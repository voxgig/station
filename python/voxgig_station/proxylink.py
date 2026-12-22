# The link to the local proxy, a port of the canonical's ProxyLink in
# typescript/src/attach.ts. One lock stands in for the canonical's single
# thread, and a warning waits for the lock to be released: the event it
# emits comes back to queue_event through the buffer's tap.

import contextlib
import errno
import http.client
import io
import json
import os
import socket
import ssl
import threading
import time
import urllib.parse

from .attach import (
    ATTACH_WAIT,
    BACKOFF_MIN,
    CALL_TIMEOUT,
    CLOSE_WAIT,
    FLUSH_DELAY,
    FORWARD_TIMEOUT,
    POLL_TIMEOUT,
    PROBE_TIMEOUT,
    QUEUE_MAX,
    _header,
    _http_base,
    _wire_error,
    answer_of,
    forward_headers,
    next_backoff,
    opening,
    probe_request,
    read_token,
    reprobes,
    verdict,
    wire_headers,
)
from .descriptor import canonical_serialize, number_text
from .readable import Readable, whole

# Refused before a byte left the process, so a direct send cannot repeat it.
_UNDELIVERED = (errno.ECONNREFUSED, errno.EHOSTUNREACH, errno.ENETUNREACH,
                errno.EADDRNOTAVAIL)


class TimedOut(Exception):
    def __init__(self):
        super().__init__('timed out')


class ProxySession:
    # A create() clone runs under its own ref; instance is the declared one
    # the proxy's config names (station.md 6.1).
    def __init__(self, sid, ref, instance, binding):
        self.id = sid
        self.ref = ref
        self.instance = instance
        self.binding = binding
        self.at = time.monotonic()
        self.poll = None

    def unfollow(self):
        if self.poll is not None:
            self.poll.cancel()
            self.poll = None


