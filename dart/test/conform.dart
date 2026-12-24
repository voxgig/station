// The station conformance suite: the pure-contract half of the design's
// (station.md 13) corpus, from spec/station.json, through voxgig/omni -
// the same file every port runs. Sections that need live SDK machinery
// (event correlation) live in the generated-SDK
// integration flow; the corpus carries what a port can prove with no SDK
// present.
//
// omni is a sibling checkout, not a published package (yet), so its Dart
// runner is imported by relative path - ../../omni, the layout every
// port's candidate list defaults to (imports are static in Dart, so the
// path cannot come from OMNI_HOME).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../../omni/dart/lib/omni.dart';

import '../lib/src/attach.dart'
    show
        BACKOFF_MIN,
        after,
        answerOf,
        aside,
        envelopeOf,
        forwardHeaders,
        nextBackoff,
        opening,
        placed,
        probeRequest,
        reprobes,
        route,
        verdict,
        wireHeaders;
import '../lib/src/allow.dart' show OpRef, allowCheck;
import '../lib/src/config_shape.dart';
import '../lib/src/construct.dart' show Place, construct;
import '../lib/src/secrets.dart' show fill;
import '../lib/voxgig_station.dart';
import 'station.dart' show FakeCtx, FakeFeature, FakeOp, FakeResult, bindCtx, makeCtx;

// Find a shared spec file by walking up from the working directory.
String specfile([String name = 'station.json']) {
  var dir = Directory.current.absolute.path;
  for (var step = 0; step < 8; step++) {
    final cand = '$dir/spec/$name';
    if (File(cand).existsSync()) {
      return cand;
    }
    final parent = Directory(dir).parent.path;
    if (parent == dir) {
      break;
    }
    dir = parent;
  }
  throw OmniError('station: spec not found: $name');
}

// Spec nulls arrive as omni's NULLMARK sentinel; restore them so the
// serializer sees what the spec means.
dynamic denull(dynamic v) {
  if (NULLMARK == v) {
    return null;
  }
  if (v is List) {
    return v.map(denull).toList();
  }
  if (v is Map) {
    final out = <String, dynamic>{};
    v.forEach((k, x) => out[k.toString()] = denull(x));
    return out;
  }
  return v;
}

dynamic SECRETNAME(List<dynamic> args) {
  final vin = args[0];
  final index = vin['index'] is num ? (vin['index'] as num).toInt() : 0;
  final secretname = secretnameOf(
      vin['slug'], index, denull(vin['secret']), denull(vin['option']));
  return <String, dynamic>{
    'envtoken': envtoken(vin['slug']),
    'secretname': secretname,
    'envkey': envkey(secretname),
  };
}

dynamic PLACEHOLDER(List<dynamic> args) => placeholderFor(args[0]);

dynamic SUBSTITUTE(List<dynamic> args) {
  final vin = args[0];
  final sent = substitute(vin['url'].toString(), vin['headers'],
      vin['placeholder'].toString(), vin['value'].toString());
  return <String, dynamic>{'url': sent.url, 'headers': sent.headers};
}

dynamic CONSTRUCT(List<dynamic> args) {
  final spec = denull(args[0]) as Map;
  return construct(spec, placeholderFor(spec['plugin']));
}

dynamic FILL(List<dynamic> args) {
  final vin = denull(args[0]) as Map;
  final defurl = vin['defurl'];
  return fill(Place.of(vin['place']), '${vin['placeholder']}', '${vin['url']}',
          defurl is String ? defurl : null, vin['headers'])
      .toJson();
}

dynamic ALLOW(List<dynamic> args) {
  final vin = denull(args[0]) as Map;
  final method = vin['method'];
  return allowCheck(
      vin['allow'], OpRef.of(vin['op']), method is String ? method : null);
}

dynamic DESCRIPTOR(List<dynamic> args) {
  final vin = args[0];
  return normalizeDescriptor(denull(vin['config']), vin['feature']).descriptor;
}

dynamic DESCRIPTORWARNINGS(List<dynamic> args) {
  final vin = args[0];
  return normalizeDescriptor(denull(vin['config']), vin['feature']).warnings.length;
}

