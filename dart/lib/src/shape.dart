// station.json's shape (design 4.3): defaults applied by normalizeConfig,
// then validateConfig at open(), which reports every fault in the file at
// once. struct's validate checks the shape; the scan here checks what a
// shape cannot say, credential values above all (design 5.2). A port of
// typescript/src/shape.ts.

import 'dart:convert';

import 'package:voxgig_struct/voxgig_struct.dart' show clone, validate;

import 'config_shape.dart';
import 'descriptor.dart';
import 'error.dart';
import 'ref.dart';
import 'secrets.dart';

// Profile-level containers, safe to materialize early: a missing one
// merges as empty regardless.
final Map<String, dynamic Function()> PROFILE_DEFAULTS = {
  'secrets': () => <String, dynamic>{
        'providers': [
          <String, dynamic>{'kind': 'env'}
        ],
      },
  'api': () => <String, dynamic>{},
  'sdk': () => <String, dynamic>{},
  'feature': () => <String, dynamic>{},
};

final Map<String, dynamic Function()> BLOCK_DEFAULTS = {
  'active': () => true,
  'feature': () => <String, dynamic>{},
};

Map<String, dynamic> _copy(Map m) {
  final out = <String, dynamic>{};
  m.forEach((k, v) => out[k.toString()] = v);
  return out;
}

dynamic normalizeConfig(dynamic raw) {
  if (raw is! Map) {
    return raw;
  }
  final out = _copy(raw);

  if (!out.containsKey('station')) {
    out['station'] = 1;
  }
  if (!out.containsKey('profiles')) {
    out['profiles'] = <String, dynamic>{};
  }
  final rawProfiles = out['profiles'];
  if (rawProfiles is! Map) {
    return out;
  }

  final profiles = <String, dynamic>{};
  rawProfiles.forEach((pname, p) {
    if (p is! Map) {
      profiles[pname.toString()] = p;
      return;
    }
    final prof = _copy(p);

    PROFILE_DEFAULTS.forEach((k, make) {
      if (!prof.containsKey(k)) {
        prof[k] = make();
      }
    });
    final secrets = prof['secrets'];
    if (secrets is Map && !secrets.containsKey('providers')) {
      prof['secrets'] = <String, dynamic>{
        ..._copy(secrets),
        'providers': [
          <String, dynamic>{'kind': 'env'}
        ],
      };
    }
    prof['feature'] = _normfeatures(prof['feature']);

    for (final bkey in const ['api', 'sdk']) {
      final rawBlocks = prof[bkey];
      if (rawBlocks is! Map) {
        continue;
      }
      final blocks = <String, dynamic>{};
      rawBlocks.forEach((ref, b) {
        if (b is! Map) {
          blocks[ref.toString()] = b;
          return;
        }
        final block = _copy(b);
        BLOCK_DEFAULTS.forEach((k, make) {
          if (!block.containsKey(k)) {
            block[k] = make();
          }
        });
        block['feature'] = _normfeatures(block['feature']);
        blocks[ref.toString()] = block;
      });
      prof[bkey] = blocks;
    }

    profiles[pname.toString()] = prof;
  });
  out['profiles'] = profiles;
  return out;
}

dynamic _normfeatures(dynamic f) {
  if (f is! Map) {
    return f;
  }
  final out = <String, dynamic>{};
  f.forEach((name, e) {
    out[name.toString()] =
        e is Map && !e.containsKey('active') ? <String, dynamic>{..._copy(e), 'active': true} : e;
  });
  return out;
}

final Map<String, dynamic> _shape =
    jsonDecode(configShapeText) as Map<String, dynamic>;

// Each validate gets a clone: a struct that rewrites the spec it walks
// must not reach the shared constant.
dynamic configShape() => clone(_shape);

// Credential-shaped keys (design 5.2). `secret` is here AND is the one
// exempt key, as the very mechanism that keeps values out of the file.
const List<String> _credentialKeys = [
  'apikey',
  'auth',
  'authorization',
  'token',
  'secret',
  'password',
  'credential',
  'bearer',
];

const List<String> _credentialSuffix = ['_KEY', '_TOKEN', '_SECRET', '_PASSWORD'];

const int _runBound = 24;
final RegExp _unbrokenRun = RegExp('[A-Za-z0-9]{' + _runBound.toString() + ',}');

