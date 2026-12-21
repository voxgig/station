// SDK features in station.json (design 8): the merge across the config's
// levels (8.3), activation and order (8.4), and the checker derived from
// the SDK's own declaration (8.5). A port of typescript/src/feature.ts;
// the order is plugin's resolveOrder.

import 'descriptor.dart';
import 'error.dart';
import 'vendor/plugin/plugin.dart' as plugin;

const List<String> RESERVED_KEYS = ['active', 'order'];

Map<String, dynamic> _copy(Map m) {
  final out = <String, dynamic>{};
  m.forEach((k, v) => out[k.toString()] = v);
  return out;
}

dynamic _get(dynamic m, String k) => m is Map ? m[k] : null;

Map<String, dynamic> mergefeatures(List<dynamic> sources) {
  final out = <String, dynamic>{};
  for (final src in sources) {
    if (src is! Map) {
      continue;
    }
    src.forEach((name, entry) {
      final key = name.toString();
      if (entry is! Map) {
        out[key] = entry;
        return;
      }
      final prior = out[key];
      out[key] = <String, dynamic>{
        if (prior is Map) ..._copy(prior),
        ..._copy(entry),
      };
    });
  }
  return out;
}

List<dynamic> featuresources(dynamic base, dynamic overlay, String api, String ref) {
  return [
    _get(base, 'feature'),
    _get(_get(_get(base, 'api'), api), 'feature'),
    _get(_get(_get(base, 'sdk'), ref), 'feature'),
    _get(overlay, 'feature'),
    _get(_get(_get(overlay, 'api'), api), 'feature'),
    _get(_get(_get(overlay, 'sdk'), ref), 'feature'),
  ];
}

const int BAND_DEFAULT = 0;
const int BAND_STATION = 100;
const int BAND_TEST = 200;

int defaultband(String name) {
  if ('test' == name) {
    return BAND_TEST;
  }
  if ('station' == name) {
    return BAND_STATION;
  }
  return BAND_DEFAULT;
}

class Ordered {
  final String name;
  final num band;
  final dynamic entry;
  Ordered(this.name, this.band, this.entry);
}

bool _active(dynamic entry) {
  if (entry is! Map) {
    return false != entry;
  }
  return false != entry['active'];
}

String _text(dynamic v) => v is String ? v : canonicalSerialize(v);

// Each feature goes to plugin as its position, never its name: plugin
// matches a constraint by a ref's name part too, so `cache` would catch
// `cache$eu`.
String _orderRef(int at) => 'f' + at.toString();

int _orderAt(dynamic ref) => int.parse(ref.toString().substring(1));

// plugin reads a band as an int: a fraction is 0, a whole double past an
// int's range clamps, and an infinite one throws. So each goes as its
// rank, counted by value: `0` and `0.0` are one band.
int _rank(List<num> bands, num band) {
  final below = <num>[];
  for (final other in bands) {
    if (other < band && !below.any((seen) => seen == other)) {
      below.add(other);
    }
  }
  return below.length;
}

// Outermost first. Constraints are edges between present features (one
// naming an absent feature holds vacuously); among the ready, the lower
// band goes first, then the earlier declared.
List<Ordered> resolveorder(Map<String, dynamic> merged) {
  final names = merged.keys.where((n) => _active(merged[n])).toList();
  Map orderof(String n) {
    final order = _get(merged[n], 'order');
    return order is Map ? order : const {};
  }

  num band(String n) {
    final b = orderof(n)['band'];
    return b is num ? b : defaultband(n);
  }

  final pos = <String, int>{};
  for (var i = 0; i < names.length; i++) {
    pos[names[i]] = i;
  }
  List<String> places(dynamic v) {
    final hit = <String>[];
    for (final one in null == v ? const [] : (v is List ? v : [v])) {
      final at = pos[_text(one)];
      if (null != at) {
        hit.add(_orderRef(at));
      }
    }
    return hit;
  }

  final bands = names.map(band).toList();
  final nodes = <plugin.OrderNode>[
    for (var at = 0; at < names.length; at++)
      plugin.OrderNode(_orderRef(at), at, <String, dynamic>{
        'band': _rank(bands, bands[at]),
        'after': places(orderof(names[at])['after']),
        'before': places(orderof(names[at])['before']),
      })
  ];

  final List<String> placed;
  try {
    placed = plugin.resolveOrder(nodes);
  } on plugin.PluginError catch (err) {
    if ('plugin_order_cycle' != err.code) {
      rethrow;
    }
    final cycle = err.details['cycle'];
    final stuck = <String>[
      for (final ref in cycle is List ? cycle : const []) names[_orderAt(ref)]
    ]..sort();
    throw StationError('station_feature_order',
        'feature ordering constraints form a cycle among [' + stuck.join(', ') + ']');
  }

  return placed.map((ref) {
    final at = _orderAt(ref);
    return Ordered(names[at], bands[at], merged[names[at]]);
  }).toList();
}

