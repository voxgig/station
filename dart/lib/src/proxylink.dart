// The link to the local proxy, a port of the canonical's ProxyLink in
// typescript/src/attach.ts. Dart's event loop is Node's, so the methods
// follow it one for one. The heartbeat ticks, and the long-poll waits, in
// isolates of their own: a timer or a socket here would hold the program
// open where Node unrefs it.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'attach.dart';
import 'descriptor.dart' show jsString;

// Refused before a byte left the process, so a direct send cannot repeat it.
const Set<String> UNDELIVERED = {
  'ECONNREFUSED',
  'ENOTFOUND',
  'EHOSTUNREACH',
  'ENETUNREACH',
  'EADDRNOTAVAIL',
};

class ProxySession {
  ProxySession(this.id, this.ref, this.instance, this.binding, this.at);

  final String id;
  final String ref;
  // A create() clone runs under its own ref; the proxy's config names the
  // declared instance.
  final String instance;
  final Map<String, dynamic> binding;
  final int at;
  _Poll? _poll;

  void _unfollow() {
    _poll?.stop();
    _poll = null;
  }
}

class _Known {
  _Known(this.descriptor, this.instance);

  final dynamic descriptor;
  final String instance;
}

class ProxyLink {
  ProxyLink(String proxy, this._warn, [this._app = ''])
      : _mode = 'require' == proxy ? 'require' : 'auto' {
    _token = readToken();
    final open =
        opening(proxy, environment()['VOXGIG_STATION_URL'], null != _token);
    url = 'off' == open['link'] ? '' : open['url'] as String;
    _base = httpBase(url);
    if ('off' == open['link']) {
      state = 'closed';
    } else if ('solo' == open['link']) {
      _solo(open['cause'] as String);
    } else {
      _probing = _probe();
    }
  }

  String state = 'probing';
  String cause = '';
  late final String url;
  Uri? _base;
  String? _token;
  Future<bool>? _probing;
  bool _everAttached = false;
  int _nextProbe = 0;
  int _backoff = BACKOFF_MIN;

  final Map<String, _Known> _known = {};
  final Map<String, ProxySession> _sessions = {};
  final Map<String, Future<ProxySession?>> _registering = {};

  List<String> _queue = [];
  List<String?> _queueRef = [];
  int _drops = 0;
  Future<void>? _flushing;
  bool _closing = false;
  Timer? _flushTimer;
  _Beat? _beat;
  num _beatEvery = 0;

  final String _mode;
  final void Function(String cause) _warn;
  final String _app;

  // The state route() reads; a probe that outlived its wait counts as
  // failed once settled.
  String linkState([bool settled = false]) {
    if ('closed' == state) {
      return 'solo';
    }
    return settled && 'probing' == state ? 'solo' : state;
  }

  bool isAttached() => 'attached' == state;

  // A probe that already failed answers at once.
  Future<bool> attached(int wait) {
    _maybeReprobe();
    if ('attached' == state) {
      return Future.value(true);
    }
    final probing = _probing;
    return null == probing ? Future.value(false) : _race(probing, wait, false);
  }

  void bind(String ref, dynamic descriptor, [String? instance]) {
    _known[ref] = _Known(descriptor, instance ?? ref);
    if ('attached' == state) {
      unawaited(session(ref));
    }
  }

  // A lost proxy is probed again, with backoff, without making anyone wait.
  void poke() => _maybeReprobe();

  Future<ProxySession?> session(String ref, [int wait = ATTACH_WAIT]) {
    final have = _sessions[ref];
    if (null != have) {
      return Future.value(have);
    }
    var pending = _registering[ref];
    if (null == pending) {
      pending = _register(ref);
      _registering[ref] = pending;
      pending.then((_) => _registering.remove(ref),
          onError: (Object _) => _registering.remove(ref));
    }
    return _race(pending, wait, null);
  }

  // A grant renews only by registering again (station-attach.md 3.4).
  Future<ProxySession?> renew(String ref) {
    final old = _sessions.remove(ref);
    if (null != old) {
      old._unfollow();
      unawaited(_end(old.id));
    }
    return session(ref);
  }

  bool ageing(ProxySession s) {
    final ttl = s.binding['grantTtlSeconds'];
    return ttl is num && 0 < ttl && _now() - s.at > ttl * 1000 * 2 / 3;
  }