dynamic validateConfig(dynamic normalized) {
  final errs = <dynamic>[];
  validate(normalized, configShape(), <String, dynamic>{'errs': errs});

  // The budget check's faults join struct's in the same throw.
  final found = _scanConfig(normalized);

  if (errs.isNotEmpty || found.invalid.isNotEmpty) {
    throw StationError(
        'station_config_invalid',
        [...errs.map((e) => e.toString()), ...found.invalid].join('; ') +
            _renamehint(normalized));
  }
  final keys = checkkeys(normalized);
  if (keys.isNotEmpty) {
    throw StationError('station_instance_api', keys.join('; '));
  }
  if (found.reserved.isNotEmpty) {
    throw StationError('station_feature_reserved', found.reserved.join('; '));
  }
  if (found.secrets.isNotEmpty) {
    throw StationError('station_config_secret', found.secrets.join('; '));
  }
  return normalized;
}

Map _profilesOf(dynamic cfg) {
  final profiles = cfg is Map ? cfg['profiles'] : null;
  return profiles is Map ? profiles : const {};
}

List<String> _sortedKeys(Map m) => m.keys.map((k) => k.toString()).toList()..sort();

// An `sdk` key is a canonical ref and an `api` key a name (design 3.1);
// any other key could never be reached by the ref an SDK binds under.
// Sorted, so every port reports the same faults in the same order.
List<String> checkkeys(dynamic cfg) {
  final faults = <String>[];
  final profiles = _profilesOf(cfg);
  for (final pname in _sortedKeys(profiles)) {
    final prof = profiles[pname];
    if (prof is! Map) {
      continue;
    }
    final where = 'profile "' + pname + '" ';

    final api = prof['api'];
    if (api is Map) {
      for (final key in _sortedKeys(api)) {
        if (!checkInstanceName(key)) {
          faults.add(where +
              'api "' +
              key +
              '": an api block is keyed by a name, and ' +
              NAME_RULE +
              ' (§3.1)');
        }
      }
    }

    final sdk = prof['sdk'];
    if (sdk is Map) {
      for (final key in _sortedKeys(sdk)) {
        final cut = key.indexOf(r'$');
        final name = -1 == cut ? key : key.substring(0, cut);
        final tag = -1 == cut ? '' : key.substring(cut + 1);
        if (!checkInstanceName(name)) {
          faults.add(where +
              'sdk "' +
              key +
              '": invalid instance name "' +
              name +
              '": ' +
              NAME_RULE +
              ' (§6.1)');
        } else if (-1 != cut && '' == tag) {
          faults.add(where +
              'sdk "' +
              key +
              '": an empty tag is written without its `\$`, so the key is "' +
              name +
              '" (§6.1)');
        } else if (!checkInstanceTag(tag)) {
          faults.add(where +
              'sdk "' +
              key +
              '": invalid instance tag "' +
              tag +
              '": ' +
              TAG_RULE +
              ' (§6.1)');
        }
      }
    }
  }
  return faults;
}

String _renamehint(dynamic cfg) {
  final profiles = _profilesOf(cfg);
  final hit = <String>[];
  profiles.forEach((p, prof) {
    if (prof is Map && prof.containsKey('plugin')) {
      hit.add('profiles.' + p.toString());
    }
  });
  if (hit.isEmpty) {
    return '';
  }
  return '; rename `plugin` to `sdk` in ' +
      hit.join(', ') +
      ' - the keys are unchanged, an untagged ref IS an api slug (§3.4)';
}

class _Found {
  final List<String> secrets = [];
  final List<String> reserved = [];
  final List<String> invalid = [];
}

// In the file's own order, as the canonical walks it.
_Found _scanConfig(dynamic cfg) {
  final found = _Found();
  _profilesOf(cfg).forEach((pname, prof) {
    if (prof is! Map) {
      return;
    }
    final ppath = 'profiles.' + pname.toString();

    _checkfeatures(prof['feature'], ppath + '.feature', found);

    for (final bkey in const ['api', 'sdk']) {
      final blocks = prof[bkey];
      if (blocks is! Map) {
        continue;
      }
      blocks.forEach((ref, block) {
        if (block is! Map) {
          return;
        }
        final bpath = ppath + '.' + bkey + '.' + ref.toString();

        // The block's own `secret` holds names, checked here for the
        // whole file at once.
        if (block.containsKey('secret')) {
          _secretnames(block['secret'], bpath + '.secret', found);
        }

        final base = block['base'];
        if (base is String) {
          _userinfo(base, bpath + '.base', found.secrets);
        }
        _scan(block['options'], bpath + '.options', found);
        _checkfeatures(block['feature'], bpath + '.feature', found);

        _checkpolicy(block['policy'], bpath + '.policy', found.invalid);
      });
    }
  });
  return found;
}

