# RUN: python3 -m unittest discover -s tests -p test_attach_daemon.py
#
# station-attach.md 8: the library against the real daemon from proxy/,
# built with `make -C proxy build`. It skips, naming why, when absent.
# go/attach_daemon_test.go is the suite this one ports.

import http.client
import json
import os
import queue
import shutil
import socket
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler
from urllib.parse import quote_plus, urlsplit

from attachkit import (
    AttachCase,
    Harness,
    LoopbackServer,
    attached_of,
    body_text,
    http_events,
)

from voxgig_station import Station

DAEMON_VALUE = 'sk_live_daemon_7'

_HERE = os.path.dirname(os.path.abspath(__file__))


def daemon_bin():
    return os.environ.get('STATION_PROXY_BIN') or os.path.abspath(
        os.path.join(_HERE, '..', '..', 'proxy', 'voxgig-station'))


class Wire:
    def __init__(self, url, token):
        self.url = url
        self.token = token

    def call(self, method, path, body=None):
        u = urlsplit(self.url)
        conn = http.client.HTTPConnection(u.hostname, u.port, timeout=10)
        try:
            headers = {'Authorization': 'Bearer ' + self.token,
                       'Station-Protocol': '1'}
            data = None
            if body is not None:
                data = json.dumps(body).encode('utf-8')
                headers['Content-Type'] = 'application/json'
            conn.request(method, path, body=data, headers=headers)
            return json.loads(conn.getresponse().read().decode('utf-8'))
        finally:
            conn.close()