  // One operation through POST /v1/forward. The outcome holds `response`
  // with its `status` and the `bytes` read, `refused` or `lost` with a
  // `message`, or `failed` reading a relayed body.
  Future<Map<String, dynamic>> forward(
      ProxySession s, String? corr, Map<String, dynamic> env,
      {String? grant, List<String>? redact, String? credential}) async {
    final List<int> body;
    try {
      body = utf8.encode(jsonText(env));
    } catch (e) {
      return {'failed': e};
    }
    final _Exchange ex;
    try {
      ex = await _open(
          'POST',
          '/v1/forward',
          forwardHeaders(s.id, s.instance, corr, grant, redact, credential),
          body,
          FORWARD_TIMEOUT);
    } catch (e) {
      return _unanswered(e);
    }

    if (null == rawHeader(ex.raw, 'station-status')) {
      final Uint8List got;
      try {
        got = await ex.read();
      } catch (e) {
        return _unanswered(e);
      }
      final answer = answerOf(ex.raw, got);
      if (answer.containsKey('lost')) {
        return {
          ...answer,
          'message':
              'proxy answered ${ex.status} without an upstream status',
        };
      }
      return answer;
    }

    ex.unbound();
    final answer = answerOf(ex.raw, null);
    if (answer.containsKey('refused')) {
      ex.discard();
      return answer;
    }
    final response = answer['response'] as Map<String, dynamic>;
    final status = response['status'] as int;
    final headers = _headerMap(response['headers'] as List);
    if (true == response['empty']) {
      ex.discard();
      return {
        'response': _fetched(status, headers, Uint8List(0)),
        'status': status,
        'bytes': 0,
      };
    }
    final Uint8List got;
    try {
      got = await ex.read();
    } catch (e) {
      return {'failed': e};
    }
    return {
      'response': _fetched(status, headers, got),
      'status': status,
      'bytes': got.length,
    };
  }

  // Lost after attaching (station.md 14): solo now, and probe again with
  // backoff.
  void lose(String cause) {
    if ('attached' != state) {
      return;
    }
    for (final s in _sessions.values) {
      s._unfollow();
    }
    _sessions.clear();
    _registering.clear();
    _solo(cause);
  }

  void queueEvent(dynamic ev, String? ref) {
    if ('closed' == state) {
      return;
    }
    if ('solo' == state && !reprobes(_mode, _everAttached)) {
      return;
    }
    final String line;
    try {
      line = jsonText(ev);
    } catch (_) {
      return;
    }
    _queue.add(line);
    _queueRef.add(ref);
    while (_queue.length > QUEUE_MAX) {
      _queue.removeAt(0);
      _queueRef.removeAt(0);
      _drops++;
    }
    _scheduleFlush();
  }

  Map<String, dynamic> status() {
    final sessions = [
      for (final s in _sessions.values)
        <String, dynamic>{
          'instance': s.ref,
          'state': s.binding['state'],
          'resolve': s.binding['resolve'] ?? 'library',
        }
    ]..sort((a, b) => (a['instance'] as String).compareTo(b['instance']));
    return {
      'url': url,
      'state': state,
      if ('' != cause) 'cause': cause,
      'sessions': sessions,
      'events': {'queued': _queue.length, 'dropped': _drops},
    };
  }

  Future<void> close() async {
    if ('closed' == state) {
      return;
    }
    final was = state;
    _closing = true;
    _stopTimers();
    for (final s in _sessions.values) {
      s._unfollow();
    }
    if ('attached' == was) {
      Future<bool> work() async {
        await _flush();
        // A registration still in flight ends its own session.
        await Future.wait([
          for (final s in _sessions.values) _end(s.id),
          ..._registering.values,
        ]);
        return true;
      }

      await _race(work(), CLOSE_WAIT, false);
    }
    state = 'closed';
    _sessions.clear();
  }

  void _solo(String cause) {
    state = 'solo';
    this.cause = cause;
    _stopTimers();
    if (reprobes(_mode, _everAttached)) {
      _nextProbe = _now() + _backoff;
      _backoff = nextBackoff(_backoff);
    }
    _warn(cause);
  }

