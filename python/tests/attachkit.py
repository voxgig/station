# station-attach.md 8: a fake proxy that speaks the wire and records what
# it is sent, so each test can read the wire back, and an SDK in miniature
# bound to the station by the carried adapter. go/attach_test.go is the
# suite these helpers port.

import hashlib
import hmac
import json
import os
import select
import shutil
import socket
import socketserver
import sys
import tempfile
import threading
import time
import types
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlsplit

import isolate  # noqa: F401

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_HERE, '..'))

try:
    import voxgig_sekreto  # noqa: F401
except ImportError:
    for name in ('plugin', 'sekreto'):
        for cand in (os.environ.get(name.upper() + '_HOME'),
                     os.path.join(_HERE, '..', '..', '..', name),
                     os.path.join(_HERE, '..', '..', '..', '..', name),
                     '/workspace/' + name, '/home/user/' + name):
            if cand and os.path.isdir(os.path.join(cand, 'python')):
                sys.path.insert(0, os.path.abspath(os.path.join(cand, 'python')))
                break

from voxgig_station import (  # noqa: E402
    Station,
    StationError,
    adapter_feature,
    placeholder_for,
)

ATTACH_TOKEN = 'token-attach-5f1e2d3c4b5a6978'
ATTACH_VALUE = 'sk_live_attach_1'

VIA_PROXY = {'acme': {'resolve': 'proxy'}}


def hmac_hex(key, text):
    return hmac.new(key.encode('utf-8'), text.encode('utf-8'),
                    hashlib.sha256).hexdigest()


def wire_failure(code, message):
    return {'error': {'code': code, 'message': message}}


def write_token(home, token=ATTACH_TOKEN):
    folder = os.path.join(home, '.voxgig', 'station')
    os.makedirs(folder, mode=0o700, exist_ok=True)
    with open(os.path.join(folder, 'token'), 'w', encoding='utf-8') as handle:
        handle.write(token + '\n')


class Seen:
    def __init__(self, method, path, pairs, body):
        self.method = method
        self.path = path
        self.pairs = pairs
        self.body = body

    def get(self, name):
        values = self.values(name)
        return values[0] if values else None

    def values(self, name):
        return [v for k, v in self.pairs if name.lower() == k.lower()]


def _shut(conn):
    try:
        conn.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass


class LoopbackServer(ThreadingHTTPServer):
    def server_bind(self):
        # Named without a reverse lookup of the loopback address.
        socketserver.TCPServer.server_bind(self)
        self.server_name = '127.0.0.1'
        self.server_port = self.server_address[1]


class _Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def setup(self):
        super().setup()
        self.server.fake._track(self.connection, True)

    def finish(self):
        try:
            super().finish()
        finally:
            self.server.fake._track(self.connection, False)

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.fake._handle(self)

    do_POST = do_PUT = do_DELETE = do_GET


