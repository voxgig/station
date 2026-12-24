// station.json lookup and profile resolution (design station.md 3.5).
//
// A port of typescript/src/profile.ts, which is canonical. Config values
// are plain string-keyed maps (jsonDecode output, or whatever the caller
// passed to open/new as `config`).

import 'dart:convert';
import 'dart:io';

import 'descriptor.dart';
import 'error.dart';
import 'shape.dart' show checkkeys;
import 'vendor/plugin/plugin.dart' as plugin;

// station.json lookup: cwd upward to the repo root, then
// ~/.voxgig/station.json (design station.md 3.5). A repo root is where
// .git lives; with no repo the walk stops at the filesystem root.
String? findConfigFile([String? from]) {
  var dir = Directory(from ?? Directory.current.path).absolute.path;
  for (;;) {
    final candidate = dir + Platform.pathSeparator + 'station.json';
    if (File(candidate).existsSync()) {
      return candidate;
    }
    final atRepoRoot =
        FileSystemEntity.typeSync(dir + Platform.pathSeparator + '.git') !=
            FileSystemEntityType.notFound;
    final parent = Directory(dir).parent.path;
    if (atRepoRoot || parent == dir) {
      break;
    }
    dir = parent;
  }

  final home = Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      '';
  if ('' != home) {
    final candidate = [home, '.voxgig', 'station.json']
        .join(Platform.pathSeparator);
    if (File(candidate).existsSync()) {
      return candidate;
    }
  }
  return null;
}

dynamic loadConfig([String? from]) {
  final file = findConfigFile(from);
  if (null == file) {
    return null;
  }
  return parseConfig(_utf8Text(File(file).readAsBytesSync(), file), file);
}

// RFC 8259 8.1: the text is UTF-8. dart's decoder drops a byte order mark,
// which every other port refuses as JSON, so the bytes are read for one.
String _utf8Text(List<int> bytes, String file) {
  if (3 <= bytes.length && 0xef == bytes[0] && 0xbb == bytes[1] && 0xbf == bytes[2]) {
    throw StationError('station_config_invalid',
        'station.json at ' + file + ' is not valid JSON: it begins with a byte order mark');
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    throw StationError(
        'station_config_invalid', 'station.json at ' + file + ' is not UTF-8');
  }
}

// A file that is not JSON is a config error, not a raw FormatException
// escaping open(). Decoders disagree about an unpaired surrogate escape,
// which I-JSON forbids, so the text is scanned before it is decoded.
dynamic parseConfig(String text, [String? file]) {
  final where = 'station.json' + (null == file ? '' : ' at ' + file);
  final literal = _unpairedSurrogate(text);
  if (null != literal) {
    throw StationError('station_config_invalid',
        where + ' has an unpaired surrogate escape in ' + literal);
  }
  try {
    return jsonDecode(text);
  } catch (err) {
    throw StationError(
        'station_config_invalid',
        where +
            ' is not valid JSON: ' +
            (err is FormatException ? err.message : err.toString()));
  }
}

// The first closed string literal, quotes included, holding a \u escape
// for a surrogate that is not half of an escaped pair.
String? _unpairedSurrogate(String text) {
  var start = -1;
  var unpaired = false;
  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (-1 == start) {
      if ('"' == c) {
        start = i;
        unpaired = false;
      }
    } else if ('"' == c) {
      if (unpaired) {
        return text.substring(start, i + 1);
      }
      start = -1;
    } else if ('\\' == c) {
      final unit = _escapedUnit(text, i);
      if (_isHighSurrogate(unit) &&
          _isLowSurrogate(_escapedUnit(text, i + 6))) {
        i += 11;
      } else if (_isHighSurrogate(unit) || _isLowSurrogate(unit)) {
        unpaired = true;
        i += 5;
      } else {
        i++;
      }
    }
  }
  return null;
}

final _hex4 = RegExp(r'^[0-9A-Fa-f]{4}$');

int _escapedUnit(String text, int at) {
  if (at + 6 > text.length || '\\' != text[at] || 'u' != text[at + 1]) {
    return -1;
  }
  final hex = text.substring(at + 2, at + 6);
  return _hex4.hasMatch(hex) ? int.parse(hex, radix: 16) : -1;
}

bool _isHighSurrogate(int unit) => 0xD800 <= unit && unit <= 0xDBFF;

bool _isLowSurrogate(int unit) => 0xDC00 <= unit && unit <= 0xDFFF;

// Profile selection: the open() option, else VOXGIG_STATION_PROFILE,
// else 'default' (design station.md 3.5 - env vars rank above
// station.json but below open() opts; profile NAME selection follows the
// same order with open() opts winning).
String selectProfile([dynamic optProfile]) {
  if (optProfile is String && '' != optProfile) {
    return optProfile;
  }
  final env = Platform.environment['VOXGIG_STATION_PROFILE'];
  if (null != env && '' != env) {
    return env;
  }
  return 'default';
}

dynamic _mget(dynamic m, String k) => m is Map ? m[k] : null;