  void _maybeReprobe() {
    if ('solo' != state || null == _base) {
      return;
    }
    if (!reprobes(_mode, _everAttached) || _now() < _nextProbe) {
      return;
    }
    // A proxy started since the last probe may have written the token, or a
    // new one.
    _token = readToken();
    if (null == _token) {
      _failed('not found');
      return;
    }
    state = 'probing';
    _probing = _probe();
  }

  // Nothing the far end sends may fail this: nobody awaits it under auto.
  Future<bool> _probe() => _probeOnce()
      .catchError((Object e) => _failed('not found: ' + describe(e)));

  Future<bool> _probeOnce() async {
    final token = _token!;
    final nonce = newNonce();
    final ask = probeRequest(token, nonce);
    final _Exchange ex;
    final Uint8List body;
    try {
      ex = await _open(ask['method'] as String, ask['path'] as String,
          ask['headers'] as Map<String, String>, null, PROBE_TIMEOUT);
      body = await ex.read();
    } catch (e) {
      final none = verdict(token, nonce, null)['cause'] as String;
      final code = describe(e);
      return _failed(UNDELIVERED.contains(code) ? none : none + ': ' + code);
    }
    final answer = verdict(token, nonce, {
      'status': ex.status,
      'proof': rawHeader(ex.raw, 'station-proof'),
      'body': textOf(body),
    });
    if ('solo' == answer['link']) {
      return _failed(answer['cause'] as String);
    }
    if ('closed' == state) {
      return false;
    }
    state = 'attached';
    cause = '';
    _everAttached = true;
    _backoff = BACKOFF_MIN;
    for (final ref in _known.keys.toList()) {
      unawaited(session(ref));
    }
    _startBeat();
    _scheduleFlush();
    return true;
  }

  bool _failed(String cause) {
    if ('closed' != state) {
      _solo(cause);
    }
    return false;
  }

  Future<ProxySession?> _register(String ref) async {
    if ('attached' != state) {
      final probing = _probing;
      if (null == probing || !(await probing)) {
        return null;
      }
    }
    final known = _known[ref];
    if (null == known) {
      return null;
    }
    final List<int> body;
    try {
      body = utf8.encode(jsonText({
        'descriptor': known.descriptor,
        'process': {'pid': pid, 'lang': 'dart', 'app': _app},
        'instance': known.instance,
      }));
    } catch (_) {
      return null;
    }
    final _Exchange ex;
    final String text;
    try {
      ex = await _open('POST', '/v1/register',
          {'content-type': 'application/json'}, body, CALL_TIMEOUT);
      text = textOf(await ex.read());
    } catch (e) {
      lose('lost: ' + describe(e));
      return null;
    }
    dynamic parsed;
    try {
      parsed = jsonDecode(text);
    } catch (_) {
      parsed = null;
    }
    final id = parsed is Map ? parsed['session'] : null;
    if (200 != ex.status || id is! String) {
      final err = wireError(text);
      lose('register refused: ' + (err?['code'] ?? 'status ${ex.status}'));
      return null;
    }
    final binding = (parsed as Map)['binding'];
    final s = ProxySession(
        id,
        ref,
        known.instance,
        binding is Map
            ? Map<String, dynamic>.from(binding)
            : <String, dynamic>{},
        _now());
    if ('attached' != state || _closing) {
      if ('attached' == state) await _postOwn(ref, s.id);
      await _end(s.id);
      return null;
    }
    _sessions[ref] = s;
    _startBeat();
    _scheduleFlush();
    _follow(s);
    return s;
  }

  // Held open while the session lives: a version that moves registers the
  // instance again, and a poll that fails waits for the next heartbeat.
  void _follow(ProxySession s) {
    final version = s.binding['version'];
    if (_closing ||
        'attached' != state ||
        null != s._poll ||
        version is! num ||
        !identical(s, _sessions[s.ref])) {
      return;
    }
    late final _Poll poll;
    poll = _Poll(
        _base!,
        _token ?? '',
        '/v1/policy/' +
            Uri.encodeComponent(s.instance) +
            '?version=' +
            jsString(version), (num? answered) {
      if (identical(poll, s._poll)) {
        s._poll = null;
      }
      if (null == answered || _closing || !identical(s, _sessions[s.ref])) {
        return;
      }
      if (answered != version) {
        unawaited(renew(s.ref));
      } else {
        _follow(s);
      }
    });
    s._poll = poll;
  }

