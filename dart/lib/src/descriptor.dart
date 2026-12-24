// Descriptor v1 (design station.md 4): a view over the SDK's embedded
// config, normalized - never a second model. Plus the canonical
// serializer and the envtoken/secretname grammar.
//
// A port of typescript/src/descriptor.ts, which is canonical.

import 'dart:convert';

import 'attach.dart' show jsonText;
import 'error.dart';
import 'secrets.dart' show validname;

// The ONLY way to build an env-var token in station, mirroring sdkgen's
// packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
// `secretname` corpus section pins the round-trip against sekreto's
// envkey() and sdkgen's envName() - the one place three grammars meet.
String envtoken(dynamic name) {
  return (name ?? '')
      .toString()
      .toUpperCase()
      .replaceAll(RegExp(r'[^A-Z0-9]+'), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
}

// The default sekreto name for a plugin (design station.md 5.1):
// envtoken(slug) lowercased, plus '.apikey'. sekreto's envkey() then
// yields exactly the env var the SDK's README documents:
// gnarly_pets.apikey -> GNARLY_PETS_APIKEY. A second credential, Basic's
// password, takes '.secret'.
String secretnameDefault(dynamic slug, [dynamic index]) {
  return envtoken(slug).toLowerCase() + (1 == index ? '.secret' : '.apikey');
}

// A block's `secret` names credentials by position; a string is a list of
// one.
String? writtenSecret(dynamic secret, int index) {
  final name = secret is List
      ? (index < secret.length ? secret[index] : null)
      : (0 == index ? secret : null);
  return name is String && '' != name ? name : null;
}

const SECRET_ORDINALS = ['first', 'second'];

// A profile's `secret` and the station feature's option are checked alike:
// one name, or a list of at most two, each a name sekreto accepts.
void checkSecret(dynamic secret, String where) {
  if (secret is! List) {
    if (!validname(secret)) {
      throw StationError('station_secret_name',
          where + 'secret name rejected by sekreto: ' + jsonText(secret));
    }
    return;
  }
  if (SECRET_ORDINALS.length < secret.length) {
    throw StationError(
        'station_config_invalid',
        where +
            'secret lists ' +
            secret.length.toString() +
            ' secret names, but an instance has at most two credentials (§5.1)');
  }
  for (var i = 0; i < secret.length; i++) {
    if (!validname(secret[i])) {
      throw StationError(
          'station_secret_name',
          where +
              SECRET_ORDINALS[i] +
              ' secret name rejected by sekreto: ' +
              jsonText(secret[i]));
    }
  }
}

// The station feature's own `secret` option: unset when null or '', its
// default, and otherwise checked, since the SDK passes any value through.
dynamic secretOption(String ref, dynamic option) {
  if (null == option || '' == option) {
    return null;
  }
  checkSecret(option, 'instance "' + ref + '" feature "station" option "secret": ');
  return option;
}

// The option replaces the block's whole wherever it is set.
String secretnameOf(String ref, int index, [dynamic secret, dynamic option]) {
  return writtenSecret(secretOption(ref, option) ?? secret, index) ??
      secretnameDefault(ref, index);
}

// Best-effort slug from a camel name, for SDKs whose embedded config
// predates main.slug (design station.md 4 legacy sentinels). The hyphen
// caveat is real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT
// 'voxgig-solardemo' - callers surface a warning event when this path is
// taken.
String _legacySlug(dynamic name) {
  return (name ?? '').toString().toLowerCase();
}

// The normalizer's result: the descriptor (a plain string-keyed map, the
// shape the corpus pins) plus any legacy warnings.
class Normalized {
  final Map<String, dynamic> descriptor;
  final List<String> warnings;
  Normalized(this.descriptor, this.warnings);
}

dynamic _mget(dynamic m, String k) => m is Map ? m[k] : null;

bool _nonempty(dynamic v) => v is String && '' != v;

// A path parameter is written `:name`, or `{name}` as sdkgen writes it.
String? _paramOf(dynamic part) {
  if (part is! String) {
    return null;
  }
  if (part.startsWith(':')) {
    return part.substring(1);
  }
  if (part.startsWith('{') && part.endsWith('}')) {
    return part.substring(1, part.length - 1);
  }
  return null;
}

// A type is a backticked struct sentinel, or a `$ONE` list of them.
String _kindOf(dynamic type) {
  if (type is String) {
    return type.startsWith(r'`$') && type.endsWith('`')
        ? type.substring(2, type.length - 1)
        : type;
  }
  if (type is List && 2 == type.length && r'`$ONE`' == type[0] && type[1] is List) {
    return (type[1] as List).map(_kindOf).join('|');
  }
  return '';
}

// Normalize a generated SDK's embedded config into descriptor v1
// (design station.md 4). The config is the one every SDK carries
// (Config.main / .feature / .options / .entity); the descriptor is a
// VIEW over it.
Normalized normalizeDescriptor(dynamic config, [dynamic activeFeatures]) {
  final warnings = <String>[];
  final main = _mget(config, 'main') ?? {};
  final options = _mget(config, 'options') ?? {};

  final name = _textOrNone(_mget(main, 'name'));
  var slug = jsString(_mget(main, 'slug') ?? '');
  if ('' == slug) {
    slug = _legacySlug(name);
    warnings.add('descriptor: legacy config has no main.slug; derived "' +
        slug +
        '" from the camel name - hyphens in the original name are lost');
  }

  final version = jsString(_mget(main, 'version') ?? '0.0.0');
  final target = jsString(_mget(main, 'target') ?? 'unknown');

  final server = <Map<String, dynamic>>[];
  final variable = _mget(_mget(options, 'server'), 'variable');
  final svr = variable is Map ? variable : _mget(options, 'server') ?? {};
  if (svr is Map) {
    final skeys = svr.keys.map((k) => k.toString()).toList()..sort();
    for (final k in skeys) {
      server.add(<String, dynamic>{'name': k, 'value': jsString(svr[k])});
    }
  }

  final auth = _authOf(config, slug);

  final entities = <String, dynamic>{};
  final entdefs = _mget(config, 'entity') ?? {};
  if (entdefs is Map) {
    final enames = entdefs.keys.map((k) => k.toString()).toList()..sort();
    for (final ename in enames) {
      final e = entdefs[ename] ?? {};
      final fields = <String, dynamic>{};
      final flist = _mget(e, 'fields');
      if (flist is List) {
        for (final f in flist) {
          if (f is Map && null != f['name']) {
            final kind = f['kind'];
            final field = <String, dynamic>{
              'kind': _nonempty(kind) ? kind : _kindOf(f['type']),
            };
            if (true == f['req']) {
              field['req'] = true;
            }
            fields[jsString(f['name'])] = field;
          }
        }
      }
      final ops = <String, dynamic>{};
      final opdefs = _mget(e, 'op') ?? {};
      if (opdefs is Map) {
        final opnames = opdefs.keys.map((k) => k.toString()).toList()..sort();
        for (final opname in opnames) {
          final op = opdefs[opname] ?? {};
          final points = <Map<String, dynamic>>[];
          final plist = _mget(op, 'points');
          if (plist is List) {
            for (final p in plist) {
              if (p is! Map) {
                continue;
              }
              final params = <String>[];
              final parts = p['parts'];
              if (parts is List) {
                for (final s in parts) {
                  final param = _paramOf(s);
                  if (null != param) {
                    params.add(param);
                  }
                }
              }
              final orig = _textOrNone(p['orig']);
              final point = <String, dynamic>{
                'method': _textOrNone(p['method']),
                'path': '' == orig ? _textOrNone(p['path']) : orig,
                'params': params,
              };
              if (null != p['select']) {
                point['select'] = p['select'];
              }
              points.add(point);
            }
          }
          ops[opname] = <String, dynamic>{'points': points};
        }
      }
      entities[ename] = <String, dynamic>{'fields': fields, 'ops': ops};
    }
  }

  final features = <Map<String, dynamic>>[];
  final fdefs = _mget(config, 'feature') ?? {};
  final factive = activeFeatures is Map ? activeFeatures : {};
  if (fdefs is Map) {
    final fnames = fdefs.keys.map((k) => k.toString()).toList()..sort();
    // station.md 7.4: each row carries the feature's declared schema and
    // its transport role.
    for (final fname in fnames) {
      final fdef = fdefs[fname];
      final row = <String, dynamic>{
        'name': fname,
        'active': true == _mget(factive[fname], 'active'),
      };
      final fopts = _mget(fdef, 'options');
      if (fopts is Map) {
        row['options'] = fopts;
      }
      final optspec = _mget(fdef, 'optspec');
      if (optspec is Map) {
        row['optspec'] = optspec;
      }
      final strict = _mget(fdef, 'strict');
      if (strict is bool) {
        row['strict'] = strict;
      }
      final transport = jsString(_mget(fdef, 'transport') ?? '');
      if ('' != transport) {
        row['transport'] = transport;
      }
      features.add(row);
    }
  }

  final descriptor = <String, dynamic>{
    'station': 1,
    'name': name,
    'slug': slug,
    'envtoken': envtoken(slug),
    'version': version,
    'target': target,
    'base': _textOrNone(_mget(options, 'base')),
    'server': server,
    'auth': auth,
    'entities': entities,
    'features': features,
  };

  return Normalized(descriptor, warnings);
}

// sdkgen writes `auth.name` and `auth.in` only where they differ from a
// header named Authorization, and its newer configs `in` on the scheme alone.
Map<String, dynamic> _authOf(dynamic config, String slug) {
  final given = _mget(_mget(config, 'options'), 'auth');
  final opts = given is Map ? given : const <String, dynamic>{};
  final active = null != given && false != opts['active'];
  final auth = <String, dynamic>{
    'active': active,
    'prefix': _textOrNone(opts['prefix']),
    'secretname': secretnameDefault(slug),
    'credential': <dynamic>[],
  };
  if (!active) {
    return auth;
  }

  final primary = _primaryScheme(config);
  if (_nonempty(opts['name'])) {
    auth['name'] = opts['name'];
  }
  final where =
      _nonempty(opts['in']) ? opts['in'] : _mget(_mget(primary, 'auth'), 'in');
  if (_nonempty(where)) {
    auth['in'] = where;
  }

  auth['kind'] = _credentialKind(_mget(primary, 'kind'), opts, where);

  final needs = _mget(config, 'needs');
  final options = needs is List && needs.isNotEmpty
      ? [for (final n in needs.take(2)) jsString(n)]
      : 'basic' == auth['kind']
          ? ['apikey', 'secret']
          : ['apikey'];
  auth['credential'] = [
    for (var i = 0; i < options.length; i++)
      <String, dynamic>{
        'option': options[i],
        'secretname': secretnameDefault(slug, i),
      }
  ];
  return auth;
}

// The scheme whose `needs` are the config's, else the first.
dynamic _primaryScheme(dynamic config) {
  final listed = _mget(config, 'schemes');
  final schemes = listed is List ? listed.whereType<Map>().toList() : <Map>[];
  final needs = _jsonOf(_mget(config, 'needs'));
  for (final s in schemes) {
    final own = s['needs'] is List ? _jsonOf(s['needs']) : null;
    if (null != own && own == needs) {
      return s;
    }
  }
  return schemes.isEmpty ? null : schemes.first;
}

const List<String> _KINDS = ['apikey', 'bearer', 'basic', 'hmac'];

String _credentialKind(dynamic declared, Map opts, dynamic where) {
  if (_KINDS.contains(declared)) {
    return declared as String;
  }
  if (true == opts['basic']) {
    return 'basic';
  }
  if ('bearer' == _truthyText(opts['prefix']).toLowerCase() &&
      (null == where || 'header' == where)) {
    return 'bearer';
  }
  return 'apikey';
}

// JavaScript's String(v || ''): a falsy value reads as empty.
String _truthyText(dynamic v) =>
    null == v || false == v || '' == v || (v is num && (0 == v || v.isNaN))
        ? ''
        : jsString(v);

String? _jsonOf(dynamic v) {
  if (null == v) {
    return null;
  }
  try {
    return jsonEncode(v);
  } catch (_e) {
    return null;
  }
}

// Canonical serialization (design station.md 4): UTF-8, object keys
// sorted bytewise, no insignificant whitespace, minimal JSON escaping.
// The proxy dedupes registrations by a hash of this, so every language
// must produce identical bytes - the `canonical` corpus section carries
// the adversarial cases.
String canonicalSerialize(dynamic value) {
  if (null == value) {
    return 'null';
  }
  if (value is bool) {
    return value ? 'true' : 'false';
  }
  if (value is num) {
    return value.toDouble().isFinite ? numberText(value) : 'null';
  }
  if (value is String) {
    return jsonEncode(value);
  }
  if (value is List) {
    return '[' + value.map(canonicalSerialize).join(',') + ']';
  }
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList();
    keys.sort(_bytewise);
    return '{' +
        keys
            .map((k) => jsonEncode(k) + ':' + canonicalSerialize(value[k]))
            .join(',') +
        '}';
  }
  return 'null';
}

