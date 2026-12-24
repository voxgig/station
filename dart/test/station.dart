// Focused unit tests for the contracts the JSON corpus cannot express
// (design station.md 13): the ambient instance, the event ring + tap,
// the broker's hit/miss/refusal semantics over sekreto, the profile lookup
// walk, and the adapter half - featureBinding, the wrap-position guard,
// copy-on-inject, mock skip, hosts policy - exercised against a minimal
// duck-typed stand-in for the generated SDK's client/utility/ctx
// surface (the full pipeline is exercised by the generated-SDK
// integration flow, st-dart-sdk).
//
// Env-dependent cases (a real environment hit) need the variables the
// Makefile's `test` target exports; run standalone they skip with a
// notice rather than fail.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/voxgig_station.dart';
import '../lib/src/attach.dart' show jsonText;
import '../lib/src/descriptor.dart' show jsString;

// --- a minimal duck-typed slice of the generated SDK surface ---

class FakeUtility {
  dynamic fetcher;
}

class FakeClient {
  String mode = 'live';
  List<dynamic> features = [];
  final Map<String, dynamic> track = {};
}

class FakeFeature {
  String name;
  Map<String, dynamic> options = {};
  FakeFeature(this.name);
}

class FakeOp {
  final String? entity;
  final String name;
  final String input;
  FakeOp(this.entity, this.name, [this.input = 'match']);
}

class FakeResult {
  dynamic err;
  dynamic ok;
  FakeResult({this.err, this.ok});
}

class FakeCtx {
  dynamic client;
  dynamic utility;
  dynamic options;
  dynamic config;
  dynamic op;
  dynamic result;
  dynamic reqdata;
  dynamic reqmatch;
  final Map<String, dynamic> out = {};
  FakeCtx({this.client, this.utility, this.options, this.config});
}

Map<String, dynamic> petsConfig() => <String, dynamic>{
      'main': {
        'name': 'GnarlyPets',
        'slug': 'gnarly-pets',
        'version': '0.0.1',
        'target': 'dart',
      },
      'options': {
        'base': 'http://localhost:8903',
        'auth': {'prefix': 'Bearer'},
        'entity': {'pet': {}},
      },
      'entity': {
        'pet': {
          'fields': [
            {'name': 'name', 'kind': 'String'}
          ],
          'op': {
            'load': {
              'points': [
                {
                  'method': 'GET',
                  'orig': '/api/pet/:pet_id',
                  'parts': ['api', 'pet', ':pet_id'],
                }
              ]
            }
          }
        }
      },
      'feature': {'test': {}},
    };

// Build a bindable fake ctx: one client, the station feature at the
// guard-correct position (first; no test feature), a mutable fetcher.
FakeCtx makeCtx({dynamic inner, Map<String, dynamic>? options}) {
  final client = FakeClient();
  client.features.add(FakeFeature('station'));
  final utility = FakeUtility();
  utility.fetcher = inner ??
      (dynamic fctx, dynamic url, dynamic def) async => <String, dynamic>{
            'status': 200,
            'statusText': 'OK',
            'headers': {'content-length': '2'},
            'body': '[]',
            'json': () => [],
          };
  return FakeCtx(
    client: client,
    utility: utility,
    options: options ??
        <String, dynamic>{
          'apikey': '',
          'base': 'http://localhost:8903',
          'feature': {
            'station': {'active': true}
          },
        },
    config: petsConfig(),
  );
}

FeatureBinding? bindCtx(Station st, FakeCtx ctx) {
  return featureBinding(ctx, {'station': st, 'calleropts': {}});
}

// --- assertion helpers (dependency-free, like the omni harness) ---

void check(bool cond, String msg) {
  if (!cond) {
    throw StateError('check failed: ' + msg);
  }
}

void eq(dynamic actual, dynamic expected, String msg) {
  if (actual != expected) {
    throw StateError(
        'eq failed: ' + msg + ': expected [$expected] got [$actual]');
  }
}

class Skip implements Exception {
  Skip(this.why);
  final String why;
}

Future<void> expectCode(String code, FutureOr<void> Function() body) async {
  try {
    await body();
  } catch (e) {
    final c = e is StationError ? e.code : '';
    eq(c, code, 'error code');
    return;
  }
  throw StateError('expected StationError ' + code);
}

List<Map<String, dynamic>> ofKind(Station st, String kind) {
  return st.events().where((e) => kind == e['kind']).toList();
}

bool hasEnv(String name) => Platform.environment.containsKey(name);

Future<StationError> caught(String code, FutureOr<void> Function() body) async {
  try {
    await body();
  } on StationError catch (e) {
    eq(e.code, code, 'error code');
    return e;
  }
  throw StateError('expected StationError ' + code);
}

Map<String, dynamic> chainConfig(List<dynamic> providers) => {
      'station': 1,
      'profiles': {
        'default': {
          'secrets': {'providers': providers}
        }
      }
    };

// A stand-in HashiCorp KV v2 vault on loopback, holding `paths` under the
// default mount; any `status` other than 200 answers every request.
Future<HttpServer> stubVault(Map<String, Map<String, String>> paths,
    {int status = 200}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    const mount = '/v1/secret/data/';
    final path = req.uri.path;
    final fields =
        path.startsWith(mount) ? paths[path.substring(mount.length)] : null;
    if (200 != status) {
      req.response.statusCode = status;
    } else if ('stub-token' != req.headers.value('x-vault-token')) {
      req.response.statusCode = 403;
    } else if (null == fields) {
      req.response.statusCode = 404;
    } else {
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'data': {'data': fields}
      }));
    }
    await req.response.close();
  });
  return server;
}

Map<String, dynamic> vaultAt(HttpServer vault) => {
      'kind': 'hashicorp',
      'addr': 'http://127.0.0.1:${vault.port}',
      'token': 'stub-token',
    };

// A stand-in vault whose first answer waits for release; later ones come
// at once. Each request takes the next of `answers`, the last repeating.
class HeldVault {
  final HttpServer server;
  final Completer<void> entered = Completer<void>();
  final Completer<void> released = Completer<void>();
  int calls = 0;

  HeldVault._(this.server);

  static Future<HeldVault> start(List<String> answers) async {
    final held =
        HeldVault._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    held.server.listen((req) async {
      final answer =
          answers[held.calls < answers.length ? held.calls : answers.length - 1];
      held.calls++;
      if (1 == held.calls) {
        held.entered.complete();
        await held.released.future;
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'data': {
          'data': {'apikey': answer}
        }
      }));
      await req.response.close();
    });
    return held;
  }
}