dynamic CANONICAL(List<dynamic> args) => canonicalSerialize(denull(args[0]));

// A `ref` asks for the options that named instance is constructed with.
dynamic INSTANCE(List<dynamic> args) {
  final vin = args[0];
  final profile =
      resolveProfile(denull(vin['config']), vin['profile'].toString());
  final ref = vin['ref'];
  if (ref is! String) {
    return profile;
  }
  return instanceOptions(blockOf(profile, ref), denull(vin['opts']));
}

dynamic CONFIG(List<dynamic> args) {
  final vin = args[0];
  return validateConfig(
      normalizeConfig(vin is String ? parseConfig(vin) : denull(vin)));
}

dynamic FEATURE(List<dynamic> args) {
  final vin = args[0];
  if (null != vin['check']) {
    return [
      for (final f in checkfeatures(
          denull(vin['check']), {'features': denull(vin['features'])}))
        {
          'code': f.code,
          'feature': f.feature,
          if (null != f.key) 'key': f.key,
          if (true == vin['message']) 'message': f.message,
        }
    ];
  }
  if (null != vin['merged']) {
    final ordered = resolveorder(denull(vin['merged']));
    checkpin(ordered);
    return [for (final o in ordered) o.name];
  }
  return mergefeatures(featuresources(denull(vin['base']),
      denull(vin['overlay']), vin['api'].toString(), vin['ref'].toString()));
}

// The 6.1 `as` rule: pure over (api, opts), so it is corpus-shaped even
// though it decides a registry key.
dynamic INSTANCEREF(List<dynamic> args) {
  final vin = args[0];
  return instanceRef(vin['api'].toString(), denull(vin['opts']));
}

dynamic ERRORS(List<dynamic> args) => isKnownCode(args[0]);

// The wire's decisions (station-attach.md). One driver, one entry shape per
// decision, each named by its key.
dynamic DEGRADE(List<dynamic> args) {
  final d = denull(args[0]) as Map;
  if (d.containsKey('open')) {
    final o = d['open'];
    return opening(o['proxy'], o['env'], true == o['token']);
  }
  if (d.containsKey('probe')) {
    return probeRequest(d['probe']['token'], d['probe']['nonce']);
  }
  if (d.containsKey('handshake')) {
    final h = d['handshake'];
    return verdict(h['token'], h['nonce'], h['health']);
  }
  if (d.containsKey('route')) {
    final r = d['route'];
    return route(r['proxy'], r['link'], r['rung'], true == r['live']);
  }
  if (d.containsKey('aside')) {
    return aside(d['aside']['proxy'], d['aside']['rung']);
  }
  if (d.containsKey('after')) {
    final a = d['after'];
    return after(a['proxy'], a['rung'], a['attempt'], a);
  }
  if (d.containsKey('reprobe')) {
    return reprobes(d['reprobe']['proxy'], true == d['reprobe']['ever']);
  }
  final waits = <int>[];
  for (var wait = BACKOFF_MIN;
      waits.length < d['backoff'];
      wait = nextBackoff(wait)) {
    waits.add(wait);
  }
  return waits;
}

Uint8List unhex(String text) => Uint8List.fromList([
      for (var i = 0; i + 1 < text.length; i += 2)
        int.parse(text.substring(i, i + 2), radix: 16)
    ]);

// A request as the SDK hands it over, or the proxy's answer as raw header
// pairs. A body of bytes is spelled in hex.
dynamic ENVELOPE(List<dynamic> args) {
  final d = denull(args[0]) as Map;
  if (d.containsKey('answer')) {
    final a = d['answer'];
    return answerOf([
      for (final pair in a['headers'] as List)
        for (final part in pair as List) '$part'
    ], a['body']);
  }
  final r = d['request'] as Map;
  final body = r['body'] is Map ? unhex(r['body']['hex']) : r['body'];
  final envelope =
      envelopeOf(r['url'], r['method'], r['headers'], body, r['carries']);
  if (null == envelope) {
    return {'gap': 'body'};
  }
  return {
    'headers': wireHeaders(
        r['token'],
        '/v1/forward',
        forwardHeaders(r['session'], r['instance'], r['corr'], r['grant'],
            r['redact'], r['credential'])),
    'envelope': envelope,
  };
}

