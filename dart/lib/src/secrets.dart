// The secret broker (design station.md 5): sekreto resolves, station
// places. Resolved values stay private to the broker; the SDK sees only
// the placeholder. A port of typescript/src/secrets.ts over the copy of
// sekreto's Dart port in vendor/, which vendor/VENDORED.md describes.

import 'dart:convert';

import 'construct.dart' show Place;
import 'error.dart';
import 'vendor/sekreto/plugins/plugins.dart' show allplugins;
import 'vendor/sekreto/src/sekreto.dart' as sekreto;
import 'vendor/sekreto/src/support.dart' show specof;

String placeholderFor(dynamic slug) {
  return '[station:' + (slug ?? '').toString() + ']';
}

/// A Basic credential's one value: the Base64 of the first, a colon and the
/// second.
String basicComposite(String first, String second) {
  return base64.encode(utf8.encode(first + ':' + second));
}

// A substituted URL plus its header copy.
class Substituted {
  final String url;
  final Map<String, dynamic> headers;
  Substituted(this.url, this.headers);
}

bool _unreserved(int byte) =>
    (0x41 <= byte && byte <= 0x5A) ||
    (0x61 <= byte && byte <= 0x7A) ||
    (0x30 <= byte && byte <= 0x39) ||
    0x2D == byte ||
    0x2E == byte ||
    0x5F == byte ||
    0x7E == byte;

// Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX.
String encodeQueryValue(String value) {
  final out = StringBuffer();
  for (final byte in utf8.encode(value)) {
    if (_unreserved(byte)) {
      out.writeCharCode(byte);
    } else {
      out.write('%' + byte.toRadixString(16).toUpperCase().padLeft(2, '0'));
    }
  }
  return out.toString();
}

int _hexValue(int unit) {
  if (0x30 <= unit && unit <= 0x39) {
    return unit - 0x30;
  }
  if (0x41 <= unit && unit <= 0x46) {
    return unit - 0x37;
  }
  if (0x61 <= unit && unit <= 0x66) {
    return unit - 0x57;
  }
  return -1;
}

int _matchAt(String text, int at, int end, String placeholder) {
  var i = at;
  for (final ch in placeholder.codeUnits) {
    if (i < end && text.codeUnitAt(i) == ch) {
      i++;
      continue;
    }
    if (i + 3 <= end && 0x25 == text.codeUnitAt(i)) {
      final hi = _hexValue(text.codeUnitAt(i + 1));
      final lo = _hexValue(text.codeUnitAt(i + 2));
      if (0 <= hi && 0 <= lo && ch == hi * 16 + lo) {
        i += 3;
        continue;
      }
    }
    return -1;
  }
  return i - at;
}

// The placeholder becomes the value in header values and in the URL query,
// where an SDK percent-encodes it (any hex case) and the value is encoded in
// turn. The path and fragment are never touched; the headers are a copy.
Substituted substitute(
    String url, dynamic headers, String placeholder, String value) {
  final out = <String, dynamic>{};
  if (headers is Map) {
    headers.forEach((k, v) => out[k.toString()] = v);
  }
  if ('' == placeholder) {
    return Substituted(url, out);
  }

  for (final h in out.keys.toList()) {
    final v = out[h];
    if (v is String && v.contains(placeholder)) {
      out[h] = v.split(placeholder).join(value);
    }
  }

  final q = url.indexOf('?');
  final hash = url.indexOf('#');
  if (-1 == q || (-1 != hash && hash < q)) {
    return Substituted(url, out);
  }
  final end = -1 == hash ? url.length : hash;
  final encoded = encodeQueryValue(value);
  final query = StringBuffer();
  var i = q + 1;
  while (i < end) {
    final n = _matchAt(url, i, end, placeholder);
    if (0 < n) {
      query.write(encoded);
      i += n;
    } else {
      query.write(url[i]);
      i++;
    }
  }
  return Substituted(
      url.substring(0, q + 1) + query.toString() + url.substring(end), out);
}

// Whether the placeholder is where `substitute` would find it.
bool holds(String url, dynamic headers, String placeholder) {
  if ('' == placeholder) {
    return false;
  }
  if (headers is Map) {
    for (final v in headers.values) {
      if (v is String && v.contains(placeholder)) {
        return true;
      }
    }
  }
  final q = url.indexOf('?');
  final hash = url.indexOf('#');
  if (-1 == q || (-1 != hash && hash < q)) {
    return false;
  }
  final end = -1 == hash ? url.length : hash;
  for (var i = q + 1; i < end; i++) {
    if (0 < _matchAt(url, i, end, placeholder)) {
      return true;
    }
  }
  return false;
}

