// The link against a fake proxy that speaks the wire and records what it is
// sent (station-attach.md 8), the bytes an http event counts, and the real
// daemon from proxy/, which skips, naming why, when it is not built. Each
// case has its own HOME, and closes what it opened.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../lib/voxgig_station.dart';
import '../lib/src/attach.dart'
    show
        DEFAULT_URL,
        appName,
        environmentOverride,
        envelopeOf,
        hex,
        hmacSha256,
        httpBase,
        newNonce,
        opening,
        proof,
        readToken,
        sha256,
        textOf,
        tokenPath,
        utf8Text;
import '../lib/src/descriptor.dart' show jsString;
import '../lib/src/proxylink.dart' show describe;

import 'declarative.dart' show featureEntry;
import 'station.dart'
    show FakeClient, FakeCtx, FakeFeature, FakeUtility, Skip, check, eq;

final String TOKEN =
    'token-' + hex([for (var i = 0; i < 8; i++) Random.secure().nextInt(256)]);
const String VALUE = 'sk_live_attach_1';
const String DAEMON_VALUE = 'sk_live_daemon_7';

final String E9 = String.fromCharCode(0xe9);
final String SECT = String.fromCharCode(0xa7);

// --- the fake proxy: HTTP/1.1 by hand, so a header can repeat, carry a
// latin1 byte, or stall after the head ---

class Seen {
  final String method;
  final String path;
  final Map<String, String> query;
  final Map<String, String> headers;
  final List<int> bytes;
  Seen(this.method, this.path, this.query, this.headers, this.bytes);
  String get body => utf8.decode(bytes, allowMalformed: true);
}

// A body is text, or the bytes the wire carries.
class Answer {
  final int status;
  final List<List<String>> headers;
  final Object body;
  const Answer(this.status, [this.headers = const [], this.body = '']);
}

List<int> _bytes(Object body) =>
    body is String ? utf8.encode(body) : body as List<int>;

Answer refusal(int status, String code, String message) => Answer(
    status,
    const [],
    jsonEncode({
      'error': {'code': code, 'message': message}
    }));

typedef Forward = Answer Function(Map env, Map<String, String> headers, int n);

// The milliseconds to wait before answering a request, given its path, its
// body and its count on that path from 1; a stop cuts the wait short.
typedef Delay = int Function(String path, String body, int n);

// A long-poll's answer, given its instance, the version it holds from and its
// count from 1: nothing holds it until it is cut.
typedef Policy = FutureOr<Map<String, dynamic>?> Function(
    String instance, num version, int n);

const Map<int, String> _reasons = {
  200: 'OK',
  400: 'Bad Request',
  401: 'Unauthorized',
  403: 'Forbidden',
  404: 'Not Found',
  502: 'Bad Gateway',
};

class FakeProxy {
  final ServerSocket _server;
  final String _proof;
  final dynamic _binding;
  final Forward? _forward;
  final List<String> _stall;
  final List<String> _cutShort;
  final List<String> _silent;
  final int Function(int n)? _events;
  final Answer? Function(int n)? _register;
  final Delay? _delay;
  final Policy? _policy;
  final List<Seen> seen = [];
  final List<String> cut = [];
  final Set<Socket> _open = {};
  final Map<String, int> _counts = {};
  final Set<Timer> _waits = {};
  int _sessions = 0;
  int _forwards = 0;
  int _batches = 0;

  FakeProxy._(
      this._server,
      this._proof,
      this._binding,
      this._forward,
      this._stall,
      this._cutShort,
      this._silent,
      this._events,
      this._register,
      this._delay,
      this._policy);

  static Future<FakeProxy> start(
      {String proof = 'good',
      dynamic binding,
      Forward? forward,
      List<String> stall = const [],
      List<String> cutShort = const [],
      List<String> silent = const [],
      int Function(int n)? events,
      Answer? Function(int n)? register,
      Delay? delay,
      Policy? policy,
      int port = 0,
      InternetAddress? host}) async {
    final server =
        await ServerSocket.bind(host ?? InternetAddress.loopbackIPv4, port);
    final fake = FakeProxy._(server, proof, binding, forward, stall, cutShort,
        silent, events, register, delay, policy);
    server.listen(fake._accept, onError: (Object _) {});
    return fake;
  }

  int get port => _server.port;

  String get url => InternetAddressType.IPv6 == _server.address.type
      ? 'http://[::1]:$port'
      : 'http://127.0.0.1:$port';

  List<Seen> calls(String path) => [
        for (final s in seen)
          if (path == s.path) s
      ];

  // The paths of the http events posted to /v1/events, in the order posted.
  List<String> postedPaths() {
    final out = <String>[];
    for (final c in calls('/v1/events')) {
      for (final line in c.body.split('\n')) {
        final ev = '' == line ? null : jsonDecode(line);
        if (ev is Map && 'http' == ev['kind']) {
          out.add(ev['http']['path'] as String);
        }
      }
    }
    return out;
  }

  Future<void> stop() async {
    for (final wait in _waits) {
      wait.cancel();
    }
    _waits.clear();
    await _server.close();
    final open = _open.toList();
    _open.clear();
    for (final s in open) {
      s.destroy();
    }
  }

  void _accept(Socket socket) {
    _open.add(socket);
    socket.done.then((_) {}, onError: (Object _) {});
    final data = <int>[];
    String? stalled;
    var answered = false;
    void gone() {
      if (null != stalled && _open.contains(socket)) {
        cut.add(stalled!);
      }
      _open.remove(socket);
      socket.destroy();
    }

    socket.listen((chunk) {
      if (answered) {
        return;
      }
      data.addAll(chunk);
      final req = _parse(data);
      if (null == req) {
        return;
      }
      answered = true;
      seen.add(req);
      final n = _counts[req.path] = (_counts[req.path] ?? 0) + 1;
      if (req.path.startsWith('/v1/policy/') &&
          'Bearer ' + TOKEN == req.headers['authorization']) {
        stalled = req.path;
        Future<Map<String, dynamic>?>.sync(() => _policy?.call(
                Uri.decodeComponent(req.path.substring('/v1/policy/'.length)),
                num.tryParse(req.query['version'] ?? '') ?? double.nan,
                n)).then((answer) {
          if (null != answer && _open.contains(socket)) {
            stalled = null;
            _polled(socket, req, answer);
          }
        }, onError: (Object _) {});
        return;
      }
      if (_stall.contains(req.path) || _silent.contains(req.path)) {
        stalled = req.path;
      }
      if (_silent.contains(req.path)) {
        return;
      }
      final ms = _delay?.call(req.path, req.body, n) ?? 0;
      if (0 < ms) {
        late final Timer wait;
        wait = Timer(Duration(milliseconds: ms), () {
          _waits.remove(wait);
          _answer(socket, req);
        });
        _waits.add(wait);
      } else {
        _answer(socket, req);
      }
    }, onError: (Object _) => gone(), onDone: gone, cancelOnError: true);
  }

  void _answer(Socket socket, Seen req) {
    void json(int status, Object body, [List<List<String>> extra = const []]) {
      _write(socket, req.path, status, [
        ['Content-Type', 'application/json'],
        ...extra
      ], utf8.encode(jsonEncode(body)));
    }

    if ('/v1/health' == req.path) {
      final nonce = req.query['nonce'] ?? '';
      final extra = 'none' == _proof
          ? <List<String>>[]
          : 'latin1' == _proof
              ? [
                  ['Station-Proof', E9 * 64]
                ]
              : [
                  [
                    'Station-Proof',
                    proof('good' == _proof ? TOKEN : 'not-the-token', nonce)
                  ]
                ];
      json(200, {'ok': true, 'protocol': 1}, extra);
      return;
    }
    if ('Bearer ' + TOKEN != req.headers['authorization'] ||
        '1' != req.headers['station-protocol']) {
      json(401, {
        'error': {'code': 'station_token_allow', 'message': 'no'}
      });
      return;
    }
    if ('/v1/register' == req.path) {
      _sessions++;
      final refused = _register?.call(_sessions);
      if (null != refused) {
        _write(socket, req.path, refused.status, refused.headers,
            _bytes(refused.body));
        return;
      }
      final binding = _binding is Function ? _binding(_sessions) : _binding;
      json(200, {
        'session': 's$_sessions',
        'binding': binding ??
            {'state': 'approved', 'resolve': 'library', 'ttlSeconds': 300},
      });
      return;
    }
    if ('/v1/events' == req.path) {
      _batches++;
      final status = null == _events ? 200 : _events!(_batches);
      if (200 != status) {
        json(status, {
          'error': {'code': 'station_no_session', 'message': 'gone'}
        });
        return;
      }
      json(200,
          {'accepted': req.body.split('\n').where((l) => '' != l).length});
      return;
    }
    if ('/v1/session' == req.path) {
      json(200, {'ok': true, 'removed': true});
      return;
    }
    if ('/v1/forward' == req.path) {
      _forwards++;
      final env = jsonDecode(req.body) as Map;
      final a = null != _forward
          ? _forward!(env, req.headers, _forwards)
          : Answer(200, [
              ['Station-Status', '201'],
              ['Station-Up-Content-Type', 'application/json'],
              ['Station-Up-X-Rep', 'a'],
              ['Station-Up-X-Rep', 'b'],
            ], jsonEncode({'echo': env['url']}));
      _write(socket, req.path, a.status, a.headers, _bytes(a.body));
      return;
    }
    json(404, {
      'error': {'code': 'station_no_route', 'message': req.path}
    });
  }

  void _polled(Socket socket, Seen req, Map<String, dynamic> answer) {
    if (true == answer['cut']) {
      _open.remove(socket);
      socket.destroy();
      return;
    }
    final status = answer['status'];
    _write(
        socket,
        req.path,
        status is int ? status : 200,
        [
          ['Content-Type', 'application/json']
        ],
        utf8.encode(jsonEncode(status is int
            ? {
                'error': {'code': 'station_no_route', 'message': 'no'}
              }
            : {
                'ref': Uri.decodeComponent(
                    req.path.substring('/v1/policy/'.length)),
                'version': answer['version'],
                'state': 'approved'
              })));
  }

  // A stalled answer sends its head and the start of its body, and holds
  // the connection; one cut short declares more than it sends, and closes.
  void _write(Socket socket, String path, int status,
      List<List<String>> headers, List<int> body) {
    final stall = _stall.contains(path);
    final short = _cutShort.contains(path);
    final head =
        StringBuffer('HTTP/1.1 $status ${_reasons[status] ?? 'Status'}\r\n');
    for (final h in headers) {
      head.write(h[0] + ': ' + h[1] + '\r\n');
    }
    head.write('Content-Length: ${short ? body.length + 64 : body.length}\r\n');
    if (!stall) {
      head.write('Connection: close\r\n');
    }
    head.write('\r\n');
    try {
      socket.add(latin1.encode(head.toString()));
      socket.add(stall ? body.sublist(0, min(4, body.length)) : body);
      if (!stall) {
        socket.close().then((_) {}, onError: (Object _) {});
      }
    } catch (_) {
      // The client left first.
    }
  }
}

