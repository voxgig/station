// The declarative front door (station design 6.2, 6.4, 8.7): the cases
// that need a constructor to call. The pure halves are the corpus's.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/voxgig_station.dart';
import '../lib/src/station.dart' show Construction;

import 'station.dart'
    show
        FakeCtx,
        FakeFeature,
        FakeUtility,
        Skip,
        check,
        eq,
        expectCode,
        hasEnv,
        makeCtx;

// A station over one profile, the env provider first: `extra` is the rest
// of the profile, as JSON text.
Station profileStation(String extra, [String provider = '{ "kind": "env" }']) {
  return configStation('{ "station": 1, "profiles": { "default": '
          '{ "secrets": { "providers": [ ' +
      provider +
      ' ] }' +
      extra +
      ' } } }');
}

Station configStation(String text) =>
    Station(<String, dynamic>{'config': jsonDecode(text), 'proxy': 'off'});

Map<String, dynamic> sdkConfig(String name, String slug) => <String, dynamic>{
      'main': {'name': name, 'slug': slug, 'version': '0.0.1', 'target': 'dart'},
      'feature': {'test': {}},
      'options': {
        'base': 'http://localhost:8000',
        'auth': {'prefix': ''},
        'entity': {'todo': {}},
      },
    };

// One entry of options.feature, read as a generated SDK reads it: from
// sdkgen's ordered list by name, or from a map by key.
Map<String, dynamic>? featureEntry(dynamic feature, String name) {
  if (feature is Map) {
    final entry = feature[name];
    return entry is Map ? Map<String, dynamic>.from(entry) : null;
  }
  if (feature is List) {
    for (final item in feature) {
      if (item is Map && name == item['name']) {
        return Map<String, dynamic>.from(item);
      }
    }
  }
  return null;
}

// A generated client, standing in: it keeps the options it was built
// with, and its features in the order options.feature lists them.
class FrontClient {
  final Map<String, dynamic> options;
  final List<FakeFeature> features;
  String mode = 'live';
  late FakeCtx ctx;

  FrontClient(this.options)
      : features = [
          for (final item in options['feature'] is List
              ? options['feature'] as List
              : const [])
            if (item is Map) FakeFeature(item['name'].toString())
        ];

  List<String> get featureNames => [for (final f in features) f.name];

  Map<String, dynamic>? feature(String name) =>
      featureEntry(options['feature'], name);
}

// A generated package's constructor, as station calls it. It binds with
// the station entry station built, which is where the instance name
// rides (design 7.5), as the generated adapter does.
Factory fakeFactory([Map<String, dynamic>? config]) {
  final cfg = config ?? sdkConfig('Taskpad', 'taskpad');
  return Factory(cfg, (Map<String, dynamic> options) {
    final client = FrontClient(options);
    final utility = FakeUtility()
      ..fetcher = (dynamic fctx, dynamic url, dynamic def) async =>
          <String, dynamic>{'status': 200, 'headers': <String, dynamic>{}};
    client.ctx =
        FakeCtx(client: client, utility: utility, options: options, config: cfg);
    final entry = featureEntry(options['feature'], 'station');
    if (null == entry || entry['station'] is! Construction) {
      throw StationError('station_no_plugin', 'the options carry no station');
    }
    featureBinding(client.ctx, entry);
    return client;
  });
}

String names(List<Map<String, dynamic>> rows, [String key = 'name']) =>
    [for (final row in rows) row[key]].join(',');

String sortedNames(List<Map<String, dynamic>> rows) =>
    ([for (final row in rows) row['name'].toString()]..sort()).join(',');

String strings(dynamic val) => (val is List ? val : const []).join(',');

// The code and message of what `body` throws; ('', '') when it returns.
List<String> failure(dynamic Function() body) {
  try {
    body();
    return ['', ''];
  } on StationError catch (err) {
    return [err.code, err.message];
  }
}

List<String> warnings(Iterable<Map<String, dynamic>> events) => [
      for (final ev in events)
        if (ev['meta'] is Map && ev['meta']['warn'] is String)
          ev['meta']['warn'] as String
    ];

