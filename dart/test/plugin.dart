// W8.4: the ref grammar, the feature order and the option ladder are
// voxgig/plugin's, from the copy of its Dart library the package
// carries. These hold station's side of each call.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/src/profile.dart' show BLOCK_SHAPE, ladder, ladderDoc;
import '../lib/voxgig_station.dart';
import 'conform.dart' show specfile;
import 'station.dart' show caught, check, eq;

String _orderOf(String text) =>
    resolveorder(jsonDecode(text) as Map<String, dynamic>).map((o) => o.name).join(',');

Map<String, dynamic> _banded(num band) => <String, dynamic>{
      'order': <String, dynamic>{'band': band}
    };

String _bandText(num band) =>
    (band is double && 0 == band && band.isNegative ? '-' : '') + canonicalSerialize(band);

// A shape node that takes a map: `$MAP`, a map of its own, or a `$NOF`
// with such an alternative.
bool _mapish(dynamic node) {
  if (node is String) {
    return '`\$MAP`' == node;
  }
  if (node is Map) {
    return true;
  }
  return node is List && 2 < node.length && '`\$NOF`' == node[0] && node.skip(2).any(_mapish);
}

// The map-valued keys of a block under `api` or `sdk`, in the grammar.
List<String> _mapKeys(String level) {
  final shape = jsonDecode(File(specfile('config-shape.json')).readAsStringSync());
  final block = shape['profiles']['`\$CHILD`'][level]['`\$CHILD`'] as Map;
  return [
    for (final key in block.keys)
      if (_mapish(block[key])) key.toString()
  ]..sort();
}

Map<String, dynamic> _parsed(String text) => jsonDecode(text) as Map<String, dynamic>;