Map<String, dynamic> _mmap(dynamic v) {
  final out = <String, dynamic>{};
  if (v is Map) {
    v.forEach((k, x) => out[k.toString()] = x);
  }
  return out;
}

List<dynamic>? _providersOf(dynamic profile) {
  final providers = _mget(_mget(profile, 'secrets'), 'providers');
  return providers is List ? providers : null;
}

// sekreto's memory store takes text. A null is no value, and stays one.
dynamic _textValues(dynamic provider) {
  final held = _mget(provider, 'values');
  if (held is! Map) return provider;
  return {
    ...(provider as Map),
    'values': {
      for (final entry in held.entries)
        entry.key: null == entry.value ? null : jsString(entry.value)
    },
  };
}

// The one block key carrying the timing rule: applied AFTER the merge,
// never before (design 3.3, 4.2).
const List<String> MERGE_SENSITIVE = ['active'];

// The block defaults, allocated FRESH per application so no two
// instances ever share one `feature` map. `active` is a real JSON
// boolean - the corpus compares the serialized value.
Map<String, dynamic> _blockDefaults() => <String, dynamic>{
      'active': true,
      'feature': <String, dynamic>{},
    };

// The api half of a ref is the substring before the first `$`, and an
// untagged ref IS an api slug (design 3.4). LEXICAL, and that is the
// point: under the old free-form identity which api an instance used
// was itself a merged value, so a port that got the phasing wrong
// silently picked another api's defaults.
String refapi(dynamic ref) {
  final s = (ref ?? '').toString();
  final at = s.indexOf(r'$');
  return -1 == at ? s : s.substring(0, at);
}

// §3.3: a block merges shallow, one key at a time, and plugin merges
// maps deeply unless the shape says otherwise. So every map-valued block
// key replaces: an overlay's `policy` takes the base's place rather than
// widening its `hosts`. test/plugin.dart holds this list to the grammar.
const Map<String, dynamic> BLOCK_SHAPE = {
  'options': {r'$MERGE': 'replace'},
  'policy': {r'$MERGE': 'replace'},
  'agent': {r'$MERGE': 'replace'},
  'feature': {r'$MERGE': 'replace'},
};

Map<String, dynamic>? _blocks(dynamic map) {
  if (map is! Map) {
    return null;
  }
  final out = <String, dynamic>{};
  map.forEach((k, v) {
    if (v is Map) {
      out[k.toString()] = <String, dynamic>{'options': v};
    }
  });
  return out;
}

// plugin's document: the base profile's blocks, and the selected
// profile's as its overlay, `pname` ('' for the default profile).
Map<String, dynamic> ladderDoc(
        String pname, dynamic baseApi, dynamic baseSdk, dynamic overApi, dynamic overSdk) =>
    <String, dynamic>{
      'default': _blocks(baseApi),
      'instance': _blocks(baseSdk),
      'profile': <String, dynamic>{
        pname: <String, dynamic>{
          'default': _blocks(overApi),
          'instance': _blocks(overSdk),
        },
      },
    };

Map<String, dynamic> ladder(String ref, String pname, Map<String, dynamic> doc) {
  try {
    return plugin.resolveOptions(<String, dynamic>{
      'ref': ref,
      'shape': BLOCK_SHAPE,
      'profile': pname,
      'doc': doc,
    });
  } on plugin.PluginError catch (err) {
    throw StationError('station_instance_api', err.message);
  }
}

// Sorted union of the keys of every map argument (non-maps skipped).
List<String> _mergedKeys(List<dynamic> maps) {
  final keys = <String>{};
  for (final m in maps) {
    if (m is Map) {
      for (final k in m.keys) {
        keys.add(k.toString());
      }
    }
  }
  return keys.toList()..sort();
}