// Number::toString's text of the double nearest the number. Below 1e21 dart
// writes an integral double as javascript does, plus ".0".
String numberText(num value) {
  final d = value.toDouble();
  if (d.isFinite && d == d.truncateToDouble() && d.abs() < 1e21) {
    final text = (0 == d ? 0.0 : d).toString();
    return text.substring(0, text.length - 2);
  }
  return d.toString();
}

// What String(value) gives in JavaScript, for a value JSON can hold.
String jsString(dynamic value) {
  if (value is num) {
    return numberText(value);
  }
  if (value is List) {
    return value.map((one) => null == one ? '' : jsString(one)).join(',');
  }
  return value is Map ? '[object Object]' : value.toString();
}

// The text of a field for which 0 and false are none.
String _textOrNone(dynamic value) =>
    null == value || false == value || 0 == value ? '' : jsString(value);

// Bytewise sort: compare UTF-8 byte sequences, not UTF-16 code units.

int _bytewise(String a, String b) {
  final ab = utf8.encode(a);
  final bb = utf8.encode(b);
  final n = ab.length < bb.length ? ab.length : bb.length;
  for (var i = 0; i < n; i++) {
    if (ab[i] != bb[i]) {
      return ab[i] - bb[i];
    }
  }
  return ab.length - bb.length;
}