// station is the innermost wrapper: last, or immediately outside the
// base-transport feature when one is active.
void checkpin(List<Ordered> ordered) {
  final at = ordered.indexWhere((o) => 'station' == o.name);
  if (-1 == at) {
    return;
  }
  final base = ordered.indexWhere((o) => 'test' == o.name);
  final want = -1 == base ? ordered.length - 1 : base - 1;
  if (at != want) {
    throw StationError(
        'station_feature_order',
        'an ordering would move `station` away from immediately outside the '
            'base transport; its position is pinned innermost and is not '
            'orderable (§8.4)');
  }
}

class FeatureFault {
  final String code;
  final String feature;
  final String? key;
  final String message;
  FeatureFault(this.code, this.feature, this.key, this.message);
}

String faultMessages(List<FeatureFault> faults) =>
    faults.map((f) => f.message).join('; ');

List<String> _sortedKeys(Map m) => m.keys.map((k) => k.toString()).toList()..sort();

List<FeatureFault> checkfeatures(Map<String, dynamic> merged, dynamic descriptor) {
  final faults = <FeatureFault>[];
  final declared = _get(descriptor, 'features');
  final byname = <String, dynamic>{};
  for (final f in declared is List ? declared : const []) {
    byname[_text(_get(f, 'name'))] = f;
  }

  for (final name in _sortedKeys(merged)) {
    final spec = byname[name];
    if (null == spec) {
      faults.add(FeatureFault(
          'station_feature_unknown',
          name,
          null,
          'the SDK has no feature "' +
              name +
              '"; it declares [' +
              _sortedKeys(byname).join(', ') +
              ']'));
      continue;
    }

    final entry = merged[name];
    if (entry is! Map) {
      continue;
    }
    final rawDefaults = _get(spec, 'options');
    final rawTyped = _get(spec, 'optspec');
    final Map defaults = rawDefaults is Map ? rawDefaults : const {};
    final Map typed = rawTyped is Map ? rawTyped : const {};

    for (final key in _sortedKeys(entry)) {
      if (RESERVED_KEYS.contains(key)) {
        continue;
      }

      if (!defaults.containsKey(key) && !typed.containsKey(key)) {
        // A feature the SDK does not close is $OPEN in its own option
        // spec, so refusing the key would be stricter than the SDK.
        if (true != _get(spec, 'strict')) {
          continue;
        }
        faults.add(FeatureFault(
            'station_feature_option',
            name,
            key,
            'feature "' +
                name +
                '" declares no option "' +
                key +
                '"; it declares [' +
                ({..._sortedKeys(defaults), ..._sortedKeys(typed)}.toList()..sort())
                    .join(', ') +
                ']'));
        continue;
      }

      // sdkgen widens every declared option to admit null, and a null
      // default constrains nothing.
      if (null == entry[key]) {
        continue;
      }

      // The type outranks the default, as in sdkgen's option spec.
      final want = typed.containsKey(key)
          ? _speckinds(typed[key])
          : null == defaults[key]
              ? null
              : [_kindof(defaults[key])];
      final got = _kindof(entry[key]);
      if (null != want && !want.contains(got)) {
        faults.add(FeatureFault(
            'station_feature_option',
            name,
            key,
            'feature "' +
                name +
                '" option "' +
                key +
                '" expects ' +
                want.join(' or ') +
                ', but found ' +
                got +
                ': ' +
                _stringify(entry[key])));
      }
    }
  }

  return faults;
}