// A filled request: its URL, the fetchdef's own URL where it has one, and a
// copy of its headers.
class Filled {
  String url;
  String? defurl;
  final Map<String, dynamic> headers;
  Filled(this.url, this.defurl, this.headers);

  Map<String, dynamic> toJson() => <String, dynamic>{
        'url': url,
        if (null != defurl) 'defurl': defurl,
        'headers': headers,
      };
}

// The placeholder where the SDK placed no credential, by the proxy's rules
// (`fillCredential`): a request that holds one keeps what it holds.
Filled fill(Place? place, String placeholder, String url, String? defurl,
    dynamic headers) {
  final out = <String, dynamic>{};
  if (headers is Map) {
    headers.forEach((k, v) => out[k.toString()] = v);
  }
  final filled = Filled(url, defurl, out);
  if (null == place ||
      holds(url, out, placeholder) ||
      (null != defurl && holds(defurl, null, placeholder))) {
    return filled;
  }

  if ('query' == place.at) {
    filled.url = fillQuery(url, place.name, placeholder);
    if (null != defurl) {
      filled.defurl = fillQuery(defurl, place.name, placeholder);
    }
    return filled;
  }

  if ('cookie' == place.at) {
    final pair = place.name + '=' + placeholder;
    String? at;
    for (final h in out.keys) {
      if ('cookie' == h.toLowerCase()) {
        at = h;
        break;
      }
    }
    if (null == at) {
      out['cookie'] = pair;
      return filled;
    }
    final jar = out[at] is String ? out[at] as String : '';
    if (jar.split(';').any((c) => c.trim().split('=')[0] == place.name)) {
      return filled;
    }
    out[at] = '' == jar ? pair : jar + '; ' + pair;
    return filled;
  }

  final name = place.name.toLowerCase();
  final same = out.keys.where((h) => name == h.toLowerCase()).toList();
  if (same.any((h) => out[h] is String && '' != out[h])) {
    return filled;
  }
  for (final h in same) {
    out.remove(h);
  }
  out[name] = '' == place.prefix ? placeholder : place.prefix + ' ' + placeholder;
  return filled;
}

// A URL holding a parameter of that name, as a form decoder reads it, keeps it.
String fillQuery(String url, String name, String placeholder) {
  final hash = url.indexOf('#');
  final end = -1 == hash ? url.length : hash;
  final q = url.substring(0, end).indexOf('?');
  if (-1 != q) {
    for (final pair in url.substring(q + 1, end).split('&')) {
      final cut = pair.indexOf('=');
      if (name == _formDecode(-1 == cut ? pair : pair.substring(0, cut))) {
        return url;
      }
    }
  }
  final sep = -1 == q
      ? '?'
      : q == end - 1
          ? ''
          : '&';
  return url.substring(0, end) +
      sep +
      encodeQueryValue(name) +
      '=' +
      encodeQueryValue(placeholder) +
      url.substring(end);
}

// A key with a malformed escape names no parameter, as Go's ParseQuery skips
// it. Uri.decodeComponent refuses a raw non-ASCII character, which a form
// decoder keeps.
String? _formDecode(String text) {
  final bytes = <int>[];
  final units = text.replaceAll('+', ' ');
  for (var i = 0; i < units.length; i++) {
    final unit = units.codeUnitAt(i);
    if (0x25 != unit) {
      final end = i + 1 < units.length &&
              0xD800 <= unit &&
              unit < 0xDC00
          ? i + 2
          : i + 1;
      bytes.addAll(utf8.encode(units.substring(i, end)));
      i = end - 1;
      continue;
    }
    if (i + 3 > units.length) {
      return null;
    }
    final hi = _hexValue(units.codeUnitAt(i + 1));
    final lo = _hexValue(units.codeUnitAt(i + 2));
    if (hi < 0 || lo < 0) {
      return null;
    }
    bytes.add(hi * 16 + lo);
    i += 2;
  }
  try {
    return utf8.decode(bytes);
  } catch (_e) {
    return null;
  }
}

bool validname(dynamic name) => sekreto.validname(name);

String envkey(dynamic name, [String prefix = '']) {
  try {
    return sekreto.envkey(name, prefix);
  } catch (e) {
    throw StationError('station_secret_error', _message(e));
  }
}