class ProxyLink:
    def __init__(self, proxy, warn, app=''):
        self._mu = threading.Lock()
        self._warns = []
        self._warn = warn
        self._app = app
        self._mode = 'require' if 'require' == proxy else 'auto'
        self.state = 'probing'
        self.cause = ''
        self._probing = None
        self._ever = False
        self._next_probe = 0.0
        self._backoff = BACKOFF_MIN
        self._known = {}
        self._sessions = {}
        self._registering = {}
        self._queue = []
        self._drops = 0
        self._flushing = None
        self._closing = False
        self._flush_timer = None
        self._beat = None
        self._beat_every = 0
        self._tls = None

        with self._locked():
            self._token = read_token()
            start = opening(proxy, os.environ.get('VOXGIG_STATION_URL'),
                            self._token is not None)
            self.url = '' if 'off' == start['link'] else start['url']
            self._base = _http_base(self.url)
            if 'off' == start['link']:
                self.state = 'closed'
            elif 'solo' == start['link']:
                self._solo_locked(start['cause'])
            else:
                self._probe_locked()

    @contextlib.contextmanager
    def _locked(self):
        self._mu.acquire()
        try:
            yield
        finally:
            warns, self._warns = self._warns, []
            self._mu.release()
            for cause in warns:
                self._warn(cause)

    def link_state(self, settled=False):
        """The state route() reads; a probe that outlived its wait counts as
        failed once settled."""
        with self._locked():
            if 'closed' == self.state or (settled and 'probing' == self.state):
                return 'solo'
            return self.state

    def is_attached(self):
        with self._locked():
            return 'attached' == self.state

    def current_cause(self):
        with self._locked():
            return self.cause

    def attached(self, wait):
        """Attached within the wait? A probe that already failed answers at
        once."""
        with self._locked():
            self._maybe_reprobe_locked()
            if 'attached' == self.state:
                return True
            probing = self._probing
        if probing is None:
            return False
        return probing.within(wait, False)

    def bind(self, ref, descriptor, instance=None):
        """An instance to register once attached; registering starts now if
        it is."""
        with self._locked():
            self._known[ref] = {
                'descriptor': descriptor,
                'instance': ref if instance is None else instance,
            }
            if 'attached' == self.state:
                self._session_start_locked(ref)

    def poke(self):
        """A lost proxy is probed again, with backoff, without making anyone
        wait."""
        with self._locked():
            self._maybe_reprobe_locked()

    def session(self, ref, wait=ATTACH_WAIT):
        with self._locked():
            have = self._sessions.get(ref)
            if have is not None:
                return have
            registering = self._session_start_locked(ref)
        return registering.within(wait, None)

    def renew(self, ref):
        """A fresh session and grant (station-attach.md 3.4: a grant renews
        only by re-registering)."""
        with self._locked():
            old = self._sessions.pop(ref, None)
            if old is not None:
                old.unfollow()
        if old is not None:
            _spawn(self._end, old.id)
        return self.session(ref)

    def ageing(self, s):
        ttl = s.binding['grantTtlSeconds']
        return ttl is not None and 0 < ttl and \
            time.monotonic() - s.at > ttl * 2 / 3

    def lose(self, cause):
        """Lost after attaching (station.md 14): solo now, and probe again
        with backoff."""
        with self._locked():
            self._lose_locked(cause)

    def queue_event(self, ev, ref):
        with self._locked():
            if 'closed' == self.state:
                return
            if 'solo' == self.state and not reprobes(self._mode, self._ever):
                return
            try:
                line = _json_text(ev)
            except (TypeError, ValueError):
                return
            self._queue.append((line, ref))
            while len(self._queue) > QUEUE_MAX:
                self._queue.pop(0)
                self._drops += 1
            self._schedule_flush_locked()

    def status(self):
        with self._locked():
            out = {'url': self.url, 'state': self.state}
            if '' != self.cause:
                out['cause'] = self.cause
            out['sessions'] = sorted(
                ({'instance': s.ref, 'state': s.binding['state'],
                  'resolve': s.binding['resolve']}
                 for s in self._sessions.values()),
                key=lambda row: row['instance'])
            out['events'] = {'queued': len(self._queue), 'dropped': self._drops}
            return out

    def close(self):
        with self._locked():
            if 'closed' == self.state:
                return
            was = self.state
            self._closing = True
            self._stop_timers_locked()
            for s in self._sessions.values():
                s.unfollow()
        if 'attached' == was:
            done = threading.Event()

            def finish():
                try:
                    self._flush()
                    with self._locked():
                        registering = list(self._registering.values())
                    self._each_session(self._end)
                    # A registration still in flight ends its own session.
                    for pending in registering:
                        pending.wait()
                finally:
                    done.set()

            _spawn(finish)
            done.wait(CLOSE_WAIT / 1000)
        with self._locked():
            self.state = 'closed'
            self._sessions = {}

    def forward(self, s, corr, env, grant=None, redact=None, credential=None,
                signal=None, streams=False):
        """One operation through POST /v1/forward. The outcome is one of
        {'response', 'status'}, {'refused', 'message'}, {'lost', 'message'},
        {'aborted'} by the caller's signal, or {'failed'} reading a relayed
        body."""
        if _signalled(signal):
            return {'aborted': True}
        try:
            body = _json_bytes(env)
        except (TypeError, ValueError) as e:
            return {'failed': e}
        headers = forward_headers(s.id, s.instance, corr, grant, redact, credential)
        try:
            exchange = self._open('POST', '/v1/forward', headers, body,
                                  FORWARD_TIMEOUT)
        except Exception as e:
            return _unanswered(e, signal)

        raw = _raw_pairs(exchange.resp)
        if _header(raw, 'station-status') is None:
            status = exchange.resp.status
            try:
                text = exchange.read_whole()
            except Exception as e:
                return _unanswered(e, signal)
            answer = answer_of(raw, text)
            if 'lost' in answer:
                return {'lost': {'delivered': True},
                        'message': 'proxy answered ' + str(status) +
                        ' without an upstream status'}
            return answer

        # A relayed body may outlast the deadline.
        exchange.deadline.stop()
        answer = answer_of(raw, None)
        if 'refused' in answer:
            exchange.close()
            return answer
        status = answer['response']['status']
        upheaders = _header_map(answer['response']['headers'])
        streamed = streams and status < 400
        if answer['response']['empty']:
            exchange.close()
            if streamed:
                return {'response': _unread(status, upheaders, io.BytesIO(b'')),
                        'status': status}
            return {'response': _fetched(status, upheaders, b''), 'status': status}
        if streamed:
            return {'response': _unread(status, upheaders, _RelayedBody(exchange)),
                    'status': status}
        try:
            text = exchange.read_whole()
        except Exception as e:
            if _signalled(signal):
                return {'aborted': True}
            return {'failed': e}
        return {'response': _fetched(status, upheaders, text), 'status': status}

    def _lose_locked(self, cause):
        if 'attached' != self.state:
            return
        for s in self._sessions.values():
            s.unfollow()
        self._sessions = {}
        self._registering = {}
        self._solo_locked(cause)

    def _session_start_locked(self, ref):
        registering = self._registering.get(ref)
        if registering is not None:
            return registering
        registering = _Pending()
        self._registering[ref] = registering

        def run():
            s = None
            try:
                s = self._register(ref, registering)
            finally:
                with self._locked():
                    self._settled_locked(ref, registering)
                registering.settle(s)

        _spawn(run)
        return registering

    def _settled_locked(self, ref, registering):
        if self._registering.get(ref) is registering:
            del self._registering[ref]

    def _solo_locked(self, cause):
        self.state = 'solo'
        self.cause = cause
        self._stop_timers_locked()
        if reprobes(self._mode, self._ever):
            self._next_probe = time.monotonic() + self._backoff / 1000
            self._backoff = next_backoff(self._backoff)
        self._warns.append(cause)

    def _maybe_reprobe_locked(self):
        if 'solo' != self.state or self._base is None:
            return
        if not reprobes(self._mode, self._ever) or \
                time.monotonic() < self._next_probe:
            return
        # A proxy started since the last probe may have written the token,
        # or a new one.
        self._token = read_token()
        if self._token is None:
            self._failed_locked('not found')
            return
        self.state = 'probing'
        self._probe_locked()

    def _probe_locked(self):
        probing = _Pending()
        self._probing = probing
        token = self._token

        # Nothing the far end sends may break this: nobody waits on it under
        # auto.
        def run():
            ok = False
            try:
                ok = self._probe_once(token)
            except Exception as e:
                with self._locked():
                    ok = self._failed_locked('not found: ' + _describe(e))
            finally:
                probing.settle(ok)

        _spawn(run)

    def _probe_once(self, token):
        nonce = os.urandom(32).hex()
        ask = probe_request(token, nonce)
        try:
            status, raw, body = self._call(ask['method'], ask['path'],
                                           ask['headers'], None, PROBE_TIMEOUT)
        except Exception as e:
            cause = verdict(token, nonce, None)['cause']
            if not _undelivered(e):
                cause += ': ' + _describe(e)
            with self._locked():
                return self._failed_locked(cause)
        answer = verdict(token, nonce, {
            'status': status,
            'proof': _header(raw, 'station-proof'),
            'body': body.decode('utf-8', 'replace'),
        })
        with self._locked():
            if 'solo' == answer['link']:
                return self._failed_locked(answer['cause'])
            if 'closed' == self.state or self._closing:
                return False
            self.state = 'attached'
            self.cause = ''
            self._ever = True
            self._backoff = BACKOFF_MIN
            for ref in list(self._known):
                self._session_start_locked(ref)
            self._start_beat_locked()
            self._schedule_flush_locked()
            return True

    def _failed_locked(self, cause):
        if 'closed' != self.state:
            self._solo_locked(cause)
        return False

    def _register(self, ref, registering):
        with self._locked():
            attached = 'attached' == self.state
            probing = self._probing
        if not attached and (probing is None or not probing.wait()):
            return None
        with self._locked():
            known = self._known.get(ref)
        if known is None:
            return None
        try:
            body = _json_bytes({
                'descriptor': known['descriptor'],
                'process': {'pid': os.getpid(), 'lang': 'python', 'app': self._app},
                'instance': known['instance'],
            })
        except (TypeError, ValueError):
            return None
        try:
            status, _raw, text = self._call(
                'POST', '/v1/register', {'content-type': 'application/json'},
                body, CALL_TIMEOUT)
        except Exception as e:
            self.lose('lost: ' + _describe(e))
            return None
        text = text.decode('utf-8', 'replace')
        try:
            parsed = json.loads(text)
        except ValueError:
            parsed = None
        sid = parsed.get('session') if isinstance(parsed, dict) else None
        if 200 != status or not isinstance(sid, str):
            failure = _wire_error(text)
            self.lose('register refused: ' + (
                failure['code'] if failure is not None else 'status ' + str(status)))
            return None
        with self._locked():
            orphan = 'attached' != self.state or self._closing
            own = self._take_own_locked(ref) if orphan and 'attached' == self.state else []
            if not orphan:
                s = ProxySession(sid, ref, known['instance'],
                                 _binding_of(parsed.get('binding')))
                self._sessions[ref] = s
                # Settled with the session it publishes, so a renewal from
                # here on registers afresh.
                self._settled_locked(ref, registering)
                self._start_beat_locked()
                self._schedule_flush_locked()
                self._follow_locked(s)
        if orphan:
            if own:
                self._post(sid, own)
            self._end(sid)
            return None
        return s

    def _follow_locked(self, s):
        # Held open while the session lives: a version that moves registers
        # the instance again, and a poll that fails waits for the next
        # heartbeat.
        version = s.binding['version']
        if self._closing or 'attached' != self.state or s.poll is not None or \
                version is None or s is not self._sessions.get(s.ref):
            return
        poll = s.poll = _Poll()
        path = '/v1/policy/' + urllib.parse.quote(s.instance, safe='') + \
            '?version=' + _version_text(version)

        def run():
            answered = None
            try:
                status, _raw, text = self._call('GET', path, {}, None,
                                                POLL_TIMEOUT, poll.started)
                if 200 == status:
                    answered = _number(json.loads(text.decode('utf-8')).get('version'))
            except Exception:
                pass
            with self._locked():
                if s.poll is poll:
                    s.poll = None
                if answered is None or self._closing or \
                        s is not self._sessions.get(s.ref):
                    return
                if answered != version:
                    _spawn(self.renew, s.ref)
                else:
                    self._follow_locked(s)

        _spawn(run)

    def _take_own_locked(self, ref):
        # The events that waited for this instance's session, which a close
        # ends at once.
        own = [line for line, r in self._queue if ref == r]
        self._queue = [(line, r) for line, r in self._queue if ref != r]
        return own

    def _end(self, sid):
        try:
            self._call('DELETE', '/v1/session', {'station-session': sid}, None,
                       CLOSE_WAIT)
        except Exception:
            pass

    def _schedule_flush_locked(self):
        if self._closing or self._flush_timer is not None or \
                'attached' != self.state or 0 == len(self._queue):
            return

        def fire():
            with self._locked():
                if self._flush_timer is not timer:
                    return
                self._flush_timer = None
            self._flush()

        timer = threading.Timer(FLUSH_DELAY / 1000, fire)
        timer.daemon = True
        self._flush_timer = timer
        timer.start()

    def _flush(self):
        # What was queued behind a batch in flight goes once that batch
        # settles.
        while True:
            with self._locked():
                flushing = self._flushing
                if flushing is None:
                    self._flushing = mine = _Pending()
            if flushing is None:
                break
            flushing.wait()
        try:
            self._send_queued()
        finally:
            with self._locked():
                self._flushing = None
            mine.settle(None)

    def _send_queued(self):
        with self._locked():
            if 'attached' != self.state or 0 == len(self._sessions):
                return
            first = next(iter(self._sessions.values()))
            batches = {}
            keep = []
            for line, ref in self._queue:
                s = first
                if ref is not None:
                    s = self._sessions.get(ref)
                    if s is None and ref not in self._known:
                        s = first
                if s is None:
                    keep.append((line, ref))
                    continue
                batches.setdefault(s.id, []).append(line)
            self._queue = keep
        _parallel([(self._post, sid, lines) for sid, lines in batches.items()])

    def _post(self, sid, lines):
        body = '\n'.join(lines) + '\n' if lines else ''
        try:
            status, _raw, _text = self._call(
                'POST', '/v1/events',
                {'station-session': sid, 'content-type': 'application/x-ndjson'},
                body.encode('utf-8', 'backslashreplace'), CALL_TIMEOUT)
        except Exception:
            with self._locked():
                self._drops += len(lines)
            return
        with self._locked():
            if 404 == status:
                for ref, s in list(self._sessions.items()):
                    if s.id == sid:
                        s.unfollow()
                        del self._sessions[ref]
                        self._session_start_locked(ref)
            if 200 != status:
                self._drops += len(lines)

    def _start_beat_locked(self):
        # Every third of the shortest session TTL, so none lapses while idle.
        if 'attached' != self.state:
            return
        every = 60000.0
        for s in self._sessions.values():
            ttl = s.binding['ttlSeconds']
            if ttl is not None and 0 < ttl:
                every = min(every, ttl * 1000 / 3)
        every = max(every, 1.0)
        if self._beat is not None:
            if every >= self._beat_every:
                return
            self._beat.set()
        self._beat_every = every
        stop = threading.Event()
        self._beat = stop

        def run():
            while not stop.wait(every / 1000):
                with self._locked():
                    for s in list(self._sessions.values()):
                        self._follow_locked(s)
                self._flush()
                self._each_session(lambda sid: self._post(sid, []))

        _spawn(run)

    def _stop_timers_locked(self):
        if self._flush_timer is not None:
            self._flush_timer.cancel()
            self._flush_timer = None
        if self._beat is not None:
            self._beat.set()
            self._beat = None

    def _each_session(self, fn):
        with self._locked():
            ids = [s.id for s in self._sessions.values()]
        _parallel([(fn, sid) for sid in ids])

    def _call(self, method, path, headers, body, timeout, started=None):
        """One call to the proxy, read whole within the timeout."""
        exchange = self._open(method, path, headers, body, timeout, started)
        status = exchange.resp.status
        raw = _raw_pairs(exchange.resp)
        return status, raw, exchange.read_whole()

    def _open(self, method, path, headers, body, timeout, started=None):
        # The proxy is reached directly, whatever the environment's proxy
        # settings, and its redirects are its answers.
        with self._locked():
            base, token = self._base, self._token
            if base is not None and 'https' == base.scheme and self._tls is None:
                self._tls = ssl.create_default_context()
            tls = self._tls
        if base is None:
            raise OSError('no proxy URL')
        seconds = timeout / 1000
        if 'https' == base.scheme:
            conn = http.client.HTTPSConnection(base.hostname, base.port,
                                               timeout=seconds, context=tls)
        else:
            conn = http.client.HTTPConnection(base.hostname, base.port,
                                              timeout=seconds)
        conn._create_connection = _connector(time.monotonic() + seconds)
        exchange = _Exchange(conn, timeout)
        try:
            conn.putrequest(method, base.path.rstrip('/') + path,
                            skip_accept_encoding=True)
            for name, value in wire_headers(token or '', path, headers).items():
                conn.putheader(name, value)
            if body is not None:
                conn.putheader('content-length', str(len(body)))
            conn.endheaders(body)
            exchange.sock = conn.sock
            if started is not None:
                started(exchange)
            exchange.resp = conn.getresponse()
        except Exception as e:
            exchange.close()
            if exchange.deadline.fired:
                raise TimedOut() from e
            raise
        return exchange