  // The events that waited for this instance's session, which a close ends at once.
  Future<void> _postOwn(String ref, String id) async {
    final lines = <String>[];
    final keep = <String>[];
    final keepRef = <String?>[];
    for (var i = 0; i < _queue.length; i++) {
      if (ref == _queueRef[i]) {
        lines.add(_queue[i]);
      } else {
        keep.add(_queue[i]);
        keepRef.add(_queueRef[i]);
      }
    }
    _queue = keep;
    _queueRef = keepRef;
    if (lines.isNotEmpty) await _post(id, lines);
  }

  Future<void> _end(String id) async {
    try {
      final ex = await _open('DELETE', '/v1/session',
          {'station-session': id}, null, CLOSE_WAIT);
      ex.discard();
    } catch (_) {
      // The session lapses on its own TTL.
    }
  }

  void _scheduleFlush() {
    if (_closing ||
        null != _flushTimer ||
        'attached' != state ||
        _queue.isEmpty) {
      return;
    }
    _flushTimer = Timer(const Duration(milliseconds: FLUSH_DELAY), () {
      _flushTimer = null;
      unawaited(_flush());
    });
  }

  Future<void> _flush() async {
    // What was queued behind a batch in flight goes once that batch settles.
    while (null != _flushing) {
      await _flushing;
    }
    final work = _sendQueued().whenComplete(() => _flushing = null);
    _flushing = work;
    return work;
  }

  Future<void> _sendQueued() async {
    if ('attached' != state || _sessions.isEmpty) {
      return;
    }
    final any = _sessions.values.first;
    final batches = <String, List<String>>{};
    final keep = <String>[];
    final keepRef = <String?>[];
    for (var i = 0; i < _queue.length; i++) {
      final ref = _queueRef[i];
      final s = null == ref
          ? any
          : _sessions[ref] ?? (_known.containsKey(ref) ? null : any);
      if (null == s) {
        keep.add(_queue[i]);
        keepRef.add(ref);
        continue;
      }
      (batches[s.id] ??= <String>[]).add(_queue[i]);
    }
    _queue = keep;
    _queueRef = keepRef;
    await Future.wait(
        [for (final batch in batches.entries) _post(batch.key, batch.value)]);
  }

  Future<void> _post(String id, List<String> lines) async {
    try {
      final ex = await _open(
          'POST',
          '/v1/events',
          {'station-session': id, 'content-type': 'application/x-ndjson'},
          utf8.encode(lines.isEmpty ? '' : lines.join('\n') + '\n'),
          CALL_TIMEOUT);
      ex.discard();
      if (404 == ex.status) {
        for (final held in _sessions.entries.toList()) {
          if (held.value.id == id) {
            _sessions.remove(held.key);
            held.value._unfollow();
            unawaited(session(held.key));
          }
        }
      }
      if (200 != ex.status) {
        _drops += lines.length;
      }
    } catch (_) {
      _drops += lines.length;
    }
  }

  // Every third of the shortest session TTL, so none lapses while idle.
  void _startBeat() {
    if ('attached' != state) {
      return;
    }
    num every = 60000;
    for (final s in _sessions.values) {
      final ttl = s.binding['ttlSeconds'];
      if (ttl is num && 0 < ttl) {
        every = min(every, ttl * 1000 / 3);
      }
    }
    final beat = _beat;
    if (null != beat) {
      if (every >= _beatEvery) {
        return;
      }
      beat.stop();
    }
    _beatEvery = every;
    _beat = _Beat(every, () => unawaited(_beatOnce()));
  }

  Future<void> _beatOnce() async {
    for (final s in _sessions.values) {
      _follow(s);
    }
    await _flush();
    await Future.wait(
        [for (final s in _sessions.values.toList()) _post(s.id, const [])]);
  }

  void _stopTimers() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _beat?.stop();
    _beat = null;
  }

  Future<_Exchange> _open(String method, String path,
          Map<String, String> headers, List<int>? body, int timeout) =>
      _Exchange(timeout)
          .open(_base!, _token ?? '', method, path, headers, body);
}