Seen? _parse(List<int> data) {
  final end = _find(data, const [13, 10, 13, 10], 0);
  if (end < 0) {
    return null;
  }
  final lines = latin1.decode(data.sublist(0, end)).split('\r\n');
  final first = lines.first.split(' ');
  final headers = <String, String>{};
  for (final line in lines.skip(1)) {
    final at = line.indexOf(':');
    if (at < 0) {
      continue;
    }
    final name = line.substring(0, at).trim().toLowerCase();
    final value = line.substring(at + 1).trim();
    final had = headers[name];
    headers[name] = null == had ? value : had + ', ' + value;
  }
  final rest = data.sublist(end + 4);
  List<int> body = const [];
  final length = headers['content-length'];
  if (null != length) {
    final n = int.parse(length);
    if (rest.length < n) {
      return null;
    }
    body = rest.sublist(0, n);
  } else if ('chunked' == headers['transfer-encoding']?.toLowerCase()) {
    final whole = _dechunk(rest);
    if (null == whole) {
      return null;
    }
    body = whole;
  }
  final uri = Uri.parse('http://fake' + first[1]);
  return Seen(first[0], uri.path, uri.queryParameters, headers, body);
}

int _find(List<int> data, List<int> what, int from) {
  for (var i = from; i + what.length <= data.length; i++) {
    var j = 0;
    while (j < what.length && data[i + j] == what[j]) {
      j++;
    }
    if (j == what.length) {
      return i;
    }
  }
  return -1;
}

List<int>? _dechunk(List<int> data) {
  final out = <int>[];
  var at = 0;
  for (;;) {
    final eol = _find(data, const [13, 10], at);
    if (eol < 0) {
      return null;
    }
    final size = int.parse(
        latin1.decode(data.sublist(at, eol)).split(';').first.trim(),
        radix: 16);
    at = eol + 2;
    if (0 == size) {
      return _find(data, const [13, 10], at) < 0 ? null : out;
    }
    if (data.length < at + size + 2) {
      return null;
    }
    out.addAll(data.sublist(at, at + size));
    at += size + 2;
  }
}

// --- what a case opens, closed at its end ---

class Scope {
  final List<Station> _stations = [];
  final List<FakeProxy> _fakes = [];
  final List<Directory> _dirs = [];
  String home = '';

  String temp(String prefix) {
    final dir = Directory.systemTemp.createTempSync(prefix);
    _dirs.add(dir);
    return dir.path;
  }

  String withToken(String? token) {
    home = temp('station-attach-');
    if (null != token) {
      putToken(utf8.encode(token + '\n'));
    }
    environmentOverride = {'HOME': home};
    return home;
  }

  void putToken(List<int> bytes) {
    Directory(home + '/.voxgig/station').createSync(recursive: true);
    File(home + '/.voxgig/station/token').writeAsBytesSync(bytes);
  }

  void useUrl(String url) {
    environmentOverride = {...?environmentOverride, 'VOXGIG_STATION_URL': url};
  }

  Station station(Map<String, dynamic> opts) {
    final st = Station(opts);
    _stations.add(st);
    return st;
  }

  Future<FakeProxy> fake(
      {String proof = 'good',
      dynamic binding,
      Forward? forward,
      List<String> stall = const [],
      List<String> cutShort = const [],
      List<String> silent = const [],
      int Function(int n)? events,
      Answer? Function(int n)? register,
      Delay? delay,
      Policy? policy,
      int port = 0,
      InternetAddress? host}) async {
    final fake = await FakeProxy.start(
        proof: proof,
        binding: binding,
        forward: forward,
        stall: stall,
        cutShort: cutShort,
        silent: silent,
        events: events,
        register: register,
        delay: delay,
        policy: policy,
        port: port,
        host: host);
    _fakes.add(fake);
    return fake;
  }

  Future<void> end() async {
    for (final st in _stations) {
      try {
        await st.close().timeout(const Duration(seconds: 3));
      } catch (_) {
        // A case that failed may leave a close that cannot finish.
      }
    }
    for (final fake in _fakes) {
      await fake.stop();
    }
    for (final dir in _dirs) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {
        // Already gone.
      }
    }
  }
}

// --- a bound client, as the generated SDK binds one ---

Map<String, dynamic> acmeConfig([String slug = 'acme']) => jsonDecode(
        '{"main":{"slug":"$slug","name":"$slug","version":"1.0.0"},'
        '"options":{"auth":{"prefix":"Bearer "},"server":{}},"entity":{}}')
    as Map<String, dynamic>;

Map<String, dynamic> viaProxy([String sdk = '{"acme":{"resolve":"proxy"}}']) =>
    jsonDecode('{"station":1,"profiles":{"default":{"sdk":' + sdk + '}}}')
        as Map<String, dynamic>;

Map<String, dynamic> answered(String? body,
        [int status = 200, Map<String, dynamic>? headers]) =>
    <String, dynamic>{
      'status': status,
      'statusText': 'OK',
      'headers': headers ?? <String, dynamic>{},
      'body': body,
      'json': () => null,
    };

class Bound {
  final FakeCtx ctx;
  final String corr;
  final List<Map<String, dynamic>> direct;
  Bound(this.ctx, this.corr, this.direct);

  dynamic get apikey => ctx.options['apikey'];

  Future<dynamic> send(String url, [Map<String, dynamic> def = const {}]) async {
    final fctx = FakeCtx(client: ctx.client);
    fctx.out[r'station$'] = {'corr': corr};
    final headers = <String, dynamic>{
      'authorization': 'Bearer ' + apikey.toString()
    };
    if (def['headers'] is Map) {
      headers.addAll(Map<String, dynamic>.from(def['headers'] as Map));
    }
    return await ctx.utility.fetcher(
        fctx, url, <String, dynamic>{'method': 'GET', ...def, 'headers': headers});
  }
}

Bound bound(Station st,
    {String key = VALUE,
    String corr = 'c1',
    dynamic inner,
    String slug = 'acme'}) {
  final direct = <Map<String, dynamic>>[];
  final client = FakeClient();
  client.features.add(FakeFeature('station'));
  final utility = FakeUtility();
  utility.fetcher = inner ??
      (dynamic fctx, dynamic url, dynamic def) async {
        direct.add({'url': url.toString(), 'def': def});
        return answered('direct');
      };
  // Constructed with the placeholder station's construction plants, the
  // credential held for the instance as its registration would hoist it.
  final ctx = FakeCtx(
      client: client,
      utility: utility,
      options: <String, dynamic>{
        'apikey': placeholderFor(slug),
        'feature': <String, dynamic>{}
      },
      config: acmeConfig(slug));
  if ('' != key) {
    st.hoist(slug, key);
  }
  featureBinding(ctx, {'station': st, 'calleropts': <String, dynamic>{}});
  return Bound(ctx, corr, direct);
}

Future<dynamic> nothingDirect(dynamic fctx, dynamic url, dynamic def) async {
  throw StateError('nothing may go direct');
}

// --- reading what happened ---

List<String> warns(Station st) => [
      for (final e in st.events())
        if ('station' == e['kind'] &&
            e['meta'] is Map &&
            e['meta']['warn'] is String &&
            !(e['meta']['warn'] as String).startsWith('a resident credential'))
          e['meta']['warn'] as String
    ];

int warnsWith(Station st, String text) =>
    warns(st).where((w) => w.contains(text)).length;

List<List<int>> sizes(Station st) => [
      for (final e in st.events())
        if ('http' == e['kind'])
          [e['http']['status'] as int, e['http']['bytes'] as int]
    ];

Map<String, dynamic> proxyOf(Station st) =>
    st.status()['proxy'] as Map<String, dynamic>;

bool attached(Station st) => 'attached' == st.status()['mode'];

bool hasSessions(Station st) => (proxyOf(st)['sessions'] as List).isNotEmpty;

List<dynamic> states(Station st) =>
    [for (final x in proxyOf(st)['sessions'] as List) x['state']];

bool ended(FakeProxy fake, String id) => fake.seen
    .any((x) => 'DELETE' == x.method && id == x.headers['station-session']);

Map envOf(Seen s) => jsonDecode(s.body) as Map;

List<String?> sessionsSeen(List<Seen> calls) =>
    [for (final c in calls) c.headers['station-session']];

String show(dynamic v) => jsonEncode(v, toEncodable: (o) => o.toString());

String codeOf(dynamic v) =>
    v is StationError ? v.code : 'not a station error: ' + show(v);

bool same(dynamic a, dynamic b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((k) => b.containsKey(k) && same(a[k], b[k]));
  }
  if (a is List && b is List) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (!same(a[i], b[i])) {
        return false;
      }
    }
    return true;
  }
  return a == b;
}

void deq(dynamic actual, dynamic expected, String msg) {
  if (!same(actual, expected)) {
    throw StateError('deq failed: ' +
        msg +
        ': expected [' +
        show(expected) +
        '] got [' +
        show(actual) +
        ']');
  }
}