def _lookup(host, port):
    return socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)


def _address(host):
    for family in (socket.AF_INET, socket.AF_INET6):
        try:
            socket.inet_pton(family, host)
            return True
        except OSError:
            pass
    return False


def _resolve(host, port, until, lookup=None):
    """The addresses to try for host. The system resolver takes no
    deadline, so a name is looked up on a thread of its own, waited for
    only as long as the time left; an address is not looked up."""
    if _address(host):
        return socket.getaddrinfo(host, port, type=socket.SOCK_STREAM,
                                  flags=socket.AI_NUMERICHOST)
    lookup = lookup or _lookup
    pending = _Pending()

    def run():
        try:
            pending.settle((lookup(host, port), None))
        except Exception as e:
            pending.settle((None, e))

    _spawn(run)
    found, err = pending.within(max(0, until - time.monotonic()) * 1000,
                                (None, TimedOut()))
    if err is not None:
        raise err
    return found


def _connector(until):
    """Connects as socket.create_connection does, within the deadline."""
    def create(address, timeout, source_address=None):
        last = None
        for family, kind, proto, _, addr in _resolve(address[0], address[1], until):
            sock = None
            try:
                sock = socket.socket(family, kind, proto)
                sock.settimeout(max(0.001, until - time.monotonic()))
                sock.connect(addr)
            except OSError as e:
                if sock is not None:
                    sock.close()
                last = e
                continue
            sock.settimeout(timeout)
            return sock
        raise last if last is not None else OSError('no address for ' + address[0])
    return create