dynamic REDACT(List<dynamic> args) {
  final vin = denull(args[0]) as Map;
  return placed(vin['rung'], vin['url'], vin['headers'], vin['placeholder'],
      vin['value'] ?? '', vin['carries']);
}

// The transport answers in a Future and the runner calls a subject
// synchronously, so each event entry is run first and its events kept.
final Map<String, dynamic> EVENTS = {};

Future<void> runEvents(dynamic section) async {
  for (final entry in section['set'] as List) {
    final vin = denull(entry['in']);
    EVENTS[jsonEncode(vin)] = await eventsOf(vin as Map);
  }
}

dynamic EVENT(List<dynamic> args) => EVENTS[jsonEncode(denull(args[0]))];

// One instance of a fake SDK, solo: one request through its transport, or one
// operation through its hooks. The events of that kind, less clock and corr.
Future<List<dynamic>> eventsOf(Map vin) async {
  final st = Station({'config': null, 'proxy': 'off'});
  final ctx = makeCtx();
  ctx.config['main']['name'] = vin['plugin'];
  ctx.config['main']['slug'] = vin['plugin'];
  ctx.client.mode = 'test';
  final binding = bindCtx(st, ctx)!;

  final kind = null == vin['http'] ? 'op' : 'http';
  if ('http' == kind) {
    await ctx.utility.fetcher(FakeCtx(client: ctx.client), vin['http']['url'],
        <String, dynamic>{'method': vin['http']['method'], 'headers': {}});
  } else {
    final opctx = makeCtx();
    opctx.op = FakeOp(vin['op']['entity'], vin['op']['name']);
    for (final stage in vin['op']['stages'] as List) {
      final hook = '$stage'.split(':');
      if (1 < hook.length) {
        opctx.result = FakeResult(ok: 'ok' == hook[1]);
      }
      if ('PrePoint' == hook[0]) {
        binding.prePoint(opctx);
      } else if ('PreDone' == hook[0]) {
        binding.preDone(opctx);
      } else {
        binding.preUnexpected(opctx);
      }
    }
  }

  final keys = 'http' == kind
      ? ['method', 'host', 'path', 'status']
      : ['entity', 'op', 'outcome'];
  final shown = [
    for (final e in st.events())
      if (kind == e['kind'])
        {
          'kind': kind,
          'plugin': e['plugin'],
          'api': e['api'],
          kind: {for (final k in keys) k: e[kind][k]},
        }
  ];
  st.close();
  return shown;
}

final Map<String, dynamic> INJECTS = {};

Future<void> runInjects(dynamic section) async {
  for (final entry in section['set'] as List) {
    final vin = denull(entry['in']);
    INJECTS[jsonEncode(vin)] = await injectOf(vin as Map);
  }
}

dynamic INJECT(List<dynamic> args) => INJECTS[jsonEncode(denull(args[0]))];

// One request through a fake SDK's transport, its credentials hoisted by
// position: what the inner transport is handed, and what the SDK's own
// fetchdef and options hold after the request.
Future<Map<String, dynamic>> injectOf(Map vin) async {
  final st = Station({'config': null, 'proxy': 'off'});
  dynamic sent;
  final ctx = makeCtx(inner: (dynamic fctx, dynamic url, dynamic def) async {
    sent = jsonDecode(jsonEncode({
      'url': url,
      if (null != def['url']) 'defurl': def['url'],
      if (null != def['headers']) 'headers': def['headers'],
    }));
    return <String, dynamic>{
      'status': 200,
      'statusText': 'OK',
      'headers': {'content-length': '0'},
      'body': '',
      'json': () => null,
    };
  });
  ctx.options = jsonDecode(jsonEncode(vin['options']));
  ctx.config = <String, dynamic>{
    ...(vin['config'] as Map),
    'main': {'slug': vin['plugin'], 'name': vin['plugin'], 'version': '1.0.0'},
    'entity': <String, dynamic>{},
  };
  final held = vin['held'] as List;
  for (var i = 0; i < held.length; i++) {
    st.hoist(vin['plugin'], held[i], i);
  }
  ctx.client.mode = vin['mode'];
  bindCtx(st, ctx);

  final given = vin['fetchdef'] as Map;
  final fetchdef = <String, dynamic>{
    ...given,
    'headers': <String, dynamic>{...(given['headers'] as Map)},
  };
  await ctx.utility.fetcher(FakeCtx(client: ctx.client), vin['url'], fetchdef);
  st.close();
  return {
    'sent': sent,
    'kept': {
      'headers': fetchdef['headers'],
      'options': ctx.options,
      'url': fetchdef['url'],
    },
  };
}