const Map<String, String> _tokenKind = {
  'MAP': 'map',
  'LIST': 'list',
  'ARRAY': 'list',
  'STRING': 'string',
  'NUMBER': 'number',
  'INTEGER': 'number',
  'DECIMAL': 'number',
  'BOOLEAN': 'boolean',
  'FUNCTION': 'function',
  'NULL': 'null',
  'NIL': 'null',
};

final RegExp _tokenRe = RegExp(r'^`\$([A-Z]+)`$');

// The kinds an `optspec` type admits, or null when it admits any.
List<String>? _speckinds(dynamic spec) {
  if (spec is String) {
    final token = _tokenRe.firstMatch(spec);
    if (null == token) {
      return [_kindof(spec)];
    }
    final kind = _tokenKind[token.group(1)];
    return null == kind ? null : [kind];
  }

  // A value has one kind, so the alternatives bound it only when at least
  // one of them has to admit it.
  if (spec is List && spec.isNotEmpty && r'`$NOF`' == spec[0]) {
    if (_leastof(1 < spec.length ? spec[1] : null) < 1) {
      return null;
    }
    final kinds = <String>[];
    for (final alt in spec.skip(2)) {
      final some = _speckinds(alt);
      if (null == some) {
        return null;
      }
      for (final k in some) {
        if (!kinds.contains(k)) {
          kinds.add(k);
        }
      }
    }
    return kinds;
  }

  if (spec is List && spec.isNotEmpty && r'`$EXACT`' == spec[0]) {
    final kinds = <String>[];
    for (final v in spec.skip(1)) {
      final k = _kindof(v);
      if (!kinds.contains(k)) {
        kinds.add(k);
      }
    }
    return kinds;
  }

  return [_kindof(spec)];
}

// The fewest alternatives a `$NOF` count requires to admit a value.
num _leastof(dynamic count) {
  if (count is num) {
    return count;
  }
  final min = _get(count, 'min');
  return min is num ? min : 0;
}

String _kindof(dynamic v) {
  if (null == v) {
    return 'null';
  }
  if (v is List) {
    return 'list';
  }
  if (v is num) {
    return 'number';
  }
  if (v is Map) {
    return 'map';
  }
  if (v is String) {
    return 'string';
  }
  if (v is bool) {
    return 'boolean';
  }
  if (v is Function) {
    return 'function';
  }
  return 'object';
}

// JSON.stringify's rendering: the map's own key order, and a whole double
// as the integer it is.
String _stringify(dynamic v) {
  if (v is Map) {
    return '{' +
        v.entries
            .map((e) => canonicalSerialize(e.key.toString()) + ':' + _stringify(e.value))
            .join(',') +
        '}';
  }
  if (v is List) {
    return '[' + v.map(_stringify).join(',') + ']';
  }
  return canonicalSerialize(v);
}

// Compose the resolved order into the ARRAY FORM the constructor takes.
// The resolver runs outermost first; the array is init order, innermost
// first, as each wrapper wraps what the earlier ones left.
List<Map<String, dynamic>> composefeatures(List<Ordered> ordered) {
  return ordered
      .map((o) {
        final entry = o.entry is Map ? o.entry as Map : const {};
        final out = <String, dynamic>{'name': o.name, 'active': true};
        entry.forEach((k, v) {
          if (!RESERVED_KEYS.contains(k)) {
            out[k.toString()] = v;
          }
        });
        return out;
      })
      .toList()
      .reversed
      .toList();
}

// sdkgen's ordered list form of `options.feature`, or a map, as a map.
Map<String, dynamic> featuremap(dynamic feature) {
  if (feature is! List) {
    return feature is Map ? _copy(feature) : <String, dynamic>{};
  }
  final out = <String, dynamic>{};
  for (final f in feature) {
    if (f is Map && f['name'] is String) {
      out[f['name'] as String] = _copy(f)..remove('name');
    }
  }
  return out;
}