class _Pending:
    def __init__(self):
        self._done = threading.Event()
        self._value = None

    def settle(self, value):
        self._value = value
        self._done.set()

    def wait(self):
        self._done.wait()
        return self._value

    def within(self, wait, otherwise):
        return self._value if self._done.wait(wait / 1000) else otherwise


class _Poll:
    """A held long-poll, which a cancel cuts once its request is out."""

    def __init__(self):
        self._mu = threading.Lock()
        self._exchange = None
        self._cancelled = False

    def started(self, exchange):
        with self._mu:
            self._exchange = exchange
            cancelled = self._cancelled
        if cancelled:
            exchange.cut()

    def cancel(self):
        with self._mu:
            self._cancelled = True
            exchange = self._exchange
        if exchange is not None:
            exchange.cut()


class _Deadline:
    def __init__(self, timeout, cut):
        self.fired = False
        self._cut = cut
        self._timer = threading.Timer(timeout / 1000, self._fire)
        self._timer.daemon = True
        self._timer.start()

    def _fire(self):
        self.fired = True
        self._cut()

    def stop(self):
        self._timer.cancel()


class _Exchange:
    def __init__(self, conn, timeout):
        self.conn = conn
        self.sock = None
        self.resp = None
        self.deadline = _Deadline(timeout, self.cut)

    def cut(self):
        # Shutting the socket down is what ends a read already blocked on
        # it. An answer that ends its connection takes the socket from conn.
        for sock in (self.conn.sock, self.sock):
            if sock is not None:
                try:
                    sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    def read_whole(self):
        try:
            data = self.resp.read()
        except Exception as e:
            if self.deadline.fired:
                raise TimedOut() from e
            raise
        finally:
            self.close()
        if self.deadline.fired:
            raise TimedOut()
        return data

    def close(self):
        self.deadline.stop()
        for part in (self.resp, self.conn):
            if part is not None:
                try:
                    part.close()
                except Exception:
                    pass