class FakeProxy:
    """proof is good (the default), none, wrong or latin1. stall names paths
    answered with headers and a body that never ends; trickle, paths whose
    body comes a byte at a time, each sooner than a socket timeout; hold,
    forwards counted from 1 that are never answered; closes, an answer that
    closes its connection; delay, the milliseconds to wait before answering
    a request, given its path, its body and its count on that path from 1,
    a wait a stop cuts short; policy, a long-poll's answer, given its
    instance, the version it holds from and its count from 1: a version, a
    status, a cut, or None, which holds it until it is cut; raw, what goes
    out for the JSON an answer would have been, given its path."""

    def __init__(self, proof='good', binding=None, forward=None, stall=(),
                 trickle=(), hold=(), closes=False, delay=None, policy=None,
                 raw=None, port=0):
        self.proof = proof
        self.binding = binding
        self.forward = forward
        self.stall = tuple(stall)
        self.trickle = tuple(trickle)
        self.hold = tuple(hold)
        self.closes = closes
        self.delay = delay
        self.policy = policy
        self.raw = raw
        self._polls = 0
        self._counts = {}
        self._stopping = threading.Event()
        self._mu = threading.Lock()
        self._seen = []
        self._cut = []
        self._sessions = 0
        self._forwards = 0
        self._conns = set()
        self._released = threading.Event()
        self._stopped = False
        self.server = LoopbackServer(('127.0.0.1', port), _Handler)
        self.server.fake = self
        self.port = self.server.server_address[1]
        self.url = 'http://127.0.0.1:' + str(self.port)
        threading.Thread(target=self.server.serve_forever,
                         kwargs={'poll_interval': 0.05}, daemon=True).start()

    def stop(self):
        with self._mu:
            if self._stopped:
                return
            self._stopped = True
            conns = list(self._conns)
        self._stopping.set()
        self._released.set()
        self.server.shutdown()
        for conn in conns:
            _shut(conn)
        self.server.server_close()

    def release(self):
        """The held forwards end, unanswered."""
        self._released.set()

    def calls(self, path):
        with self._mu:
            return [c for c in self._seen if path == c.path]

    def all(self):
        with self._mu:
            return list(self._seen)

    def posted_paths(self):
        """The paths of the http events posted to /v1/events, in the order
        posted."""
        out = []
        for call in self.calls('/v1/events'):
            for line in call.body.split('\n'):
                if line:
                    ev = json.loads(line)
                    if 'http' == ev.get('kind'):
                        out.append(ev['http']['path'])
        return out

    def was_cut(self, path):
        with self._mu:
            return path in self._cut

    def cuts(self):
        with self._mu:
            return list(self._cut)

    def open_connections(self):
        with self._mu:
            return len(self._conns)

    def _track(self, conn, live):
        with self._mu:
            if not live:
                self._conns.discard(conn)
                return
            self._conns.add(conn)
            stopped = self._stopped
        if stopped:
            _shut(conn)

    def _gone(self, req):
        # The client hangs up, or stop() does it for them.
        try:
            req.connection.settimeout(None)
            while req.connection.recv(4096):
                pass
        except OSError:
            pass
        req.close_connection = True

    def _send(self, req, status, pairs, data):
        req.send_response(status)
        for name, value in pairs:
            req.send_header(name, value)
        req.send_header('Content-Length', str(len(data)))
        if self.closes:
            req.send_header('Connection', 'close')
            req.close_connection = True
        req.end_headers()
        path = urlsplit(req.path).path
        if path in self.stall:
            req.wfile.write(data[:4])
            req.wfile.flush()
            self._gone(req)
        elif path in self.trickle:
            if self._dribbled(req, data):
                return
        else:
            req.wfile.write(data)
            return
        with self._mu:
            self._cut.append(path)

    def _dribbled(self, req, data):
        # Whether every byte went before the client hung up.
        for at in range(len(data)):
            try:
                req.wfile.write(data[at:at + 1])
                req.wfile.flush()
                ready, _, _ = select.select([req.connection], [], [], 0.3)
                if ready and not req.connection.recv(4096):
                    break
            except OSError:
                break
        else:
            return True
        req.close_connection = True
        return False

    def _handle(self, req):
        length = int(req.headers.get('Content-Length') or 0)
        raw = req.rfile.read(length) if 0 < length else b''
        parts = urlsplit(req.path)
        path = parts.path
        with self._mu:
            self._seen.append(Seen(req.command, path, list(req.headers.items()),
                                   raw.decode('utf-8', 'replace')))
            self._counts[path] = self._counts.get(path, 0) + 1
            n = self._counts[path]
        ms = 0 if self.delay is None else self.delay(
            path, raw.decode('utf-8', 'replace'), n)
        if 0 < ms and self._stopping.wait(ms / 1000):
            req.close_connection = True
            return

        def answer(status, value, extra=()):
            text = json.dumps(value, separators=(',', ':'))
            if self.raw is not None:
                text = self.raw(path, text)
            pairs = [('Content-Type', 'application/json')] + list(extra)
            self._send(req, status, pairs, text.encode('utf-8'))

        if '/v1/health' == path:
            nonce = (parse_qs(parts.query).get('nonce') or [''])[0]
            extra = []
            if 'latin1' == self.proof:
                # What a server writing UTF-8 into a header sends.
                extra.append(('Station-Proof',
                              ('é' * 64).encode('utf-8').decode('latin-1')))
            elif 'wrong' == self.proof:
                extra.append(('Station-Proof', hmac_hex('not-the-token', nonce)))
            elif 'none' != self.proof:
                extra.append(('Station-Proof', hmac_hex(ATTACH_TOKEN, nonce)))
            answer(200, {'ok': True, 'protocol': 1}, extra)
            return
        if 'Bearer ' + ATTACH_TOKEN != req.headers.get('Authorization') or \
                '1' != req.headers.get('Station-Protocol'):
            answer(401, wire_failure('station_token_allow', 'no'))
            return

        if '/v1/register' == path:
            with self._mu:
                self._sessions += 1
                n = self._sessions
            binding = {'state': 'approved', 'resolve': 'library', 'ttlSeconds': 300}
            if self.binding is not None:
                binding = self.binding(n)
            answer(200, {'session': 's' + str(n), 'binding': binding})
        elif '/v1/events' == path:
            lines = [one for one in raw.decode('utf-8', 'replace').split('\n') if one]
            answer(200, {'accepted': len(lines)})
        elif '/v1/session' == path:
            answer(200, {'ok': True, 'removed': True})
        elif '/v1/forward' == path:
            self._forward(req, raw)
        elif path.startswith('/v1/policy/'):
            self._policy(req, path, parts.query, answer)
        else:
            answer(404, wire_failure('station_no_route', path))

    def _policy(self, req, path, query, answer):
        instance = unquote(path[len('/v1/policy/'):])
        version = json.loads((parse_qs(query).get('version') or ['null'])[0])
        with self._mu:
            self._polls += 1
            n = self._polls
        got = None if self.policy is None else self.policy(instance, version, n)
        if got is None:
            self._gone(req)
            with self._mu:
                self._cut.append(path)
        elif got.get('cut'):
            _shut(req.connection)
            req.close_connection = True
        elif 'status' in got:
            answer(got['status'], wire_failure('station_no_route', 'no'))
        else:
            answer(200, {'ref': instance, 'version': got['version'],
                         'state': 'approved'})

    def _forward(self, req, raw):
        with self._mu:
            self._forwards += 1
            n = self._forwards
        if n in self.hold:
            self._released.wait(30)
            _shut(req.connection)
            req.close_connection = True
            return
        try:
            env = json.loads(raw.decode('utf-8'))
        except ValueError:
            env = {}
        status, pairs = 200, [
            ('Station-Status', '201'), ('Station-Up-Content-Type', 'application/json'),
            ('Station-Up-X-Rep', 'a'), ('Station-Up-X-Rep', 'b')]
        body = json.dumps({'echo': env.get('url')}, separators=(',', ':'))
        if self.forward is not None:
            status, pairs, body = self.forward(env, req.headers, n)
        self._send(req, status, pairs,
                   body.encode('utf-8') if isinstance(body, str) else body)