final Map<String, dynamic> ORDERS = {};

Future<void> runOrders(dynamic section) async {
  for (final entry in section['set'] as List) {
    final vin = denull(entry['in']);
    try {
      ORDERS[jsonEncode(vin)] = await orderOf(vin as Map);
    } on StationError catch (err) {
      ORDERS[jsonEncode(vin)] = err;
    }
  }
}

dynamic ORDER(List<dynamic> args) {
  final out = ORDERS[jsonEncode(denull(args[0]))];
  if (out is StationError) {
    throw out;
  }
  return out;
}

// A fake SDK whose features init in the order given, each wrapping the
// transport the one before it left, then each request as one operation: what
// reached the wire, and the http and op events station saw.
Future<Map<String, dynamic>> orderOf(Map vin) async {
  final st = Station({'config': null, 'proxy': 'off'});
  final names = [for (final name in vin['features'] as List) '$name'];
  final statuses = vin['statuses'] as List;
  var sent = 0;
  Map<String, dynamic> answer(int status) => <String, dynamic>{
        'status': status,
        'statusText': '',
        'headers': {'content-length': '0'},
        'body': '',
        'json': () => null,
      };
  final ctx = makeCtx(inner: (dynamic fctx, dynamic url, dynamic def) async {
    final status = sent < statuses.length ? statuses[sent] as int : 200;
    sent++;
    return answer(status);
  });
  ctx.config['main']['name'] = vin['plugin'];
  ctx.config['main']['slug'] = vin['plugin'];
  (ctx.config['options'] as Map).remove('auth');
  ctx.client.mode = names.contains('test') ? 'test' : 'live';
  ctx.client.features = [for (final name in names) FakeFeature(name)];

  FeatureBinding? binding;
  try {
    for (final name in names) {
      final inner = ctx.utility.fetcher;
      if ('station' == name) {
        binding = bindCtx(st, ctx);
      } else if ('test' == name) {
        ctx.utility.fetcher = (dynamic fctx, dynamic url, dynamic def) async => answer(200);
      } else if ('retry' == name) {
        ctx.utility.fetcher = (dynamic fctx, dynamic url, dynamic def) async {
          var res = await inner(fctx, url, def);
          for (var i = 0; i < 2 && 503 == res['status']; i++) {
            res = await inner(fctx, url, def);
          }
          return res;
        };
      } else if ('cache' == name) {
        final memo = <String, dynamic>{};
        ctx.utility.fetcher = (dynamic fctx, dynamic url, dynamic def) async {
          if (!memo.containsKey('$url')) {
            memo['$url'] = await inner(fctx, url, def);
          }
          return memo['$url'];
        };
      }
    }
  } catch (_) {
    st.close();
    rethrow;
  }

  for (var i = 0; i < (vin['requests'] as int); i++) {
    final opctx = makeCtx();
    opctx.client = ctx.client;
    opctx.op = FakeOp('note', 'list');
    binding!.prePoint(opctx);
    final res = await ctx.utility.fetcher(opctx, 'https://api.example.com/v1/notes',
        <String, dynamic>{'method': 'GET', 'headers': {}});
    opctx.result = FakeResult(ok: 400 > (res['status'] as int));
    binding!.preDone(opctx);
  }

  final events = [
    for (final e in st.events())
      if ('http' == e['kind'])
        {'kind': 'http', 'status': e['http']['status']}
      else if ('op' == e['kind'])
        {'kind': 'op', 'outcome': e['op']['outcome']}
  ];
  st.close();
  return {'sent': sent, 'events': events};
}

