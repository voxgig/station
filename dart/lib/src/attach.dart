// The library's half of the wire (docs/design/station-attach.md): discovery,
// the proof-of-token handshake and the /v1/forward envelope; proxylink.dart
// holds the sessions. A port of typescript/src/attach.ts, which is canonical.
// Its decisions are pure, so the corpus's degrade, envelope and redact
// sections run them as they are.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'descriptor.dart';
import 'error.dart';
import 'secrets.dart';

const String PROTOCOL = '1';
const String DEFAULT_URL = 'http://127.0.0.1:8299';
const int PROBE_TIMEOUT = 1000;
const int ATTACH_WAIT = 3000;
const int CALL_TIMEOUT = 5000;
// The proxy's own upstream timeout is 30s; a relayed body may run past this.
const int FORWARD_TIMEOUT = 35000;
// The proxy holds a long-poll for 25s by default.
const int POLL_TIMEOUT = 35000;
const int FLUSH_DELAY = 250;
const int QUEUE_MAX = 1000;
const int CLOSE_WAIT = 1000;
const int BACKOFF_MIN = 1000;
const int BACKOFF_MAX = 30000;

// Dart cannot set a variable in its own process, so a test replaces the
// environment the link reads.
Map<String, String>? environmentOverride;

Map<String, String> environment() =>
    environmentOverride ?? Platform.environment;

String tokenPath() {
  final env = environment();
  final home = env['HOME'] ?? env['USERPROFILE'] ?? '';
  return [home, '.voxgig', 'station', 'token'].join(Platform.pathSeparator);
}

String? readToken() {
  final env = environment();
  if ('' == (env['HOME'] ?? env['USERPROFILE'] ?? '')) {
    return null;
  }
  try {
    final text = _jsTrim(File(tokenPath()).readAsStringSync());
    return '' == text ? null : text;
  } catch (_) {
    return null;
  }
}

String proof(String token, String nonce) =>
    hex(hmacSha256(utf8.encode(token), utf8.encode(nonce)));

String newNonce() {
  final random = Random.secure();
  return hex([for (var i = 0; i < 32; i++) random.nextInt(256)]);
}

// The `app` a registration names: the nearest pubspec.yaml's `name` up from
// the application root, within its repository, else the main script's file
// name.
String appName(String root, [String? main]) {
  var dir = _resolve(root);
  for (;;) {
    final name = _pubspecName(dir + Platform.pathSeparator + 'pubspec.yaml');
    if (null != name) {
      return name;
    }
    final parent = Directory(dir).parent.path;
    final atRepoRoot =
        FileSystemEntity.typeSync(dir + Platform.pathSeparator + '.git') !=
            FileSystemEntityType.notFound;
    if (atRepoRoot || parent == dir) {
      break;
    }
    dir = parent;
  }
  return _basename(main ?? _scriptPath());
}

// Design 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.
String discover(String proxy, String? env) {
  if ('auto' != proxy && 'require' != proxy) {
    return proxy;
  }
  return null != env && '' != env ? env : DEFAULT_URL;
}

// station-attach.md 1: where the link starts, before any probe answers.
Map<String, dynamic> opening(String proxy, String? env, bool token) {
  if ('off' == proxy) {
    return {'link': 'off'};
  }
  final url = discover(proxy, env);
  if (null == httpBase(url)) {
    return {
      'link': 'solo',
      'url': url,
      'cause': 'not found: "' + url + '" is not an http(s) URL'
    };
  }
  return token
      ? {'link': 'probing', 'url': url}
      : {'link': 'solo', 'url': url, 'cause': 'not found'};
}

// station-attach.md 1: the probe carries a nonce for the proof, and no token.
Map<String, dynamic> probeRequest(String token, String nonce) {
  final path = '/v1/health?nonce=' + nonce;
  return {
    'method': 'GET',
    'path': path,
    'headers': wireHeaders(token, path, {}),
  };
}

final RegExp _proofShape = RegExp(r'^[0-9a-f]{64}$');