// Register the unit cases with the shared harness (test/run.dart).
void stationCases(void Function(String, FutureOr<void> Function()) testcase) {
  // The corpus runs these through parseConfig; the refusal loadConfig
  // raises names the file, which no corpus entry can.
  testcase('config: an unpaired surrogate escape is refused', () {
    for (final literal in [
      '"joplin\$a\\ud800"',
      '"x\\uDC00y"',
      '"\\ud83d\\ud83d"',
      '"\\ude00\\ud83d"',
    ]) {
      try {
        parseConfig('{"station": 1, "profiles": {' + literal + ': {}}}');
        check(false, 'refused: ' + literal);
      } on StationError catch (err) {
        check('station_config_invalid' == err.code, 'code');
        check(
            'station_config_invalid: station.json has an unpaired surrogate '
                    'escape in ' +
                    literal ==
                err.message,
            err.message);
      }
    }
    final config = parseConfig(
        '{"pair": "\\ud83d\\ude00", "text": "\\\\ud800"}');
    check('\u{1F600}' == config['pair'], 'an escaped pair is one character');
    check('\\ud800' == config['text'], 'an escaped backslash is no escape');

    final dir = Directory.systemTemp.createTempSync('station-surrogate-');
    Directory(dir.path + '/.git').createSync();
    final file = dir.path + '/station.json';
    File(file).writeAsStringSync(
        '{"station": 1, "profiles": {"x\\ud800": {}}}');
    try {
      loadConfig(dir.path);
      check(false, 'loadConfig refuses it');
    } on StationError catch (err) {
      check(
          'station_config_invalid: station.json at ' +
                  file +
                  ' has an unpaired surrogate escape in "x\\ud800"' ==
              err.message,
          err.message);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  // The corpus is JSON text, so it cannot carry these bytes.
  testcase('config: station.json is read as UTF-8, and refused when it is not', () {
    final dir = Directory.systemTemp.createTempSync('station-utf8-');
    Directory(dir.path + '/.git').createSync();
    final file = dir.path + '/station.json';
    List<int> doc(List<int> note) => [
          ...utf8.encode('{ "station": 1, "profiles": { "default": { "sdk": '
              '{ "joplin": { "options": { "note": "'),
          ...note,
          ...utf8.encode('" } } } } } }'),
        ];
    try {
      File(file).writeAsBytesSync(doc(utf8.encode('\u00e9\u{1F600}')));
      final note = loadConfig(dir.path)['profiles']['default']['sdk']['joplin']
          ['options']['note'] as String;
      check(2 == note.runes.length && '\u00e9\u{1F600}' == note,
          'raw UTF-8 reads as its characters');

      const notUtf8 = {
        'stray': [0xe9],
        'overlong': [0xc0, 0xaf],
        'surrogate': [0xed, 0xa0, 0x80],
        'outofrange': [0xf4, 0x90, 0x80, 0x80],
        'truncated': [0xf0, 0x9f, 0x98],
      };
      for (final entry in notUtf8.entries) {
        File(file).writeAsBytesSync(doc(entry.value));
        try {
          loadConfig(dir.path);
          check(false, entry.key + ' is refused');
        } on StationError catch (err) {
          check('station_config_invalid: station.json at ' + file + ' is not UTF-8' ==
              err.message, entry.key + ': ' + err.message);
        }
      }

      File(file).writeAsBytesSync([0xef, 0xbb, 0xbf, ...doc(utf8.encode('ok'))]);
      try {
        loadConfig(dir.path);
        check(false, 'a byte order mark is refused');
      } on StationError catch (err) {
        check(err.message.contains(' is not valid JSON: '), err.message);
      }
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  // --- ambient instance (design station.md 10.2) ---

  testcase('open is idempotent; conflicting options are an error', () {
    Station.reset();
    check(null == Station.current(), 'no ambient before open');
    final st = Station.open({'config': null});
    check(identical(st, Station.open({'config': null})), 'idempotent');
    check(identical(st, Station.current()), 'current');
    return expectCode('station_open_conflict',
        () => Station.open({'config': null, 'profile': 'prod'}));
  });

  testcase('new stays isolated from the ambient instance', () {
    Station.reset();
    final ambient = Station.open({'config': null});
    final isolated = Station({'config': null});
    check(!identical(ambient, isolated), 'isolated');
    check(identical(ambient, Station.current()), 'ambient unchanged');
    Station.reset();
  });

  testcase('close is idempotent and drops the ambient slot', () {
    Station.reset();
    final st = Station.open({'config': null});
    check(false == st.closed, 'open');
    st.close();
    check(true == st.closed, 'closed');
    st.close();
    check(null == Station.current(), 'ambient dropped');
  });

  // --- construction events ---

  testcase('auto proxy degrades to solo with one warning event', () {
    final st = Station({'config': null});
    final events = st.events();
    check(events.isNotEmpty, 'warning emitted');
    eq(events[0]['kind'], 'station', 'kind');
    check(events[0]['meta']['warn'].toString().contains('running solo'),
        'warn names solo');
  });

  testcase('proxy off emits no degradation warning', () {
    final st = Station({'config': null, 'proxy': 'off'});
    eq(st.events().length, 0, 'no events');
  });

  testcase('a chain naming a sekreto plugin kind opens with no warning', () {
    final st = Station({
      'proxy': 'off',
      'config': chainConfig([
        {'kind': 'env'},
        {'kind': 'hashicorp', 'addr': 'https://vault.example', 'token': 't'}
      ]),
    });
    eq(st.events().length, 0, 'no warning');
  });

  testcase('a kind sekreto does not have is refused at open, in its words',
      () async {
    Station.reset();
    final err = await caught(
        'station_secret_error',
        () => Station.open({
              'proxy': 'off',
              'config': chainConfig([
                {'kind': 'env'},
                {'kind': 'minivault', 'file': 'secrets.vault'}
              ]),
            }));
    check(err.message.contains('unknown provider kind: minivault'),
        'sekreto refuses: ' + err.message);
    check(null == Station.current(), 'no ambient station');
  });

  testcase('close warns of a declared instance never built', () {
    final st = Station({
      'proxy': 'off',
      'config': {
        'station': 1,
        'profiles': {
          'default': {
            'sdk': {
              'typod': {'base': 'http://x'}
            }
          }
        }
      },
    });
    st.close();
    final events = st.events();
    eq(events.length, 1, 'one warning');
    eq(events[0]['meta']['warn'], 'declared instance "typod" was never built',
        'names the ref');
  });

  testcase('close warns of what no instance used', () {
    final st = Station({
      'proxy': 'off',
      'config': {
        'station': 1,
        'profiles': {
          'default': {
            'api': {
              'gnarly-pets': {'base': 'http://s'},
              'gnarly-pest': {'base': 'http://t'},
              'pets': {},
              'billing': {},
            },
            'sdk': {
              'gnarly-pets': {},
              r'gnarly-pets$us': {},
              r'pets$off': {'active': false},
            },
          }
        }
      },
    });
    bindCtx(st, makeCtx());
    final billing = makeCtx();
    billing.config['main']['slug'] = 'billing';
    bindCtx(st, billing);
    final before = st.events().length;
    st.close();
    final warns = st
        .events()
        .sublist(before)
        .where((e) => 'station' == e['kind'] && null != e['meta']?['warn'])
        .map((e) => e['meta']['warn'])
        .toList();
    eq(warns.length, 2, 'two warnings');
    eq(warns[0], r'declared instance "gnarly-pets$us" was never built',
        'the instance');
    eq(warns[1], 'api block "gnarly-pest" is referenced by no instance',
        'the api block');
  });

  // --- the event ring (design station.md 6) ---

  testcase('ring is bounded, drops oldest, and counts drops in status', () {
    final buf = EventBuffer(3);
    for (var n = 1; n <= 5; n++) {
      buf.emit({'n': n});
    }
    final events = buf.events();
    eq(events.length, 3, 'bounded');
    eq(events[0]['n'], 3, 'oldest dropped');
    eq(events[2]['n'], 5, 'newest kept');
    eq(buf.status()['buffered'], 3, 'buffered');
    eq(buf.status()['dropped'], 2, 'dropped');
  });

  testcase('tap sees events, unsubscribes, a throwing tap never fails emit',
      () {
    final st = Station({'config': null, 'proxy': 'off'});
    final seen = <Map<String, dynamic>>[];
    final untapRaise = st.tap((ev) => throw StateError('tap boom'));
    final untap = st.tap((ev) => seen.add(ev));

    st.emit({'t': 1, 'kind': 'station', 'meta': {'warn': 'w1'}});
    eq(seen.length, 1, 'tap saw the event');

    untap();
    untapRaise();
    st.emit({'t': 2, 'kind': 'station', 'meta': {'warn': 'w2'}});
    eq(seen.length, 1, 'unsubscribed');
    eq(st.status()['events']['buffered'], 2, 'both buffered');
  });

  testcase('status shape', () {
    final st = Station({'config': null, 'proxy': 'off'});
    final status = st.status();
    eq(status['mode'], 'solo', 'mode');
    eq(status['profile'], 'default', 'profile');
    eq((status['plugins'] as List).length, 0, 'plugins');
    eq(status['events']['buffered'], 0, 'buffered');
    eq(status['events']['dropped'], 0, 'dropped');
  });

  // --- the broker, over sekreto (design station.md 5) ---

  testcase('env provider resolves the sekreto env key', () async {
    if (!hasEnv('STATIONTEST_ONE_APIKEY')) {
      throw Skip('STATIONTEST_ONE_APIKEY not set - use make test');
    }
    final broker = SecretBroker(null);
    eq(await broker.value('stationtest-one', 'stationtest_one.apikey'),
        Platform.environment['STATIONTEST_ONE_APIKEY'], 'env hit');
  });

  testcase('an env store reads under its prefix', () async {
    if (!hasEnv('STATIONTEST_ONE_APIKEY')) {
      throw Skip('STATIONTEST_ONE_APIKEY not set - use make test');
    }
    final broker = SecretBroker([
      {'kind': 'env', 'prefix': 'STATIONTEST_'}
    ]);
    eq(await broker.value('p', 'one.apikey'),
        Platform.environment['STATIONTEST_ONE_APIKEY'], 'prefixed hit');
  });

  testcase('a miss is not an error: station_secret_no_value', () {
    final broker = SecretBroker([
      {'kind': 'env'}
    ]);
    return expectCode('station_secret_no_value',
        () => broker.value('p', 'stationtest_missing.apikey'));
  });

  testcase('an empty chain asks no store', () {
    if (!hasEnv('STATIONTEST_ONE_APIKEY')) {
      throw Skip('STATIONTEST_ONE_APIKEY not set - use make test');
    }
    return expectCode('station_secret_no_value',
        () => SecretBroker([]).value('p', 'stationtest_one.apikey'));
  });

  testcase(
      'a store that cannot be read fails the lookup, and an absent one is a miss',
      () async {
    final dir = Directory.systemTemp.createTempSync('station-unread-').path;
    void mode(String to) => Process.runSync('chmod', [to, '$dir/locked']);
    for (final at in [
      'folder/STATIONTEST_DEEP_APIKEY',
      'folder/.env',
      'locked/deep'
    ]) {
      Directory('$dir/$at').createSync(recursive: true);
    }
    Link('$dir/loop').createSync('$dir/loop');
    File('$dir/plain').createSync();
    mode('0');
    try {
      final unread = [
        'loop',
        'loop/deep',
        'folder',
        // Root enters any folder.
        if (FileSystemEntityType.notFound ==
            FileStat.statSync('$dir/locked/deep').type) ...[
          'locked',
          'locked/deep'
        ]
      ];
      for (final at in [...unread, 'absent/deep', 'plain', 'plain/deep']) {
        for (final store in [
          {'kind': 'file', 'dir': '$dir/$at'},
          {'kind': 'dotenv', 'file': '$dir/$at/.env'},
          {'kind': 'dotenv', 'file': '$dir/$at'},
        ]) {
          final broker = SecretBroker([
            store,
            {
              'kind': 'memory',
              'values': {'STATIONTEST_DEEP_APIKEY': 'weaker'}
            }
          ]);
          String got;
          try {
            got = await broker.value('p', 'stationtest_deep.apikey');
          } on StationError catch (e) {
            check(e.message.contains('provider cannot read'), e.message);
            got = e.code;
          }
          eq(got, unread.contains(at) ? 'station_secret_error' : 'weaker',
              '$store');
        }
      }
    } finally {
      mode('700');
      Directory(dir).deleteSync(recursive: true);
    }
  });

  testcase('dotenv and memory stores answer through sekreto', () async {
    final dir = Directory.systemTemp.createTempSync('station-dotenv-');
    try {
      File('${dir.path}/.env')
          .writeAsStringSync('STATIONTEST_DOT_APIKEY=dot-value\n');
      final broker = SecretBroker([
        {'kind': 'dotenv', 'file': '${dir.path}/.env'},
        {
          'kind': 'memory',
          'values': {
            'STATIONTEST_MEM_APIKEY': 'mem-value',
            'STATIONTEST_NUM_APIKEY': 42
          }
        },
      ]);
      eq(await broker.value('p', 'stationtest_dot.apikey'), 'dot-value',
          'dotenv');
      eq(await broker.value('p', 'stationtest_mem.apikey'), 'mem-value',
          'memory');
      eq(await broker.value('p', 'stationtest_num.apikey'), '42',
          'a memory value is a string');
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  testcase('a memory store: a number is its text, and a null falls through',
      () async {
    final profile = resolveProfile({
      'station': 1,
      'profiles': {
        'default': {
          'secrets': {
            'providers': [
              {
                'kind': 'memory',
                'values': {'PAD_APIKEY': 5.0, 'ODD_APIKEY': null}
              },
              {
                'kind': 'memory',
                'values': {'PAD_APIKEY': 'weaker', 'ODD_APIKEY': 'odd-key'}
              },
            ]
          }
        }
      }
    }, 'default');
    final broker = SecretBroker(profile['providers']);
    eq(await broker.value('pad', 'pad.apikey'), '5', 'the number');
    eq(await broker.value('odd', 'odd.apikey'), 'odd-key', 'the null');
    eq(broker.scrub('k=5'), 'k=[redacted]', 'scrubbed as it was sent');
  });

  testcase('a resolved value is scrubbed in its encoded form too', () async {
    final broker = SecretBroker([
      {
        'kind': 'memory',
        'values': {'STATIONTEST_ENC_APIKEY': 'a b/c!'}
      },
    ]);
    eq(await broker.value('p', 'stationtest_enc.apikey'), 'a b/c!',
        'resolved');
    eq(broker.scrub('q=a%20b%2Fc%21&r=a b/c!'), 'q=[redacted]&r=[redacted]',
        'the placed form and the value');
  });

  testcase('a store that cannot answer errs, never falls through', () async {
    final dir = Directory.systemTemp.createTempSync('station-dotenv-');
    try {
      final broker = SecretBroker([
        {'kind': 'dotenv', 'file': dir.path},
        {
          'kind': 'memory',
          'values': {'STATIONTEST_CHAIN_APIKEY': 'weaker'}
        },
      ]);
      final err = await caught('station_secret_error',
          () => broker.value('p', 'stationtest_chain.apikey'));
      check(err.message.contains('dotenv provider cannot read'),
          'sekreto says why: ' + err.message);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  testcase('an env hit earlier in the chain never reaches a later store',
      () async {
    if (!hasEnv('STATIONTEST_FIRST_APIKEY')) {
      throw Skip('STATIONTEST_FIRST_APIKEY not set - use make test');
    }
    final broker = SecretBroker([
      {'kind': 'env'},
      {'kind': 'hashicorp'}
    ]);
    eq(await broker.value('p', 'stationtest_first.apikey'),
        Platform.environment['STATIONTEST_FIRST_APIKEY'], 'hit');
  });

  testcase('an invalid secret name is a station_secret_error', () async {
    final broker = SecretBroker([
      {'kind': 'memory', 'values': <String, String>{}}
    ]);
    final err = await caught(
        'station_secret_error', () => broker.value('p', 'Not A Name'));
    check(err.message.contains('invalid name'), 'sekreto says why');
  });

  testcase('envkey refuses what sekreto refuses, as a station error', () {
    eq(envkey('stationtest_one.apikey'), 'STATIONTEST_ONE_APIKEY', 'key');
    eq(envkey('one.apikey', 'STATIONTEST_'), 'STATIONTEST_ONE_APIKEY',
        'prefixed');
    check(!validname('Not A Name'), 'invalid');
    return expectCode('station_secret_error', () => envkey('Not A Name'));
  });

  testcase('hoisted values win over the chain', () async {
    final broker = SecretBroker([
      {'kind': 'env'}
    ]);
    broker.hoist('solardemo', 'resident-key');
    eq(await broker.value('solardemo', 'x.apikey'), 'resident-key',
        'override');
  });

  testcase('a refresh reads a rotated store again', () async {
    final dir = Directory.systemTemp.createTempSync('station-secretdir-');
    try {
      final file = File('${dir.path}/STATIONTEST_ROT_APIKEY')
        ..writeAsStringSync('one\n');
      final broker = SecretBroker([
        {'kind': 'file', 'dir': dir.path}
      ]);
      eq(await broker.value('p', 'stationtest_rot.apikey'), 'one', 'read');
      file.writeAsStringSync('two\n');
      eq(await broker.value('p', 'stationtest_rot.apikey'), 'one', 'cached');
      broker.refresh();
      eq(await broker.value('p', 'stationtest_rot.apikey'), 'two', 'rotated');
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  testcase("a vault read answers through sekreto's hashicorp kind", () async {
    final vault = await stubVault({
      'stationtest_vault': {'apikey': 'vault-value'}
    });
    try {
      final broker = SecretBroker([vaultAt(vault)]);
      eq(await broker.value('p', 'stationtest_vault.apikey'), 'vault-value',
          'vault hit');
      await expectCode('station_secret_no_value',
          () => broker.value('p', 'stationtest_absent.apikey'));
    } finally {
      await vault.close(force: true);
    }
  });

  testcase('a lookup a refresh overtook answers, and caches nothing',
      () async {
    final vault = await HeldVault.start(['old', 'new']);
    try {
      final broker = SecretBroker([vaultAt(vault.server)]);
      final pending = broker.value('p', 'held.apikey');
      await vault.entered.future;
      broker.refresh();
      vault.released.complete();
      eq(await pending, 'old', 'the overtaken lookup answers');
      eq(await broker.value('p', 'held.apikey'), 'new', 'read again');
      eq(await broker.value('p', 'held.apikey'), 'new', 'cached');
      eq(vault.calls, 2, 'the broker caches what it read after the refresh');
      eq(broker.scrub('old new'), '[redacted] [redacted]', 'both scrubbed');
    } finally {
      await vault.server.close(force: true);
    }
  });

  testcase('a vault that cannot answer errs, never falls through', () async {
    final vault = await stubVault({}, status: 500);
    try {
      final broker = SecretBroker([
        vaultAt(vault),
        {
          'kind': 'memory',
          'values': {'STATIONTEST_VAULT_APIKEY': 'weaker'}
        },
      ]);
      final err = await caught('station_secret_error',
          () => broker.value('p', 'stationtest_vault.apikey'));
      check(err.message.contains('hashicorp error: 500'),
          'sekreto says why: ' + err.message);
      check(!err.message.contains('stub-token'), 'the token stays out');
    } finally {
      await vault.close(force: true);
    }
  });

  testcase('scrub is exact-value with no length floor', () {
    final broker = SecretBroker(null);
    broker.hoist('a', 'k');
    broker.hoist('b', 'long-secret-value');
    final out = broker.scrub('got k and long-secret-value back');
    check(!out.contains('long-secret-value'), 'long value scrubbed');
    check(out.contains('[redacted]'), 'redaction marker');
    check(!out.contains(' k '), 'one-char value scrubbed');
  });

  testcase('scrub matches every form against the original text', () {
    for (final held in [
      ['%', 'secret!'],
      ['secret!', '%'],
    ]) {
      final broker = SecretBroker(null);
      broker.hoist('a', held[0]);
      broker.hoist('b', held[1]);
      eq(broker.scrub('token=secret%21'), 'token=[redacted]', held.join(' '));
    }
    final broker = SecretBroker(null);
    broker.hoist('a', 'ab!');
    broker.hoist('b', '!c');
    eq(broker.scrub('x=ab%21c&y=!c'), 'x=[redacted]&y=[redacted]',
        'forms that overlap in the text are one span');
  });

  testcase('redact runs the broker scrub through the station', () {
    final st = Station({'config': null, 'proxy': 'off'});
    st.hoist('solardemo', 'sekrit');
    check(!st.redact('a sekrit b').contains('sekrit'), 'scrubbed');
  });

  // --- profile lookup (design station.md 3.5) ---

  testcase('findConfigFile walks cwd upward', () {
    final base = Directory.systemTemp.createTempSync('station-test-');
    try {
      final nested = Directory(base.path + '/a/b')..createSync(recursive: true);
      File(base.path + '/station.json').writeAsStringSync('{ "station": 1 }');
      final found = findConfigFile(nested.path);
      eq(found, base.path + Platform.pathSeparator + 'station.json', 'found');
      final config = loadConfig(nested.path);
      eq(config['station'], 1, 'parsed');
    } finally {
      base.deleteSync(recursive: true);
    }
  });

  testcase('profile selection: option beats env beats default', () {
    eq(selectProfile('prod'), 'prod', 'option wins');
    if (!hasEnv('VOXGIG_STATION_PROFILE')) {
      eq(selectProfile(null), 'default', 'default');
      eq(selectProfile(''), 'default', 'empty option is no option');
    }
  });

  // --- canonical serializer edges beyond the corpus ---

  testcase('canonical serializer escapes control characters JSON-style', () {
    eq(canonicalSerialize('a' + String.fromCharCode(1) + 'b\nc'),
        '"a\\u0001b\\nc"', 'escapes');
  });

  testcase('canonical serializer escapes a surrogate with no partner', () {
    eq(canonicalSerialize('a\uD800b\uDC00\u{1F600}'), '"a\\ud800b\\udc00\u{1F600}"', 'text');
    // Node sorts such a surrogate as U+FFFD, so the two here are equal and
    // keep their order.
    eq(
        canonicalSerialize(
            {'\u{1F600}': 1, '\uFFFF': 2, '\uDFFF': 3, '\uD800': 4, '\uE000': 5}),
        '{"\uE000":5,"\\udfff":3,"\\ud800":4,"\uFFFF":2,"\u{1F600}":1}',
        'names');
  });

  // Each text is node's JSON.stringify of the number, or its String().
  testcase('canonical: a number is written as the canonical writes it', () {
    final cases = <List<Object>>[
      [9223372036854775807.0, '9223372036854776000'],
      [-9223372036854775808.0, '-9223372036854776000'],
      [9007199254740991.0, '9007199254740991'],
      [4611686018427387904.0, '4611686018427388000'],
      [18446744073709551615.0, '18446744073709552000'],
      [1e19, '10000000000000000000'],
      [1e20, '100000000000000000000'],
      [1e21, '1e+21'],
      [9.5e21, '9.5e+21'],
      [1.5e300, '1.5e+300'],
      [double.maxFinite, '1.7976931348623157e+308'],
      [5e-324, '5e-324'],
      [1 / 17592186044416, '5.684341886080802e-14'],
      [1 / 33554432, '2.9802322387695312e-8'],
      [82575135323620.125, '82575135323620.12'],

      [1e-7, '1e-7'],
      [-2.5e-10, '-2.5e-10'],
      [0.000001, '0.000001'],
      [0.1 + 0.2, '0.30000000000000004'],
      [123456.789, '123456.789'],
      [-123.456, '-123.456'],
      [1.5, '1.5'],
      [100.0, '100'],
      [0.0, '0'],
      [-0.0, '0'],
      [double.infinity, 'null'],
      [double.negativeInfinity, 'null'],
      [double.nan, 'null'],
      [9223372036854775807, '9223372036854776000'],
      [-9223372036854775808, '-9223372036854776000'],
      [9007199254740993, '9007199254740992'],
      [100, '100'],
    ];
    for (final c in cases) {
      eq(canonicalSerialize(c[0]), c[1], '${c[1]}');
    }

    final doc = parseConfig('{ "least": 5e-324, "limit": 9223372036854775807, "over": 1e400, '
        '"past": 18446744073709551615, "huge": 99999999999999999999999 }');
    eq(
        canonicalSerialize(doc),
        '{"huge":1e+23,"least":5e-324,"limit":9223372036854776000,'
        '"over":null,"past":18446744073709552000}',
        'a parsed document');

    // A header's number and the link's version.
    final strings = <List<Object>>[
      [double.infinity, 'Infinity'],
      [double.negativeInfinity, '-Infinity'],
      [double.nan, 'NaN'],
      [9223372036854775807, '9223372036854776000'],
      [0.1 + 0.2, '0.30000000000000004'],
      [1234567.5, '1234567.5'],
      [1e21, '1e+21'],
      [100.0, '100'],
      [9007199254740993, '9007199254740992'],
    ];
    for (final s in strings) {
      eq(jsString(s[0]), s[1], 'String ${s[1]}');
    }

    // The link writes JSON.stringify's text, in the order it was given.
    eq(
        jsonText(<String, dynamic>{
          't': 1e21,
          'none': double.nan,
          'big': 9223372036854775807,
          'list': [1e-6, double.negativeInfinity, 100.0],
        }),
        '{"t":1e+21,"none":null,"big":9223372036854776000,"list":[0.000001,null,100]}',
        "the link's text");

    final descriptor = normalizeDescriptor(<String, dynamic>{
      'main': {'name': 'Pad', 'slug': 'pad', 'version': 100.0, 'target': 1e21},
      'options': {
        'server': {'port': 9223372036854775807}
      },
    }).descriptor;
    eq(
        [descriptor['version'], descriptor['target'], descriptor['server'][0]['value']]
            .join(' '),
        '100 1e+21 9223372036854776000',
        "a descriptor's numbers as String text");
  });

  testcase('envtoken trims and collapses non-alphanumerics', () {

    eq(envtoken('gnarly-pets'), 'GNARLY_PETS', 'hyphen');
    eq(envtoken('Weird--Name..2'), 'WEIRD_NAME_2', 'runs collapse');
    eq(envtoken(null), '', 'null');
  });

  testcase('normalize: auth-inactive config plans no credential', () {
    final normalized = normalizeDescriptor(<String, dynamic>{
      'main': {
        'name': 'Solardemo',
        'slug': 'solardemo',
        'version': '1.2.3',
        'target': 'dart',
      },
      'options': {'base': 'http://localhost:8901'},
      'entity': {},
      'feature': {},
    });
    eq(normalized.warnings.length, 0, 'no warnings');
    eq(normalized.descriptor['auth']['active'], false, 'inactive');
    eq(normalized.descriptor['auth']['secretname'], 'solardemo.apikey',
        'name still derived');
    eq(normalized.descriptor['target'], 'dart', 'target');
  });

  // --- the adapter half (design station.md 3) ---

  testcase('featureBinding without a station is an inert no-op', () {
    Station.reset();
    final ctx = makeCtx();
    check(null == featureBinding(ctx, {'active': true}), 'null binding');
    check(ctx.utility.fetcher is! StationTransport, 'transport untouched');
  });

  testcase('featureBinding registers and wraps, writing nothing into the options', () {
    final st = Station({'config': null, 'proxy': 'off'});
    final ctx = makeCtx();
    final before = canonicalSerialize(ctx.options);
    final binding = bindCtx(st, ctx);
    check(null != binding, 'bound');
    eq(binding!.slug, 'gnarly-pets', 'slug');
    eq(canonicalSerialize(ctx.options), before, 'the options as given');
    check(ctx.utility.fetcher is StationTransport, 'transport wrapped');
    eq(ofKind(st, 'construct').length, 1, 'construct event');
    eq(st.plugins().length, 1, 'registered');
    eq(st.plugins()[0]['rung'], 'R1', 'rung');
    final d = st.descriptorOf('gnarly-pets');
    eq(d['envtoken'], 'GNARLY_PETS', 'envtoken');
    eq(d['auth']['secretname'], 'gnarly_pets.apikey', 'secretname');
    check(st.canonicalDescriptor('gnarly-pets').startsWith('{"auth":'),
        'canonical form sorted');
  });

  testcase('a second arrival on the same client is inert', () {
    final st = Station({'config': null, 'proxy': 'off'});
    final ctx = makeCtx();
    check(null != bindCtx(st, ctx), 'first binds');
    check(null == bindCtx(st, ctx), 'second inert');
    eq(ofKind(st, 'construct').length, 1, 'one construct event');
  });

  testcase('binding a second client of the same SDK is station_bound_twice',
      () {
    final st = Station({'config': null, 'proxy': 'off'});
    check(null != bindCtx(st, makeCtx()), 'first binds');
    return expectCode('station_bound_twice', () => bindCtx(st, makeCtx()));
  });

  testcase('a credential the SDK holds itself is held to scrub, and warned of once', () {
    final st = Station({'config': null, 'proxy': 'off'});
    final ctx = makeCtx();
    ctx.options['apikey'] = 'resident-secret';
    check(null != bindCtx(st, ctx), 'bound');
    eq(ctx.options['apikey'], 'resident-secret', 'the SDK keeps what it holds');
    check(!st.redact('x resident-secret y').contains('resident-secret'),
        'held to scrub');
    final warns = [
      for (final ev in st.events())
        if ('station' == ev['kind'] && null != ev['meta']?['warn'])
          ev['meta']['warn'].toString()
    ];
    eq(warns.length, 1, 'one warning');
    check(
        warns[0].contains('[apikey]') &&
            warns[0].contains('construct the SDK through station'),
        warns[0]);
  });

  testcase('connect keeps as and instance out of the SDK options', () {
    final st = Station({'config': null, 'proxy': 'off'});
    dynamic built;
    String keys() => ((built as Map).keys.toList()..sort()).join(',');

    st.connect((dynamic options) => built = options,
        {'as': 'spare', 'base': 'http://x'});
    eq(keys(), 'base,extend,feature', 'sdk options');
    eq(built['feature']['station']['as'], 'spare', 'as rides the entry');

    st.connect((dynamic options) => built = options,
        {'instance': r'gnarly-pets$spare'});
    eq(keys(), 'extend,feature', 'sdk options');
    eq(built['feature']['station']['instance'], r'gnarly-pets$spare',
        'instance rides the entry');
  });

  testcase('connect and adopt hand a named instance its declared options', () {
    final st = Station({
      'config': {
        'station': 1,
        'profiles': {
          'default': {
            'sdk': {
              'notes': {
                'base': 'http://127.0.0.1:9',
                'options': {
                  'headers': {'x-api-version': '2022-06-28'},
                  'prefix': '/v1',
                },
              },
            },
          },
        },
      },
      'proxy': 'off',
    });
    final seen = <String>[];
    dynamic record(dynamic options) {
      final plain = Map<String, dynamic>.from(options as Map)
        ..remove('feature')
        ..remove('extend');
      seen.add(canonicalSerialize(plain));
      return plain;
    }

    st.connect(record, {'instance': 'notes'});
    st.adopt(record, {'instance': 'notes'});
    st.connect(record, {
      'feature': {
        'station': {'instance': 'notes'}
      }
    });
    final want = canonicalSerialize({
      'base': 'http://127.0.0.1:9',
      'headers': {'x-api-version': '2022-06-28'},
      'prefix': '/v1',
    });
    eq(seen.length, 3, 'three constructions');
    for (final one in seen) {
      eq(one, want, 'the block options reach the SDK');
    }

    st.connect(record, {
      'as': r'notes$',
      'headers': {'x-caller': 'yes'},
      'suffix': '.json',
    });
    eq(
        seen[3],
        canonicalSerialize({
          'base': 'http://127.0.0.1:9',
          'headers': {'x-caller': 'yes'},
          'prefix': '/v1',
          'suffix': '.json',
        }),
        'the caller wins per top-level key, as in build()');
  });

  testcase('an unnamed connect warns that declared options cannot reach', () {
    final st = Station({
      'config': {
        'station': 1,
        'profiles': {
          'default': {
            'sdk': {
              'gnarly-pets': {
                'options': {
                  'headers': {'x-api-version': '1'}
                },
              },
            },
          },
        },
      },
      'proxy': 'off',
    });
    // A generated SDK runs its extend features as it constructs, so the
    // registry holds the client connect returns.
    dynamic generated(dynamic options) {
      final ctx = makeCtx(options: options as Map<String, dynamic>);
      for (final f in options['extend'] as List) {
        f.init(ctx, options['feature']['station']);
      }
      return ctx.client;
    }

    final client = st.connect(generated, {'prefix': '/mine'});
    check(null != st.boundEntry(client), 'bound');
    final warns = st
        .events()
        .where((ev) =>
            'gnarly-pets' == ev['plugin'] && null != ev['meta']?['warn'])
        .map((ev) => ev['meta']['warn'].toString())
        .toList();
    eq(warns.length, 1, 'one warning');
    check(warns[0].contains('[headers]'), 'names the options: ' + warns[0]);
    check(warns[0].contains('{ instance: "gnarly-pets" }'),
        'names the fix: ' + warns[0]);
  });

  testcase('a vault value reaches the wire through the transport', () async {
    final vault = await stubVault({
      'gnarly_pets': {'apikey': 'vault-key'}
    });
    try {
      final st = Station({
        'config': chainConfig([vaultAt(vault)]),
        'proxy': 'off',
      });
      dynamic seendef;
      final ctx =
          makeCtx(inner: (dynamic fctx, dynamic url, dynamic def) async {
        seendef = def;
        return {'status': 200, 'headers': {'content-length': '2'}};
      });
      final binding = bindCtx(st, ctx)!;
      final opctx = FakeCtx(client: ctx.client, utility: ctx.utility);
      binding.prePoint(opctx);

      final fetchdef = <String, dynamic>{
        'method': 'GET',
        'headers': <String, dynamic>{
          'authorization': 'Bearer [station:gnarly-pets]'
        },
      };
      final res = await ctx.utility.fetcher(
          opctx, 'http://localhost:8903/api/pet/p1', fetchdef);
      eq(res['status'], 200, 'response through');
      eq(seendef['headers']['authorization'], 'Bearer vault-key',
          'the wire got the vault value');
      eq(st.redact('key=vault-key'), 'key=[redacted]', 'held for redact');
    } finally {
      await vault.close(force: true);
    }
  });

  testcase('copy-on-inject: the wire gets the value, ctx keeps the placeholder',
      () async {
    if (!hasEnv('GNARLY_PETS_APIKEY')) {
      throw Skip('GNARLY_PETS_APIKEY not set - use make test');
    }
    final apikey = Platform.environment['GNARLY_PETS_APIKEY'];
    final st = Station({'config': null, 'proxy': 'off'});
    dynamic seendef;
    final ctx = makeCtx(inner: (dynamic fctx, dynamic url, dynamic def) async {
      seendef = def;
      return {'status': 200, 'headers': {'content-length': '2'}};
    });
    final binding = bindCtx(st, ctx)!;

    final opctx = FakeCtx(client: ctx.client, utility: ctx.utility);
    binding.prePoint(opctx);

    final fetchdef = <String, dynamic>{
      'method': 'GET',
      'headers': <String, dynamic>{
        'authorization': 'Bearer [station:gnarly-pets]'
      },
    };
    final res = await ctx.utility.fetcher(
        opctx, 'http://localhost:8903/api/pet/p1', fetchdef);
    eq(res['status'], 200, 'response through');

    eq(seendef['headers']['authorization'], 'Bearer ' + apikey!,
        'wire got the real value');
    eq(fetchdef['headers']['authorization'], 'Bearer [station:gnarly-pets]',
        'the ctx-reachable fetchdef keeps the placeholder');

    final http = ofKind(st, 'http');
    eq(http.length, 1, 'one http event');
    eq(http[0]['http']['status'], 200, 'status');
    eq(http[0]['http']['path'], '/api/pet/p1', 'path');
    eq(http[0]['corr'], opctx.out[r'station$']['corr'], 'correlated');

    binding.preDone(opctx..result = FakeResult(ok: true));
    final op = ofKind(st, 'op');
    eq(op.length, 1, 'one op event');
    eq(op[0]['corr'], http[0]['corr'], 'op/http correlate');
    eq(op[0]['op']['outcome'], 'ok', 'outcome');
  });

  testcase('a query-placed credential reaches the wire encoded, and nothing else',
      () async {
    final st = Station({'config': null, 'proxy': 'off'});
    dynamic seenurl;
    dynamic seendef;
    final ctx =
        makeCtx(inner: (dynamic fctx, dynamic wireurl, dynamic def) async {
      seenurl = wireurl;
      seendef = def;
      return {'status': 200, 'headers': {}};
    });
    st.hoist('gnarly-pets', 'tok!en 1');
    bindCtx(st, ctx);

    const url = 'http://localhost:8903/api/pet/p1?fields=id%2Ctitle&token='
        '%5Bstation%3Agnarly-pets%5D';
    final fetchdef = <String, dynamic>{
      'url': url,
      'method': 'GET',
      'headers': <String, dynamic>{},
    };
    await ctx.utility.fetcher(FakeCtx(client: ctx.client), url, fetchdef);

    const wire =
        'http://localhost:8903/api/pet/p1?fields=id%2Ctitle&token=tok%21en%201';
    eq(seenurl, wire, 'the value reaches the wire encoded');
    eq(seendef['url'], wire, 'the sent fetchdef url agrees');
    eq(fetchdef['url'], url, 'the ctx-reachable fetchdef keeps the placeholder');
    final events = st.events().toString();
    check(!events.contains('tok%21en%201') && !events.contains('tok!en 1'),
        'events carry no value');
  });

  testcase('a transport error quoting the placed URL is scrubbed', () async {
    const url = 'http://localhost:8903/api/pet/p1?token=%5Bstation%3Agnarly-pets%5D';

    // Thrown, and returned as a value (the generated pipeline's iserr).
    for (final raise in [true, false]) {
      final st = Station({'config': null, 'proxy': 'off'});
      final ctx =
          makeCtx(inner: (dynamic fctx, dynamic wireurl, dynamic def) async {
        final failure = Exception('failed: GET ' + wireurl.toString());
        if (raise) {
          throw failure;
        }
        return failure;
      });
      st.hoist('gnarly-pets', 'tok!en 1');
      bindCtx(st, ctx);

      dynamic err;
      try {
        err = await ctx.utility.fetcher(FakeCtx(client: ctx.client), url,
            <String, dynamic>{'url': url, 'method': 'GET', 'headers': {}});
      } catch (e) {
        err = e;
      }
      final text = err.toString();
      check(err is ScrubbedError, 'scrubbed copy: ' + text);
      check(!text.contains('tok%21en%201'), 'scrubbed: ' + text);
      check(text.contains('[redacted]'), 'scrub marker: ' + text);
      check(!st.events().toString().contains('tok%21en%201'),
          'events carry no value');
    }
  });

  testcase('a transport error keeping the placed URL in a field is scrubbed',
      () async {
    // Long enough that the error's text shows only the start of it.
    final url = 'http://localhost:8x03/api/pet/p1/' +
        'x' * 60 +
        '?token=%5Bstation%3Agnarly-pets%5D';
    final st = Station({'config': null, 'proxy': 'off'});
    final ctx =
        makeCtx(inner: (dynamic fctx, dynamic wireurl, dynamic def) async {
      return Uri.parse(wireurl.toString());
    });
    st.hoist('gnarly-pets', 'tok!en 1');
    bindCtx(st, ctx);

    dynamic err;
    try {
      err = await ctx.utility.fetcher(FakeCtx(client: ctx.client), url,
          <String, dynamic>{'url': url, 'method': 'GET', 'headers': {}});
    } catch (e) {
      err = e;
    }
    check(err is ScrubbedError, 'scrubbed copy: ' + err.runtimeType.toString());
    check(!err.toString().contains('tok%21en%201'),
        'scrubbed: ' + err.toString());
  });

  testcase('a transport error quoting only the fetchdef url is scrubbed',
      () async {
    const url = 'http://localhost:8903/api/pet/p1';
    const defurl = url + '?token=%5Bstation%3Agnarly-pets%5D';

    for (final raise in [true, false]) {
      final st = Station({'config': null, 'proxy': 'off'});
      final ctx =
          makeCtx(inner: (dynamic fctx, dynamic wireurl, dynamic def) async {
        final failure = Exception('failed: GET ' + def['url'].toString());
        if (raise) {
          throw failure;
        }
        return failure;
      });
      st.hoist('gnarly-pets', 'tok!en 1');
      bindCtx(st, ctx);

      dynamic err;
      try {
        err = await ctx.utility.fetcher(FakeCtx(client: ctx.client), url,
            <String, dynamic>{'url': defurl, 'method': 'GET', 'headers': {}});
      } catch (e) {
        err = e;
      }
      final text = err.toString();
      check(!text.contains('tok%21en%201'), 'scrubbed: ' + text);
      check(text.contains('[redacted]'), 'scrub marker: ' + text);
    }
  });

  testcase('no injection into mock transports', () async {
    final st = Station({'config': null, 'proxy': 'off'});
    dynamic seendef;
    final ctx = makeCtx(inner: (dynamic fctx, dynamic url, dynamic def) async {
      seendef = def;
      return {'status': 200, 'headers': {}};
    });
    bindCtx(st, ctx);
    ctx.client.mode = 'test';
    final fetchdef = <String, dynamic>{
      'method': 'GET',
      'headers': {'authorization': 'Bearer [station:gnarly-pets]'},
    };
    await ctx.utility.fetcher(
        FakeCtx(client: ctx.client), 'http://localhost:8903/api/pet/p1',
        fetchdef);
    eq(seendef['headers']['authorization'], 'Bearer [station:gnarly-pets]',
        'placeholder rode through untouched');
    eq(ofKind(st, 'http').length, 1, 'the mock attempt is still observed');
  });

  testcase('an http event keeps no userinfo of a URL reported whole', () async {
    eq(withoutUserinfo('https://u:s3cret@h x/y'), 'https://h x/y', 'a space in the host');
    eq(withoutUserinfo('https://u:p@h:99999/x'), 'https://h:99999/x', 'a port out of range');
    eq(withoutUserinfo('https://h x/y@z'), 'https://h x/y@z', 'an @ after the authority');
    eq(withoutUserinfo('/a@b'), '/a@b', 'a relative reference');

    final st = Station({'config': null, 'proxy': 'off'});
    final ctx = makeCtx();
    bindCtx(st, ctx);
    ctx.client.mode = 'test';
    for (final url in ['https://u:s3cret@h x/y', 'https://u:p@h:99999/x', 'https://u:p@ss@h/x']) {
      await ctx.utility.fetcher(FakeCtx(client: ctx.client), url,
          <String, dynamic>{'method': 'GET', 'headers': {}});
    }
    for (final e in ofKind(st, 'http')) {
      final shown = '${e['http']['host']} ${e['http']['path']}';
      check(!shown.contains('s3cret') && !shown.contains('@'), shown);
    }
  });

  testcase('a missing secret is station_secret_no_value on the op path',
      () async {
    if (hasEnv('GNARLY_PETS_APIKEY')) {
      // The value resolving would defeat this case; use a slug-less name.
      return;
    }
    final st = Station({'config': null, 'proxy': 'off'});
    final ctx = makeCtx();
    bindCtx(st, ctx);
    final res = await ctx.utility.fetcher(
        FakeCtx(client: ctx.client), 'http://localhost:8903/api/pet/p1',
        <String, dynamic>{'method': 'GET', 'headers': {}});
    check(res is StationError, 'error value, not a throw');
    eq((res as StationError).code, 'station_secret_no_value', 'code');
    final errs = ofKind(st, 'error');
    eq(errs.length, 1, 'error event');
    eq(errs[0]['err']['code'], 'station_secret_no_value', 'event code');
  });

  testcase('hosts policy: denial and manual redirects', () async {
    final st = Station({
      'proxy': 'off',
      'config': {
        'station': 1,
        'profiles': {
          'default': {
            'sdk': {
              'gnarly-pets': {
                'policy': {
                  'hosts': ['api.ok']
                }
              }
            }
          }
        }
      },
    });
    dynamic seendef;
    final ctx = makeCtx(inner: (dynamic fctx, dynamic url, dynamic def) async {
      seendef = def;
      return {'status': 200, 'headers': {}};
    });
    // Auth-inactive keeps injection out of the way of this case.
    (ctx.config['options'] as Map).remove('auth');
    bindCtx(st, ctx);

    final denied = await ctx.utility.fetcher(FakeCtx(client: ctx.client),
        'http://api.evil/x', <String, dynamic>{'method': 'GET', 'headers': {}});
    check(denied is StationError, 'denied is an error value');
    eq((denied as StationError).code, 'station_host_allow', 'code');
    check(null == seendef, 'inner never called');

    final allowed = await ctx.utility.fetcher(FakeCtx(client: ctx.client),
        'http://api.ok/x', <String, dynamic>{'method': 'GET', 'headers': {}});
    eq(allowed['status'], 200, 'allowed through');
    eq(seendef['redirect'], 'manual',
        'redirects come back manual under a hosts policy');
  });

  // An IPv6 host keeps its brackets, and neither a port nor the userinfo,
  // a raw `@` in its password among it, reaches the host.
  Future<List<dynamic>> modeRequest(Map<String, dynamic> policy,
      [String mode = 'live']) async {
    final st = Station({
      'proxy': 'off',
      'config': {
        'station': 1,
        'profiles': {
          'default': {
            'sdk': {
              'gnarly-pets': {'policy': policy}
            }
          }
        }
      },
    });
    var called = false;
    final ctx = makeCtx(inner: (dynamic fctx, dynamic url, dynamic def) async {
      called = true;
      return {'status': 200, 'headers': {}};
    });
    (ctx.config['options'] as Map).remove('auth');
    bindCtx(st, ctx);
    ctx.client.mode = mode;
    final out = await ctx.utility.fetcher(FakeCtx(client: ctx.client),
        'http://localhost:8903/x', <String, dynamic>{'method': 'GET', 'headers': {}});
    return [st, out, called];
  }

  testcase('policy mode block refuses with its own code', () async {
    for (final policy in [
      {'mode': 'block'},
      {
        'mode': 'block',
        'hosts': ['localhost']
      },
    ]) {
      final got = await modeRequest(policy);
      final out = got[1];
      check(false == got[2], 'the transport is not called');
      eq(out is StationError ? out.code : null, 'station_blocked', '$policy');
      check(out.toString().contains('mode "block"'), out.toString());
      final codes = ofKind(got[0] as Station, 'error')
          .map((e) => (e['err'] as Map)['code'])
          .toList();
      eq(codes.join(','), 'station_blocked', 'one error event');
    }
  });

  testcase("an api block's policy reaches an instance with no sdk block",
      () async {
    final cases = [
      [
        <String, dynamic>{'mode': 'block'},
        'http://localhost:8903/x',
        'station_blocked'
      ],
      [
        <String, dynamic>{
          'hosts': ['api.good.example']
        },
        'http://evil.example/x',
        'station_host_allow'
      ],
    ];
    for (final c in cases) {
      final st = Station({
        'proxy': 'off',
        'config': {
          'station': 1,
          'profiles': {
            'default': {
              'api': {
                'gnarly-pets': {'policy': c[0]}
              }
            }
          }
        },
      });
      final ctx = makeCtx(
          inner: (dynamic fctx, dynamic url, dynamic def) async =>
              {'status': 200, 'headers': {}});
      (ctx.config['options'] as Map).remove('auth');
      bindCtx(st, ctx);
      final out = await ctx.utility.fetcher(FakeCtx(client: ctx.client), c[1],
          <String, dynamic>{'method': 'GET', 'headers': {}});
      eq(out is StationError ? out.code : null, c[2], '${c[0]}');
    }
  });

  testcase('policy modes that need a proxy fail station_no_proxy', () async {
    for (final mode in ['record', 'replay', 'mock']) {
      final got = await modeRequest({'mode': mode});
      final out = got[1];
      eq(out is StationError ? out.code : null, 'station_no_proxy', mode);
    }
  });

  testcase('policy mode live or absent passes, and only live is gated',
      () async {
    final cases = [
      [<String, dynamic>{'mode': 'live'}, 'live'],
      [
        <String, dynamic>{
          'hosts': ['localhost']
        },
        'live'
      ],
      [<String, dynamic>{'mode': 'block'}, 'test'],
    ];
    for (final c in cases) {
      final got = await modeRequest(c[0] as Map<String, dynamic>, c[1] as String);
      check(got[1] is! StationError && true == got[2], '${c[0]} in ${c[1]}');
    }
  });

  testcase('the hosts policy compares the hostname URL.hostname reads',
      () async {
    final cases = [
      ['[::1]', 'http://[::1]:8080/x', true],
      ['[::1]', 'http://[::2]:8080/x', false],
      ['api.test', 'https://api.test:443/x', true],
      ['api.test', 'https://evil.test:443/x', false],
      ['api.test', 'https://u:p@ss@api.test/x', true],
      ['api.test', 'https://api.test:x@evil.test/x', false],
      ['api.test', 'https://API.TEST/x', true],
      ['api.test', 'https://EVIL.TEST/x', false],
    ];
    for (final c in cases) {
      final st = Station({
        'proxy': 'off',
        'config': {
          'station': 1,
          'profiles': {
            'default': {
              'sdk': {
                'gnarly-pets': {
                  'policy': {
                    'hosts': [c[0]]
                  }
                }
              }
            }
          }
        },
      });
      final ctx = makeCtx(
          inner: (dynamic fctx, dynamic url, dynamic def) async =>
              {'status': 200, 'headers': {}});
      (ctx.config['options'] as Map).remove('auth');
      bindCtx(st, ctx);
      final out = await ctx.utility.fetcher(FakeCtx(client: ctx.client),
          c[1], <String, dynamic>{'method': 'GET', 'headers': {}});
      eq(out is StationError ? out.code : null,
          true == c[2] ? null : 'station_host_allow', '${c[0]} against ${c[1]}');
    }
  });

  testcase('require fails closed on the operation path', () async {
    final st = Station({'config': null, 'proxy': 'require'});
    final ctx = makeCtx();
    bindCtx(st, ctx);
    final res = await ctx.utility.fetcher(FakeCtx(client: ctx.client),
        'http://localhost:8903/x', <String, dynamic>{'method': 'GET'});
    check(res is StationError, 'error value');
    eq((res as StationError).code, 'station_no_proxy', 'code');
  });

  testcase('a retried op yields N station http events', () async {
    final st = Station({'config': null, 'proxy': 'off'});
    final ctx = makeCtx();
    (ctx.config['options'] as Map).remove('auth');
    bindCtx(st, ctx);
    final wrapped = ctx.utility.fetcher;
    final opctx = FakeCtx(client: ctx.client);
    // A retry feature wrapped OUTSIDE station calls the wrap once per
    // attempt - each attempt is wire truth (design station.md 3.3).
    await wrapped(opctx, 'http://localhost:8903/x', {'method': 'GET'});
    await wrapped(opctx, 'http://localhost:8903/x', {'method': 'GET'});
    eq(ofKind(st, 'http').length, 2, 'one http event per attempt');
  });

  testcase('the double-wrap guard trips on a station-wrapped slot', () {
    final st = Station({'config': null, 'proxy': 'off'});
    final ctx = makeCtx();
    bindCtx(st, ctx);
    // A second client (a DIFFERENT plugin, so registration passes) whose
    // transport slot ALREADY carries a station wrap: the marker is the
    // wrap's concrete type, dart's stand-in for the ts closure property.
    final ctx2 = makeCtx();
    (ctx2.config['main'] as Map)['name'] = 'OtherPets';
    (ctx2.config['main'] as Map)['slug'] = 'other-pets';
    ctx2.utility.fetcher = ctx.utility.fetcher;
    return expectCode('station_bound_twice', () => bindCtx(st, ctx2));
  });

  testcase('descriptorOf an unknown plugin lists the candidates', () {
    final st = Station({'config': null, 'proxy': 'off'});
    bindCtx(st, makeCtx());
    try {
      st.descriptorOf('nope');
    } catch (e) {
      check(e is StationError, 'station error');
      eq((e as StationError).code, 'station_no_plugin', 'code');
      check(e.message.contains('gnarly-pets'), 'candidates listed');
      return;
    }
    throw StateError('expected station_no_plugin');
  });
}