Future<void> until(bool Function() cond, [int ms = 3000]) async {
  final end = DateTime.now().millisecondsSinceEpoch + ms;
  while (!cond()) {
    if (DateTime.now().millisecondsSinceEpoch > end) {
      throw StateError('condition not met in ${ms}ms');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> untilAsync(Future<bool> Function() cond, int ms) async {
  final end = DateTime.now().millisecondsSinceEpoch + ms;
  while (!await cond()) {
    if (DateTime.now().millisecondsSinceEpoch > end) {
      throw StateError('condition not met in ${ms}ms');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<void> pause(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

Future<Object?> thrownBy(Future<dynamic> Function() body) async {
  try {
    await body();
  } catch (e) {
    return e;
  }
  return null;
}

const Map<String, dynamic> CARRIES = {
  'state': 'approved',
  'resolve': 'library',
  'ttlSeconds': 300,
  'carries': ['body', 'url'],
};

const Map<String, dynamic> GRANT = {
  'state': 'approved',
  'resolve': 'proxy',
  'ttlSeconds': 300,
  'grant': 'g1',
  'grantTtlSeconds': 900,
};

const Map<String, dynamic> PENDING = {
  'state': 'pending',
  'resolve': 'library',
  'ttlSeconds': 300,
};

// --- the real daemon ---

final String BIN = Platform.environment['STATION_PROXY_BIN'] ??
    Directory.current.parent.path + '/proxy/voxgig-station';

void needDaemon() {
  if (!File(BIN).existsSync()) {
    throw Skip('no daemon at ' + BIN + ' (make -C proxy build)');
  }
}

Future<int> freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

Future<dynamic> wireCall(String url, String token, String path,
    [String method = 'GET', Object? body]) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl(method, Uri.parse(url + path));
    req.headers.set('Authorization', 'Bearer ' + token);
    req.headers.set('Station-Protocol', '1');
    if (null != body) {
      final bytes = utf8.encode(jsonEncode(body));
      req.headers.contentType = ContentType.json;
      req.contentLength = bytes.length;
      req.add(bytes);
    }
    final res = await req.close();
    return jsonDecode(await utf8.decodeStream(res));
  } finally {
    client.close(force: true);
  }
}

Future<int> healthStatus(String url) async {
  final client = HttpClient();
  try {
    final req = await client
        .getUrl(Uri.parse(url + '/v1/health'))
        .timeout(const Duration(seconds: 1));
    final res = await req.close().timeout(const Duration(seconds: 1));
    await res.drain<void>();
    return res.statusCode;
  } catch (_) {
    return 0;
  } finally {
    client.close(force: true);
  }
}

Future<void> stopDaemon(Process daemon) async {
  daemon.kill();
  await daemon.exitCode.timeout(const Duration(seconds: 5), onTimeout: () {
    daemon.kill(ProcessSignal.sigkill);
    return -1;
  });
}

class Daemon {
  final String url;
  final String api;
  final Future<dynamic> Function(String path) wire;
  Daemon(this.url, this.api, this.wire);
}

// A daemon whose config declares `sdk`, in front of an API served by `api`.
Future<void> withDaemon(Scope s, Map<String, dynamic> sdk,
    Future<void> Function(HttpRequest req) api,
    Future<void> Function(Daemon d) run) async {
  final home = s.withToken(null);
  final config = home + '/station.json';
  File(config).writeAsStringSync(jsonEncode({
    'station': 1,
    'profiles': {
      'default': {'sdk': sdk}
    }
  }));
  final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  upstream.listen((req) => api(req).catchError((Object _) {}));
  final port = await freePort();
  final url = 'http://127.0.0.1:$port';
  final daemon = await Process.start(
      BIN, ['run', '--listen', '127.0.0.1:$port', '--config', config],
      environment: {'HOME': home});
  daemon.stdout.drain<void>();
  daemon.stderr.drain<void>();
  try {
    final tokenFile = home + '/.voxgig/station/token';
    await untilAsync(
        () async =>
            File(tokenFile).existsSync() && 200 == await healthStatus(url),
        10000);
    final token = File(tokenFile).readAsStringSync().trim();
    await run(Daemon(url, 'http://127.0.0.1:${upstream.port}',
        (path) => wireCall(url, token, path)));
  } finally {
    await stopDaemon(daemon);
    await upstream.close(force: true);
  }
}

class Kit {
  final String url;
  final Future<dynamic> Function(String path, [String method, Object? body])
      wire;
  Kit(this.url, this.wire);
}

// The daemon in testkit mode: its clock moves only when told, and the
// transcript answers for the API, so nothing here reaches a network.
Future<void> withTestkit(Scope s, Object config, Object transcript,
    Future<void> Function(Kit k) run) async {
  final home = s.withToken(null);
  final configFile = home + '/station.json';
  final transcriptFile = home + '/transcript.json';
  File(configFile).writeAsStringSync(jsonEncode(config));
  File(transcriptFile).writeAsStringSync(jsonEncode(transcript));
  final daemon = await Process.start(
      BIN,
      [
        'testkit',
        '--config',
        configFile,
        '--transcript',
        transcriptFile,
        '--session-ttl',
        '1h'
      ],
      environment: {'HOME': home});
  daemon.stderr.drain<void>();
  final first = Completer<String>();
  daemon.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(
      (line) {
    if (!first.isCompleted) {
      first.complete(line);
    }
  }, onError: (Object _) {});
  try {
    final line = await first.future.timeout(const Duration(seconds: 10));
    final info = jsonDecode(line) as Map;
    final url = info['url'] as String;
    final token = File(info['tokenFile'] as String).readAsStringSync().trim();
    await run(Kit(
        url,
        (String path, [String method = 'GET', Object? body]) =>
            wireCall(url, token, path, method, body)));
  } finally {
    await stopDaemon(daemon);
  }
}

class CloneSdk {
  final FakeCtx ctx;
  CloneSdk(this.ctx);

  Future<dynamic> send(String url) async => await ctx.utility.fetcher(
      FakeCtx(client: ctx.client), url, <String, dynamic>{
        'method': 'GET',
        'headers': <String, dynamic>{
          'authorization': 'Bearer ' + ctx.options['apikey'].toString()
        }
      });
}

void attachCases(void Function(String, FutureOr<void> Function()) testcase) {
  void attach(String name, Future<void> Function(Scope s) body) {
    testcase('attach: ' + name, () async {
      final saved = environmentOverride;
      Station.reset();
      Station.resetFactories();
      final s = Scope();
      try {
        await body(s);
      } finally {
        await s.end();
        environmentOverride = saved;
        Station.reset();
        Station.resetFactories();
      }
    });
  }

  attach('a proxy that proves the token carries the operation as an envelope',
      (s) async {
    final home = s.withToken(TOKEN);
    final app = home + '/app';
    Directory(app).createSync();
    File(app + '/pubspec.yaml').writeAsStringSync('name: attach_app\n');
    final fake = await s.fake();
    final st = s.station({'config': null, 'proxy': fake.url, 'folder': app});
    await until(() => attached(st));
    final b = bound(st);
    final res = await b.send('http://api.test/notes?q=1');

    eq(res['status'], 201, 'the upstream status');
    eq(res['headers']['x-rep'], 'a, b', 'a repeated header, joined');
    eq(res['headers']['content-type'], 'application/json', 'its type');
    deq(res['json'](), {'echo': 'http://api.test/notes?q=1'}, 'its body');
    eq(res['unreadable'], false, 'JSON');
    eq(b.direct.length, 0, 'nothing went direct');

    final reg = jsonDecode(fake.calls('/v1/register').first.body) as Map;
    eq(reg['instance'], 'acme', 'instance');
    eq(reg['process']['lang'], 'dart', 'lang');
    eq(reg['process']['app'], 'attach_app', 'app');
    eq(reg['descriptor']['slug'], 'acme', 'descriptor');

    final probe = fake.calls('/v1/health').first;
    check(RegExp(r'^[0-9a-f]{64}$').hasMatch(probe.query['nonce'] ?? ''),
        'the probe carries a nonce of 32 bytes');
    eq(probe.headers['authorization'], null, 'and no token');

    final fwd = fake.calls('/v1/forward').first;
    eq(fwd.headers['station-session'], 's1', 'session');
    eq(fwd.headers['station-plugin'], 'acme', 'plugin');
    eq(fwd.headers['station-corr'], 'c1', 'corr');
    eq(fwd.headers['station-redact'], 'authorization', 'redact');
    eq(fwd.headers['station-grant'], null, 'no grant');
    deq(
        envOf(fwd),
        {
          'url': 'http://api.test/notes?q=1',
          'method': 'GET',
          'headers': {'authorization': 'Bearer ' + VALUE},
          'body': '',
        },
        'the envelope');

    final http = st.events().firstWhere((e) => 'http' == e['kind']);
    eq(http['http']['status'], 201, 'the event');
    check(!show(st.events()).contains(VALUE), 'no event carries the value');

    await st.close();
    deq([
      for (final x in fake.calls('/v1/session'))
        [x.method, x.headers['station-session']]
    ], [
      ['DELETE', 's1']
    ], 'close ended the session');
    final lines = [
      for (final x in fake.calls('/v1/events'))
        for (final l in x.body.split('\n'))
          if ('' != l) jsonDecode(l) as Map
    ];
    check(lines.any((e) => 'http' == e['kind'] && 'acme' == e['plugin']),
        'the events reached the proxy');
    check(!fake.seen.any((x) => x.path.startsWith('/v1/policy/')),
        'a binding without a version starts no poll');
    check(
        !fake.seen
            .any((x) => x.body.contains(VALUE) && '/v1/forward' != x.path),
        'only the envelope carries the value, and Station-Redact names it');
  });

  attach('an event reaches the proxy with each number as the canonical writes it',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake();
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    bound(st);
    await until(() => hasSessions(st));
    st.emit(<String, dynamic>{
      't': 1,
      'kind': 'note',
      'meta': {
        'n': 100.0,
        'big': 9223372036854775807,
        'tiny': 5e-324,
        'list': [1e21, 0.1],
      },
    });
    st.emit(<String, dynamic>{
      't': 2,
      'kind': 'note',
      'meta': {'none': double.nan, 'over': double.negativeInfinity},
    });
    await st.close();
    deq([
      for (final x in fake.calls('/v1/events'))
        for (final l in x.body.split('\n'))
          if (l.contains('"kind":"note"')) l
    ], [
      '{"t":1,"kind":"note","meta":{"n":100,"big":9223372036854776000,'
          '"tiny":5e-324,"list":[1e+21,0.1]}}',
      '{"t":2,"kind":"note","meta":{"none":null,"over":null}}',
    ], 'each line is the text JSON.stringify writes');
  });

  attach('without a token file the library is solo at once, warning at construction',
      (s) async {
    s.withToken(null);
    final st = s.station({'config': null});
    deq(warns(st), ['proxy absent (not found); running solo'], 'warned');
    eq(st.status()['mode'], 'solo', 'mode');
    eq(proxyOf(st)['state'], 'solo', 'link');
    eq(proxyOf(st)['cause'], 'not found', 'its cause');
    final b = bound(st);
    eq((await b.send('http://api.test/x'))['body'], 'direct', 'went direct');
    deq(proxyOf(st)['events'], {'queued': 0, 'dropped': 0},
        'a link that never attached keeps no events for a proxy');
  });

  for (final mode in ['wrong', 'none']) {
    attach('a proxy that cannot prove the token reads as absence ($mode proof)',
        (s) async {
      s.withToken(TOKEN);
      final fake = await s.fake(proof: mode);
      final st = s.station({'config': null, 'proxy': fake.url});
      await until(() => 'solo' == proxyOf(st)['state']);
      deq(warns(st), ['proxy absent (proof-of-token failed); running solo'],
          'warned');
      final b = bound(st);
      final res = await b.send('http://api.test/x');
      eq(res['body'], 'direct', 'went direct');
      eq(b.direct.length, 1, 'once');
      eq(b.direct[0]['def']['headers']['authorization'], 'Bearer ' + VALUE,
          'with the value');
      check(!fake.seen.any((x) => '/v1/health' != x.path),
          'nothing but the probe reached it');
    });
  }

  attach('require fails each operation with station_no_proxy, naming the cause',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake();
    final url = fake.url;
    await fake.stop();
    s.useUrl(url);
    final st = s.station({'config': null, 'proxy': 'require'});
    final b = bound(st);
    final out = await b.send('http://api.test/x');
    eq(codeOf(out), 'station_no_proxy', 'code');
    eq(
        (out as StationError).message,
        'station_no_proxy: proxy: "require" is set and no proxy is attached'
        ' (not found)',
        'its message');
    eq(b.direct.length, 0, 'no request leaves the process unproxied');
    deq(
        warns(st),
        [
          'proxy not attached (not found); every operation fails'
              ' station_no_proxy until it is'
        ],
        'warned');
  });

  attach('require waits for the probe, then sends through the proxy', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake();
    s.useUrl(fake.url);
    final st = s.station({'config': null, 'proxy': 'require'});
    final b = bound(st);
    final res = await b.send('http://api.test/x');
    eq(res['status'], 201, 'through the proxy');
    eq(b.direct.length, 0, 'nothing direct');
  });

  attach('R2 never resolves in process: the placeholder rides with the grant',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: GRANT);
    final st = s.station({'config': viaProxy(), 'proxy': fake.url});
    final b = bound(st, key: '');
    final res = await b.send('http://api.test/x');
    eq(res['status'], 201, 'through the proxy');
    final fwd = fake.calls('/v1/forward').first;
    eq(fwd.headers['station-grant'], 'g1', 'the grant');
    eq(fwd.headers['station-redact'], null, 'nothing to redact');
    eq(envOf(fwd)['headers']['authorization'], 'Bearer [station:acme]',
        'the placeholder');
    eq(st.plugins()[0]['rung'], 'R2', 'rung');
  });

  attach('R2 without a proxy fails closed, and never falls back to the chain',
      (s) async {
    s.withToken(null);
    final st = s.station({'config': viaProxy()});
    final b = bound(st);
    final out = await b.send('http://api.test/x');
    eq(codeOf(out), 'station_no_proxy', 'code');
    eq(
        (out as StationError).message,
        'station_no_proxy: instance "acme" resolves its secret through the'
        ' proxy (resolve: proxy), and no proxy is attached (not found)',
        'its message');
    eq(b.direct.length, 0, 'the hoisted value stays unused');
  });

  attach('R2 pending approval at the proxy fails closed, naming the approval',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: PENDING);
    final st = s.station({'config': viaProxy(), 'proxy': fake.url});
    final b = bound(st, key: '');
    final out = await b.send('http://api.test/x');
    eq(codeOf(out), 'station_no_proxy', 'code');
    check((out as StationError).message.contains('voxgig-station approve acme'),
        out.message);
    check(fake.calls('/v1/forward').isEmpty, 'no forward');
  });

  attach('the proxy\'s refusals map onto the catalog', (s) async {
    s.withToken(TOKEN);
    final answers = {
      'host': refusal(403, 'station_host_allow', 'egress denied'),
      'invalid': refusal(400, 'station_forward_invalid', 'bad envelope'),
      'upstream': refusal(
          502, 'station_upstream', 'upstream request failed: refused ' + VALUE),
    };
    var next = 'host';
    final fake = await s.fake(forward: (env, h, n) => answers[next]!);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);

    final host = await b.send('http://api.test/x');
    eq(codeOf(host), 'station_host_allow', 'host');
    eq((host as StationError).message, 'station_host_allow: egress denied',
        'its message');

    next = 'invalid';
    final invalid = await b.send('http://api.test/x');
    eq(codeOf(invalid), 'station_protocol', 'a request the library built');
    eq(
        (invalid as StationError).message,
        'station_protocol: the proxy refused a request this library built:'
        ' bad envelope',
        'its message');

    next = 'upstream';
    final thrown = await thrownBy(() => b.send('http://api.test/x'));
    check(thrown is TransportError, 'a transport error: $thrown');
    check('$thrown'.contains('upstream request failed: refused'), '$thrown');
    check(!'$thrown'.contains(VALUE), 'the value is redacted: $thrown');
    eq(st.status()['mode'], 'attached', 'a refusal is not a lost proxy');
  });

  attach('an expired grant re-registers once, and the operation goes through',
      (s) async {
    s.withToken(TOKEN);
    final polled = <String>[];
    final fake = await s.fake(
        binding: {...GRANT, 'grant': 'g', 'version': 1},
        policy: (instance, version, n) {
          polled.add(instance);
          return null;
        },
        forward: (env, h, n) => 1 == n
            ? refusal(403, 'station_grant_expired', 'expired')
            : const Answer(200, [
                ['Station-Status', '200']
              ], 'ok'));
    final st = s.station({'config': viaProxy(), 'proxy': fake.url});
    final b = bound(st, key: '');
    await until(() => 1 == polled.length);
    final res = await b.send('http://api.test/x');
    eq(res['body'], 'ok', 'sent once more');
    eq(res['unreadable'], true, 'not JSON');
    deq(sessionsSeen(fake.calls('/v1/forward')), ['s1', 's2'], 'sessions');
    await until(() => ended(fake, 's1'));
    await until(() => 2 == polled.length && 1 == fake.cut.length);
    deq(fake.cut, ['/v1/policy/acme'], 'and its poll, while the new one holds');
  });

  attach('a lost proxy degrades R1 to direct when the envelope never arrived',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake();
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    await until(() => hasSessions(st));
    await fake.stop();

    final res = await b.send('http://api.test/x');
    eq(res['body'], 'direct', 'went direct');
    eq(b.direct.length, 1, 'once');
    eq(st.status()['mode'], 'solo', 'solo now');
    deq(proxyOf(st)['sessions'], [], 'its sessions went with it');
    deq(warns(st), ['proxy absent (lost: ECONNREFUSED); running solo'],
        'warned');
  });

  attach('a credential in the URL goes directly, with one warning (gap 1)',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake();
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    final url = 'http://api.test/x?key=' + Uri.encodeComponent(b.apikey);
    await b.send(url);
    await b.send(url);
    eq(b.direct.length, 2, 'both direct');
    eq(b.direct[0]['url'], 'http://api.test/x?key=' + VALUE, 'with the value');
    check(fake.calls('/v1/forward').isEmpty, 'the proxy never saw it');
    deq(
        warns(st),
        [
          'the credential of "acme" goes in the URL, where the proxy would'
              ' capture it (station-attach.md ' +
              SECT +
              '7); it goes directly instead'
        ],
        'one warning');
  });

  attach('an R2 placeholder in the URL fails closed, naming the gap', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: GRANT);
    final st = s.station({'config': viaProxy(), 'proxy': fake.url});
    final b = bound(st, key: '');
    final out = await b
        .send('http://api.test/x?key=' + Uri.encodeComponent(b.apikey));
    eq(codeOf(out), 'station_no_proxy', 'code');
    eq(
        (out as StationError).message,
        'station_no_proxy: the credential of "acme" goes in the URL, where the'
        ' proxy cannot place it (station-attach.md ' +
            SECT +
            '7)',
        'its message');
    eq(b.direct.length, 0, 'nothing direct');
    check(fake.calls('/v1/forward').isEmpty, 'no forward');
  });

  attach('a credential in the URL rides as Station-Credential to a proxy that carries url',
      (s) async {
    s.withToken(TOKEN);
    final value = 'sk live/1&' + E9;
    final fake = await s.fake(binding: CARRIES);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st, key: value);
    final url =
        'http://api.test/x?key=' + Uri.encodeComponent(b.apikey) + '&q=1';
    final res = await b.send(url);
    eq(res['status'], 201, 'through the proxy');
    eq(b.direct.length, 0, 'nothing went direct');

    final fwd = fake.calls('/v1/forward').first;
    eq(fwd.headers['station-credential'], 'sk%20live%2F1%26%C3%A9',
        'the value, encoded');
    eq(fwd.headers['station-redact'], 'authorization', 'redact');
    final env = envOf(fwd);
    eq(env['url'], url, 'the envelope keeps the placeholder');
    eq(env['headers']['authorization'], 'Bearer ' + value, 'the header value');
    eq(warnsWith(st, 'goes in the URL'), 0, 'no warning');
    check(!show(st.events()).contains('sk%20live'), 'no event carries it');
    check(!show(st.events()).contains(value), 'nor its text');
  });

  attach('an R2 placeholder in the URL goes to a proxy that carries url, for it to place',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: {...CARRIES, ...GRANT, 'carries': CARRIES['carries']});
    final st = s.station({'config': viaProxy(), 'proxy': fake.url});
    final b = bound(st, key: '');
    final url = 'http://api.test/x?key=' + Uri.encodeComponent(b.apikey);
    final res = await b.send(url);
    eq(res['status'], 201, 'through the proxy');
    eq(b.direct.length, 0, 'nothing direct');
    final fwd = fake.calls('/v1/forward').first;
    eq(fwd.headers['station-grant'], 'g1', 'the grant');
    eq(fwd.headers['station-credential'], null,
        'the library holds no value to send');
    eq(envOf(fwd)['url'], url, 'the placeholder');
  });

  attach('bytes go as base64 to a proxy that carries body, from any view of them',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: CARRIES);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    Future<Map> sent(Map<String, dynamic> def) async {
      final before = fake.seen.length;
      eq((await b.send('http://api.test/up', {'method': 'PUT', ...def}))['status'],
          201, 'through the proxy');
      return envOf(
          fake.seen.skip(before).firstWhere((x) => '/v1/forward' == x.path));
    }

    final bytes = await sent({
      'body': Uint8List.fromList([0, 1, 0xfe, 0xff]),
      'headers': {'content-type': 'application/octet-stream'}
    });
    deq(bytes['body'], {'base64': 'AAH+/w=='}, 'bytes');
    eq(bytes['headers']['content-type'], 'application/octet-stream', 'its type');

    final buffer = await sent({'body': Uint8List.fromList([0xff, 0xfe]).buffer});
    deq(buffer['body'], {'base64': '//4='}, 'a buffer');

    final view = await sent(
        {'body': Uint8List.fromList([9, 0xff, 0xfe, 9]).buffer.asUint8List(1, 2)});
    deq(view['body'], {'base64': '//4='}, 'a view, by its offset and length');

    final data = await sent(
        {'body': ByteData.view(Uint8List.fromList([9, 0xfe, 9]).buffer, 1, 1)});
    deq(data['body'], {'base64': '/g=='}, 'a ByteData view');

    final text = await sent({'body': utf8.encode('{"a":1}')});
    eq(text['body'], '{"a":1}', 'bytes that are UTF-8 stay text');
    eq(b.direct.length, 0, 'nothing direct');
  });

  attach('bytes go directly, with one warning, past a proxy that does not carry body (gap 2)',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake();
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    final body = Uint8List.fromList([0xff, 0xfe]);
    await b.send('http://api.test/up', {'method': 'PUT', 'body': body});
    await b.send('http://api.test/up', {'method': 'PUT', 'body': body});
    eq(b.direct.length, 2, 'both direct');
    check(identical(b.direct[0]['def']['body'], body),
        'the SDK\'s body goes as it was');
    check(fake.calls('/v1/forward').isEmpty, 'the proxy never saw it');
    eq(warnsWith(st, 'is not text'), 1, 'one warning');
  });

  attach('a stream is carried by no proxy, and goes directly', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: CARRIES);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    final body = Stream<List<int>>.fromIterable([
      [1]
    ]);
    await b.send('http://api.test/up', {'method': 'PUT', 'body': body});
    eq(b.direct.length, 1, 'direct');
    check(fake.calls('/v1/forward').isEmpty, 'no forward');
    eq(warnsWith(st, 'neither text nor bytes'), 1, 'one warning');
  });

  attach('what a forward carries follows the binding a renewal brings',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        binding: (int n) => 1 == n ? CARRIES : null,
        forward: (env, h, n) => refusal(404, 'station_no_session', 'gone'));
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    await until(() => hasSessions(st));
    final res = await b
        .send('http://api.test/x?key=' + Uri.encodeComponent(b.apikey));
    eq(res['body'], 'direct', 'went direct');
    eq(fake.calls('/v1/forward').length, 1,
        'the renewed proxy does not carry url, so the second attempt never reaches it');
    eq(b.direct.length, 1, 'once');
    eq(b.direct[0]['url'], 'http://api.test/x?key=' + VALUE, 'with the value');
    eq(warnsWith(st, 'goes in the URL'), 1, 'one warning');
  });

  attach('a status with no body gets an empty one', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        forward: (env, h, n) => const Answer(200, [
              ['Station-Status', '204']
            ]));
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    final res = await b.send('http://api.test/x', {'method': 'DELETE'});
    eq(res['status'], 204, 'status');
    eq(res['body'], null, 'no body');
  });

  attach('warm() never resolves an R2 secret in process', (s) async {
    s.withToken(null);
    final st = s.station({
      'config': viaProxy(
          r'{"acme":{"resolve":"proxy"},"acme$later":{"resolve":"proxy"}}')
    });
    bound(st);
    deq(
        await st.warm(['acme', r'acme$later']),
        {
          'warmed': [],
          'missed': ['acme', r'acme$later']
        },
        'the broker holds the hoisted value, so a local resolution would have warmed it');
  });

  attach('warm() reports an R2 instance warm once the proxy holds a grant',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: GRANT);
    final st = s.station({'config': viaProxy(), 'proxy': fake.url});
    bound(st, key: '');
    deq(await st.warm(['acme']), {
      'warmed': ['acme'],
      'missed': []
    }, 'warmed');
  });

  attach('warm() reports an R2 instance missed while its approval is pending',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: PENDING);
    final st = s.station({'config': viaProxy(), 'proxy': fake.url});
    bound(st, key: '');
    deq(await st.warm(['acme']), {
      'warmed': [],
      'missed': ['acme']
    }, 'missed');
  });

  attach('an auto-mode station reattaches once the proxy is back', (s) async {
    s.withToken(TOKEN);
    var fake = await s.fake();
    final port = fake.port;
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    await until(() => hasSessions(st));
    await fake.stop();
    await b.send('http://api.test/x');
    eq(st.status()['mode'], 'solo', 'lost');

    fake = await s.fake(port: port);
    await pause(1100);
    await b.send('http://api.test/x');
    await until(() => attached(st));
    await until(() => hasSessions(st));
    final res = await b.send('http://api.test/x');
    eq(res['status'], 201, 'through the proxy again');
    eq(b.direct.length, 2, 'only the operations before reattaching went direct');
    check(fake.calls('/v1/forward').isNotEmpty, 'the new proxy forwarded');
    eq(fake.calls('/v1/register').length, 1,
        'registered anew with the proxy that came back');
  });

  attach('a failed reprobe waits out the next backoff before probing again',
      (s) async {
    s.withToken(TOKEN);
    var fake = await s.fake();
    final port = fake.port;
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    await until(() => hasSessions(st));
    await fake.stop();
    await b.send('http://api.test/x');
    eq(st.status()['mode'], 'solo', 'lost');

    fake = await s.fake(proof: 'wrong', port: port);
    int probes() => fake.calls('/v1/health').length;
    await pause(1100);
    await b.send('http://api.test/x');
    await until(() => 1 == probes() && 'solo' == proxyOf(st)['state']);
    for (var i = 0; i < 5; i++) {
      await b.send('http://api.test/x');
    }
    await pause(100);
    eq(probes(), 1, 'the next probe waits for the doubled backoff');
    await pause(1000);
    await b.send('http://api.test/x');
    await pause(100);
    eq(probes(), 1, 'two seconds, not the one before it');
  });

  attach('require reads the token file again before each reprobe', (s) async {
    s.withToken(null);
    final fake = await s.fake();
    s.useUrl(fake.url);
    final st = s.station({'config': null, 'proxy': 'require'});
    final b = bound(st);
    eq(codeOf(await b.send('http://api.test/x')), 'station_no_proxy',
        'no token yet');

    s.putToken(utf8.encode(TOKEN + '\n'));
    await pause(1100);
    final res = await b.send('http://api.test/x');
    eq(res['status'], 201, 'through the proxy');
    eq(b.direct.length, 0, 'nothing direct');
  });

  attach('heartbeats keep an idle session inside a short TTL', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        binding: {'state': 'approved', 'resolve': 'library', 'ttlSeconds': 0.3});
    final st = s.station({'config': null, 'proxy': fake.url});
    bound(st);
    await until(() => hasSessions(st));
    int beats() => fake
        .calls('/v1/events')
        .where((x) => '' == x.body && 's1' == x.headers['station-session'])
        .length;
    await until(() => 2 <= beats(), 2000);
    // A third of the TTL apart: one a TTL would take 1.2s for four more.
    await until(() => 6 <= beats(), 1000);
  });

  attach('a program that attaches ends when its own work does', (s) async {
    final home = s.withToken(TOKEN);
    final fake = await s.fake();
    final root = Directory.current.path;
    final child = s.temp('station-exit-') + '/child.dart';
    File(child).writeAsStringSync('''
import 'dart:convert';

import '${Uri.file(root + '/lib/voxgig_station.dart')}';
import '${Uri.file(root + '/test/station.dart')}'
    show FakeClient, FakeCtx, FakeFeature, FakeUtility;

Future<void> main(List<String> args) async {
  final st = Station({'config': null, 'proxy': 'require'});
  final client = FakeClient();
  client.features.add(FakeFeature('station'));
  final utility = FakeUtility()
    ..fetcher = (dynamic f, dynamic u, dynamic d) async => 'direct';
  final ctx = FakeCtx(
      client: client,
      utility: utility,
      options: <String, dynamic>{'apikey': '$VALUE', 'feature': <String, dynamic>{}},
      config: jsonDecode(args[0]));
  featureBinding(ctx, {'station': st, 'calleropts': <String, dynamic>{}});
  final fctx = FakeCtx(client: client);
  fctx.out[r'station\$'] = {'corr': 'c1'};
  final res = await ctx.utility.fetcher(fctx, 'https://api.example.com/x', <String, dynamic>{
    'method': 'GET',
    'headers': <String, dynamic>{'authorization': 'Bearer $VALUE'}
  });
  print(res is Map ? res['status'] : res);
}
''');
    final p = await Process.start(
        Platform.resolvedExecutable,
        [
          '--packages=' + root + '/.dart_tool/package_config.json',
          child,
          jsonEncode(acmeConfig())
        ],
        environment: {'HOME': home, 'VOXGIG_STATION_URL': fake.url});
    final out = p.stdout.transform(utf8.decoder).join();
    final err = p.stderr.transform(utf8.decoder).join();
    // A heartbeat on the program's own isolate would hold it open for good.
    final code = await p.exitCode.timeout(const Duration(seconds: 60),
        onTimeout: () {
      p.kill(ProcessSignal.sigkill);
      return -1;
    });
    check(0 == code, 'it ended, with ' + code.toString() + ': ' + await err);
    eq((await out).trim(), '201', 'its operation went through the proxy');
    check(fake.calls('/v1/register').isNotEmpty, 'it held a session');
    check(
        fake.calls('/v1/events').any((x) => x.body.contains('"kind":"http"')),
        'the events it queued went before it ended');
  });

  attach(
      'a session polls its policy from the binding\'s version, and registers again once it moves',
      (s) async {
    s.withToken(TOKEN);
    final polled = <List<Object>>[];
    final approved = Completer<void>();
    final fake = await s.fake(
        binding: (int n) => {
              'state': 1 == n ? 'pending' : 'approved',
              'resolve': 'library',
              'ttlSeconds': 300,
              'version': n
            },
        policy: (instance, version, n) {
          polled.add([instance, version]);
          return 1 == n
              ? approved.future.then((_) => <String, dynamic>{'version': 2})
              : null;
        });
    final st = s.station({'config': null, 'proxy': fake.url});
    bound(st);
    await until(() => 1 == polled.length);
    deq(states(st), ['pending'], 'pending');
    approved.complete();
    await until(() => 2 == polled.length);
    deq(polled, [
      ['acme', 1],
      ['acme', 2]
    ], 'polled');
    deq(states(st), ['approved'], 'approved');
    await until(() => ended(fake, 's1'));
    deq(fake.cut, [], 'nothing cut');
    final started = DateTime.now();
    await st.close();
    final took = DateTime.now().difference(started).inMilliseconds;
    check(took < 1000, 'close took ${took}ms');
    await until(() => 1 == fake.cut.length, 1000);
    deq(fake.cut, ['/v1/policy/acme'], 'close ended the held poll');
  });

  for (final failure in [
    ['refused', <String, dynamic>{'status': 500}],
    ['cut short', <String, dynamic>{'cut': true}]
  ]) {
    final how = failure[0] as String;
    final failed = failure[1] as Map<String, dynamic>;
    attach(
        'a poll answered at the same version is held again, and one $how waits for the heartbeat',
        (s) async {
      s.withToken(TOKEN);
      final polled = <num>[];
      final fake = await s.fake(
          binding: {
            'state': 'approved',
            'resolve': 'library',
            'ttlSeconds': 300,
            'version': 4
          },
          policy: (instance, version, n) {
            polled.add(version);
            return 3 > n
                ? {'version': version}
                : 3 == n
                    ? failed
                    : null;
          });
      final st = s.station({'config': null, 'proxy': fake.url});
      bound(st);
      await until(() => 3 == polled.length);
      await pause(400);
      deq(polled, [4, 4, 4], 'nothing polls again before the heartbeat');
      eq(fake.calls('/v1/register').length, 1,
          'an unmoved version registers nothing');
      eq(st.status()['mode'], 'attached', 'a failed poll is not a lost proxy');
    });
  }

  attach('the heartbeat starts a refused poll again', (s) async {
    s.withToken(TOKEN);
    var polls = 0;
    final fake = await s.fake(
        binding: {
          'state': 'approved',
          'resolve': 'library',
          'ttlSeconds': 0.6,
          'version': 1
        },
        policy: (instance, version, n) {
          polls++;
          return {'status': 500};
        });
    final st = s.station({'config': null, 'proxy': fake.url});
    bound(st);
    await until(() => 3 <= polls, 2000);
  });

  attach('losing the proxy ends the held poll', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        binding: {
          'state': 'approved',
          'resolve': 'library',
          'ttlSeconds': 300,
          'version': 1
        },
        policy: (instance, version, n) => null,
        forward: (env, h, n) => refusal(401, 'station_token_allow', 'no'));
    final st = s.station({'config': null, 'proxy': fake.url});
    final b = bound(st);
    await until(() => fake.calls('/v1/policy/acme').isNotEmpty);
    await b.send('http://api.test/x');
    eq(st.status()['mode'], 'solo', 'lost');
    await until(() => 1 == fake.cut.length, 1000);
    deq(fake.cut, ['/v1/policy/acme'], 'the held poll is cut');
  });

  attach('a held poll keeps no program open', (s) async {
    final home = s.withToken(TOKEN);
    final fake = await s.fake(
        binding: {
          'state': 'approved',
          'resolve': 'library',
          'ttlSeconds': 300,
          'version': 1
        },
        policy: (instance, version, n) => null);
    final root = Directory.current.path;
    final child = s.temp('station-held-') + '/child.dart';
    // Bound, and kept alive by its stdin alone until the case lets it go.
    File(child).writeAsStringSync('''
import 'dart:convert';
import 'dart:io';

import '${Uri.file(root + '/lib/voxgig_station.dart')}';
import '${Uri.file(root + '/test/station.dart')}'
    show FakeClient, FakeCtx, FakeFeature, FakeUtility;

Future<void> main(List<String> args) async {
  final client = FakeClient();
  client.features.add(FakeFeature('station'));
  final ctx = FakeCtx(
      client: client,
      utility: FakeUtility(),
      options: <String, dynamic>{'apikey': '$VALUE', 'feature': <String, dynamic>{}},
      config: jsonDecode(args[0]));
  featureBinding(ctx, {
    'station': Station({'config': null, 'proxy': args[1]}),
    'calleropts': <String, dynamic>{}
  });
  await stdin.drain<void>();
}
''');
    final p = await Process.start(
        Platform.resolvedExecutable,
        [
          '--packages=' + root + '/.dart_tool/package_config.json',
          child,
          jsonEncode(acmeConfig()),
          fake.url
        ],
        environment: {'HOME': home});
    p.stdout.drain<void>();
    final err = p.stderr.transform(utf8.decoder).join();
    try {
      await until(() => fake.calls('/v1/policy/acme').isNotEmpty, 30000);
      await p.stdin.close();
      final code = await p.exitCode
          .timeout(const Duration(seconds: 5), onTimeout: () => -1);
      check(
          0 == code,
          'the program ended with its poll held, with $code' +
              (-1 == code ? '' : ': ' + await err));
    } finally {
      p.kill(ProcessSignal.sigkill);
    }
  });

  attach('a create() clone registers as the instance the proxy declares',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: GRANT);
    final config = acmeConfig();
    Station.provide(
        'acme',
        Factory(config, (Map<String, dynamic> options) {
          final client = FakeClient();
          client.features.add(FakeFeature('station'));
          final utility = FakeUtility()
            ..fetcher = (dynamic f, dynamic u, dynamic d) async =>
                answered('direct');
          final ctx = FakeCtx(
              client: client,
              utility: utility,
              options: <String, dynamic>{'feature': <String, dynamic>{}},
              config: config);
          featureBinding(ctx, featureEntry(options['feature'], 'station'));
          return CloneSdk(ctx);
        }));
    final st = s.station({
      'config': viaProxy(r'{"acme$prod":{"resolve":"proxy"}}'),
      'proxy': fake.url
    });
    final sdk = st.create(r'acme$prod') as CloneSdk;
    final res = await sdk.send('http://api.test/x');
    eq(res['status'], 201, 'through the proxy');
    eq((jsonDecode(fake.calls('/v1/register').first.body) as Map)['instance'],
        r'acme$prod', 'registered as declared');
    eq(fake.calls('/v1/forward').first.headers['station-plugin'], r'acme$prod',
        'forwarded as declared');
    deq([for (final p in st.plugins()) p['name']], [r'acme$1'], 'its own name');
  });

  attach('a malformed proof reads as absence and never throws', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(proof: 'latin1');
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => 'solo' == proxyOf(st)['state']);
    deq(warns(st), ['proxy absent (proof-of-token failed); running solo'],
        'warned');
  });

  attach('a probe whose answer stalls after its headers fails at its deadline',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(stall: ['/v1/health']);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => 'solo' == proxyOf(st)['state'], 3000);
    deq(warns(st), ['proxy absent (not found: timed out); running solo'],
        'warned');
    await until(() => fake.cut.contains('/v1/health'));
  });

  attach('a registration whose answer stalls detaches at its deadline',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(stall: ['/v1/register']);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    final res = await b.send('http://api.test/x');
    eq(res['body'], 'direct', 'an operation waits for its session no longer');
    eq(
        warns(st)[0],
        'instance "acme" is not registered with the proxy; it goes directly'
        ' instead',
        'warned');
    await until(() => 'solo' == proxyOf(st)['state'], 7000);
    check(warns(st).contains('proxy absent (lost: timed out); running solo'),
        warns(st).join(' | '));
    await until(() => fake.cut.contains('/v1/register'));
  });

  attach('an IPv6 literal reaches the proxy', (s) async {
    s.withToken(TOKEN);
    final FakeProxy fake;
    try {
      fake = await s.fake(host: InternetAddress.loopbackIPv6);
    } on SocketException catch (e) {
      throw Skip('::1 cannot bind (' + e.message + ')');
    }
    final st = s.station({'config': null, 'proxy': 'http://[::1]:${fake.port}'});
    await until(() => attached(st));
    final b = bound(st);
    eq((await b.send('http://api.test/x'))['status'], 201, 'through the proxy');
  });

  attach('an approval given after registering takes effect at the next operation',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        binding: (int n) => 1 == n ? PENDING : {...GRANT, 'grant': 'g2'});
    final st = s.station({'config': viaProxy(), 'proxy': fake.url});
    final b = bound(st, key: '');
    await until(() => hasSessions(st));
    final res = await b.send('http://api.test/x');
    eq(res['status'], 201, 'through the proxy');
    eq(fake.calls('/v1/forward').first.headers['station-grant'], 'g2',
        'the grant the approval brought');
  });

  attach('events reach the proxy in a batch while the station is open',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake();
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    eq((await b.send('http://api.test/x'))['status'], 201, 'through the proxy');
    List<Seen> batches() => [
          for (final x in fake.calls('/v1/events'))
            if (x.body.split('\n').any((l) =>
                '' != l && 'acme' == (jsonDecode(l) as Map)['plugin']))
              x
        ];
    await until(() => batches().isNotEmpty);
    eq(batches().first.headers['station-session'], 's1', 'under its session');
    check(attached(st), 'still attached');
  });

  attach('a batch the proxy answers 404 registers its session again',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(events: (int n) => 1 == n ? 404 : 200);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    eq((await b.send('http://api.test/x'))['status'], 201, 'through the proxy');
    await until(() => 2 == fake.calls('/v1/register').length);
    await until(() => hasSessions(st));
    check(0 < (proxyOf(st)['events']['dropped'] as int), 'its batch is dropped');
    eq((await b.send('http://api.test/x'))['status'], 201,
        'the next operation goes through');
    deq(sessionsSeen(fake.calls('/v1/forward')), ['s1', 's2'],
        'under the new session');
    eq(b.direct.length, 0, 'nothing goes around the proxy');
    check(attached(st), 'still attached');
  });

  attach('a grant two thirds through its life is renewed before the next forward',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        binding: (int n) =>
            {...GRANT, 'grant': 'g$n', 'grantTtlSeconds': 1.5});
    final st = s.station({'config': viaProxy(), 'proxy': fake.url});
    final b = bound(st, key: '');
    await b.send('http://api.test/x');
    await pause(1100);
    await b.send('http://api.test/y');
    final forwards = fake.calls('/v1/forward');
    deq(sessionsSeen(forwards), ['s1', 's2'],
        'the second forward goes under a new session');
    deq([for (final f in forwards) f.headers['station-grant']], ['g1', 'g2'],
        'and a renewed grant');
    eq(fake.calls('/v1/register').length, 2, 'by registering again');
  });

  attach('an answer cut short fails as a direct read would', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(cutShort: ['/v1/forward']);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    await until(() => hasSessions(st));
    final thrown = await thrownBy(() => b.send('http://api.test/x'));
    check(
        thrown is HttpException &&
            thrown.message.startsWith('Connection closed while receiving data'),
        'the error a read gives: $thrown');
    eq(st.status()['mode'], 'attached', 'the upstream answered');
    eq(b.direct.length, 0, 'nothing direct');
  });

  attach('a body sent with no type gets the one the SDK\'s fetcher gives',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(binding: CARRIES);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    Map headersOf(int at) => envOf(fake.calls('/v1/forward')[at])['headers'] as Map;

    await b.send('http://api.test/form', {'method': 'POST', 'body': 'a=1'});
    eq(envOf(fake.calls('/v1/forward')[0])['body'], 'a=1', 'the text');
    eq(headersOf(0)['content-type'], 'application/json', 'typed as JSON');

    await b.send('http://api.test/up', {
      'method': 'POST',
      'body': Uint8List.fromList([0xff, 1])
    });
    eq(headersOf(1)['content-type'], 'application/json', 'bytes too');

    await b.send('http://api.test/form', {
      'method': 'POST',
      'headers': {'Content-Type': 'text/plain'},
      'body': 'a=1'
    });
    deq(Map.fromEntries(
        headersOf(2).entries.where((e) => 'authorization' != e.key)),
        {'Content-Type': 'text/plain'}, 'the request\'s own type, as named');

    await b.send('http://api.test/x', {'method': 'POST'});
    eq(headersOf(3)['content-type'], null, 'no body, no type');
    eq(b.direct.length, 0, 'nothing direct');
  });

  attach('status names the proxy and its sessions, and close() ends them',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake();
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    bound(st);
    await until(() => hasSessions(st));
    final proxy = proxyOf(st);
    eq(proxy['url'], fake.url, 'url');
    eq(proxy['state'], 'attached', 'state');
    deq(proxy['sessions'], [
      {'instance': 'acme', 'state': 'approved', 'resolve': 'library'}
    ], 'sessions');
    await st.close();
    eq(proxyOf(st)['state'], 'closed', 'closed');
    eq(fake.calls('/v1/session').length, 1, 'the session ended');
  });

  attach('close sends the events queued behind a batch in flight', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        delay: (path, body, n) =>
            '/v1/events' == path && body.contains('/one') ? 400 : 0);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    await until(() => hasSessions(st));
    await b.send('http://api.test/one');
    await until(() => fake.postedPaths().contains('/one'));
    await b.send('http://api.test/two');
    await st.close();
    deq(fake.postedPaths(), ['/one', '/two'], 'posted');
  });

  attach('a session that registers while the link closes is ended', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        delay: (path, body, n) => '/v1/register' == path && 2 == n ? 200 : 0);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    bound(st);
    await until(() => hasSessions(st));
    bound(st, slug: 'beta');
    await until(() => 2 == fake.calls('/v1/register').length);
    await st.close();
    deq(
        [
          for (final c in fake.calls('/v1/session'))
            '${c.method} ${c.headers['station-session']}'
        ]..sort(),
        ['DELETE s1', 'DELETE s2'],
        'both sessions ended');
  });

  attach(
      'a registration that settles while the link closes posts its events,'
      ' then ends', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        delay: (path, body, n) => '/v1/register' == path && 2 == n ? 300 : 0);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    bound(st);
    await until(() => hasSessions(st));
    bound(st, slug: 'beta');
    await until(() => 2 == fake.calls('/v1/register').length);
    final started = DateTime.now();
    await st.close();
    final took = DateTime.now().difference(started).inMilliseconds;
    check(took < 1000, 'close took ${took}ms');
    final seen = fake.seen.toList();
    final under = [
      for (var i = 0; i < seen.length; i++)
        if ('s2' == seen[i].headers['station-session']) i
    ];
    final posted = under.where((i) => '/v1/events' == seen[i].path).firstOrNull;
    final ended = under.where((i) => '/v1/session' == seen[i].path).firstOrNull;
    check(null != posted && null != ended && posted < ended,
        'posted at $posted, ended at $ended');
    final queued = [
      for (final ev in st.events())
        if ('beta' == ev['plugin']) '${ev['kind']} ${ev['plugin']}'
    ];
    check(queued.contains('construct beta'), 'beta queued $queued');
    deq(
        [
          for (final line in seen[posted!].body.split('\n'))
            if ('' != line)
              '${jsonDecode(line)['kind']} ${jsonDecode(line)['plugin']}'
        ],
        queued,
        'posted under s2');
  });

  attach('an event queued while the link closes starts no flush', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        delay: (path, body, n) => '/v1/session' == path ? 600 : 0);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    await until(() => hasSessions(st));
    final closing = st.close();
    await until(() => fake.calls('/v1/session').isNotEmpty);
    await b.send('http://api.test/late');
    await closing;
    check(!fake.postedPaths().contains('/late'), 'no flush carries /late');
  });

  attach('a proxy answer with no upstream status is a lost proxy', (s) async {
    s.withToken(TOKEN);
    final fake =
        await s.fake(forward: (env, h, n) => const Answer(200, [], 'no relay'));
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    await until(() => hasSessions(st));
    final thrown = await thrownBy(() => b.send('http://api.test/x'));
    check(thrown is TransportError, 'a transport error: $thrown');
    eq('$thrown',
        'proxy lost during the operation: proxy answered 200 without an'
        ' upstream status',
        'its message');
    eq(b.direct.length, 0, 'delivered, so never sent again');
    deq(
        warns(st),
        [
          'proxy absent (lost: proxy answered 200 without an upstream status);'
              ' running solo'
        ],
        'detached');
  });

  attach('under require, a proxy lost during the operation fails it',
      (s) async {
    s.withToken(TOKEN);
    final fake =
        await s.fake(forward: (env, h, n) => const Answer(200, [], 'no relay'));
    s.useUrl(fake.url);
    final st = s.station({'config': null, 'proxy': 'require'});
    final b = bound(st);
    final out = await b.send('http://api.test/x');
    eq(codeOf(out), 'station_no_proxy', 'code');
    eq(
        (out as StationError).message,
        'station_no_proxy: the proxy was lost during the operation (proxy'
        ' answered 200 without an upstream status)',
        'its message');
    eq(b.direct.length, 0, 'nothing direct');
    eq(proxyOf(st)['state'], 'solo', 'detached');
  });

  attach('a probe that gets no answer at all fails at its deadline', (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(silent: ['/v1/health']);
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => 'solo' == proxyOf(st)['state'], 3000);
    deq(warns(st), ['proxy absent (not found: timed out); running solo'],
        'warned');
    await until(() => fake.cut.contains('/v1/health'));
  });

  attach('a registration the proxy refuses detaches, naming why', (s) async {
    s.withToken(TOKEN);
    final cases = <List<Object>>[
      [
        refusal(400, 'station_register_invalid', 'bad descriptor'),
        'station_register_invalid'
      ],
      [const Answer(500, [], 'down'), 'status 500'],
    ];
    for (final c in cases) {
      final fake = await s.fake(register: (n) => c[0] as Answer);
      final st = s.station({'config': null, 'proxy': fake.url});
      await until(() => attached(st));
      bound(st);
      await until(() => 'solo' == proxyOf(st)['state']);
      deq(warns(st), ['proxy absent (register refused: ${c[1]}); running solo'],
          '${c[1]}');
    }
  });

  attach('the event queue keeps the newest thousand, and counts what it drops',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake();
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    for (var i = 0; i < 1100; i++) {
      st.emit({
        't': i,
        'kind': 'station',
        'meta': {'note': 'n$i'}
      });
    }
    deq(proxyOf(st)['events'], {'queued': 1000, 'dropped': 100},
        'held for a session');
  });

  attach('bytes: a declared Content-Length is the count, in any case and with spaces',
      (s) async {
    final st = s.station({'config': null, 'proxy': 'off'});
    eq(st.status().containsKey('proxy'), false, 'off holds no link');
    final answers = [
      answered('{"a":1}', 201, {'content-length': '7'}),
      answered('x', 200, {'Content-Length': ' 7 '}),
      answered('x', 200, {'content-length': 'abc'}),
    ];
    var i = 0;
    final b = bound(st, inner: (dynamic f, dynamic u, dynamic d) async => answers[i++]);
    for (var n = 0; n < answers.length; n++) {
      await b.send('http://h/x');
    }
    deq(sizes(st), [
      [201, 7],
      [200, 7],
      [200, 0]
    ], 'declared, unread');
  });

  attach('bytes: live text with no Content-Length counts in UTF-8, a mock none',
      (s) async {
    final st = s.station({'config': null, 'proxy': 'off'});
    final b = bound(st,
        inner: (dynamic f, dynamic u, dynamic d) async =>
            answered('{"a":"caf' + E9 + '"}'));
    await b.send('http://h/x');
    (b.ctx.client as FakeClient).mode = 'test';
    await b.send('http://h/x');
    deq(sizes(st), [
      [200, 13],
      [200, 0]
    ], 'twelve characters, one of them two bytes; then a mock');

    final none = s.station({'config': null, 'proxy': 'off'});
    final c = bound(none,
        inner: (dynamic f, dynamic u, dynamic d) async => 'not a response');
    await c.send('http://h/x');
    deq(sizes(none), [
      [0, 0]
    ], 'an answer that is no response');
  });

  attach('bytes: through the proxy, what was read, unless the upstream declared it',
      (s) async {
    s.withToken(TOKEN);
    final fake = await s.fake(
        forward: (env, h, n) => switch (n) {
              1 => Answer(200, [
                  ['Station-Status', '200']
                ], '{"a":"caf' + E9 + '"}'),
              2 => const Answer(200, [
                  ['Station-Status', '200'],
                  ['Station-Up-Content-Length', '99']
                ], 'short'),
              _ => const Answer(200, [
                  ['Station-Status', '200']
                ], [0xff, 0xfe]),
            });
    final st = s.station({'config': null, 'proxy': fake.url});
    await until(() => attached(st));
    final b = bound(st);
    for (var i = 0; i < 3; i++) {
      await b.send('http://api.test/x');
    }
    deq(sizes(st), [
      [200, 13],
      [200, 99],
      [200, 2]
    ], 'read, then declared, then bytes whose text is longer');
  });

  attach('the digests match known answers', (s) async {
    final a = 'a';
    final digests = {
      '': 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      'abc': 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      a * 55: '9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318',
      a * 56: 'b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a',
      a * 63: '7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34',
      a * 64: 'ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb',
      a * 65: '635361c48bb9eab14198e76ea8ab7f1a41685d6ad62aa9146d301d4f17eb0ae0',
      a * 1000:
          '41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3',
    };
    digests.forEach((text, want) =>
        eq(hex(sha256(utf8.encode(text))), want, 'sha256 of ${text.length}'));

    final macs = <List<Object>>[
      [
        List.filled(20, 0x0b),
        'Hi There',
        'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7'
      ],
      [
        utf8.encode('Jefe'),
        'what do ya want for nothing?',
        '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843'
      ],
      [
        List.filled(131, 0xaa),
        'Test Using Larger Than Block-Size Key - Hash Key First',
        '60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54'
      ],
      [
        utf8.encode('k' * 64),
        'exact block key',
        'b563f92fb1a114877408fa27ee56cdc4a0b2dd30807de9559d4bff27f5a2c1fb'
      ],
      [
        utf8.encode('k' * 100),
        'long key',
        '5903eedefe0bba3f15b658715e41d71f1848739bddf19e497e968df5723dcd56'
      ],
      [
        utf8.encode('t' + E9),
        'n' + E9,
        'd5f235e5b14c8291a022e0b480a8db119da5ff14a4c172c3d383513e1db72d0e'
      ],
    ];
    for (final m in macs) {
      eq(hex(hmacSha256(m[0] as List<int>, utf8.encode(m[1] as String))), m[2],
          'hmac of ' + (m[1] as String));
    }
    eq(proof('tok-1', '0123456789abcdef'),
        '54cca52dcfe7a3e5d997c6c5e7641d793e4899ecf732afcd991b7a1ce8767ea9',
        'the proof');
    final nonces = [newNonce(), newNonce()];
    check(nonces.every(RegExp(r'^[0-9a-f]{64}$').hasMatch),
        'a nonce is 32 bytes in hex');
    check(nonces[0] != nonces[1], 'and fresh each time');
  });

  attach('where the link starts, and what counts as a base', (s) async {
    deq(opening('off', 'http://ignored', true), {'link': 'off'}, 'off');
    deq(opening('auto', null, false),
        {'link': 'solo', 'url': DEFAULT_URL, 'cause': 'not found'}, 'no token');
    deq(opening('auto', 'http://127.0.0.1:9', true),
        {'link': 'probing', 'url': 'http://127.0.0.1:9'}, 'the variable');
    deq(opening('require', '', true), {'link': 'probing', 'url': DEFAULT_URL},
        'an empty variable');
    deq(opening('http://h:1', 'http://ignored', true),
        {'link': 'probing', 'url': 'http://h:1'}, 'an explicit URL wins');
    for (final bad in ['http://', 'http:foo', 'ftp://h', 'http://user@:8299']) {
      deq(
          opening(bad, null, true),
          {
            'link': 'solo',
            'url': bad,
            'cause': 'not found: "' + bad + '" is not an http(s) URL'
          },
          bad);
    }
    eq(httpBase('http://:8299'), null, 'empty host');
    eq(httpBase('https://h')?.port, 443, 'https default port');
    eq(httpBase('http://[::1]:9/p/')?.host, '::1', 'an IPv6 host');
  });

  attach('the token file is read at each call, trimmed as javascript trims, and only as UTF-8',
      (s) async {
    final home = s.withToken(null);
    eq(readToken(), null, 'no file');
    final nel = String.fromCharCode(0x85);
    final cases = <List<Object?>>[
      [utf8.encode('  tok  '), 'tok', 'trimmed'],
      [
        utf8.encode(String.fromCharCode(0x2028) + 'tok' + String.fromCharCode(0xfeff)),
        'tok',
        'trimmed as javascript trims'
      ],
      [utf8.encode('tok' + nel), 'tok' + nel, 'javascript keeps U+0085'],
      [
        [0xff, 0x74],
        null,
        'not UTF-8'
      ],
      [utf8.encode(' \n\t'), null, 'blank'],
      [utf8.encode('a'), 'a', 'read'],
      [utf8.encode('b'), 'b', 'read again, not kept'],
    ];
    for (final c in cases) {
      s.putToken(c[0] as List<int>);
      eq(readToken(), c[1], c[2] as String);
    }
    eq(tokenPath(), home + '/.voxgig/station/token', 'under HOME');
    environmentOverride = {'USERPROFILE': home};
    eq(readToken(), 'b', 'USERPROFILE where HOME is unset');
    environmentOverride = {};
    eq(readToken(), null, 'no home at all');
  });

  attach('the app name is the nearest pubspec.yaml name within the repository, else the main script',
      (s) async {
    final top = s.temp('station-app-');
    void put(String rel, Object text) {
      final file = File(top + '/' + rel);
      file.parent.createSync(recursive: true);
      if (text is String) {
        file.writeAsStringSync(text);
      } else {
        file.writeAsBytesSync(text as List<int>);
      }
    }

    Directory(top + '/repo/.git').createSync(recursive: true);
    put('repo/pubspec.yaml', 'name: outer\nversion: 1.0.0\n');
    put('repo/a/pubspec.yaml', 'description: no name here\n');
    put('repo/a/b/pubspec.yaml', [0xff, 0xfe, 0x00]);
    Directory(top + '/repo/a/b/c').createSync(recursive: true);
    put('repo/inner/pubspec.yaml', 'name: inner\n');
    put('repo/quoted/pubspec.yaml', "name: 'quoted_app' # quoted\n");
    put('repo/commented/pubspec.yaml', 'name: commented_app # the app\n');
    put('repo/nested/pubspec.yaml', 'environment:\n  name: not_this\n');
    put('repo/empty/pubspec.yaml', "name: ''\n");
    Directory(top + '/bare/.git').createSync(recursive: true);
    Directory(top + '/bare/src').createSync(recursive: true);
    put('pubspec.yaml', 'name: beyond_the_repository\n');

    final cases = [
      ['repo/inner', '/srv/main.dart', 'inner'],
      ['repo/a/b/c', '/srv/main.dart', 'outer'],
      ['repo/quoted', '/srv/main.dart', 'quoted_app'],
      ['repo/commented', '/srv/main.dart', 'commented_app'],
      ['repo/nested', '/srv/main.dart', 'outer'],
      ['repo/empty', '/srv/main.dart', 'outer'],
      ['bare/src', '/srv/main.dart', 'main.dart'],
      ['bare/src', '/srv/bin/app/', 'app'],
      ['bare/src', '', ''],
    ];
    for (final c in cases) {
      eq(appName(top + '/' + c[0], c[1]), c[2], c[0] + ' ' + c[1]);
    }
  });

  attach('a connection error is described as node describes it', (s) async {
    final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = closed.port;
    await closed.close();
    final refused =
        await thrownBy(() => Socket.connect(InternetAddress.loopbackIPv4, port));
    eq(describe(refused), 'ECONNREFUSED', 'a refused connection: $refused');
    eq(describe(TimeoutException('slow')), 'timed out', 'a deadline');
    eq(describe(const SocketException('Failed host lookup: nowhere.invalid')),
        'ENOTFOUND', 'a lookup');
    eq(describe(const SocketException('Connection timed out')), 'timed out',
        'a timeout the system reports');
    eq(
        describe(const SocketException('odd',
            osError: OSError('the system says', 99999))),
        'the system says',
        'an errno with no name');
    eq(describe(const SocketException('odd')), 'odd', 'no errno');
    eq(
        describe(const HttpException(
            'Connection closed before full header was received')),
        'ECONNRESET',
        'closed before the head');
    eq(describe(const HttpException('Connection closed while receiving data')),
        'answer cut short', 'closed in the body');
    eq(describe(const HttpException('something else')), 'something else',
        'other');
    eq(describe('plain'), 'plain', 'anything else');
    if (Platform.isLinux) {
      eq(
          describe(const SocketException('reset',
              osError: OSError('Connection reset by peer', 104))),
          'ECONNRESET',
          'an errno by its name');
    }
  });

  attach('text keeps a byte order mark, and numbers print as javascript prints them',
      (s) async {
    final bom = String.fromCharCode(0xfeff);
    eq(utf8Text([0xef, 0xbb, 0xbf, 0x61]), bom + 'a', 'strict, the mark kept');
    eq(utf8Text([0x61, 0xff]), null, 'not UTF-8');
    eq(textOf([0xef, 0xbb, 0xbf, 0x61]), bom + 'a', 'lenient, the mark kept');
    eq(textOf([0x61, 0xff]), 'a' + String.fromCharCode(0xfffd),
        'malformed bytes replaced');
    eq(utf8Text([0xef, 0xbb, 0xbf]), bom, 'the mark alone');
    eq(textOf([0xef, 0xbb, 0x61]), String.fromCharCode(0xfffd) + 'a',
        'two bytes of a mark are no mark');
    final numbers = <List<Object>>[
      [1.0, '1'],
      [-0.0, '0'],
      [1.5, '1.5'],
      [1e20, '100000000000000000000'],
      [73786976294838206464.0, '73786976294838210000'],
      [1e21, '1e+21'],
      [7, '7'],
      [true, 'true'],
      ['x', 'x'],
    ];
    for (final n in numbers) {
      eq(jsString(n[0]), n[1], 'String(${n[0]})');
    }
    deq(
        envelopeOf('http://h/', 'get', {
          'x-d': 2.0,
          'x-l': [1.0, 'a'],
          'x-i': 3
        }, null)?['headers'],
        {
          'x-d': '2',
          'x-l': ['1', 'a'],
          'x-i': '3'
        },
        'a header number prints as javascript prints it');
  });

  attach('the real daemon forwards, captures without the credential, and ends the session',
      (s) async {
    needDaemon();
    await withDaemon(s, {
      'acme': {'capture': 'full'}
    }, (HttpRequest req) async {
      req.response.headers.set('Content-Type', 'text/plain');
      req.response.headers.add('X-Rep', 'a');
      req.response.headers.add('X-Rep', 'b');
      req.response.write('you sent ' + (req.headers.value('authorization') ?? ''));
      await req.response.close();
    }, (d) async {
      final st = s.station({'config': null, 'proxy': d.url});
      await until(() => attached(st), 5000);
      final b = bound(st, key: DAEMON_VALUE, corr: 'k9', inner: nothingDirect);
      final res = await b.send(d.api + '/echo');

      eq(res['status'], 200, 'status');
      eq(res['headers']['x-rep'], 'a, b', 'a repeated header');
      eq(res['body'], 'you sent Bearer ' + DAEMON_VALUE,
          'the API got the real value');

      final traffic = await d.wire('/v1/traffic?plugin=acme');
      eq((traffic['captures'] as List).length, 1, 'one capture');
      final cap = traffic['captures'][0];
      eq(cap['corr'], 'k9', 'corr');
      eq(cap['status'], 200, 'its status');
      eq(cap['depth'], 'full', 'Station-Redact let the daemon keep the bodies');
      check(!show(cap).contains(DAEMON_VALUE),
          'the capture never holds the value: ' + show(cap));

      check(show(await d.wire('/v1/status')).contains('acme'),
          'the session is live in the daemon\'s status');

      await st.close();
      final after = await d.wire('/v1/status');
      check(!show(after['sessions'] ?? []).contains('acme'),
          'close() ended the session');
    });
  });

  attach('the real daemon cuts short a body the API cuts short, and the station stays attached',
      (s) async {
    needDaemon();
    await withDaemon(s, {'acme': {}}, (HttpRequest req) async {
      if ('/short' == req.uri.path) {
        final sock = await req.response.detachSocket(writeHeaders: false);
        sock.write('HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{"partial":"seven');
        await sock.flush();
        sock.destroy();
        return;
      }
      if ('/gzip' == req.uri.path) {
        req.response.headers.set('Content-Encoding', 'gzip');
        req.response.write('this is not gzip');
      } else {
        req.response.write('whole');
      }
      await req.response.close();
    }, (d) async {
      final st = s.station({'config': null, 'proxy': d.url});
      await until(() => attached(st), 5000);
      final b = bound(st, key: DAEMON_VALUE, corr: 'k9', inner: nothingDirect);
      for (final path in ['/short', '/gzip']) {
        final thrown = await thrownBy(() => b.send(d.api + path));
        check(thrown is HttpException,
            'the read of $path through the proxy fails too: $thrown');
      }
      eq(st.status()['mode'], 'attached', 'a body that failed is not a lost proxy');
      eq((await b.send(d.api + '/whole'))['body'], 'whole', 'the next call reads whole');
      final caps = (await d.wire('/v1/traffic?plugin=acme'))['captures'] as List;
      eq(
          caps
              .where((c) => '${c['reason'] ?? ''}'.contains('upstream body failed'))
              .length,
          2,
          'the daemon recorded both failures: ' + show(caps));
    });
  });

  attach('the real daemon places a credential in the query and carries bytes, capturing neither',
      (s) async {
    needDaemon();
    final got = <List<int>>[];
    await withDaemon(s, {
      'acme': {'capture': 'full'}
    }, (HttpRequest req) async {
      got.add(await req.fold<List<int>>(<int>[], (a, c) => a..addAll(c)));
      req.response.headers.set('Content-Type', 'text/plain');
      req.response.write('you sent ' + req.uri.toString());
      await req.response.close();
    }, (d) async {
      final st = s.station({'config': null, 'proxy': d.url});
      await until(() => attached(st), 5000);
      final b = bound(st, key: DAEMON_VALUE, corr: 'k9', inner: nothingDirect);
      final target = d.api + '/up?key=' + Uri.encodeComponent(b.apikey);
      final res = await b.send(target, {
        'method': 'PUT',
        'body': Uint8List.fromList([0, 0xff, 0xfe, 1]),
        'headers': {'content-type': 'application/octet-stream'},
      });

      eq(res['status'], 200, 'status');
      eq(res['body'], 'you sent /up?key=' + DAEMON_VALUE,
          'the API got the value in its query');
      deq(got[0], [0, 0xff, 0xfe, 1], 'and the bytes as the SDK sent them');

      final cap = (await d.wire('/v1/traffic?plugin=acme'))['captures'][0];
      eq(cap['reqUrl'], target, 'the capture keeps the placeholder');
      eq(cap['reqBinary'], true, 'binary');
      eq(cap['reqBodyBytes'], 4, 'by its size');
      eq(cap['reqBody'], null, 'bytes are recorded by their size alone');
      eq(cap['replayable'], false, 'not replayable');
      eq(cap['resBody'], 'you sent /up?key=[redacted]', 'the echo, redacted');
      check(!show(cap).contains(DAEMON_VALUE),
          'the capture never holds the value: ' + show(cap));
    });
  });

  attach('a grant the testkit clock expires renews by re-registering, and the operation goes once more',
      (s) async {
    needDaemon();
    await withTestkit(s, {
      'station': 1,
      'profiles': {
        'default': {
          'secrets': {
            'providers': [
              {
                'kind': 'memory',
                'values': {'ACME_APIKEY': DAEMON_VALUE}
              }
            ]
          },
          'sdk': {
            'acme': {
              'resolve': 'proxy',
              'capture': 'full',
              'policy': {
                'hosts': ['api.acme.test']
              }
            }
          },
        }
      },
    }, {
      'transcript': 1,
      'exchanges': [
        for (final name in ['first', 'second'])
          {
            'name': name,
            'request': {
              'method': 'GET',
              'url': 'https://api.acme.test/item',
              'headers': {'authorization': 'Bearer ' + DAEMON_VALUE},
            },
            'response': {
              'headers': {'content-type': 'text/plain'},
              'body': name
            },
          }
      ],
    }, (k) async {
      await k.wire('/v1/approve/acme', 'POST');
      final st = s.station({'config': viaProxy(), 'proxy': k.url});
      await until(() => attached(st), 5000);
      final b = bound(st, key: '', corr: 'k9', inner: nothingDirect);
      check(!b.apikey.toString().contains(DAEMON_VALUE),
          'the application never holds the value');

      eq((await b.send('https://api.acme.test/item'))['body'], 'first', 'first');
      final before = [
        for (final x in (await k.wire('/v1/status'))['sessions'] as List)
          x['session']
      ];

      eq((await k.wire('/v1/testkit/clock', 'POST', {'advance': '16m'}))['clock'],
          '2026-01-01T00:16:00Z', 'the clock moved');
      eq((await b.send('https://api.acme.test/item'))['body'], 'second',
          'the daemon refused the expired grant, and the library renewed it and sent once more');

      final after = [
        for (final x in (await k.wire('/v1/status'))['sessions'] as List)
          x['session']
      ];
      check(after.any((x) => !before.contains(x)),
          'renewal registered a new session');
      final kit = await k.wire('/v1/testkit');
      deq([for (final x in kit['exchanges'] as List) x['used']], [true, true],
          'both exchanges used');
      eq(kit['unmatched'], 0,
          'every request the daemon sent was one the transcript expected');
      final traffic = await k.wire('/v1/traffic?plugin=acme');
      eq((traffic['captures'] as List).length, 2, 'two captures');
      check(!show(traffic).contains(DAEMON_VALUE),
          'no capture holds the value: ' + show(traffic));
    });
  });

  attach('an approval and a revocation reach a running station through its policy poll',
      (s) async {
    needDaemon();
    await withTestkit(s, {
      'station': 1,
      'profiles': {
        'default': {
          'secrets': {
            'providers': [
              {
                'kind': 'memory',
                'values': {'ACME_APIKEY': DAEMON_VALUE}
              }
            ]
          },
          'sdk': {
            'acme': {
              'resolve': 'proxy',
              'capture': 'full',
              'policy': {
                'hosts': ['api.acme.test']
              }
            }
          },
        }
      },
    }, {
      'transcript': 1,
      'exchanges': [
        {
          'name': 'item',
          'request': {
            'method': 'GET',
            'url': 'https://api.acme.test/item',
            'headers': {'authorization': 'Bearer ' + DAEMON_VALUE},
          },
          'response': {
            'headers': {'content-type': 'text/plain'},
            'body': 'item'
          },
        }
      ],
    }, (k) async {
      Future<List<dynamic>> sessions() async => [
            for (final x in (await k.wire('/v1/status'))['sessions'] as List)
              x['session']
          ];
      final st = s.station({'config': viaProxy(), 'proxy': k.url});
      final b = bound(st, key: '', corr: 'k9', inner: nothingDirect);
      await until(() => same(states(st), ['pending']), 5000);
      final pending = await sessions();

      await k.wire('/v1/approve/acme', 'POST');
      await until(() => same(states(st), ['approved']), 5000);
      await untilAsync(() async => 1 == (await sessions()).length, 5000);
      final approved = await sessions();
      check(!pending.contains(approved[0]),
          'the approval registered the instance again, before any call');

      eq((await b.send('https://api.acme.test/item'))['body'], 'item', 'item');
      deq(await sessions(), approved,
          'the call went with the grant that registration brought');

      await k.wire('/v1/grants/acme', 'DELETE');
      await untilAsync(() async {
        final now = await sessions();
        return 1 == now.length && !approved.contains(now[0]);
      }, 5000);
      deq(states(st), ['approved'],
          'a revocation ends the grant, and the instance registers again under its approval');
    });
  });
}