// station-attach.md 1: the link after the probe's answer, or after none.
Map<String, dynamic> verdict(String token, String nonce, Map? health) {
  if (null == health) {
    return {'link': 'solo', 'cause': 'not found'};
  }
  final status = health['status'];
  if (401 == status || 403 == status) {
    return {'link': 'solo', 'cause': 'auth failed'};
  }
  if ('station_protocol' == wireError(health['body'])?['code']) {
    return {'link': 'solo', 'cause': 'protocol ' + PROTOCOL + ' not accepted'};
  }
  final got = health['proof'] is String ? health['proof'] as String : '';
  if (!_proofShape.hasMatch(got) || !_sameText(got, proof(token, nonce))) {
    return {'link': 'solo', 'cause': 'proof-of-token failed'};
  }
  return {'link': 'attached'};
}

// station-attach.md 1 and 4: how one operation goes, by the link's state.
Map<String, dynamic> route(String proxy, String link, String rung, bool live) {
  if ('attached' == link) {
    return {'then': live ? 'forward' : 'direct'};
  }
  if ('require' != proxy && !(live && 'R2' == rung)) {
    return {'then': 'direct'};
  }
  return 'probing' == link ? {'then': 'wait'} : {'raise': 'station_no_proxy'};
}

// station-attach.md 7: an operation the envelope cannot carry.
Map<String, dynamic> aside(String proxy, String rung) => _strict(proxy, rung)
    ? {'raise': 'station_no_proxy'}
    : {'then': 'direct', 'warn': true};

// station-attach.md 5 and 6: what is left to do after a forward that did
// not answer. The outcome holds `lost` or `refused`.
Map<String, dynamic> after(
    String proxy, String rung, int attempt, Map outcome) {
  final strictly = _strict(proxy, rung);
  if (outcome.containsKey('lost')) {
    final delivered = true == (outcome['lost'] as Map)['delivered'];
    return strictly
        ? {'detach': true, 'raise': 'station_no_proxy'}
        : {'detach': true, 'then': delivered ? 'transport' : 'direct'};
  }
  final code = outcome['refused'];
  if (0 == attempt &&
      ('station_no_session' == code || 'station_grant_expired' == code)) {
    return {'then': 'renew'};
  }
  if ('station_upstream' == code) {
    return {'then': 'transport'};
  }
  if (isKnownCode(code)) {
    return {'raise': code};
  }
  if ('station_forward_invalid' == code || 'station_register_invalid' == code) {
    return {'raise': 'station_protocol'};
  }
  return strictly
      ? {'detach': true, 'raise': 'station_no_proxy'}
      : {'detach': true, 'then': 'direct'};
}

// station-attach.md 6: under auto, a link that never attached is not probed
// again.
bool reprobes(String proxy, bool ever) => ever || 'require' == proxy;

int nextBackoff(int wait) => min(wait * 2, BACKOFF_MAX);

// station-attach.md 4 and 7: an attached operation's headers, and what
// Station-Redact and Station-Credential carry.
Map<String, dynamic> placed(String rung, String url, Map headers,
    String placeholder, String value,
    [dynamic carries]) {
  final urls = carried(carries, 'url');
  if ('R1' == rung) {
    final sent = substitute(url, headers, placeholder, value);
    final query = sent.url != url;
    if (query && !urls) {
      return {'gap': 'url'};
    }
    final names = redactNames([
      for (final h in sent.headers.keys)
        if (sent.headers[h] != headers[h]) h
    ]);
    return query
        ? {'headers': sent.headers, 'redact': names, 'credential': value}
        : {'headers': sent.headers, 'redact': names};
  }
  if ('R2' == rung &&
      !urls &&
      substitute(url, null, placeholder, '\u0000').url != url) {
    return {'gap': 'url'};
  }
  return {
    'headers': <String, dynamic>{
      for (final e in headers.entries) e.key.toString(): e.value
    },
    'redact': <String>[],
  };
}