class _RelayedBody(Readable):
    """A relayed answer the SDK reads as it goes, the way its own transport
    hands over a raw body."""

    def __init__(self, exchange):
        self._exchange = exchange
        self._open = True
        self._reading = threading.Lock()

    def read(self, size=-1):
        # Before 3.13, http.client reads a negative size past the body's end.
        return super().read(None if whole(size) else size)

    def _take(self, name, arg, ended):
        with self._reading:
            if not self._open:
                return [] if 'readlines' == name else \
                    0 if 'readinto' in name else b''
            try:
                got = getattr(self._exchange.resp, name)(arg)
            except BaseException:
                self._end()
                raise
            if ended(got):
                self._end()
            return got

    def close(self):
        # The response is not safe to close under a read, so a read waiting
        # on the socket is ended first.
        self._exchange.cut()
        with self._reading:
            self._end()

    def _end(self):
        if self._open:
            self._open = False
            self._exchange.close()


def _binding_of(raw):
    fields = raw if isinstance(raw, dict) else {}
    state = fields.get('state')
    resolve = fields.get('resolve')
    grant = fields.get('grant')
    return {
        'state': state if isinstance(state, str) else '',
        'resolve': resolve if isinstance(resolve, str) else 'library',
        'ttlSeconds': _number(fields.get('ttlSeconds')),
        'grantTtlSeconds': _number(fields.get('grantTtlSeconds')),
        'grant': grant if isinstance(grant, str) else None,
        'carries': fields.get('carries'),
        'version': _number(fields.get('version')),
    }