final Map<String, dynamic> SCRUBS = {};

Future<void> runScrubs(dynamic section) async {
  for (final entry in section['set'] as List) {
    final vin = denull(entry['in']);
    SCRUBS[jsonEncode(vin)] = await scrubOf(vin as Map);
  }
}

dynamic SCRUB(List<dynamic> args) => SCRUBS[jsonEncode(denull(args[0]))];

// A transport failure whose text is its message alone.
class WireFailure implements Exception {
  final String message;

  WireFailure(this.message);

  @override
  String toString() => message;
}

// Held values over a text, or one request through a fake SDK's transport
// with its credential hoisted before it binds, which fails quoting a header
// where one is named: the failure as the SDK sees it, and the http and
// error events station recorded.
Future<dynamic> scrubOf(Map vin) async {
  final st = Station({'config': null, 'proxy': 'off'});
  if (vin.containsKey('text')) {
    final held = vin['held'] as List;
    for (var i = 0; i < held.length; i++) {
      st.hoist('held$i', held[i]);
    }
    final out = st.redact(vin['text']);
    st.close();
    return out;
  }

  final answer = vin['answer'] as Map;
  final ctx = makeCtx(inner: (dynamic fctx, dynamic url, dynamic def) async {
    if (true == answer['fail']) {
      final quote = answer['quote'];
      throw WireFailure('failed: GET $url (${def['url']})' +
          (null == quote ? '' : ' $quote: ${def['headers'][quote]}'));
    }
    final body = answer['body'] as String;
    return <String, dynamic>{
      'status': answer['status'],
      'statusText': '',
      'headers': {'content-length': '${utf8.encode(body).length}'},
      'body': body,
      'json': () => null,
    };
  });
  ctx.config['main']['name'] = vin['plugin'];
  ctx.config['main']['slug'] = vin['plugin'];
  ctx.config.addAll(Map<String, dynamic>.from((vin['config'] as Map?) ?? {}));
  ctx.options = vin.containsKey('options')
      ? jsonDecode(jsonEncode(vin['options']))
      : <String, dynamic>{'feature': <String, dynamic>{}};
  if (vin.containsKey('apikey')) {
    st.hoist(vin['plugin'], vin['apikey']);
  }
  ctx.client.mode = 'live';
  bindCtx(st, ctx);

  final out = <String, dynamic>{};
  try {
    final res = await ctx.utility
        .fetcher(FakeCtx(client: ctx.client), vin['url'], vin['fetchdef']);
    if (res is Error || res is Exception) {
      out['err'] = res.toString();
    }
  } catch (e) {
    out['err'] = e.toString();
  }
  final every = jsonEncode(st.events());
  out['events'] = [
    for (final ev in st.events())
      if ('http' == ev['kind'])
        {'kind': 'http', 'status': ev['http']['status']}
      else if ('error' == ev['kind'])
        {'kind': 'error', 'message': ev['err']['message']}
  ];
  out['clean'] = every == st.redact(every);
  st.close();
  return out;
}

final Map<String, dynamic> SOLOS = {};

Future<void> runSolos(dynamic section) async {
  for (final entry in section['set'] as List) {
    final vin = denull(entry['in']);
    SOLOS[jsonEncode(vin)] = await soloOf(vin as Map);
  }
}

dynamic SOLO(List<dynamic> args) => SOLOS[jsonEncode(denull(args[0]))];

