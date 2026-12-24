// What station hands an SDK's constructor (design station.md 3.6, the
// `construct` corpus section). Nothing is written into an SDK's options
// after this. A port of typescript/src/construct.ts, which is canonical.

// The names any sdkgen SDK has used for a credential option.
const List<String> CREDENTIAL_OPTIONS = [
  'apikey',
  'token',
  'username',
  'password',
  'secret',
];

class Stripped {
  final Map<String, dynamic> options;
  final Map<String, dynamic> calleropts;
  // Every credential option taken out, whatever its value.
  final Map<String, dynamic> taken;
  Stripped(this.options, this.calleropts, this.taken);
}

class Classified {
  final Map<String, String> hoisted;
  final List<String> dropped;
  final List<String> kept;
  Classified(this.hoisted, this.dropped, this.kept);
}

// Where the transport wrap puts the placeholder the SDK did not.
class Place {
  final String at;
  final String name;
  final String prefix;
  Place(this.at, this.name, this.prefix);

  Map<String, dynamic> toJson() =>
      <String, dynamic>{'in': at, 'name': name, 'prefix': prefix};

  static Place? of(dynamic spec) {
    if (spec is! Map) {
      return null;
    }
    return Place('${spec['in'] ?? 'header'}', '${spec['name'] ?? ''}',
        '${spec['prefix'] ?? ''}');
  }
}

List<String> credentialOptions(dynamic auth) {
  if (auth is! Map || true != auth['active']) {
    return <String>[];
  }
  final credential = auth['credential'];
  return credential is List
      ? [for (final c in credential) if (c is Map) '${c['option']}']
      : <String>[];
}

// Auth is switched off where the options' `auth` is null or not active.
bool switchedOff(dynamic opts) {
  if (opts is! Map || !opts.containsKey('auth')) {
    return false;
  }
  final auth = opts['auth'];
  return null == auth || (auth is Map && false == auth['active']);
}

// The credential options taken out of `opts`, the options without them,
// and, for a known API key or bearer token, the placeholder at each.
Stripped strip(dynamic auth, bool known, dynamic opts, String placeholder) {
  final ids = credentialOptions(auth);
  final signs = auth is Map && 'hmac' == auth['kind'];
  final names = known
      ? ({...CREDENTIAL_OPTIONS, ...ids}.toList()..sort())
          .where((name) => !(signs && ids.contains(name)))
          .toList()
      : CREDENTIAL_OPTIONS;

  var options = opts is Map ? _copy(opts) : <String, dynamic>{};
  final taken = <String, dynamic>{};
  for (final name in names) {
    final out = _takeOut(options, name.split('.'));
    if (out.had) {
      options = out.map as Map<String, dynamic>;
      taken[name] = out.value;
    }
  }

  var calleropts = options;
  for (final name in [...CREDENTIAL_OPTIONS, 'key', if (known) ...ids]) {
    calleropts = _takeOut(calleropts, name.split('.')).map as Map<String, dynamic>;
  }

  if (known &&
      auth is Map &&
      true == auth['active'] &&
      !switchedOff(opts) &&
      ('apikey' == auth['kind'] || 'bearer' == auth['kind'])) {
    for (final id in ids) {
      options = _putIn(options, id.split('.'), placeholder);
    }
  }

  return Stripped(options, calleropts, taken);
}

String rungOf(dynamic auth, bool switched, [dynamic resolve]) {
  if (auth is! Map || true != auth['active'] || 'hmac' == auth['kind'] || switched) {
    return 'none';
  }
  return 'proxy' == resolve ? 'R2' : 'R1';
}

// What became of the values construction took out, once the instance's
// auth is known, and which credential options the SDK still holds.
Classified classify(dynamic auth, Map<String, dynamic> taken, dynamic options,
    String placeholder, String rung) {
  final ids = credentialOptions(auth);
  final hoisted = <String, String>{};
  final dropped = <String>[];
  for (final name in taken.keys.toList()..sort()) {
    final value = taken[name];
    if (value is! String || '' == value || placeholder == value) {
      continue;
    }
    if ('none' != rung && ids.contains(name)) {
      hoisted[name] = value;
    } else {
      dropped.add(name);
    }
  }
  final kept = ids.where((id) {
    final value = optionValue(options, id);
    return value is String && '' != value && placeholder != value;
  }).toList()
    ..sort();
  return Classified(hoisted, dropped, kept);
}

Place? placeOf(dynamic auth, dynamic opts, String rung) {
  if ('none' == rung || auth is! Map) {
    return null;
  }
  final own = opts is Map && opts['auth'] is Map ? opts['auth'] as Map : const {};
  final where = '${auth['in'] ?? 'header'}'.toLowerCase();
  final at = 'query' == where || 'cookie' == where ? where : 'header';
  final name = _nonempty(own['name'])
      ? own['name'] as String
      : _nonempty(auth['name'])
          ? auth['name'] as String
          : 'Authorization';
  final ownPrefix = own['prefix'];
  return Place(at, 'header' == at ? name.toLowerCase() : name,
      ownPrefix is String ? ownPrefix : '${auth['prefix'] ?? ''}');
}

// The whole construction step, as the corpus states it.
Map<String, dynamic> construct(Map spec, String placeholder) {
  final auth = spec['auth'];
  final known = true == spec['known'];
  final stripped = strip(auth, known, spec['opts'], placeholder);
  final rung = rungOf(auth, switchedOff(spec['opts']), spec['resolve']);
  final classified =
      classify(auth, stripped.taken, stripped.options, placeholder, rung);
  return <String, dynamic>{
    'calleropts': stripped.calleropts,
    'dropped': classified.dropped,
    'hoisted': classified.hoisted,
    'kept': classified.kept,
    'options': stripped.options,
    'place': placeOf(auth, stripped.options, rung)?.toJson() ?? false,
    'rung': rung,
  };
}

dynamic optionValue(dynamic options, String id) {
  dynamic at = options;
  for (final key in id.split('.')) {
    if (at is! Map || !at.containsKey(key)) {
      return null;
    }
    at = at[key];
  }
  return at;
}

class _Taken {
  final dynamic map;
  final bool had;
  final dynamic value;
  _Taken(this.map, this.had, [this.value]);
}

_Taken _takeOut(dynamic map, List<String> keys) {
  final key = keys.first;
  final rest = keys.sublist(1);
  if (map is! Map || !map.containsKey(key)) {
    return _Taken(map, false);
  }
  if (rest.isEmpty) {
    final others = _copy(map)..remove(key);
    return _Taken(others, true, map[key]);
  }
  final inner = _takeOut(map[key], rest);
  if (!inner.had) {
    return _Taken(map, false);
  }
  final out = _copy(map);
  if (inner.map is Map && (inner.map as Map).isEmpty) {
    out.remove(key);
  } else {
    out[key] = inner.map;
  }
  return _Taken(out, true, inner.value);
}

Map<String, dynamic> _putIn(dynamic map, List<String> keys, dynamic value) {
  final key = keys.first;
  final rest = keys.sublist(1);
  final base = map is Map ? _copy(map) : <String, dynamic>{};
  base[key] = rest.isEmpty ? value : _putIn(base[key], rest, value);
  return base;
}

Map<String, dynamic> _copy(Map map) =>
    {for (final entry in map.entries) '${entry.key}': entry.value};

bool _nonempty(dynamic v) => v is String && '' != v;