def _number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return value


def _version_text(version):
    # As the canonical writes a number into the path.
    return number_text(version)


def _unread(status, headers, body):
    """A raw success as the SDK's own fetcher leaves one: unread, with no
    json."""
    return {
        'status': status,
        'statusText': http.client.responses.get(status) or 'OK',
        'headers': headers,
        'body': body,
    }


def _fetched(status, headers, raw):
    """The answer as the SDK's own fetcher shapes one it read whole."""
    text = raw.decode('utf-8', 'replace')
    parsed = None
    unreadable = False
    if text.strip():
        try:
            parsed = json.loads(text)
        except Exception:
            unreadable = True
    return {
        'status': status,
        'statusText': http.client.responses.get(status) or
        ('OK' if status < 400 else 'Error'),
        'headers': headers,
        'json': lambda: parsed,
        'body': text,
        'unreadable': unreadable,
    }


def _header_map(pairs):
    out = {}
    for name, value in pairs:
        out[name] = out[name] + ', ' + value if name in out else value
    return out


def _raw_pairs(resp):
    return [text for pair in resp.getheaders() for text in pair]


def _json_text(value):
    # JSON.stringify's text, each number as the canonical writes it.
    if isinstance(value, dict):
        return '{' + ','.join(
            json.dumps(str(k), ensure_ascii=False) + ':' + _json_text(v)
            for k, v in value.items()) + '}'
    if isinstance(value, (list, tuple)):
        return '[' + ','.join(_json_text(v) for v in value) + ']'
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return canonical_serialize(value)
    return json.dumps(value, ensure_ascii=False)