// One request through a fake SDK's transport with no proxy anywhere, the
// instance's block in the station's profile, as the operation `op` where it
// is given: refused, with its error event, or sent, with its http event.
Future<dynamic> soloOf(Map vin) async {
  final plugin = vin['plugin'];
  final st = Station({
    'proxy': vin['proxy'],
    'config': {
      'station': 1,
      'profiles': {
        'default': {
          'sdk': {plugin: vin['block'] ?? <String, dynamic>{}}
        }
      },
    },
  });
  var sent = 0;
  final ctx = makeCtx(inner: (dynamic fctx, dynamic url, dynamic def) async {
    sent++;
    return <String, dynamic>{
      'status': 200,
      'statusText': 'OK',
      'headers': {'content-length': '0'},
      'body': '',
      'json': () => null,
    };
  });
  ctx.config['main']['name'] = plugin;
  ctx.config['main']['slug'] = plugin;
  if (true != vin['auth']) {
    (ctx.config['options'] as Map).remove('auth');
  }
  ctx.client.mode = vin['mode'];
  bindCtx(st, ctx);

  final fctx = FakeCtx(client: ctx.client);
  final op = vin['op'];
  if (op is Map) {
    fctx.op = FakeOp(op['entity'], op['name']);
  }
  final out = <String, dynamic>{};
  try {
    final res = await ctx.utility.fetcher(fctx, vin['url'],
        <String, dynamic>{'method': 'GET', 'headers': <String, dynamic>{}});
    if (res is Error || res is Exception) {
      out['err'] = res.toString();
    }
  } catch (e) {
    out['err'] = e.toString();
  }
  out['sent'] = sent;
  out['events'] = [
    for (final ev in st.events())
      if ('http' == ev['kind'])
        {'kind': 'http', 'status': ev['http']['status']}
      else if ('error' == ev['kind'])
        {
          'kind': 'error',
          'code': ev['err']['code'],
          'message': ev['err']['message']
        }
  ];
  st.close();
  return out;
}

// One driver per section this port RUNS. `conform: sections covered` holds
// the table, with the pending pins, to exactly the corpus's sections.
final Map<String, dynamic Function(List<dynamic>)> DRIVERS = {
  'secretname': SECRETNAME,
  'placeholder': PLACEHOLDER,
  'substitute': SUBSTITUTE,
  'construct': CONSTRUCT,
  'fill': FILL,
  'allow': ALLOW,
  'descriptor': DESCRIPTOR,
  'descriptorwarnings': DESCRIPTORWARNINGS,
  'canonical': CANONICAL,
  'config': CONFIG,
  'instance': INSTANCE,
  'feature': FEATURE,
  'instanceref': INSTANCEREF,
  'errors': ERRORS,
  'event': EVENT,
  'inject': INJECT,
  'order': ORDER,
  'scrub': SCRUB,
  'solo': SOLO,
  'degrade': DEGRADE,
  'envelope': ENVELOPE,
  'redact': REDACT,
};

// A section this port does not run, named with the reason.
const Map<String, String> PENDING = {};

// Register the corpus sections with the shared harness (test/run.dart).
void conformCases(void Function(String, FutureOr<void> Function()) testcase) {
  final R = makeRunner(specfile()).runner('station');

  DRIVERS.forEach((name, driver) {
    testcase('conform: $name', () async {
      if ('event' == name) {
        await runEvents(R.set(name));
      }
      if ('inject' == name) {
        await runInjects(R.set(name));
      }
      if ('order' == name) {
        await runOrders(R.set(name));
      }
      if ('scrub' == name) {
        await runScrubs(R.set(name));
      }
      if ('solo' == name) {
        await runSolos(R.set(name));
      }
      R.runset(R.set(name), driver);
    });
  });

  testcase('conform: sections covered', () {
    final spec = jsonDecode(File(specfile()).readAsStringSync());
    final present = [
      for (final k in (spec['primary']['station'] as Map).keys) '$k'
    ]..sort();
    final covered = [...DRIVERS.keys, ...PENDING.keys]..sort();
    if (present.join(',') != covered.join(',')) {
      throw 'sections in spec/station.json $present vs sections run or '
          'pinned pending $covered';
    }
  });

  // The shape is mirrored into the library by `make sync-shape`, since a
  // package carries no spec/.
  testcase('conform: shape mirror', () {
    final file = File(specfile('config-shape.json')).readAsStringSync();
    if (configShapeText != file) {
      throw 'lib/src/config_shape.dart differs from spec/config-shape.json: '
          'run `make sync-shape`';
    }
  });
}