// One request on a client of its own, so the deadline covers the connect.
class _Exchange {
  _Exchange(int timeout)
      : _client = HttpClient()
          ..autoUncompress = false
          ..userAgent = null
          ..connectionTimeout = Duration(milliseconds: timeout) {
    _deadline = Timer(Duration(milliseconds: timeout), () {
      expired = true;
      _client.close(force: true);
    });
  }

  final HttpClient _client;
  late final Timer _deadline;
  HttpClientResponse? res;
  bool expired = false;
  int status = 0;
  List<String> raw = const [];

  void check() {
    if (expired) {
      throw TimeoutException('timed out');
    }
  }

  Future<_Exchange> open(Uri base, String token, String method, String path,
      Map<String, String> headers, List<int>? body) async {
    try {
      final prefix = base.path.replaceFirst(RegExp(r'/+$'), '');
      final req =
          await _client.openUrl(method, Uri.parse(base.origin + prefix + path));
      check();
      req.persistentConnection = false;
      req.followRedirects = false;
      wireHeaders(token, path, headers).forEach((name, value) =>
          req.headers.set(name, value, preserveHeaderCase: true));
      req.headers.removeAll(HttpHeaders.acceptEncodingHeader);
      if (null != body) {
        req.contentLength = body.length;
        req.add(body);
      }
      final res = await req.close();
      check();
      final raw = <String>[];
      res.headers.forEach((name, values) {
        for (final value in values) {
          raw
            ..add(name)
            ..add(value);
        }
      });
      this
        ..res = res
        ..status = res.statusCode
        ..raw = raw;
      return this;
    } catch (e) {
      end();
      throw expired ? TimeoutException('timed out') : e;
    }
  }

  // A relayed body may outlast the deadline; the proxy's own may not.
  void unbound() => _deadline.cancel();

  Future<Uint8List> read() async {
    final body = BytesBuilder(copy: false);
    try {
      await for (final chunk in res!) {
        body.add(chunk);
      }
      return body.takeBytes();
    } catch (e) {
      throw expired ? TimeoutException('timed out') : e;
    } finally {
      end();
    }
  }

  void discard() {
    read().then((_) {}, onError: (Object _) {});
  }

  void end() {
    _deadline.cancel();
    _client.close(force: true);
  }
}

// The long-poll, in an isolate whose port leaves this one free to end. A
// killed isolate keeps its socket open, so a stop asks the poll to close it.
class _Poll {
  _Poll(Uri base, String token, String path, void Function(num?) answered) {
    _port = RawReceivePort((Object? message) {
      if (message is SendPort) {
        _halt = message;
        if (_stopped) {
          stop();
        }
        return;
      }
      _port.close();
      if (!_stopped) {
        answered(message is num ? message : null);
      }
    })
      ..keepIsolateAlive = false;
    Isolate.spawn(_poller, <Object>[_port.sendPort, base, token, path]).then(
        (_) {}, onError: (Object _) {
      _port.close();
      if (!_stopped) {
        answered(null);
      }
    });
  }

  late final RawReceivePort _port;
  SendPort? _halt;
  bool _stopped = false;

  void stop() {
    _stopped = true;
    final halt = _halt;
    if (null != halt) {
      halt.send(null);
      _port.close();
    }
  }
}

// What a poll answers goes back as its version, or null for none, after the
// port that ends it at once.
Future<void> _poller(List<Object> args) async {
  final out = args[0] as SendPort;
  final ex = _Exchange(POLL_TIMEOUT);
  final halt = RawReceivePort((Object? _) => ex.end());
  out.send(halt.sendPort);
  Object? version;
  try {
    await ex.open(args[1] as Uri, args[2] as String, 'GET', args[3] as String,
        const <String, String>{}, null);
    final text = textOf(await ex.read());
    if (200 == ex.status) {
      final answer = jsonDecode(text);
      version = answer is Map ? answer['version'] : null;
    }
  } catch (_) {
    // Followed again at the next heartbeat.
  } finally {
    ex.end();
    halt.close();
  }
  out.send(version is num ? version : null);
}