def _json_bytes(value):
    # A lone surrogate goes as the escape JSON.stringify writes for it.
    return _json_text(value).encode('utf-8', 'backslashreplace')


def _signalled(signal):
    is_set = getattr(signal, 'is_set', None)
    return callable(is_set) and is_set() is True


def _unanswered(e, signal):
    if _signalled(signal):
        return {'aborted': True}
    return {'lost': {'delivered': not _undelivered(e)}, 'message': _describe(e)}


def _undelivered(e):
    if isinstance(e, socket.gaierror):
        return True
    if isinstance(e, ssl.SSLError):
        return False
    return getattr(e, 'errno', None) in _UNDELIVERED


def _describe(e):
    """Node's code for a socket error where there is one, as the canonical
    gives."""
    if isinstance(e, (TimedOut, TimeoutError)):
        return 'timed out'
    if isinstance(e, http.client.IncompleteRead):
        return 'answer cut short'
    if isinstance(e, socket.gaierror):
        return 'ENOTFOUND'
    if isinstance(e, ssl.SSLError):
        return getattr(e, 'reason', None) or str(e)
    if isinstance(e, ConnectionResetError):
        return 'ECONNRESET'
    code = getattr(e, 'errno', None)
    if isinstance(code, int) and code in errno.errorcode:
        return errno.errorcode[code]
    return str(e) or type(e).__name__


def _spawn(fn, *args):
    thread = threading.Thread(target=fn, args=args, daemon=True)
    thread.start()
    return thread


def _parallel(calls):
    if 1 == len(calls):
        fn, *args = calls[0]
        fn(*args)
        return
    for thread in [_spawn(*call) for call in calls]:
        thread.join()