void pluginCases(void Function(String, FutureOr<void> Function()) testcase) {
  testcase('plugin: a name outside the ref grammar orders like any other', () async {
    eq(
        _orderOf('{ "two words": { "order": { "after": "Cache!" } }, "Cache!": {},'
            ' "retry": { "order": { "before": "two words" } } }'),
        'Cache!,retry,two words',
        'names outside the grammar');

    // A constraint names a feature, and plugin would match a ref's name
    // part too.
    eq(_orderOf('{ "cache\$eu": {}, "log": { "order": { "before": "cache" } }, "cache": {} }'),
        'cache\$eu,log,cache', 'a constraint names one feature');

    // `f1` is no feature here, and is the ref the second one goes under.
    eq(
        _orderOf('{ "first": { "order": { "after": "f1" } }, "second": {},'
            ' "f1": { "active": false } }'),
        'first,second',
        'an absent name holds vacuously');

    // Declared `z!` first, and named in station's order all the same.
    final cycle = await caught('station_feature_order', () {
      _orderOf('{ "z!": { "order": { "after": "x y" } },'
          ' "x y": { "order": { "after": "z!" } }, "free": {} }');
    });
    eq(cycle.message,
        'station_feature_order: feature ordering constraints form a cycle among [x y, z!]',
        'the cycle, in station\'s terms');
  });

  testcase('plugin: a band orders by its value and keeps it', () {
    final rows = resolveorder(<String, dynamic>{
      'far': _banded(1e12),
      'test': <String, dynamic>{},
      'station': <String, dynamic>{},
      'whole': _banded(7),
      'retry': _banded(0.5),
      'late': _banded(0.1 + 0.2),
      'soon': _banded(0.3),
      'cache': _banded(-3),
      'log': <String, dynamic>{},
      'flat': _banded(0.0),
      'minus': _banded(-0.0),
      'trace': <String, dynamic>{},
    });
    eq(
        rows.map((o) => o.name + ':' + _bandText(o.band)).join(' '),
        'cache:-3 log:0 flat:0 minus:-0 trace:0 soon:0.3 late:0.30000000000000004 '
            'retry:0.5 whole:7 station:100 test:200 far:1000000000000',
        'bands');
  });

  // plugin's Dart port turns a whole band into an `int`, which clamps a
  // double past an int's range and throws on an infinite one. A rank is
  // never either.
  testcase('plugin: a band past an integer\'s range orders and keeps it', () {
    final rows = resolveorder(<String, dynamic>{
      'huge': _banded(1e300),
      'edge': _banded(1e19),
      'over': _parsed('{ "order": { "band": 1e400 } }'),
      'mid': <String, dynamic>{},
      'tiny': _banded(-1e300),
    });
    eq(rows.map((o) => o.name).join(','), 'tiny,mid,edge,huge,over', 'order');
    eq(rows.map((o) => o.band).toList().toString(),
        [-1e300, 0, 1e19, 1e300, double.infinity].toString(), 'bands kept');
  });

  testcase('plugin: a feature freed late takes its declared place', () {
    // `first` waits for `early`, then goes ahead of `second`, declared
    // after it.
    eq(
        _orderOf('{ "first": { "order": { "after": "early" } }, "second": {},'
            ' "early": { "order": { "band": -1 } } }'),
        'early,first,second',
        'freed late');

    // Past nine features a position is two digits long.
    final names = [for (var i = 0; i < 12; i++) 'n$i'];
    eq(
        resolveorder(<String, dynamic>{for (final n in names) n: <String, dynamic>{}})
            .map((o) => o.name)
            .join(','),
        names.join(','),
        'twelve keep their places');
  });

  testcase('plugin: a code-supplied block hands the SDK its values as given', () {
    String greet(String name) => 'hi ' + name;
    final nested = <String, dynamic>{
      'm': <String, dynamic>{'z': true, 'a': false},
      'third': 0.1 + 0.2,
    };
    final hosts = ['b', 'a'];
    final features = <String, dynamic>{
      'zz': <String, dynamic>{},
      'aa': <String, dynamic>{'retries': 2},
    };
    final given = <String, dynamic>{
      'zeta': 1e300,
      'big': 9007199254740993,
      'nested': nested,
      'hosts': hosts,
      'greet': greet,
      'none': null,
      'minus': -0.0,
    };
    final config = <String, dynamic>{
      'station': 1,
      'profiles': <String, dynamic>{
        'default': <String, dynamic>{
          'api': <String, dynamic>{
            'pad': <String, dynamic>{
              'base': 'http://base',
              'options': <String, dynamic>{'kept': 'base', 'zeta': 1},
            },
          },
        },
        'live': <String, dynamic>{
          'sdk': <String, dynamic>{
            'pad': <String, dynamic>{'options': given, 'feature': features},
          },
        },
      },
    };

    final profile = resolveProfile(config, 'live');
    final block = profile['sdk']['pad'] as Map;
    final options = block['options'] as Map;

    // The overlay's options take the place of the base's, whole.
    check(identical(options, given), 'the options are the map given');
    check(identical(options['nested'], nested), 'the nested map itself');
    check(identical(options['hosts'], hosts), 'the list itself');
    check(identical(options['greet'], greet), 'the function itself');
    check(options['big'] is int && 9007199254740993 == options['big'], 'an int past 2^53');
    check(options.containsKey('none') && null == options['none'], 'a null kept');
    check((options['minus'] as double).isNegative, 'a zero keeps its sign');
    eq(block['base'], 'http://base', 'the api block beneath');
    check(identical(block['feature'], features), 'the feature map itself');
    eq((block['feature'] as Map).keys.join(','), 'zz,aa', 'features in declared order');

    // The api level is a report of its own, and holds no instance's block.
    eq(canonicalSerialize(profile['api']['pad']),
        '{"base":"http://base","options":{"kept":"base","zeta":1}}', 'the api report');
  });

  testcase('plugin: a profile resolved without validation refuses a key no ref can be', () async {
    for (final pair in [
      ['sdk', 'bad key'],
      ['api', 'a b'],
    ]) {
      final config = <String, dynamic>{
        'station': 1,
        'profiles': <String, dynamic>{
          'default': <String, dynamic>{
            pair[0]: <String, dynamic>{pair[1]: <String, dynamic>{}}
          }
        },
      };
      final err = await caught('station_instance_api', () => resolveProfile(config, 'default'));
      final want = 'station_instance_api: profile "default" ${pair[0]} "${pair[1]}"';
      check(err.message.startsWith(want), err.message);
    }

    // Both faults, in one refusal.
    final both = await caught(
        'station_instance_api',
        () => resolveProfile(
            _parsed('{ "station": 1, "profiles": {'
                ' "default": { "sdk": { "bad key": {} } }, "live": { "api": { "a b": {} } } } }'),
            'default'));
    check(both.message.contains('sdk "bad key"'), both.message);
    check(both.message.contains('; profile "live" api "a b"'), both.message);
  });

  testcase('plugin: a ladder refusal is station\'s own', () async {
    final err = await caught(
        'station_instance_api', () => ladder('bad ref', '', ladderDoc('', null, null, null, null)));
    check(err.message.startsWith('station_instance_api: plugin/plugin_bad_name: '), err.message);
  });

  testcase('plugin: every map-valued block key replaces, and only those', () {
    // plugin merges a map deeply unless the shape says otherwise, so a
    // map-valued key missing here would widen an overlay silently.
    final replaces = BLOCK_SHAPE.keys.toList()..sort();
    for (final level in ['api', 'sdk']) {
      final keys = _mapKeys(level);
      check(keys.isNotEmpty, level);
      eq(replaces.join(','), keys.join(','), level);
    }

    for (final key in _mapKeys('sdk')) {
      final profile = resolveProfile(
          _parsed('{ "station": 1, "profiles": { "default": { "api": { "pad": { "$key":'
              ' { "a": 1, "b": { "c": 2 } } } }, "sdk": { "pad": {} } },'
              ' "live": { "api": { "pad": { "$key": { "b": { "d": 3 } } } } } } }'),
          'live');
      eq(canonicalSerialize(profile['sdk']['pad'][key]), '{"b":{"d":3}}', 'sdk ' + key);
      eq(canonicalSerialize(profile['api']['pad'][key]), '{"b":{"d":3}}', 'api ' + key);
    }
  });

  testcase('plugin: a block that is no map is skipped', () {
    final profile = resolveProfile(
        _parsed('{ "station": 1, "profiles": {'
            ' "default": { "api": { "pad": 5, "pod": { "base": "http://pod" } },'
            ' "sdk": { "pad": "text", "pod": [1] } },'
            ' "live": { "api": { "pod": true }, "sdk": { "pod": null } } } }'),
        'live');
    eq(canonicalSerialize(profile['api']), '{"pad":{},"pod":{"base":"http://pod"}}', 'api');
    eq(
        canonicalSerialize(profile['sdk']),
        '{"pad":{"active":true,"feature":{}},'
            '"pod":{"active":true,"base":"http://pod","feature":{}}}',
        'sdk');
  });

  testcase('plugin: the selected profile overlays the base and no other does', () {
    final config = _parsed('{ "station": 1, "profiles": {'
        ' "default": { "api": { "pad": { "base": "http://api", "secret": "pad.base" } },'
        ' "sdk": { "pad\$eu": { "base": "http://eu" } } },'
        ' "live": { "api": { "pad": { "base": "http://live" } },'
        ' "sdk": { "pad\$eu": { "secret": "pad.live" } } },'
        ' "other": { "api": { "pad": { "base": "http://other" } },'
        ' "sdk": { "pad\$eu": { "base": "http://other-eu" } } } } }');

    // base.api + base.sdk + overlay.api + overlay.sdk, lowest first: the
    // overlay's api block outranks the base's sdk block.
    final live = resolveProfile(config, 'live');
    eq(canonicalSerialize(live['sdk']['pad\$eu']),
        '{"active":true,"base":"http://live","feature":{},"secret":"pad.live"}', 'live sdk');
    eq(canonicalSerialize(live['api']['pad']), '{"base":"http://live","secret":"pad.base"}',
        'live api');

    final base = resolveProfile(config, 'default');
    eq(canonicalSerialize(base['sdk']['pad\$eu']),
        '{"active":true,"base":"http://eu","feature":{},"secret":"pad.base"}', 'default sdk');
    eq(canonicalSerialize(base['api']['pad']), '{"base":"http://api","secret":"pad.base"}',
        'default api');
  });

  testcase('plugin: a name reaches the grammar whole', () {
    check(!checkInstanceName('a\u0000b'), 'a NUL in a name');
    check(!checkInstanceTag('1\u0000'), 'a NUL in a tag');
    check(!checkInstanceName(null), 'no name');
    check(!checkInstanceTag(null), 'no tag');
    check(!checkInstanceName(7), 'a number is no name');
    check(!checkInstanceTag(7), 'a number is no tag');
    check(!checkInstanceName(''), 'the empty name');
    check(checkInstanceTag(''), 'the empty tag');
    check(checkInstanceName('a' * 1024), '1024 long');
    check(!checkInstanceName('a' * 1025), '1025 long');
    check(checkInstanceTag('0' * 1024), 'a tag 1024 long');
    check(!checkInstanceTag('0' * 1025), 'a tag 1025 long');

    // A letter is an ASCII letter.
    for (final name in ['caf\u00e9', 'cafe\u0301', '\u212a', '\uff41']) {
      check(!checkInstanceName(name), name);
      check(!checkInstanceTag(name), name);
    }
  });
}