// Merge the base profile ('default') with the selected overlay.
//
// Design 3.3's total order for the two block levels, lowest first:
//
//   base.api[<api>] + base.sdk[<ref>] + overlay.api[<api>] + overlay.sdk[<ref>]
//
// PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE FLAT
// LEFT-TO-RIGHT MERGE. It must not be reorganized into "collapse each
// namespace, then put instance over api" - that lets every instance
// value beat every api value, so a production `api.stripe.policy` would
// fail to override a default profile's `sdk.stripe$test.policy`,
// silently keeping the wider allowlist in production.
//
// `secrets.providers` replaces wholesale, never merges (3.5, 5.2):
// chain order decides which store wins, so a positional merge would be
// actively dangerous.
//
// Returns { name, providers, api, sdk } as a plain map (the corpus
// shape - the `instance` section pins it).
Map<String, dynamic> resolveProfile(dynamic config, String profileName) {
  final profiles = _mmap(_mget(config, 'profiles'));
  final base = _mmap(profiles['default']);
  final overlay =
      'default' == profileName ? <String, dynamic>{} : _mmap(profiles[profileName]);

  final chain = _providersOf(overlay) ??
      _providersOf(base) ??
      [
        {'kind': 'env'}
      ];
  final providers = [for (final provider in chain) _textValues(provider)];

  // plugin raises its own error on a key outside the ref grammar, and a
  // profile resolved without validation must still refuse it as station.
  final faults = checkkeys(config);
  if (faults.isNotEmpty) {
    throw StationError('station_instance_api', faults.join('; '));
  }

  final baseApi = _mmap(base['api']);
  final overApi = _mmap(overlay['api']);
  final baseSdk = _mmap(base['sdk']);
  final overSdk = _mmap(overlay['sdk']);
  final pname = 'default' == profileName ? '' : profileName;

  // The api-level defaults in effect for this profile. A REPORT, not an
  // input to the instance merge below.
  final apiDoc = ladderDoc(pname, baseApi, null, overApi, null);
  final api = <String, dynamic>{};
  for (final slug in _mergedKeys([baseApi, overApi])) {
    api[slug] = ladder(slug, pname, apiDoc);
  }

  // An api block declares no instance of its own (3.1), so the ref set
  // comes from the two `sdk` maps alone.
  final sdkDoc = ladderDoc(pname, baseApi, baseSdk, overApi, overSdk);
  final sdk = <String, dynamic>{};
  for (final ref in _mergedKeys([baseSdk, overSdk])) {
    final merged = ladder(ref, pname, sdkDoc);

    // Defaults are applied ONCE, to the fully merged instance. Had the
    // overlay block carried a synthesized `active` into the merge, a
    // one-key environment override would silently re-enable an
    // integration the base declared inactive. Key MEMBERSHIP, not
    // truthiness: an explicit false or {} survives.
    _blockDefaults().forEach((k, v) {
      if (!merged.containsKey(k)) {
        merged[k] = v;
      }
    });

    sdk[ref] = merged;
  }

  _checksecrets(sdk, profileName);

  return <String, dynamic>{
    'name': profileName,
    'providers': providers,
    'api': api,
    'sdk': sdk,
  };
}

// The block that governs an instance: its own, else its api's.
Map<String, dynamic>? blockOf(Map<String, dynamic> profile, String ref) {
  final own = _mget(profile['sdk'], ref);
  final block = own is Map ? own : _mget(profile['api'], refapi(ref));
  return block is Map ? _mmap(block) : null;
}

// station.md 3.5 for a named instance: the block's `options`, then its
// `base` (steps 3-6), under the caller's options (step 9), per top-level
// key.
Map<String, dynamic> instanceOptions(dynamic block, dynamic opts) {
  final out = <String, dynamic>{..._mmap(_mget(block, 'options'))};
  final base = _mget(block, 'base');
  if (null != base) {
    out['base'] = base;
  }
  out.addAll(_mmap(opts));
  return out;
}

// A configured secret name sekreto would reject is caught at profile
// load, not first request (14 station_secret_name) - and then the
// DERIVED names are checked for uniqueness, because envtoken is lossy:
// it collapses any run of non-alphanumerics to `_`, so `stripe$test`
// and an untagged instance of a `stripe-test` api both derive
// `stripe_test.apikey` and would silently share one credential.
//
// Two instances that EXPLICITLY name one secret are not a collision -
// that is the shared-key case the api-level `secret` exists for.
void _checksecrets(Map<String, dynamic> sdk, String profileName) {
  final refs = sdk.keys.toList()..sort();

  for (final ref in refs) {
    final secret = _mget(sdk[ref], 'secret');
    if (null != secret) {
      checkSecret(secret, 'profile "' + profileName + '" sdk "' + ref + '": ');
    }
  }

  // Every first name before any second, so a collision of first names
  // reads the same whatever the second names hold.
  final seen = <String, (String, int, bool)>{};
  for (var index = 0; index < SECRET_ORDINALS.length; index++) {
    for (final ref in refs) {
      final written = writtenSecret(_mget(sdk[ref], 'secret'), index);
      final derived = null == written;
      final name = written ?? secretnameDefault(ref, index);

      final prior = seen[name];
      if (null != prior && (derived || prior.$3)) {
        throw StationError(
            'station_secret_collision',
            prior.$1 == ref
                ? 'profile "' +
                    profileName +
                    '": instance "' +
                    ref +
                    '" resolves both its credentials to secret name "' +
                    name +
                    '", so they would be one value; name the second ' +
                    'explicitly too, as a list (§5.1)'
                : 'profile "' +
                    profileName +
                    '": instances ' +
                    _credentialOf(prior.$1, prior.$2) +
                    ' and ' +
                    _credentialOf(ref, index) +
                    ' both resolve to secret name "' +
                    name +
                    '", so they would share one credential; name it ' +
                    'explicitly on each, or at the api level to share it ' +
                    'deliberately (§5.1)');
      }
      if (null == prior) {
        seen[name] = (ref, index, derived);
      }
    }
  }
}

String _credentialOf(String ref, int index) =>
    '"' + ref + '"' + (0 == index ? '' : ' (second credential)');