# --- the library side ---

def sdk_config(slug):
    return {
        'main': {'name': slug.capitalize(), 'slug': slug, 'version': '0.0.1',
                 'target': 'py'},
        'feature': {},
        'options': {'base': 'http://api.test', 'auth': {'prefix': 'Bearer'},
                    'entity': {}},
        'entity': {},
    }


class FakeClient:
    def __init__(self, mode='live'):
        self.mode = mode
        self.features = []


class FakeUtility:
    def __init__(self, fetcher):
        self.fetcher = fetcher


class FakeCtx:
    def __init__(self, client, utility, options, config):
        self.client = client
        self.utility = utility
        self.options = options
        self.config = config
        self.op = None
        self.entity = None
        self.result = None


class Harness:
    """One SDK bound to the station as the carried adapter binds it, sending
    as the SDK's pipeline does: the placeholder in its auth header, as
    station's construction plants it."""

    def __init__(self, st, slug, fetcher):
        self.client = FakeClient()
        self.utility = FakeUtility(fetcher)
        self.options = {'apikey': placeholder_for(slug)}
        self.ctx = FakeCtx(self.client, self.utility, self.options,
                           sdk_config(slug))
        self.adapter = adapter_feature(st, None)
        self.client.features.append(self.adapter)
        self.adapter.init(self.ctx, {'active': True})

    def op(self):
        """An operation's context, as the pipeline hands it to a hook and to
        the transport."""
        return types.SimpleNamespace(client=self.client, point=None, op=None,
                                     entity=None, result=None)

    def begin(self, opctx):
        self.adapter.PrePoint(opctx)

    def done(self, opctx, entity, op):
        opctx.op = types.SimpleNamespace(entity=entity, name=op)
        opctx.result = types.SimpleNamespace(ok=True, err=None)
        self.adapter.PreDone(opctx)

    def fetch(self, fullurl, fetchdef, opctx=None):
        return self.utility.fetcher(self.op() if opctx is None else opctx,
                                    fullurl, fetchdef)

    def send(self, fullurl, extra=None, opctx=None):
        headers = {'authorization': 'Bearer ' + self.options['apikey']}
        fetchdef = {'method': 'GET'}
        for key, value in (extra or {}).items():
            if 'headers' == key:
                headers.update(value)
            else:
                fetchdef[key] = value
        fetchdef['headers'] = headers
        return self.fetch(fullurl, fetchdef, opctx)