// `station` is reserved: station composes its own wrap, and a config that
// reconfigures it asks for a state the ordering rules cannot express.
void _checkfeatures(dynamic f, String path, _Found found) {
  if (f is! Map) {
    return;
  }
  f.forEach((name, entry) {
    final fpath = path + '.' + name.toString();
    if ('station' == name) {
      found.reserved.add(path +
          '.station is reserved: station composes its own wrap and it '
              'cannot be configured from station.json');
    }
    _scan(entry, fpath, found);
  });
}

const List<String> _budgetKeys = ['concurrency', 'rps'];

void _checkpolicy(dynamic policy, String path, List<String> invalid) {
  if (policy is! Map) {
    return;
  }
  final budget = policy['budget'];
  if (budget is Map) {
    final unknown =
        _sortedKeys(budget).where((k) => !_budgetKeys.contains(k)).toList();
    if (unknown.isNotEmpty) {
      invalid.add('Unexpected keys at field ' + path + '.budget: ' + unknown.join(', '));
    }
  }
}

// Every nested map and list: a credential one level down is the case a
// top-level scan misses.
void _scan(dynamic node, String path, _Found found) {
  if (node is List) {
    for (var i = 0; i < node.length; i++) {
      _scan(node[i], path + '.' + i.toString(), found);
    }
    return;
  }
  if (node is String) {
    _userinfo(node, path, found.secrets);
    return;
  }
  if (node is! Map) {
    return;
  }

  node.forEach((k, val) {
    final key = k.toString();
    final kpath = path + '.' + key;

    if ('feature' == key) {
      found.reserved.add(kpath +
          ' is reserved: configure features under the block\'s own '
              '`feature` key, not through `options`');
      return;
    }

    if ('secret' == key.toLowerCase()) {
      _secretvalue(val, kpath, found.secrets);
      return;
    }

    if (_credentialkey(key)) {
      found.secrets.add(kpath +
          ' is a credential-shaped key: station.json holds secret NAMES, '
              'never values (§5.2)');
      return;
    }

    _scan(val, kpath, found);
  });
}

final RegExp _nonAlnum = RegExp(r'[^a-z0-9]+');

bool _credentialkey(String key) {
  final low = key.toLowerCase().replaceAll(_nonAlnum, '');
  if (_credentialKeys.contains(low)) {
    return true;
  }
  final tok = envtoken(key);
  return _credentialSuffix.any((s) => tok.endsWith(s));
}

// A block's `secret`: one name, or one per credential position.
void _secretnames(dynamic val, String path, _Found found) {
  if (val is! List) {
    _secretvalue(val, path, found.secrets);
    return;
  }
  if (SECRET_ORDINALS.length < val.length) {
    found.invalid.add(path +
        ' lists ' +
        val.length.toString() +
        ' secret names, but an instance has at most two credentials (§5.1)');
  }
  for (var i = 0; i < val.length; i++) {
    _secretvalue(val[i], path + '.' + i.toString(), found.secrets);
  }
}

void _secretvalue(dynamic val, String path, List<String> secrets) {
  if (val is! String) {
    secrets.add(path + ' must be a secret name (a string), but found ' + _kindof(val));
    return;
  }
  if (!validname(val)) {
    secrets.add(path +
        ' is not a valid sekreto name, so it cannot be a name and must not '
            'be a value: ' +
        canonicalSerialize(val));
    return;
  }
  if (_unbrokenRun.hasMatch(val)) {
    secrets.add(path +
        ' contains an unbroken alphanumeric run of ' +
        _runBound.toString() +
        ' or more characters, which is not a name anybody writes');
  }
}

final RegExp _authority = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://([^/?#]*)');

// The `proxy` feature makes this concrete:
// `http://user:pass@proxy.internal:8080`. The userinfo is what precedes
// the authority's last `@`, as a URL parser reads it.
void _userinfo(String val, String path, List<String> secrets) {
  final authority = _authority.firstMatch(val)?.group(1);
  if (null == authority) {
    return;
  }
  final at = authority.lastIndexOf('@');
  if (-1 == at || 0 == at || ':' == authority.substring(0, at)) {
    return;
  }
  secrets.add(path +
      ' is a URL carrying userinfo, which puts a credential in the config '
          'file; use the proxy feature\'s `fromEnv` option instead (§8.6)');
}

String _kindof(dynamic v) {
  if (null == v) {
    return 'null';
  }
  if (v is List) {
    return 'list';
  }
  if (v is int) {
    return 'integer';
  }
  if (v is double) {
    return v.isFinite && v == v.roundToDouble() ? 'integer' : 'decimal';
  }
  if (v is bool) {
    return 'boolean';
  }
  if (v is Map) {
    return 'object';
  }
  if (v is Function) {
    return 'function';
  }
  return 'string';
}