// station-attach.md 4: protocol 1's envelope, or null for a body it cannot
// carry.
Map<String, dynamic>? envelopeOf(
    String url, dynamic method, Map headers, dynamic body,
    [dynamic carries]) {
  final sent = _envelopeBody(body, carried(carries, 'body'));
  if (null == sent) {
    return null;
  }
  return {
    'url': url,
    'method':
        (null == method || '' == method ? 'GET' : method.toString()).toUpperCase(),
    'headers': _envelopeHeaders(headers),
    'body': sent,
  };
}

// station-attach.md 2: does the binding say the proxy carries this?
bool carried(dynamic carries, String what) =>
    carries is List && carries.contains(what);

// station-attach.md 4: the headers one POST /v1/forward adds.
Map<String, String> forwardHeaders(String session, String instance,
    String? corr, String? grant, List? redact,
    [String? credential]) {
  final headers = <String, String>{
    'station-session': session,
    'station-plugin': instance,
    'content-type': 'application/json',
  };
  if (null != corr && '' != corr) {
    headers['station-corr'] = corr;
  }
  if (null != grant) {
    headers['station-grant'] = grant;
  }
  final names = redactNames([for (final n in redact ?? const []) '$n']);
  if (names.isNotEmpty) {
    headers['station-redact'] = names.join(', ');
  }
  if (null != credential) {
    headers['station-credential'] = encodeQueryValue(credential);
  }
  return headers;
}

// Design 8.1: every call names the protocol, and every call but the probe
// carries the token.
Map<String, String> wireHeaders(
    String token, String path, Map<String, String> headers) {
  final all = <String, String>{...headers, 'station-protocol': PROTOCOL};
  if (!path.startsWith('/v1/health')) {
    all['authorization'] = 'Bearer ' + token;
  }
  return all;
}

final RegExp _digits = RegExp(r'^[0-9]+$');

// station-attach.md 4 and 5: the proxy's answer to a forward, from its raw
// header pairs, flat.
Map<String, dynamic> answerOf(List<String> raw, dynamic body) {
  final statusText = rawHeader(raw, 'station-status');
  if (null == statusText) {
    final err = wireError(body);
    return null == err
        ? {
            'lost': {'delivered': true}
          }
        : {'refused': err['code'], 'message': err['message']};
  }
  final status = _digits.hasMatch(statusText) ? int.tryParse(statusText) : null;
  if (null == status || !(200 <= status && status <= 599)) {
    return {
      'refused': 'station_upstream',
      'message': 'upstream status ' + statusText + ' cannot be carried'
    };
  }
  final headers = <List<String>>[];
  for (var i = 0; i + 1 < raw.length; i += 2) {
    final name = raw[i].toLowerCase();
    if (name.startsWith('station-up-')) {
      headers.add([name.substring('station-up-'.length), raw[i + 1]]);
    }
  }
  return {
    'response': {
      'status': status,
      'headers': headers,
      'empty': 204 == status || 205 == status || 304 == status,
    }
  };
}

String? rawHeader(List<String> raw, String name) {
  for (var i = 0; i + 1 < raw.length; i += 2) {
    if (raw[i].toLowerCase() == name) {
      return raw[i + 1];
    }
  }
  return null;
}

Map<String, String>? wireError(dynamic body) {
  if (null == body) {
    return null;
  }
  try {
    final text = body is List<int> ? textOf(body) : body.toString();
    final parsed = jsonDecode(text);
    final e = parsed is Map ? parsed['error'] : null;
    if (e is Map && e['code'] is String) {
      return {
        'code': e['code'] as String,
        'message': e['message'] is String ? e['message'] as String : '',
      };
    }
  } catch (_) {}
  return null;
}

Uri? httpBase(String url) {
  final base = Uri.tryParse(url);
  if (null == base || '' == base.host) {
    return null;
  }
  return 'http' == base.scheme || 'https' == base.scheme ? base : null;
}

// The proxy reads the names case-insensitively; one spelling and order keeps
// ports alike.
List<String> redactNames(Iterable<String> names) =>
    {for (final n in names) n.toLowerCase()}.toList()..sort();

