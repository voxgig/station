// The station conformance suite: the pure-contract half of the design's
// (station.md 13) corpus, from spec/station.json, through voxgig/omni -
// the same file every port runs. Sections that need live SDK machinery
// (inject, order, event correlation) live in the generated-SDK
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
import '../lib/src/config_shape.dart';
import '../lib/voxgig_station.dart';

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
  final secretname = secretnameDefault(vin['slug']);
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

dynamic DESCRIPTOR(List<dynamic> args) {
  final vin = args[0];
  return normalizeDescriptor(vin['config'], vin['feature']).descriptor;
}

dynamic DESCRIPTORWARNINGS(List<dynamic> args) {
  final vin = args[0];
  return normalizeDescriptor(vin['config'], vin['feature']).warnings.length;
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
        {'code': f.code, 'feature': f.feature, if (null != f.key) 'key': f.key}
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

// One driver per section this port RUNS. `conform: sections covered` holds
// the table, with the pending pins, to exactly the corpus's sections.
final Map<String, dynamic Function(List<dynamic>)> DRIVERS = {
  'secretname': SECRETNAME,
  'placeholder': PLACEHOLDER,
  'substitute': SUBSTITUTE,
  'descriptor': DESCRIPTOR,
  'descriptorwarnings': DESCRIPTORWARNINGS,
  'canonical': CANONICAL,
  'config': CONFIG,
  'instance': INSTANCE,
  'feature': FEATURE,
  'instanceref': INSTANCEREF,
  'errors': ERRORS,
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
    testcase('conform: $name', () => R.runset(R.set(name), driver));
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