String _message(Object err) =>
    err is sekreto.SekretoError ? err.message : err.toString();

// sekreto writes a null among a store's values as the text `null`.
Map<String, dynamic> _options(dynamic provider) => provider is Map
    ? {
        for (final entry in provider.entries)
          '${entry.key}': 'values' == entry.key && entry.value is Map
              ? ({...entry.value as Map}..removeWhere((_, held) => null == held))
              : entry.value
      }
    : <String, dynamic>{};

class SecretBroker {
  final sekreto.Sekreto _sekreto;

  // Resident credentials construction took out, by instance and position
  // (design station.md 3.6).
  final Map<String, List<String?>> _overrides = {};

  // One resolved value per secret name, so instances that share a secret
  // share its value. A hoisted value stays the instance's own.
  final Map<String, String> _cache = {};
  int _refreshes = 0;

  // Every value this broker ever held, for the exact-value scrub.
  final List<String> _held = [];

  SecretBroker(List<dynamic>? providers) : _sekreto = _open(providers);

  // Every kind sekreto has: the profile, not the code, chooses the chain.
  // The broker's cache is the only one, so refresh() reaches a lookup in
  // flight.
  static sekreto.Sekreto _open(List<dynamic>? providers) {
    final chain = providers ??
        <dynamic>[
          {'kind': 'env'}
        ];
    try {
      return sekreto.Sekreto(
          providers: [for (final p in chain) specof(_options(p))],
          plugins: allplugins,
          cache: false);
    } catch (e) {
      throw StationError('station_secret_error', _message(e));
    }
  }

  void hoist(String slug, String value, [int index = 0]) {
    final held = _overrides.putIfAbsent(slug, () => <String?>[]);
    while (held.length <= index) {
      held.add(null);
    }
    held[index] = value;
    hold(value);
  }

  bool hoisted(String slug, [int index = 0]) => null != _override(slug, index);

  // A value the scrub keeps out of events and errors, never placed.
  void hold(String value) {
    if ('' != value && !_held.contains(value)) {
      _held.add(value);
    }
  }

  String? _override(String slug, int index) {
    final held = _overrides[slug];
    return null != held && index < held.length ? held[index] : null;
  }

  // A miss is station_secret_no_value, and a store that could not answer
  // is station_secret_error, never a fall-through to a weaker store
  // (design station.md 5.2).
  Future<String> value(String slug, String name, [int index = 0]) async {
    final override = _override(slug, index);
    if (null != override) {
      return override;
    }

    final cached = _cache[name];
    if (null != cached) {
      return cached;
    }

    final refreshes = _refreshes;
    String? found;
    try {
      found = await _sekreto.tryget(name);
    } catch (e) {
      throw StationError('station_secret_error', _message(e));
    }
    if (null == found) {
      throw StationError('station_secret_no_value',
          'no store had "' + name + '" for plugin "' + slug + '"');
    }

    if (refreshes == _refreshes) {
      _cache[name] = found;
    }
    hold(found);
    return found;
  }

  // sekreto's redact runs second; run first, it could split an encoded form.
  String scrub(dynamic text) =>
      _sekreto.redact(_scrubHeld((text ?? '').toString()));

  // Exact-value, deliberately WITHOUT sekreto's four-character readability
  // floor (design station.md 7): every form of every held value is matched
  // against the original text and the union of the matches redacted, so no
  // replacement can hide another form.
  String _scrubHeld(String source) {
    final forms = <String>[];
    for (final value in _held) {
      if ('' != value) {
        forms.add(value);
        forms.add(encodeQueryValue(value));
      }
    }
    int reach(int at) {
      var end = at;
      for (final form in forms) {
        if (at + form.length > end && source.startsWith(form, at)) {
          end = at + form.length;
        }
      }
      return end;
    }

    final out = StringBuffer();
    var i = 0;
    while (i < source.length) {
      var stop = reach(i);
      if (stop == i) {
        out.write(source[i]);
        i++;
        continue;
      }
      for (var j = i + 1; j < stop; j++) {
        final end = reach(j);
        if (end > stop) {
          stop = end;
        }
      }
      out.write('[redacted]');
      i = stop;
    }
    return out.toString();
  }

  // Drop the cache so the next resolve asks the stores again, a lookup
  // in flight included (rotation support, design station.md 5.3).
  // Hoisted overrides survive, as in the canonical broker.
  void refresh() {
    _sekreto.refresh();
    _refreshes++;
    _cache.clear();
  }
}