// R2 and `require` never send around the proxy.
bool _strict(String proxy, String rung) => 'require' == proxy || 'R2' == rung;

// Text travels as a JSON string, and so do bytes that are UTF-8, byte order
// mark included; other bytes only as base64.
dynamic _envelopeBody(dynamic body, bool bytesCarried) {
  if (null == body) {
    return '';
  }
  if (body is String) {
    return body;
  }
  final bytes = bytesOf(body);
  if (null == bytes) {
    return null;
  }
  final text = utf8Text(bytes);
  if (null != text) {
    return text;
  }
  return bytesCarried ? {'base64': base64Encode(bytes)} : null;
}

// A body of bytes, as the canonical's ArrayBuffer and its views.
Uint8List? bytesOf(dynamic body) {
  if (body is ByteBuffer) {
    return body.asUint8List();
  }
  if (body is TypedData) {
    return body.buffer.asUint8List(body.offsetInBytes, body.lengthInBytes);
  }
  return null;
}

// Strict UTF-8, keeping a leading byte order mark that dart's decoder
// drops.
String? utf8Text(List<int> bytes) {
  try {
    return _marked(bytes, utf8.decode(bytes));
  } on FormatException {
    return null;
  }
}

// Node's Buffer.toString('utf8'): malformed bytes replaced, the mark kept.
String textOf(List<int> bytes) =>
    _marked(bytes, utf8.decode(bytes, allowMalformed: true));

String _marked(List<int> bytes, String text) => 3 <= bytes.length &&
        0xef == bytes[0] &&
        0xbb == bytes[1] &&
        0xbf == bytes[2]
    ? '\ufeff' + text
    : text;

// The proxy's client negotiates compression itself and hands back plain
// bytes.
Map<String, dynamic> _envelopeHeaders(Map headers) {
  final out = <String, dynamic>{};
  headers.forEach((k, v) {
    final name = k.toString();
    if (null == v || 'accept-encoding' == name.toLowerCase()) {
      return;
    }
    out[name] = v is List ? [for (final x in v) jsString(x)] : jsString(v);
  });
  return out;
}

// What String(value) gives in the canonical, for the values a header holds.
// String(value) for a number, dart's own text for the rest.
String jsString(dynamic value) => value is num ? numberText(value) : '$value';

// JSON.stringify's text, each number as the canonical writes it.
String jsonText(dynamic value) {
  if (value is Map) {
    return '{' +
        value.entries.map((e) => jsonEncode(e.key.toString()) + ':' + jsonText(e.value)).join(',') +
        '}';
  }
  if (value is List) {
    return '[' + value.map(jsonText).join(',') + ']';
  }
  return value is num ? canonicalSerialize(value) : jsonEncode(value);
}


bool _sameText(String a, String b) {
  if (a.length != b.length) {
    return false;
  }
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return 0 == diff;
}

// JavaScript's trim, which keeps U+0085 where dart's strips it.
String _jsTrim(String text) {
  bool blank(int unit) =>
      (0x09 <= unit && unit <= 0x0d) ||
      0x20 == unit ||
      0xa0 == unit ||
      0x1680 == unit ||
      (0x2000 <= unit && unit <= 0x200a) ||
      0x2028 == unit ||
      0x2029 == unit ||
      0x202f == unit ||
      0x205f == unit ||
      0x3000 == unit ||
      0xfeff == unit;
  var start = 0;
  var end = text.length;
  while (start < end && blank(text.codeUnitAt(start))) {
    start++;
  }
  while (end > start && blank(text.codeUnitAt(end - 1))) {
    end--;
  }
  return text.substring(start, end);
}

String _resolve(String root) {
  final path = Uri.file(Directory('' == root ? '.' : root).absolute.path)
      .normalizePath()
      .toFilePath();
  final trimmed = path.replaceFirst(RegExp(r'[\\/]+$'), '');
  return '' == trimmed || trimmed.endsWith(':') ? path : trimmed;
}

String _scriptPath() {
  try {
    final script = Platform.script;
    return 'file' == script.scheme ? script.toFilePath() : script.path;
  } catch (_) {
    return '';
  }
}