def bound_acme(st):
    """acme bound to the station; what goes around the proxy answers
    "direct"."""
    return bound_named(st, 'acme')


def bound_named(st, slug):
    direct = []

    def base(fctx, fullurl, fetchdef):
        direct.append({'url': fullurl, 'def': fetchdef})
        return {'status': 200, 'statusText': 'OK', 'headers': {},
                'json': lambda: None, 'body': 'direct'}, None
    return Harness(st, slug, base), direct


def body_text(res):
    body = res.get('body')
    if isinstance(body, str):
        return body
    if not callable(getattr(body, 'read', None)):
        raise AssertionError('body: ' + type(body).__name__)
    out = b''
    while True:
        data = body.read(65536)
        if not data:
            break
        out += data
    body.close()
    return out.decode('utf-8')


def warns(st):
    return [e['meta']['warn'] for e in st.events()
            if 'station' == e['kind'] and isinstance(
                (e.get('meta') or {}).get('warn'), str)]


def warns_with(st, part):
    return len([w for w in warns(st) if part in w])


def http_events(st):
    return [e for e in st.events() if 'http' == e['kind']]


def env_of(call):
    return json.loads(call.body)


def events_hold(st, text):
    return text in json.dumps(st.events())


def carries_binding():
    return {'state': 'approved', 'resolve': 'library', 'ttlSeconds': 300,
            'carries': ['body', 'url']}


def always(binding):
    return lambda n: binding


def attached_of(st):
    return lambda: 'attached' == st.status()['mode']


def solo_of(st):
    return lambda: 'solo' == st.status()['proxy']['state']


def sessions_of(st):
    return lambda: 0 < len(st.status()['proxy']['sessions'])


class AttachCase(unittest.TestCase):

    def set_env(self, name, value):
        prior = os.environ.get(name)

        def restore():
            if prior is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = prior
        self.addCleanup(restore)
        if value is None:
            os.environ.pop(name, None)
        else:
            os.environ[name] = value

    def with_token(self, token):
        """A home of the test's own, holding the token when one is given, so
        no proxy on this machine takes part."""
        home = tempfile.mkdtemp(prefix='station-attach-')
        self.addCleanup(shutil.rmtree, home, True)
        if token:
            write_token(home, token)
        self.set_env('HOME', home)
        self.set_env('VOXGIG_STATION_URL', '')
        return home

    def start_fake(self, **opts):
        fake = FakeProxy(**opts)
        self.addCleanup(fake.stop)
        return fake

    def attach_station(self, proxy=None, folder=None, value=None, sdk=None):
        profile = {'secrets': {'providers': [
            {'kind': 'memory', 'values': {'ACME_APIKEY': value or ATTACH_VALUE}}]}}
        if sdk is not None:
            profile['sdk'] = sdk
        opts = {'config': {'station': 1, 'profiles': {'default': profile}}}
        if proxy is not None:
            opts['proxy'] = proxy
        if folder is not None:
            opts['folder'] = folder
        st = Station(opts)
        self.addCleanup(st.close)
        return st

    def until(self, what, ms, check):
        end = time.monotonic() + ms / 1000
        while not check():
            if time.monotonic() > end:
                self.fail(what + ': not met in ' + str(ms) + 'ms')
            time.sleep(0.01)

    def must(self, h, fullurl, extra=None, opctx=None):
        res, err = h.send(fullurl, extra, opctx)
        if err is not None:
            self.fail('send ' + fullurl + ': ' + repr(err))
        return res

    def code(self, h, fullurl, extra=None):
        _, err = h.send(fullurl, extra)
        if not isinstance(err, StationError):
            self.fail('send ' + fullurl + ': expected a station error, got ' +
                      repr(err))
        return err