// The heartbeat's clock, in an isolate whose port leaves this one free to
// end.
class _Beat {
  _Beat(num every, void Function() tick) {
    _port = RawReceivePort((_) => tick())..keepIsolateAlive = false;
    Isolate.spawn(_ticker, <Object>[_port.sendPort, max(1000, (every * 1000).round())])
        .then((isolate) {
      if (_stopped) {
        isolate.kill(priority: Isolate.immediate);
      } else {
        _isolate = isolate;
      }
    }, onError: (Object _) {});
  }

  late final RawReceivePort _port;
  Isolate? _isolate;
  bool _stopped = false;

  void stop() {
    _stopped = true;
    _port.close();
    _isolate?.kill(priority: Isolate.immediate);
  }
}

void _ticker(List<Object> args) {
  final out = args[0] as SendPort;
  Timer.periodic(
      Duration(microseconds: args[1] as int), (_) => out.send(null));
}

// Node's name for a socket error where it has one, as the canonical gives.
String describe(Object? e) {
  if (e is TimeoutException) {
    return 'timed out';
  }
  if (e is SocketException) {
    if (e.message.startsWith('Failed host lookup')) {
      return 'ENOTFOUND';
    }
    final os = e.osError;
    final name = _errnoNames[os?.errorCode];
    if (null != name) {
      return name;
    }
    if (e.message.contains('timed out')) {
      return 'timed out';
    }
    return null != os && '' != os.message ? os.message : e.message;
  }
  if (e is HttpException) {
    if (e.message.startsWith('Connection closed before full header')) {
      return 'ECONNRESET';
    }
    if (e.message.startsWith('Connection closed while receiving data')) {
      return 'answer cut short';
    }
    return e.message;
  }
  return '$e';
}

final Map<int, String> _errnoNames = Platform.isWindows
    ? const {
        10061: 'ECONNREFUSED',
        10054: 'ECONNRESET',
        10065: 'EHOSTUNREACH',
        10051: 'ENETUNREACH',
        10049: 'EADDRNOTAVAIL',
        10060: 'ETIMEDOUT',
      }
    : Platform.isMacOS || Platform.isIOS
        ? const {
            61: 'ECONNREFUSED',
            54: 'ECONNRESET',
            65: 'EHOSTUNREACH',
            51: 'ENETUNREACH',
            49: 'EADDRNOTAVAIL',
            32: 'EPIPE',
            60: 'ETIMEDOUT',
          }
        : const {
            111: 'ECONNREFUSED',
            104: 'ECONNRESET',
            113: 'EHOSTUNREACH',
            101: 'ENETUNREACH',
            99: 'EADDRNOTAVAIL',
            32: 'EPIPE',
            110: 'ETIMEDOUT',
          };

Map<String, dynamic> _unanswered(Object e) {
  final code = describe(e);
  return {
    'lost': {'delivered': !UNDELIVERED.contains(code)},
    'message': code,
  };
}

Future<T> _race<T>(Future<T> work, int wait, T otherwise) {
  final done = Completer<T>();
  final timer = Timer(Duration(milliseconds: wait), () {
    if (!done.isCompleted) {
      done.complete(otherwise);
    }
  });
  work.then((value) {
    timer.cancel();
    if (!done.isCompleted) {
      done.complete(value);
    }
  }, onError: (Object _) {
    timer.cancel();
    if (!done.isCompleted) {
      done.complete(otherwise);
    }
  });
  return done.future;
}

int _now() => DateTime.now().millisecondsSinceEpoch;

Map<String, dynamic> _headerMap(List pairs) {
  final out = <String, dynamic>{};
  for (final pair in pairs) {
    final name = pair[0] as String;
    final value = pair[1] as String;
    final had = out[name];
    out[name] = null == had ? value : '$had, $value';
  }
  return out;
}

// The answer as the SDK's own fetcher shapes one it read whole.
Map<String, dynamic> _fetched(
    int status, Map<String, dynamic> headers, Uint8List raw) {
  final text = utf8.decode(raw, allowMalformed: true);
  dynamic parsed;
  var unreadable = false;
  if ('' != text.trim()) {
    try {
      parsed = jsonDecode(text);
    } catch (_) {
      unreadable = true;
    }
  }
  return {
    'status': status,
    'statusText': '',
    'headers': headers,
    'body': '' == text ? null : text,
    'json': () => parsed,
    'unreadable': unreadable,
  };
}