String _basename(String path) {
  final parts =
      path.split(RegExp(r'[\\/]')).where((p) => '' != p).toList();
  return parts.isEmpty ? '' : parts.last;
}

final RegExp _nameLine = RegExp(r'^name[ \t]*:[ \t]*(.*)$');
final RegExp _quoted = RegExp(r'''^(["'])(.*?)\1''');
final RegExp _comment = RegExp(r'\s#.*$');

String? _pubspecName(String file) {
  final List<String> lines;
  try {
    lines = const LineSplitter().convert(File(file).readAsStringSync());
  } catch (_) {
    return null;
  }
  for (final line in lines) {
    final found = _nameLine.firstMatch(line);
    if (null == found) {
      continue;
    }
    final value = found.group(1)!;
    final quoted = _quoted.firstMatch(value);
    final name = null != quoted
        ? quoted.group(2)!
        : value.replaceFirst(_comment, '').trim();
    return '' == name ? null : name;
  }
  return null;
}

String hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

// SHA-256 and HMAC-SHA256 (FIPS 180-4, RFC 2104): the proof of token needs
// them, and dart's core libraries carry neither.
const int _MASK = 0xffffffff;

const List<int> _ROUNDS = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

int _rotr(int value, int count) =>
    (value >> count | value << (32 - count)) & _MASK;

Uint8List sha256(List<int> message) {
  final state = <int>[
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ];
  final length = message.length;
  final padded = (length + 9 + 63) ~/ 64 * 64;
  final data = Uint8List(padded)..setRange(0, length, message);
  data[length] = 0x80;
  final bits = length * 8;
  for (var i = 0; i < 8; i++) {
    data[padded - 1 - i] = bits >> (8 * i) & 0xff;
  }
  final word = List<int>.filled(64, 0);
  for (var chunk = 0; chunk < padded; chunk += 64) {
    for (var i = 0; i < 16; i++) {
      final at = chunk + i * 4;
      word[i] = data[at] << 24 |
          data[at + 1] << 16 |
          data[at + 2] << 8 |
          data[at + 3];
    }
    for (var i = 16; i < 64; i++) {
      final s0 = _rotr(word[i - 15], 7) ^
          _rotr(word[i - 15], 18) ^
          word[i - 15] >> 3;
      final s1 = _rotr(word[i - 2], 17) ^
          _rotr(word[i - 2], 19) ^
          word[i - 2] >> 10;
      word[i] = (word[i - 16] + s0 + word[i - 7] + s1) & _MASK;
    }
    final v = List<int>.of(state);
    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(v[4], 6) ^ _rotr(v[4], 11) ^ _rotr(v[4], 25);
      final choose = (v[4] & v[5]) ^ (~v[4] & _MASK & v[6]);
      final t1 = (v[7] + s1 + choose + _ROUNDS[i] + word[i]) & _MASK;
      final s0 = _rotr(v[0], 2) ^ _rotr(v[0], 13) ^ _rotr(v[0], 22);
      final major = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]);
      v.setAll(0, [
        (t1 + s0 + major) & _MASK, v[0], v[1], v[2], //
        (v[3] + t1) & _MASK, v[4], v[5], v[6],
      ]);
    }
    for (var i = 0; i < 8; i++) {
      state[i] = (state[i] + v[i]) & _MASK;
    }
  }
  final out = Uint8List(32);
  for (var i = 0; i < 8; i++) {
    out[i * 4] = state[i] >> 24 & 0xff;
    out[i * 4 + 1] = state[i] >> 16 & 0xff;
    out[i * 4 + 2] = state[i] >> 8 & 0xff;
    out[i * 4 + 3] = state[i] & 0xff;
  }
  return out;
}

Uint8List hmacSha256(List<int> key, List<int> message) {
  final block = Uint8List(64)..setAll(0, 64 < key.length ? sha256(key) : key);
  final inner = sha256([for (final b in block) b ^ 0x36, ...message]);
  return sha256([for (final b in block) b ^ 0x5c, ...inner]);
}