// Register the front-door cases with the shared harness (test/run.dart).
// Each case starts and ends with no ambient station and no factories.
void declarativeCases(
    void Function(String, FutureOr<void> Function()) testcase) {
  void front(String name, FutureOr<void> Function() body) {
    testcase('front door: ' + name, () async {
      Station.reset();
      Station.resetFactories();
      try {
        await body();
      } finally {
        Station.reset();
        Station.resetFactories();
      }
    });
  }

  front('provide is idempotent and conflicts loudly', () async {
    final factory = fakeFactory();
    final first = Station.provide('taskpad', factory);
    final again = Station.provide('taskpad', factory);
    check(identical(first, again), 'one entry, not two');
    eq(Station.provided().join(','), 'taskpad', 'provided');

    // Normalized at provide time, so check() reads the feature schema
    // with nothing constructed.
    eq(first.descriptor['slug'], 'taskpad', 'descriptor slug');

    await expectCode('station_factory_conflict',
        () => Station.provide('taskpad', fakeFactory()));

    // One constructor with another config is another build of the SDK.
    final construct = (Map<String, dynamic> options) => options;
    Station.provide('pad', Factory(sdkConfig('Pad', 'pad'), construct));
    await expectCode('station_factory_conflict',
        () => Station.provide('pad', Factory(sdkConfig('Pad', 'pad'), construct)));
  });

  testcase('order: an entry that is not a map is active unless it is false', () {
    final ordered = resolveorder(<String, dynamic>{'a': null, 'b': true, 'c': false});
    eq([for (final o in ordered) o.name].join(','), 'a,b', 'null and true are active');
  });

  front('the declared order reaches the constructor as init order', () {
    final config = sdkConfig('Taskpad', 'taskpad')
      ..['feature'] = <String, dynamic>{'ratelimit': {}, 'retry': {}, 'test': {}};
    Station.provide('taskpad', fakeFactory(config));
    final st = profileStation(
        ', "sdk": { "taskpad": { "feature": { "retry": { "retries": 2 },'
        ' "ratelimit": { "order": { "before": "retry" } } } } }');

    // ratelimit outside retry, so retry initialises first.
    final built = st.sdk('taskpad') as FrontClient;
    eq(built.featureNames.join(','), 'station,retry,ratelimit', 'init order');

    final tuned = st.create('taskpad',
            jsonDecode('{ "feature": { "retry": { "retries": 5 }, "test": {} } }'))
        as FrontClient;
    eq(tuned.featureNames.join(','), 'test,station,retry,ratelimit',
        'a per-call feature joins the order');
    eq(tuned.feature('retry')!['retries'], 5, 'the per-call option wins');
    eq(tuned.feature('retry')!['active'], true, 'merged entries stay active');

    final listed = st.create(
            'taskpad', jsonDecode('{ "feature": [{ "name": "retry", "retries": 7 }] }'))
        as FrontClient;
    eq(listed.feature('retry')!['retries'], 7, 'the list form is read too');
  });

  front('close warns of what no instance used', () {
    Station.provide('taskpad', fakeFactory());
    final st = profileStation(
        ', "api": { "taskpad": { "base": "http://s" }, "tsakpad": { "base": "http://t" },'
        ' "pets": {}, "billing": {} },'
        ' "sdk": { "taskpad\$eu": {}, "taskpad\$us": {}, "taskpad\$ca": {},'
        ' "pets\$off": { "active": false } }');
    st.sdk(r'taskpad$eu');
    st.create(r'taskpad$ca');
    final billing = makeCtx()..config = sdkConfig('Billing', 'billing');
    featureBinding(billing, {'station': st, 'calleropts': {}});

    final before = st.events().length;
    st.close();
    eq(
        warnings(st.events().skip(before)).join(' | '),
        'declared instance "taskpad\$us" was never built | '
            'api block "tsakpad" is referenced by no instance',
        'close warnings');
  });

  front('sdk caches, create autotags, and the alias carries the block',
      () async {
    Station.provide('taskpad', fakeFactory());
    final st = profileStation(
        ', "sdk": { "taskpad": { "base": "http://declared", "secret": "declared.name",'
        ' "policy": { "hosts": ["api.test"] } } }');

    final one = st.sdk('taskpad');
    check(identical(one, st.sdk('taskpad')), 'sdk() caches by name');

    // The registry is keyed by the INSTANCE.
    eq(names(st.plugins()), 'taskpad', 'registry');
    eq(st.plugins()[0]['secretname'], 'declared.name', 'declared secret');

    // create() is UNCACHED and takes the lowest free integer tag.
    final extra = st.create('taskpad') as FrontClient;
    check(!identical(one, extra), 'create() is uncached');
    eq(sortedNames(st.plugins()), r'taskpad,taskpad$1', 'autotagged');

    // The alias carries the block, not just the secret: its hosts govern
    // the tagged instance's transport.
    final tagged = st.plugins().firstWhere((row) => r'taskpad$1' == row['name']);
    eq(tagged['secretname'], 'declared.name',
        'the derived name follows the DECLARED ref, not the assigned tag');
    final refused = await st.transport(r'taskpad$1', extra.ctx.utility.fetcher,
        FakeCtx(client: extra), 'http://elsewhere.test/x', <String, dynamic>{
      'method': 'GET',
      'headers': <String, dynamic>{},
    });
    check(refused is StationError && 'station_host_allow' == refused.code,
        'the declared hosts policy reaches the tag: $refused');

    // A tag a profile declares is never assigned to another client.
    final reserved = profileStation(r', "sdk": { "taskpad": {}, "taskpad$1": {} }');
    reserved.create('taskpad');
    eq(names(reserved.plugins()), r'taskpad$2', 'a declared tag is reserved');
    eq(reserved.plugins()[0]['secretname'], secretnameDefault('taskpad'),
        'the default secret follows the declared ref');
    st.close();
    reserved.close();
  });

  front('build refuses unknown, inactive and factoryless instances', () {
    final st = profileStation(', "sdk": { "taskpad": {}, "off": { "active": false } }');

    final unknown = failure(() => st.sdk('nope'));
    eq(unknown[0], 'station_no_instance', 'unknown');
    check(unknown[1].contains('declared: [off, taskpad]'), unknown[1]);

    eq(failure(() => st.sdk('off'))[0], 'station_instance_inactive', 'inactive');

    // The message names the remedy this port offers, and says plainly
    // that `package` is not honoured here.
    final factoryless = failure(() => st.sdk('taskpad'));
    eq(factoryless[0], 'station_no_factory', 'factoryless');
    check(factoryless[1].contains('Station.provide'), factoryless[1]);
    check(factoryless[1].contains('`package` is not honoured'), factoryless[1]);

    st.close();
    eq(failure(() => st.sdk('taskpad'))[0], 'station_no_plugin', 'closed');
  });

  front('a configured package warns once at open', () {
    final st = profileStation(
        ', "api": { "taskpad": { "package": "@acme/taskpad-sdk" } },'
        ' "sdk": { "taskpad": {}, "taskpad\$eu": {} }');
    final warns = st
        .events()
        .where((ev) => warnings([ev]).any((w) => w.contains('`package` is not honoured')))
        .toList();
    eq(warns.length, 1, 'one event per api, at open, once');
    eq(warns[0]['api'], 'taskpad', 'the api is named');
  });

  front('featuresOf merges levels and records provenance', () {
    final st = configStation('{ "station": 1, "profiles": { "default": {'
        ' "feature": { "retry": { "max": 1, "wait": 100 } },'
        ' "api": { "taskpad": { "feature": { "retry": { "max": 2 } } } },'
        ' "sdk": { "taskpad\$test": { "feature": { "retry": { "max": 3 } } } } } } }');

    final set = st.featuresOf(r'taskpad$test');
    eq(set['merged']['retry']['max'], 3, 'merged max');
    eq(set['merged']['retry']['wait'], 100, 'merged wait');
    eq(set['from']['retry']['max'], 'default.sdk', 'last writer wins');
    eq(set['from']['retry']['wait'], 'default.feature', 'wait provenance');

    // The implicit `station` row is for ordering only.
    eq(strings(set['ordered']), 'retry,station', 'ordered');
    check(!(set['merged'] as Map).containsKey('station'), 'station is not merged');
  });

  front('featuresOf takes the named profile over the default', () {
    final st = Station(<String, dynamic>{
      'config': jsonDecode('{ "station": 1, "profiles": {'
          ' "default": { "feature": { "retry": { "max": 1, "wait": 100 } } },'
          ' "eu": { "sdk": { "taskpad": { "feature": { "retry": { "max": 4 } } } } } } }'),
      'profile': 'eu',
      'proxy': 'off',
    });
    final set = st.featuresOf('taskpad');
    eq(set['merged']['retry']['max'], 4, 'the overlay wins');
    eq(set['merged']['retry']['wait'], 100, 'the base survives');
    eq(set['from']['retry']['max'], 'eu.sdk', 'overlay provenance');
    eq(set['from']['retry']['wait'], 'default.feature', 'base provenance');
  });

  front('featuresOf composes the policy budget into ratelimit', () {
    final st = configStation('{ "station": 1, "profiles": { "default": { "sdk": { "taskpad": {'
        ' "feature": { "ratelimit": { "spread": true } },'
        ' "policy": { "budget": { "rps": 5, "concurrency": 2 } } } } } } }');

    final set = st.featuresOf('taskpad');
    final ratelimit = set['merged']['ratelimit'];
    eq(ratelimit['active'], true, 'active');
    eq(ratelimit['rate'], 5, 'rate from rps');
    eq(ratelimit['burst'], 2, 'burst from concurrency');
    eq(ratelimit['spread'], true, 'other tuning keys survive');
    eq(set['from']['ratelimit']['rate'], 'policy.budget', 'rate provenance');
    eq(set['from']['ratelimit']['burst'], 'policy.budget', 'burst provenance');
  });

  front('checkfeatures catches unknown features and options', () {
    final descriptor = normalizeDescriptor(
            jsonDecode('{ "main": { "name": "Pad", "slug": "pad" }, "feature": { "retry": {'
                ' "options": { "max": 1, "spread": true }, "strict": true } } }'),
            null)
        .descriptor;
    check((descriptor['features'] as List)[0].containsKey('options'),
        'options carried');

    final faults = checkfeatures(
        jsonDecode('{ "retry": { "active": true, "retires": 5, "max": "three" }, "nope": {} }'),
        descriptor);
    eq(faults.map((f) => f.code).join(','),
        'station_feature_unknown,station_feature_option,station_feature_option',
        'sorted by feature, then by option key');
    check(faults[0].message.contains('it declares [retry]'), faults[0].message);
    check(faults[1].message.contains('expects number, but found string'),
        faults[1].message);
    check(faults[2].message.contains('declares no option "retires"'),
        faults[2].message);
    check(!faults.any((f) => 'active' == f.key), 'reserved keys are never options');
  });

  front('checkfeatures reads optspec and strict', () {
    final descriptor = normalizeDescriptor(
            jsonDecode('{ "main": { "name": "Joplin", "slug": "joplin" }, "feature": {'
                ' "test": { "options": { "active": false },'
                ' "optspec": { "entity": "`\$MAP`", "net": "`\$MAP`" },'
                ' "strict": false, "transport": "base" },'
                ' "retry": { "options": { "retries": 2 } } } }'),
            null)
        .descriptor;

    final accepted = jsonDecode(
        '{ "test": { "active": true, "entity": { "note": {} }, "net": { "offline": true } },'
        ' "retry": { "retires": 5 } }');
    check(checkfeatures(accepted, descriptor).isEmpty,
        'optspec keys are declared, and a feature with no strict is open');

    final faults =
        checkfeatures(jsonDecode('{ "test": { "net": "offline" } }'), descriptor);
    eq(faults.length, 1, 'one fault');
    check(faults[0].message.contains('expects map, but found string'),
        faults[0].message);
  });

  front('build runs the feature check', () {
    Station.provide('taskpad', fakeFactory());
    final st = profileStation(
        ', "sdk": { "taskpad": { "feature": { "nosuch": { "active": true } } } }');
    final refused = failure(() => st.sdk('taskpad'));
    eq(refused[0], 'station_feature_unknown', 'refused');
    check(refused[1].contains('no feature "nosuch"'), refused[1]);
    check(st.plugins().isEmpty, 'nothing was constructed');
  });

  front("create holds the call's own order against station's pin", () {
    final config = sdkConfig('Taskpad', 'taskpad')
      ..['feature'] = <String, dynamic>{'ratelimit': {}, 'retry': {}};
    final fake = fakeFactory(config);
    var built = 0;
    Station.provide(
        'taskpad',
        Factory(config, (Map<String, dynamic> options) {
          built++;
          return fake.construct(options);
        }));
    final st = profileStation(', "sdk": { "taskpad": {} }');

    for (final feature in [
      '{ "retry": { "order": { "after": "station" } } }',
      '[{ "name": "ratelimit", "order": { "band": 150 } }]',
    ]) {
      final refused =
          failure(() => st.create('taskpad', jsonDecode('{ "feature": $feature }')));
      eq(refused[0], 'station_feature_order', feature);
    }
    eq(built, 0, 'nothing was constructed');

    final kept = st.create(
        'taskpad',
        jsonDecode('{ "feature": [{ "name": "retry", "active": true },'
            ' { "name": "ratelimit", "order": { "before": "station" } }] }')) as FrontClient;
    eq(kept.featureNames.join(','), 'station,ratelimit,retry',
        'a constraint that keeps the pin is honoured');
  });

  front("create checks the call's own features before constructing", () {
    final config = sdkConfig('Taskpad', 'taskpad')
      ..['feature'] = jsonDecode('{ "retry": { "options": { "max": 3, "wait": 100 },'
          ' "strict": true }, "test": {} }');
    final fake = fakeFactory(config);
    var built = 0;
    Station.provide(
        'taskpad',
        Factory(config, (Map<String, dynamic> options) {
          built++;
          return fake.construct(options);
        }));
    final st = profileStation(r', "sdk": { "taskpad": {}, "taskpad$t": {} }');

    final unknown = failure(() => st.create(
        'taskpad', jsonDecode('{ "feature": { "ratelimt": { "active": true } } }')));
    eq(unknown[0], 'station_feature_unknown', 'an unknown per-call feature');
    check(unknown[1].contains('no feature "ratelimt"'), unknown[1]);

    final option = failure(() => st.create(r'taskpad$t',
        jsonDecode('{ "feature": [{ "name": "retry", "retires": 5 }] }')));
    eq(option[0], 'station_feature_option', 'an unknown per-call option');
    check(option[1].contains('no option "retires"'), option[1]);
    eq(built, 0, 'nothing was constructed');

    // Station's own entry is station's to place, so an SDK that declares
    // no station feature still takes one per call.
    final made = st.create(
        'taskpad',
        jsonDecode('{ "feature": { "station": { "active": true },'
            ' "retry": { "max": 5 } } }')) as FrontClient;
    eq(built, 1, 'the checked call builds');
    eq(made.feature('retry')!['max'], 5, 'the per-call option reaches the SDK');
  });

  front('featuresOf answers an auto-tagged client from its declaration', () {
    final config = sdkConfig('Taskpad', 'taskpad')
      ..['feature'] = <String, dynamic>{'retry': {}, 'test': {}};
    Station.provide('taskpad', fakeFactory(config));
    final st = profileStation(
        ', "api": { "taskpad": { "feature": { "retry": { "active": true, "max": 1 } } } },'
        ' "sdk": { "taskpad\$eu": { "feature": { "retry": { "max": 4 } } } }');

    final made = st.create(r'taskpad$eu') as FrontClient;
    eq(made.feature('station')!['instance'], r'taskpad$1', 'the tag');
    eq(made.feature('retry')!['max'], 4, 'built from its declaration');

    final set = st.featuresOf(r'taskpad$1');
    eq(set['merged']['retry']['max'], 4,
        'the tag answers from the block it was built from');
    eq(set['from']['retry']['max'], 'default.sdk', 'max provenance');
    eq(set['from']['retry']['active'], 'default.api', 'active provenance');
  });

  front('instances reports the declared, and check constructs the active', () {
    Station.provide('taskpad', fakeFactory());
    final st = profileStation(
        r', "sdk": { "taskpad": {}, "taskpad$off": { "active": false } }');

    final rows = st.instances();
    eq(names(rows), r'taskpad,taskpad$off', 'one row per DECLARED instance');
    eq(rows[0]['active'], true, 'active');
    eq(rows[0]['live'], false, 'declared, not yet live');
    eq(rows[1]['active'], false, '`active: false` is visible');

    final result = st.check();
    eq(strings(result['ok']), 'taskpad', 'ok');
    eq((result['failed'] as List).length, 0, 'no failures');
    eq(st.instances()[0]['live'], true, 'check() constructed it');
    eq(st.instances()[0]['rung'], 'R1', 'rung');
  });

  front('check turns a deferred failure into one report', () {
    final st = profileStation(', "sdk": { "taskpad": {} }');
    final result = st.check();
    eq(strings(result['ok']), '', 'none ok');
    final failed = result['failed'] as List;
    eq(failed.length, 1, 'one failure');
    eq(failed[0]['name'], 'taskpad', 'named');
    eq(failed[0]['code'], 'station_no_factory', 'code');
  });

  front('check reports a feature fault without constructing', () {
    Station.provide('taskpad', fakeFactory());
    final st = profileStation(
        ', "sdk": { "taskpad": { "feature": { "nosuch": { "active": true } } } }');
    final failed = st.check()['failed'] as List;
    eq(failed[0]['code'], 'station_feature_unknown', 'code');
    check(st.plugins().isEmpty, 'nothing was constructed');
  });

  // The provider's prefix stands a store that holds nothing beside the
  // plain env provider, which reads what `make test` exports.
  front('warm resolves declared names and misses the rest', () async {
    if (!hasEnv('STATIONTEST_ONE_APIKEY')) {
      throw Skip('STATIONTEST_ONE_APIKEY not set - use make test');
    }
    const blocks = ', "api": { "taskpad": { "secret": "stationtest_one.apikey" } },'
        ' "sdk": { "taskpad": {}, "taskpad\$eu": {}, "taskpad\$off": { "active": false } }';
    final cold =
        profileStation(blocks, '{ "kind": "env", "prefix": "NOSUCHSTORE_" }');
    eq(strings((await cold.warm())['missed']), r'taskpad,taskpad$eu', 'unresolved');

    final st = profileStation(blocks);
    final value = Platform.environment['STATIONTEST_ONE_APIKEY']!;
    check(st.redact('[$value]') == '[$value]', 'nothing held before warm');

    final warm = await st.warm();
    eq(strings(warm['warmed']), r'taskpad,taskpad$eu', 'warmed');
    eq(strings(warm['missed']), '', 'none missed');
    check(st.redact('[$value]') != '[$value]', 'warm resolved into the broker');

    // An explicit name is an explicit request, inactive included.
    eq(strings((await st.warm([r'taskpad$off']))['warmed']), r'taskpad$off', 'explicit');

    // A name nobody declared is a miss, not a lookup.
    final undeclared = await st.warm([r'taskpad$prodd']);
    eq(strings(undeclared['warmed']), '', 'not warmed');
    eq(strings(undeclared['missed']), r'taskpad$prodd', 'missed');
  });

  front('warm asks for the first name a list of secret names writes', () async {
    const blocks = ', "api": { "taskpad": { "secret": ["shared.key", "shared.pass"] } },'
        ' "sdk": { "taskpad\$a": {}, "taskpad\$b": { "secret": [] } }';
    Future<Map<String, dynamic>> warm(String values) =>
        profileStation(blocks, '{ "kind": "memory", "values": { ' + values + ' } }')
            .warm();

    final first = await warm('"SHARED_KEY": "k"');
    eq(strings(first['warmed']), r'taskpad$a', 'the first name the list writes');
    eq(strings(first['missed']), r'taskpad$b',
        "the instance's empty list replaces the api's whole");
    eq(strings((await warm('"SHARED_PASS": "p"'))['warmed']), '',
        'the second name answers nothing');
    eq(strings((await warm('"SHARED_KEY": "k", "TASKPAD_B_APIKEY": "b"'))['warmed']),
        r'taskpad$a,taskpad$b', 'both');
  });

  // A hoisted credential answers for its own instance alone, so the
  // instance sharing its secret name warms only off the store.
  front('warm answers a hoisted credential for its own instance alone', () async {
    if (!hasEnv('STATIONTEST_ONE_APIKEY')) {
      throw Skip('STATIONTEST_ONE_APIKEY not set - use make test');
    }
    const blocks = ', "api": { "taskpad": { "secret": "stationtest_one.apikey" } },'
        ' "sdk": { "taskpad\$a": {}, "taskpad\$b": {} }';
    Future<Map<String, dynamic>> warm(List<String> names, String provider) {
      final st = profileStation(blocks, provider);
      st.hoist(r'taskpad$a', 'sk-resident-a');
      return st.warm(names);
    }

    const empty = '{ "kind": "env", "prefix": "NOSUCHSTORE_" }';
    for (final names in [
      [r'taskpad$a', r'taskpad$b'],
      [r'taskpad$b', r'taskpad$a'],
    ]) {
      final out = await warm(names, empty);
      eq(strings(out['warmed']), r'taskpad$a', 'the hoisted instance alone');
      eq(strings(out['missed']), r'taskpad$b', 'the other misses');
    }
    eq(strings((await warm([r'taskpad$a', r'taskpad$b'], '{ "kind": "env" }'))['warmed']),
        r'taskpad$a,taskpad$b', 'the store warms the other');
  });

  front('every instance sharing a secret reads the one value', () async {
    if (!hasEnv('STATIONTEST_ONE_APIKEY')) {
      throw Skip('STATIONTEST_ONE_APIKEY not set - use make test');
    }
    Station.provide('taskpad', fakeFactory());
    final st = profileStation(
        ', "api": { "taskpad": { "secret": "stationtest_one.apikey" } },'
        ' "sdk": { "taskpad": {}, "taskpad\$eu": {} }');
    eq(strings((await st.warm())['warmed']), r'taskpad,taskpad$eu', 'warmed together');

    for (final name in ['taskpad', r'taskpad$eu']) {
      final client = st.sdk(name) as FrontClient;
      dynamic sent;
      await st.transport(name, (dynamic fctx, dynamic url, dynamic def) async {
        sent = def;
        return <String, dynamic>{'status': 200, 'headers': <String, dynamic>{}};
      }, FakeCtx(client: client), 'http://localhost:8000/api/todo', <String, dynamic>{
        'method': 'GET',
        'headers': <String, dynamic>{'authorization': placeholderFor(name)},
      });
      eq(sent['headers']['authorization'],
          Platform.environment['STATIONTEST_ONE_APIKEY'], name);
    }
  });

  front('the features view narrows rows to the named feature', () {
    final st = configStation('{ "station": 1, "profiles": { "default": { "sdk": {'
        ' "pad": { "feature": { "debug": { "level": 2 }, "retry": {} } },'
        ' "pad\$eu": { "feature": { "retry": {} } },'
        ' "other": { "feature": { "debug": { "level": 9 } } } } } } }');

    eq(st.features().length, 3, 'one row per declared instance');

    // The string shorthand is loose: this instance or this api.
    eq(names(st.features('pad'), 'instance'), r'pad,pad$eu', 'loose');

    final rows = st.features(<String, dynamic>{'feature': 'debug'});
    eq(names(rows, 'instance'), 'other,pad', 'rows narrowed');
    eq(strings(rows[1]['ordered']), 'debug', 'ordered narrowed');
    check(!(rows[1]['merged'] as Map).containsKey('retry'),
        'the row is narrowed to the feature');
    eq(rows[1]['from']['debug']['level'], 'default.sdk', 'provenance');

    final byapi = st.features(<String, dynamic>{'api': 'pad'});
    eq(names(byapi, 'instance'), r'pad,pad$eu', 'by api');
    final exact = st.features(<String, dynamic>{'instance': r'pad$eu'});
    eq(names(exact, 'instance'), r'pad$eu', 'by instance');
  });

  front('the block prefers the declared instance over the api', () async {
    final st = configStation('{ "station": 1, "profiles": { "default": {'
        ' "api": { "pad": { "base": "http://api", "policy": { "hosts": ["wide.test"] } } },'
        ' "sdk": { "pad\$eu": { "policy": { "hosts": ["eu.test"] } } } } } }');

    Future<dynamic> send(String name) => st.transport(
        name,
        (dynamic fctx, dynamic url, dynamic def) async =>
            <String, dynamic>{'status': 200, 'headers': <String, dynamic>{}},
        FakeCtx(client: FrontClient(<String, dynamic>{})),
        'http://wide.test/x',
        <String, dynamic>{'method': 'GET', 'headers': <String, dynamic>{}});

    eq(st.options(r'pad$eu')['base'], 'http://api', 'the declared instance keeps the api base');
    final declared = await send(r'pad$eu');
    check(declared is StationError && 'station_host_allow' == declared.code,
        'the instance policy replaces the api policy: $declared');

    // Never declared: an imperative instance still gets the api block.
    eq(st.options(r'pad$adhoc')['base'], 'http://api', 'an undeclared tag gets the api base');
    final adhoc = await send(r'pad$adhoc');
    check(adhoc is Map && 200 == adhoc['status'], 'the api policy admits it: $adhoc');
  });

  front('validation runs at open, and a failed open leaves no ambient', () {
    final bad = jsonDecode('{ "station": 1, "profiles": { "default": {'
        ' "sdk": { "pad": { "secrets": "x" } } } } }');
    final refused = failure(() => Station(<String, dynamic>{'config': bad, 'proxy': 'off'}));
    eq(refused[0], 'station_config_invalid', 'refused at construction');

    final opened = failure(() => Station.open(<String, dynamic>{'config': bad, 'proxy': 'off'}));
    eq(opened[0], 'station_config_invalid', 'refused at open');
    check(null == Station.current(), 'no ambient after a failed open');
  });
}