class _Api(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def do_GET(self):
        length = int(self.headers.get('Content-Length') or 0)
        raw = self.rfile.read(length) if 0 < length else b''
        pairs, text = self.server.answer(self, raw)
        data = text.encode('utf-8')
        self.send_response(200)
        for name, value in pairs:
            self.send_header(name, value)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_POST = do_PUT = do_DELETE = do_GET


class _CutApi(BaseHTTPRequestHandler):
    """/short sends part of the body it declares, and /gzip a body that
    does not decode."""
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        if '/short' == self.path:
            self.send_header('Content-Length', '100')
            self.end_headers()
            self.wfile.write(b'{"partial":"seven')
            self.close_connection = True
            return
        data = b'this is not gzip' if '/gzip' == self.path else b'whole'
        if '/gzip' == self.path:
            self.send_header('Content-Encoding', 'gzip')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def holds_none(case, what, value):
    case.assertNotIn(DAEMON_VALUE, json.dumps(value), what + ' holds the value')


def write_json(file, value):
    with open(file, 'w', encoding='utf-8') as handle:
        json.dump(value, handle)


def read_trimmed(file):
    with open(file, encoding='utf-8') as handle:
        return handle.read().strip()


class TestAttachDaemon(AttachCase):

    def setUp(self):
        self.bin = daemon_bin()
        if not os.path.isfile(self.bin):
            self.skipTest('no daemon at ' + self.bin + ' (make -C proxy build)')

    def home(self):
        home = tempfile.mkdtemp(prefix='station-daemon-')
        self.addCleanup(shutil.rmtree, home, True)
        return home

    def spawn(self, args, home, stdout=subprocess.DEVNULL):
        proc = subprocess.Popen([self.bin] + args, env=dict(os.environ, HOME=home),
                                stdin=subprocess.DEVNULL, stdout=stdout,
                                stderr=subprocess.DEVNULL)

        def stop():
            proc.kill()
            proc.wait()
            if proc.stdout is not None:
                proc.stdout.close()
        self.addCleanup(stop)
        return proc

    def with_daemon(self, sdk, answer, handler=_Api):
        """A daemon whose config declares `sdk`, in front of an API whose
        answer is `answer(request, body) -> (header pairs, text)`."""
        home = self.home()
        config = os.path.join(home, 'station.json')
        write_json(config, {'station': 1, 'profiles': {'default': {'sdk': sdk}}})

        api = LoopbackServer(('127.0.0.1', 0), handler)
        api.answer = answer
        threading.Thread(target=api.serve_forever,
                         kwargs={'poll_interval': 0.05}, daemon=True).start()
        self.addCleanup(api.server_close)
        self.addCleanup(api.shutdown)

        with socket.socket() as free:
            free.bind(('127.0.0.1', 0))
            addr = '127.0.0.1:' + str(free.getsockname()[1])
        self.spawn(['run', '--listen', addr, '--config', config], home)

        base = 'http://' + addr
        token_file = os.path.join(home, '.voxgig', 'station', 'token')

        def ready():
            if not os.path.isfile(token_file):
                return False
            conn = http.client.HTTPConnection('127.0.0.1', int(addr.split(':')[1]),
                                              timeout=1)
            try:
                conn.request('GET', '/v1/health')
                return 200 == conn.getresponse().status
            except OSError:
                return False
            finally:
                conn.close()
        self.until('the daemon', 10000, ready)
        wire = Wire(base, read_trimmed(token_file))

        self.set_env('HOME', home)
        self.set_env('VOXGIG_STATION_URL', '')
        self.set_env('ACME_APIKEY', DAEMON_VALUE)
        return base, 'http://127.0.0.1:' + str(api.server_address[1]), wire

    def with_testkit(self, config, transcript):
        """The daemon in testkit mode: its clock moves only when told, and
        the transcript answers for the API, so nothing reaches a network."""
        home = self.home()
        config_file = os.path.join(home, 'station.json')
        transcript_file = os.path.join(home, 'transcript.json')
        write_json(config_file, config)
        write_json(transcript_file, transcript)
        proc = self.spawn(['testkit', '--config', config_file, '--transcript',
                           transcript_file, '--session-ttl', '1h'], home,
                          stdout=subprocess.PIPE)

        lines = queue.Queue()

        def drain():
            lines.put(proc.stdout.readline())
            for _ in proc.stdout:
                pass
        threading.Thread(target=drain, daemon=True).start()
        try:
            line = lines.get(timeout=10)
        except queue.Empty:
            self.fail('testkit printed nothing in 10s')
        announced = json.loads(line.decode('utf-8'))

        self.set_env('HOME', home)
        self.set_env('VOXGIG_STATION_URL', '')
        return Wire(announced['url'], read_trimmed(announced['tokenFile']))

    def daemon_station(self, proxy, config=None):
        st = Station({'proxy': proxy, 'config': config})
        self.addCleanup(st.close)
        self.until('attached', 5000, attached_of(st))
        return st

    def bound_to_daemon(self, st):
        def base(fctx, fullurl, fetchdef):
            raise AssertionError('nothing may go direct: ' + fullurl)
        return Harness(st, 'acme', base)

    def session_ids(self, wire):
        return [one['session'] for one in
                wire.call('GET', '/v1/status').get('sessions') or []]

    def test_forwards_captures_without_the_credential_and_ends_the_session(self):
        # The API echoes the credential back: design 15's capture case.
        def answer(req, raw):
            return ([('Content-Type', 'text/plain'), ('X-Rep', 'a'), ('X-Rep', 'b')],
                    'you sent ' + (req.headers.get('Authorization') or ''))
        url, api, wire = self.with_daemon({'acme': {'capture': 'full'}}, answer)
        st = self.daemon_station(url)
        h = self.bound_to_daemon(st)

        opctx = h.op()
        h.begin(opctx)
        res = self.must(h, api + '/echo', None, opctx)
        self.assertEqual(200, res['status'])
        self.assertEqual('a, b', res['headers']['x-rep'])
        self.assertEqual('you sent Bearer ' + DAEMON_VALUE, body_text(res),
                         'the API got the real value')

        captures = wire.call('GET', '/v1/traffic?plugin=acme')['captures']
        self.assertEqual(1, len(captures))
        capture = captures[0]
        corr = http_events(st)[0].get('corr')
        self.assertTrue(corr)
        self.assertEqual(corr, capture['corr'])
        self.assertEqual(200, capture['status'])
        self.assertEqual('full', capture['depth'],
                         'Station-Redact let the daemon keep the bodies')
        holds_none(self, 'the capture', capture)

        self.assertIn('acme', json.dumps(wire.call('GET', '/v1/status')),
                      "the session is live in the daemon's status")
        st.close()
        self.assertNotIn('acme', json.dumps(
            wire.call('GET', '/v1/status').get('sessions')), 'close ended the session')

    def test_places_a_credential_in_the_query_and_carries_bytes_capturing_neither(self):
        got = []

        def answer(req, raw):
            got.append(raw)
            return [('Content-Type', 'text/plain')], 'you sent ' + req.path
        url, api, wire = self.with_daemon({'acme': {'capture': 'full'}}, answer)
        st = self.daemon_station(url)
        h = self.bound_to_daemon(st)

        target = api + '/up?key=' + quote_plus(h.options['apikey'])
        sent = bytes([0, 0xff, 0xfe, 1])
        res = self.must(h, target, {
            'method': 'PUT', 'body': sent,
            'headers': {'content-type': 'application/octet-stream'}})
        self.assertEqual(200, res['status'])
        self.assertEqual('you sent /up?key=' + DAEMON_VALUE, body_text(res),
                         'the API got the value in its query')
        self.assertEqual([sent], got, 'and the bytes as the SDK sent them')

        capture = wire.call('GET', '/v1/traffic?plugin=acme')['captures'][0]
        self.assertEqual(target, capture['reqUrl'], 'the capture keeps the placeholder')
        self.assertIs(True, capture['reqBinary'])
        self.assertEqual(4, capture['reqBodyBytes'])
        self.assertIs(False, capture['replayable'])
        self.assertNotIn('reqBody', capture, 'bytes are recorded by their size alone')
        self.assertEqual('you sent /up?key=[redacted]', capture['resBody'])
        holds_none(self, 'the capture', capture)

    def test_fails_the_read_of_a_body_the_api_cuts_short_and_stays_attached(self):
        url, api, wire = self.with_daemon({'acme': {}}, None, _CutApi)
        u = urlsplit(api)
        conn = http.client.HTTPConnection(u.hostname, u.port, timeout=10)
        try:
            conn.request('GET', '/short')
            with self.assertRaises(http.client.IncompleteRead, msg='a direct read fails'):
                conn.getresponse().read()
        finally:
            conn.close()

        st = self.daemon_station(url)
        h = self.bound_to_daemon(st)
        for path in ('/short', '/gzip'):
            res, err = h.send(api + path)
            self.assertIsInstance(err, http.client.IncompleteRead,
                                  'the read of ' + path + ' through the proxy fails too, not ' + repr(res))
        self.assertTrue(attached_of(st)(), 'a body that failed is not a lost proxy')
        self.assertEqual('whole', body_text(self.must(h, api + '/whole')))
        reasons = [c.get('reason') or '' for c in wire.call('GET', '/v1/traffic?plugin=acme')['captures']]
        self.assertEqual(2, sum('upstream body failed' in r for r in reasons),
                         'the daemon recorded both failures: ' + json.dumps(reasons))

    def test_renews_a_grant_the_testkit_clock_expires_and_sends_once_more(self):
        exchanges = [{
            'name': name,
            'request': {'method': 'GET', 'url': 'https://api.acme.test/item',
                        'headers': {'authorization': 'Bearer ' + DAEMON_VALUE}},
            'response': {'headers': {'content-type': 'text/plain'}, 'body': name},
        } for name in ('first', 'second')]
        wire = self.with_testkit({'station': 1, 'profiles': {'default': {
            'secrets': {'providers': [
                {'kind': 'memory', 'values': {'ACME_APIKEY': DAEMON_VALUE}}]},
            'sdk': {'acme': {'resolve': 'proxy', 'capture': 'full',
                             'policy': {'hosts': ['api.acme.test']}}},
        }}}, {'transcript': 1, 'exchanges': exchanges})

        wire.call('POST', '/v1/approve/acme')
        st = self.daemon_station(wire.url, {'station': 1, 'profiles': {'default': {
            'sdk': {'acme': {'resolve': 'proxy'}}}}})
        h = self.bound_to_daemon(st)
        self.assertNotIn(DAEMON_VALUE, h.options['apikey'],
                         'the application never holds the value')

        self.assertEqual('first', body_text(self.must(h, 'https://api.acme.test/item')))
        before = self.session_ids(wire)

        clock = wire.call('POST', '/v1/testkit/clock', {'advance': '16m'})['clock']
        self.assertEqual('2026-01-01T00:16:00Z', clock)
        self.assertEqual('second', body_text(self.must(h, 'https://api.acme.test/item')),
                         'the daemon refused the expired grant, and the library '
                         'renewed it and sent once more')

        self.assertTrue(any(one not in before for one in self.session_ids(wire)),
                        'renewal registered a new session')
        kit = wire.call('GET', '/v1/testkit')
        self.assertEqual([True, True], [one['used'] for one in kit['exchanges']])
        self.assertEqual(0, kit['unmatched'],
                         'every request the daemon sent was one the transcript expected')
        traffic = wire.call('GET', '/v1/traffic?plugin=acme')
        self.assertEqual(2, len(traffic['captures']))
        holds_none(self, 'the traffic', traffic)

    def test_an_approval_and_a_revocation_reach_a_running_station_through_its_policy_poll(self):
        wire = self.with_testkit({'station': 1, 'profiles': {'default': {
            'secrets': {'providers': [
                {'kind': 'memory', 'values': {'ACME_APIKEY': DAEMON_VALUE}}]},
            'sdk': {'acme': {'resolve': 'proxy', 'capture': 'full',
                             'policy': {'hosts': ['api.acme.test']}}},
        }}}, {'transcript': 1, 'exchanges': [{
            'name': 'item',
            'request': {'method': 'GET', 'url': 'https://api.acme.test/item',
                        'headers': {'authorization': 'Bearer ' + DAEMON_VALUE}},
            'response': {'headers': {'content-type': 'text/plain'}, 'body': 'item'},
        }]})
        st = self.daemon_station(wire.url, {'station': 1, 'profiles': {'default': {
            'sdk': {'acme': {'resolve': 'proxy'}}}}})
        h = self.bound_to_daemon(st)

        def state():
            return ','.join(s['state'] for s in st.status()['proxy']['sessions'])
        self.until('pending', 5000, lambda: 'pending' == state())
        pending = self.session_ids(wire)

        wire.call('POST', '/v1/approve/acme')
        self.until('approved', 5000, lambda: 'approved' == state())
        self.until('the session the pending policy bound is ended', 5000,
                   lambda: 1 == len(self.session_ids(wire)))
        approved = self.session_ids(wire)
        self.assertNotIn(approved[0], pending,
                         'the approval registered the instance again, before any call')

        self.assertEqual('item', body_text(self.must(h, 'https://api.acme.test/item')))
        self.assertEqual(approved, self.session_ids(wire),
                         'the call went with the grant that registration brought')

        wire.call('DELETE', '/v1/grants/acme')
        self.until('registered again', 5000, lambda: (
            lambda now: 1 == len(now) and now[0] not in approved)(self.session_ids(wire)))
        self.assertEqual('approved', state(), 'a revocation ends the grant, and the '
                         'instance registers again under its approval')


if __name__ == '__main__':
    import unittest
    unittest.main()
