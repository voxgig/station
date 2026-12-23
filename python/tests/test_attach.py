# RUN: python3 -m unittest discover -s tests -p test_attach.py
#
# station-attach.md 8: the library against a fake proxy that speaks the
# wire. go/attach_test.go is the suite this one ports.

import io
import json
import os
import tempfile
import shutil
import socket
import subprocess
import sys
import threading
import time
import types
import unittest
from urllib.parse import quote_plus, urlsplit

from attachkit import (
    ATTACH_TOKEN,
    ATTACH_VALUE,
    VIA_PROXY,
    AttachCase,
    FakeClient,
    FakeCtx,
    FakeUtility,
    always,
    attached_of,
    body_text,
    bound_acme,
    bound_named,
    carries_binding,
    env_of,
    events_hold,
    http_events,
    sdk_config,
    sessions_of,
    solo_of,
    warns,
    warns_with,
    write_token,
)

from voxgig_station import StationError, proxylink, provide, reset_factories
from voxgig_station.attach import app_name


class TestAttach(AttachCase):

    def test_carries_the_operation_as_an_envelope(self):
        home = self.with_token(ATTACH_TOKEN)
        app = os.path.join(home, 'app')
        os.makedirs(app)
        with open(os.path.join(app, 'pyproject.toml'), 'w') as handle:
            handle.write('[project]\nname = "attach-app"\n')
        fake = self.start_fake()
        st = self.attach_station(proxy=fake.url, folder=app)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)

        opctx = h.op()
        h.begin(opctx)
        res = self.must(h, 'http://api.test/notes?q=1', None, opctx)
        self.assertEqual(201, res['status'])
        self.assertEqual('a, b', res['headers']['x-rep'])
        self.assertEqual('application/json', res['headers']['content-type'])
        self.assertEqual('{"echo":"http://api.test/notes?q=1"}', body_text(res))
        self.assertEqual({'echo': 'http://api.test/notes?q=1'}, res['json']())
        self.assertEqual(0, len(direct), 'nothing goes direct')
        h.done(opctx, 'note', 'list')

        reg = json.loads(fake.calls('/v1/register')[0].body)
        self.assertEqual('acme', reg['instance'])
        self.assertEqual('python', reg['process']['lang'])
        self.assertEqual('attach-app', reg['process']['app'])
        self.assertEqual('acme', reg['descriptor']['slug'])

        fwd = fake.calls('/v1/forward')[0]
        https = http_events(st)
        self.assertEqual([201], [e['http']['status'] for e in https])
        self.assertEqual('s1', fwd.get('Station-Session'))
        self.assertEqual('acme', fwd.get('Station-Plugin'))
        self.assertTrue(https[0].get('corr'))
        self.assertEqual(https[0]['corr'], fwd.get('Station-Corr'))
        self.assertEqual('authorization', fwd.get('Station-Redact'))
        self.assertEqual([], fwd.values('Station-Grant'))
        self.assertEqual({
            'url': 'http://api.test/notes?q=1', 'method': 'GET',
            'headers': {'authorization': 'Bearer ' + ATTACH_VALUE}, 'body': '',
        }, env_of(fwd))
        for call in fake.all():
            self.assertEqual([], call.values('User-Agent'),
                             'the wire carries no agent of its own: ' + call.path)
        self.assertFalse(events_hold(st, ATTACH_VALUE), 'no event carries the value')

        st.close()
        ended = fake.calls('/v1/session')
        self.assertEqual(1, len(ended))
        self.assertEqual('DELETE', ended[0].method)
        self.assertEqual('s1', ended[0].get('Station-Session'))
        reached = False
        for call in fake.calls('/v1/events'):
            for line in call.body.split('\n'):
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                reached = reached or (
                    'http' == ev.get('kind') and 'acme' == ev.get('plugin'))
        self.assertTrue(reached, 'the events reached the proxy')
        for call in fake.all():
            if '/v1/forward' != call.path:
                self.assertNotIn(ATTACH_VALUE, call.body,
                                 'only the envelope carries the value, and '
                                 'Station-Redact names it: ' + call.path)
            self.assertFalse(call.path.startswith('/v1/policy/'),
                             'a binding without a version starts no poll')

    def test_without_a_token_is_solo_at_once(self):
        self.with_token('')
        st = self.attach_station()
        self.assertEqual(['proxy absent (not found); running solo'], warns(st))
        self.assertEqual('solo', st.status()['mode'])
        self.assertEqual('solo', st.status()['proxy']['state'])

    def cannot_prove(self, proof):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(proof=proof)
        st = self.attach_station(proxy=fake.url)
        self.until('solo', 3000, solo_of(st))
        self.assertEqual(['proxy absent (proof-of-token failed); running solo'],
                         warns(st))
        h, direct = bound_acme(st)
        self.assertEqual('direct', body_text(self.must(h, 'http://api.test/x')))
        self.assertEqual(1, len(direct))
        self.assertEqual('Bearer ' + ATTACH_VALUE,
                         direct[0]['def']['headers']['authorization'])
        for call in fake.all():
            self.assertEqual('/v1/health', call.path,
                             'nothing but the probe reaches it')

    def test_a_proxy_whose_proof_is_wrong_reads_as_absence(self):
        self.cannot_prove('wrong')

    def test_a_proxy_with_no_proof_reads_as_absence(self):
        self.cannot_prove('none')

    def test_a_proxy_whose_proof_is_not_ascii_reads_as_absence(self):
        self.cannot_prove('latin1')

    def test_require_fails_each_operation_naming_the_cause(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake()
        fake.stop()
        self.set_env('VOXGIG_STATION_URL', fake.url)
        st = self.attach_station(proxy='require')
        h, direct = bound_acme(st)
        err = self.code(h, 'http://api.test/x')
        self.assertEqual('station_no_proxy', err.code)
        self.assertIn('(not found)', str(err))
        self.assertEqual(0, len(direct), 'no request leaves the process unproxied')

    def test_require_waits_for_the_probe_then_sends_through_the_proxy(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake()
        self.set_env('VOXGIG_STATION_URL', fake.url)
        st = self.attach_station(proxy='require')
        h, direct = bound_acme(st)
        self.assertEqual(201, self.must(h, 'http://api.test/x')['status'])
        self.assertEqual(0, len(direct))

    def test_r2_never_resolves_in_process(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always({
            'state': 'approved', 'resolve': 'proxy', 'ttlSeconds': 300,
            'grant': 'g1', 'grantTtlSeconds': 900}))
        st = self.attach_station(proxy=fake.url, sdk=VIA_PROXY)
        h, _ = bound_acme(st)
        self.assertEqual(201, self.must(h, 'http://api.test/x')['status'])
        fwd = fake.calls('/v1/forward')[0]
        self.assertEqual('g1', fwd.get('Station-Grant'))
        self.assertEqual([], fwd.values('Station-Redact'))
        self.assertEqual('Bearer [station:acme]',
                         env_of(fwd)['headers']['authorization'])
        self.assertEqual('R2', st.plugins()[0]['rung'])

    def test_r2_without_a_proxy_fails_closed(self):
        self.with_token('')
        st = self.attach_station(sdk=VIA_PROXY)
        h, direct = bound_acme(st)
        err = self.code(h, 'http://api.test/x')
        self.assertEqual('station_no_proxy', err.code)
        self.assertIn('resolve: proxy', str(err))
        self.assertEqual(0, len(direct), 'never falls back to the chain')

    def test_r2_pending_approval_fails_closed_naming_the_approval(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always({
            'state': 'pending', 'resolve': 'library', 'ttlSeconds': 300}))
        st = self.attach_station(proxy=fake.url, sdk=VIA_PROXY)
        h, _ = bound_acme(st)
        err = self.code(h, 'http://api.test/x')
        self.assertEqual('station_no_proxy', err.code)
        self.assertIn('voxgig-station approve acme', str(err))
        self.assertEqual(0, len(fake.calls('/v1/forward')), 'nothing is forwarded')

    def test_the_proxys_refusals_map_onto_the_catalog(self):
        self.with_token(ATTACH_TOKEN)
        answers = {
            'host': (403, [], '{"error":{"code":"station_host_allow",'
                              '"message":"egress denied"}}'),
            'invalid': (400, [], '{"error":{"code":"station_forward_invalid",'
                                 '"message":"bad envelope"}}'),
            'upstream': (502, [], '{"error":{"code":"station_upstream",'
                                  '"message":"upstream request failed: refused"}}'),
        }
        state = {'next': 'host'}
        fake = self.start_fake(forward=lambda env, headers, n: answers[state['next']])
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, _ = bound_acme(st)

        host = self.code(h, 'http://api.test/x')
        self.assertEqual('station_host_allow', host.code)
        self.assertEqual('station_host_allow: egress denied', str(host))

        state['next'] = 'invalid'
        self.assertEqual('station_protocol', self.code(h, 'http://api.test/x').code)

        state['next'] = 'upstream'
        _, err = h.send('http://api.test/x')
        self.assertIsNotNone(err)
        self.assertNotIsInstance(err, StationError)
        self.assertIn('upstream request failed', str(err))
        self.assertEqual('attached', st.status()['mode'], 'a refusal is not a lost proxy')

    def test_an_expired_grant_re_registers_once(self):
        self.with_token(ATTACH_TOKEN)

        def forward(env, headers, n):
            if 1 == n:
                return 403, [], ('{"error":{"code":"station_grant_expired",'
                                 '"message":"expired"}}')
            return 200, [('Station-Status', '200')], 'ok'
        fake = self.start_fake(binding=always({
            'state': 'approved', 'resolve': 'proxy', 'ttlSeconds': 300,
            'grant': 'g', 'grantTtlSeconds': 900, 'version': 1}),
            forward=forward, policy=lambda instance, version, n: None)
        st = self.attach_station(proxy=fake.url, sdk=VIA_PROXY)
        h, _ = bound_acme(st)
        self.until('a poll', 3000, lambda: 1 == len(fake.calls('/v1/policy/acme')))
        self.assertEqual('ok', body_text(self.must(h, 'http://api.test/x')))
        self.assertEqual(['s1', 's2'], [c.get('Station-Session')
                                        for c in fake.calls('/v1/forward')])
        self.until('the old session is ended', 3000, ended(fake, 's1'))
        self.until('and its poll, while the new one holds', 3000, lambda:
                   2 == len(fake.calls('/v1/policy/acme')) and 1 == len(fake.cuts()))
        self.assertEqual(['/v1/policy/acme'], fake.cuts())

    def test_a_lost_proxy_degrades_r1_to_direct(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(closes=True)
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        fake.stop()

        self.assertEqual('direct', body_text(self.must(h, 'http://api.test/x')))
        self.assertEqual(1, len(direct))
        self.assertEqual('solo', st.status()['mode'])
        self.assertTrue(any(w.startswith('proxy absent (lost: ECONNREFUSED)')
                            for w in warns(st)), warns(st))

    def test_a_credential_in_the_url_goes_directly_with_one_warning(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake()
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)
        fullurl = 'http://api.test/x?key=' + quote_plus(h.options['apikey'])
        self.must(h, fullurl)
        self.must(h, fullurl)
        self.assertEqual(2, len(direct))
        self.assertEqual(0, len(fake.calls('/v1/forward')), 'the proxy never sees it')
        self.assertEqual(1, warns_with(st, 'goes in the URL'), warns(st))

    def test_an_r2_placeholder_in_the_url_fails_closed(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always({
            'state': 'approved', 'resolve': 'proxy', 'ttlSeconds': 300,
            'grant': 'g1', 'grantTtlSeconds': 900}))
        st = self.attach_station(proxy=fake.url, sdk=VIA_PROXY)
        h, direct = bound_acme(st)
        err = self.code(h, 'http://api.test/x?key=' + quote_plus(h.options['apikey']))
        self.assertEqual('station_no_proxy', err.code)
        self.assertIn('goes in the URL', str(err))
        self.assertEqual(0, len(direct))
        self.assertEqual(0, len(fake.calls('/v1/forward')), 'nothing is sent')

    def test_a_credential_in_the_url_rides_as_station_credential(self):
        self.with_token(ATTACH_TOKEN)
        value = 'sk live/1&é'
        fake = self.start_fake(binding=always(carries_binding()))
        st = self.attach_station(proxy=fake.url, value=value)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)
        fullurl = 'http://api.test/x?key=' + quote_plus(h.options['apikey']) + '&q=1'
        self.assertEqual(201, self.must(h, fullurl)['status'])
        self.assertEqual(0, len(direct))
        fwd = fake.calls('/v1/forward')[0]
        self.assertEqual('sk%20live%2F1%26%C3%A9', fwd.get('Station-Credential'))
        self.assertEqual('authorization', fwd.get('Station-Redact'))
        env = env_of(fwd)
        self.assertEqual(fullurl, env['url'])
        self.assertEqual('Bearer ' + value, env['headers']['authorization'])
        self.assertEqual(0, warns_with(st, 'goes in the URL'))
        self.assertFalse(events_hold(st, 'sk%20live'), 'no event carries the value')

    def test_an_r2_placeholder_in_the_url_goes_to_a_proxy_that_carries_url(self):
        self.with_token(ATTACH_TOKEN)
        binding = dict(carries_binding(), resolve='proxy', grant='g1',
                       grantTtlSeconds=900)
        fake = self.start_fake(binding=always(binding))
        st = self.attach_station(proxy=fake.url, sdk=VIA_PROXY)
        h, direct = bound_acme(st)
        fullurl = 'http://api.test/x?key=' + quote_plus(h.options['apikey'])
        self.assertEqual(201, self.must(h, fullurl)['status'])
        self.assertEqual(0, len(direct))
        fwd = fake.calls('/v1/forward')[0]
        self.assertEqual('g1', fwd.get('Station-Grant'))
        self.assertEqual([], fwd.values('Station-Credential'),
                         'the library holds no value to send')
        self.assertEqual(fullurl, env_of(fwd)['url'])

    def test_bytes_go_as_base64_to_a_proxy_that_carries_body(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always(carries_binding()))
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)

        def sent(extra):
            before = len(fake.calls('/v1/forward'))
            extra['method'] = 'PUT'
            self.assertEqual(201, self.must(h, 'http://api.test/up', extra)['status'])
            return env_of(fake.calls('/v1/forward')[before])

        raw = sent({'body': b'\x00\x01\xfe\xff',
                    'headers': {'content-type': 'application/octet-stream'}})
        self.assertEqual({'base64': 'AAH+/w=='}, raw['body'])
        self.assertEqual('application/octet-stream', raw['headers']['content-type'])
        self.assertEqual('{"a":1}', sent({'body': b'{"a":1}'})['body'],
                         'bytes that are UTF-8 stay text')
        self.assertEqual(0, len(direct), 'nothing goes direct')

    def test_bytes_go_directly_past_a_proxy_that_does_not_carry_body(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake()
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)
        body = bytes([0xff, 0xfe])
        self.must(h, 'http://api.test/up', {'method': 'PUT', 'body': body})
        self.must(h, 'http://api.test/up', {'method': 'PUT', 'body': body})
        self.assertEqual(2, len(direct))
        self.assertEqual(0, len(fake.calls('/v1/forward')), 'the proxy never sees it')
        self.assertIs(body, direct[0]['def']['body'], "the SDK's body goes as it was")
        self.assertEqual(1, warns_with(st, 'is not text'), warns(st))

    def test_a_stream_is_carried_by_no_proxy(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always(carries_binding()))
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)
        body = io.BytesIO(b'\x01')
        self.must(h, 'http://api.test/up', {'method': 'PUT', 'body': body})
        self.assertEqual(1, len(direct))
        self.assertEqual(0, len(fake.calls('/v1/forward')))
        self.assertEqual(0, body.tell(), 'the stream goes unread')
        self.assertEqual(1, warns_with(st, 'neither text nor bytes'), warns(st))

    def test_what_a_forward_carries_follows_the_renewed_binding(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(
            binding=lambda n: carries_binding() if 1 == n else {
                'state': 'approved', 'resolve': 'library', 'ttlSeconds': 300},
            forward=lambda env, headers, n: (
                404, [], '{"error":{"code":"station_no_session","message":"gone"}}'))
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        res = self.must(h, 'http://api.test/x?key=' + quote_plus(h.options['apikey']))
        self.assertEqual('direct', body_text(res))
        self.assertEqual(1, len(fake.calls('/v1/forward')),
                         'the renewed proxy does not carry url, so the second '
                         'attempt never reaches it')
        self.assertEqual(['http://api.test/x?key=' + ATTACH_VALUE],
                         [d['url'] for d in direct])
        self.assertEqual(1, warns_with(st, 'goes in the URL'), warns(st))

    def test_a_status_with_no_body_gets_an_empty_one(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(
            forward=lambda env, headers, n: (200, [('Station-Status', '204')], ''))
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, _ = bound_acme(st)
        res = self.must(h, 'http://api.test/x', {'method': 'DELETE'})
        self.assertEqual(204, res['status'])
        self.assertEqual('', res['body'], 'read whole, as the fetcher reads '
                         'an answer that is not raw')
        self.assertIsNone(res['json']())

    def test_a_raw_success_with_no_body_is_an_empty_stream(self):
        fake, st, h, direct, opctx = self.raw_operation(
            forward=lambda env, headers, n: (
                200, [('Station-Status', env['url'].rsplit('/', 1)[1])], ''))
        for status in (204, 205, 304):
            res = self.must(h, 'http://api.test/raw/' + str(status), None, opctx)
            self.assertEqual(status, res['status'])
            self.assertNotIn('json', res)
            self.assertFalse(isinstance(res['body'], str),
                             'left unread, as the fetcher leaves a raw success')
            self.assertEqual('', body_text(res))
        self.assertEqual([[204, 0], [205, 0], [304, 0]],
                         [[e['http']['status'], e['http']['bytes']]
                          for e in http_events(st)])
        self.assertEqual(0, len(direct))

    def raw_operation(self, **opts):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(**opts)
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)
        opctx = h.op()
        opctx.point = {'response': {'kind': 'raw'}}
        h.begin(opctx)
        return fake, st, h, direct, opctx

    def test_a_raw_answer_reaches_the_sdk_as_a_stream_it_reads_in_parts(self):
        fake, st, h, direct, opctx = self.raw_operation()
        res = self.must(h, 'http://api.test/x', None, opctx)
        self.assertEqual(201, res['status'])
        self.assertNotIn('json', res)
        self.assertLessEqual(1, fake.open_connections(),
                             'the relayed answer holds its connection')
        body = res['body']
        out = body.read(4)
        self.assertEqual(b'{"ec', out)
        self.assertEqual([], http_events(st), 'counted as the SDK reads it')
        while True:
            data = body.read(5)
            if not data:
                break
            out += data
        self.assertEqual(b'{"echo":"http://api.test/x"}', out)
        self.assertEqual([len(out)], [e['http']['bytes'] for e in http_events(st)])
        self.assertEqual(b'', body.read())
        self.until('the relayed connection closed', 3000,
                   lambda: 0 == fake.open_connections())
        h.done(opctx, 'note', 'load')
        self.assertEqual(1, len(http_events(st)))
        self.assertEqual(0, len(direct))

    def test_a_whole_read_of_a_raw_answer_ends_its_connection(self):
        fake, st, h, direct, opctx = self.raw_operation()
        res = self.must(h, 'http://api.test/y', None, opctx)
        data = res['body'].read()
        self.assertEqual(b'{"echo":"http://api.test/y"}', data)
        self.assertEqual([len(data)], [e['http']['bytes'] for e in http_events(st)])
        self.until('the relayed connection closed', 3000,
                   lambda: 0 == fake.open_connections())
        self.assertEqual(0, len(direct))

    def test_a_raw_answer_is_counted_however_the_sdk_reads_it(self):
        lines = b'one\ntwo\nthree\nfour\nfive\n'
        fake, st, h, direct, opctx = self.raw_operation(
            forward=lambda env, headers, n: (200, [('Station-Status', '200')], lines))
        body = self.must(h, 'http://api.test/x', None, opctx)['body']
        got = body.readline()
        into = bytearray(4)
        got += into[:body.readinto(into)]
        got += body.read1(3)
        got += b''.join(body.readlines(1))
        self.assertEqual([], http_events(st), 'not before the end')
        for line in body:
            got += line
        self.assertEqual(lines, got)
        self.assertEqual([len(lines)], [e['http']['bytes'] for e in http_events(st)])
        self.assertEqual(b'', body.readline(), 'the end stays the end')
        self.until('the relayed connection closed', 3000,
                   lambda: 0 == fake.open_connections())
        self.assertEqual(0, len(direct))

    def test_a_raw_answer_that_ends_its_connection_ends_it_when_closed_part_read(self):
        fake, st, h, direct, opctx = self.raw_operation(
            stall=['/v1/forward'], closes=True)
        body = self.must(h, 'http://api.test/x', None, opctx)['body']
        self.assertEqual(b'{"ec', body.read(4))
        body.close()
        self.until('the relayed connection cut', 3000,
                   lambda: fake.was_cut('/v1/forward'))
        self.assertEqual([4], [e['http']['bytes'] for e in http_events(st)])
        self.assertEqual(-1, body._inner._exchange.sock.fileno(),
                         'the socket the answer took is closed, not left to the collector')

    def test_closing_a_raw_answer_ends_a_read_waiting_on_it(self):
        fake, st, h, direct, opctx = self.raw_operation(stall=['/v1/forward'])
        body = self.must(h, 'http://api.test/x', None, opctx)['body']
        self.assertEqual(b'{"ec', body.read(4))
        reader = threading.Thread(target=lambda: body.read(10), daemon=True)
        reader.start()
        time.sleep(0.2)
        closer = threading.Thread(target=body.close, daemon=True)
        closer.start()
        closer.join(3)
        reader.join(3)
        self.assertFalse(closer.is_alive(), 'the close returns')
        self.assertFalse(reader.is_alive(), 'the read ends')
        self.until('the relayed connection cut', 3000,
                   lambda: fake.was_cut('/v1/forward'))

    def test_warm_never_resolves_an_r2_secret_in_process(self):
        self.with_token('')
        st = self.attach_station(sdk={
            'acme': {'resolve': 'proxy'}, 'acme$later': {'resolve': 'proxy'}})
        bound_acme(st)
        self.assertEqual({'warmed': [], 'missed': ['acme', 'acme$later']},
                         st.warm(['acme', 'acme$later']),
                         'the memory store holds ACME_APIKEY, so a local '
                         'resolution would have warmed it')

    def test_an_auto_station_reattaches_once_the_proxy_is_back(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(closes=True)
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        fake.stop()
        self.must(h, 'http://api.test/x')
        self.assertEqual('solo', st.status()['mode'])

        back = self.start_fake(port=fake.port)
        time.sleep(1.1)
        self.must(h, 'http://api.test/x')
        self.until('attached again', 3000, attached_of(st))
        self.until('a session again', 3000, sessions_of(st))
        self.assertEqual(201, self.must(h, 'http://api.test/x')['status'])
        self.assertEqual(2, len(direct), 'only the operations before reattaching go direct')
        self.assertLess(0, len(back.calls('/v1/forward')))

    def test_a_failed_reprobe_waits_out_the_next_backoff(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(closes=True)
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, _ = bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        fake.stop()
        self.must(h, 'http://api.test/x')
        self.assertEqual('solo', st.status()['mode'])

        back = self.start_fake(proof='wrong', port=fake.port)
        time.sleep(1.1)
        self.must(h, 'http://api.test/x')
        self.until('one failed reprobe', 3000, lambda: (
            1 == len(back.calls('/v1/health')) and
            'solo' == st.status()['proxy']['state']))
        for _ in range(5):
            self.must(h, 'http://api.test/x')
        time.sleep(0.1)
        self.assertEqual(1, len(back.calls('/v1/health')),
                         'the next probe waits for the doubled backoff')

    def test_require_reads_the_token_file_again_before_each_reprobe(self):
        home = self.with_token('')
        fake = self.start_fake()
        self.set_env('VOXGIG_STATION_URL', fake.url)
        st = self.attach_station(proxy='require')
        h, direct = bound_acme(st)
        self.assertEqual('station_no_proxy', self.code(h, 'http://api.test/x').code)

        write_token(home)
        time.sleep(1.1)
        self.assertEqual(201, self.must(h, 'http://api.test/x')['status'])
        self.assertEqual(0, len(direct))

    def test_heartbeats_keep_an_idle_session_inside_a_short_ttl(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always({
            'state': 'approved', 'resolve': 'library', 'ttlSeconds': 0.3}))
        st = self.attach_station(proxy=fake.url)
        bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        self.until('two heartbeats', 2000, lambda: 2 <= len([
            c for c in fake.calls('/v1/events')
            if '' == c.body and 's1' == c.get('Station-Session')]))

    def test_close_sends_the_events_queued_behind_a_batch_in_flight(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(delay=lambda path, body, n: 400 if (
            '/v1/events' == path and '/one' in body) else 0)
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, _ = bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        self.must(h, 'http://api.test/one')
        self.until('the first batch', 3000, lambda: '/one' in fake.posted_paths())
        self.must(h, 'http://api.test/two')
        st.close()
        self.assertEqual(['/one', '/two'], fake.posted_paths())

    def test_a_session_that_registers_while_the_link_closes_is_ended(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(delay=lambda path, body, n: 200 if (
            '/v1/register' == path and 2 == n) else 0)
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        bound_named(st, 'beta')
        self.until('the second registration', 3000,
                   lambda: 2 == len(fake.calls('/v1/register')))
        st.close()
        self.assertEqual([('DELETE', 's1'), ('DELETE', 's2')], sorted(
            (c.method, c.get('Station-Session')) for c in fake.calls('/v1/session')))

    def test_a_registration_that_settles_while_the_link_closes_posts_its_events_then_ends(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(delay=lambda path, body, n: 300 if (
            '/v1/register' == path and 2 == n) else 0)
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        bound_named(st, 'beta')
        self.until('the second registration', 3000,
                   lambda: 2 == len(fake.calls('/v1/register')))
        started = time.monotonic()
        st.close()
        self.assertLess(time.monotonic() - started, 1.0)
        seen = fake.all()
        under = [i for i, c in enumerate(seen) if 's2' == c.get('Station-Session')]
        posted = [i for i in under if '/v1/events' == seen[i].path]
        ended = [i for i in under if '/v1/session' == seen[i].path]
        self.assertTrue(posted and ended and posted[0] < ended[0], [
            (c.method, c.path, c.get('Station-Session')) for c in seen])
        self.assertEqual([('construct', 'beta')], [
            (ev['kind'], ev['plugin']) for ev in
            (json.loads(line) for line in seen[posted[0]].body.split('\n') if line)])

    def test_an_event_queued_while_the_link_closes_starts_no_flush(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(
            delay=lambda path, body, n: 600 if '/v1/session' == path else 0)
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, _ = bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        closing = threading.Thread(target=st.close)
        closing.start()
        self.until("the close's end of the session", 3000,
                   lambda: 0 < len(fake.calls('/v1/session')))
        self.must(h, 'http://api.test/late')
        closing.join()
        self.assertNotIn('/late', fake.posted_paths())

    def test_a_create_clone_registers_as_the_declared_instance(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always({
            'state': 'approved', 'resolve': 'proxy', 'ttlSeconds': 300,
            'grant': 'g1', 'grantTtlSeconds': 900}))
        reset_factories()
        self.addCleanup(reset_factories)
        provide('acme', {'construct': AcmeSDK, 'config': AcmeSDK.config})
        st = self.attach_station(proxy=fake.url, sdk={'acme$prod': {'resolve': 'proxy'}})
        client = st.create('acme$prod')
        res, err = client.utility.fetcher(
            types.SimpleNamespace(client=client, point=None), 'http://api.test/x',
            {'method': 'GET',
             'headers': {'authorization': 'Bearer ' + client.options['apikey']}})
        self.assertIsNone(err)
        self.assertEqual(201, res['status'])
        reg = json.loads(fake.calls('/v1/register')[0].body)
        self.assertEqual('acme$prod', reg['instance'])
        self.assertEqual('acme$prod', fake.calls('/v1/forward')[0].get('Station-Plugin'))
        self.assertEqual(['acme$1'], [p['name'] for p in st.plugins()])

    def test_a_probe_that_stalls_after_its_headers_fails_at_its_deadline(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(stall=['/v1/health'])
        st = self.attach_station(proxy=fake.url)
        self.until('solo', 3000, solo_of(st))
        self.assertEqual(['proxy absent (not found: timed out); running solo'], warns(st))
        self.until('the probe cut', 3000, lambda: fake.was_cut('/v1/health'))

    def test_a_lookup_that_stalls_ends_at_its_deadline(self):
        def stalls(host, port):
            time.sleep(3)
            return []

        def finds(host, port):
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', port))]

        def refuses(host, port):
            raise AssertionError('an address needs no lookup')

        started = time.monotonic()
        with self.assertRaises(proxylink.TimedOut):
            proxylink._resolve('proxy.example', 8080, started + 0.3, stalls)
        self.assertLess(time.monotonic() - started, 1.5, 'at the deadline, not the lookup')

        until = time.monotonic() + 0.3
        self.assertEqual(finds('', 8080), proxylink._resolve('proxy.example', 8080, until, finds))
        for host in ('127.0.0.1', '::1'):
            found = proxylink._resolve(host, 8080, until, refuses)
            self.assertEqual((host, 8080), found[0][4][:2])

    def test_a_probe_whose_lookup_stalls_fails_at_its_deadline(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake()
        port = urlsplit(fake.url).port
        system = proxylink._lookup

        def stalls(host, _port):
            time.sleep(3)
            return system('127.0.0.1', port)

        proxylink._lookup = stalls
        self.addCleanup(setattr, proxylink, '_lookup', system)
        st = self.attach_station(proxy='http://proxy.example:%d' % port)
        self.until('solo', 2500, solo_of(st))
        self.assertEqual(['proxy absent (not found: timed out); running solo'], warns(st))
        self.assertEqual([], fake.calls('/v1/health'), 'the probe ended before the lookup')

    def test_a_names_addresses_are_tried_in_turn_until_one_answers(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake()
        port = urlsplit(fake.url).port
        system = proxylink._lookup

        # The fake listens on 127.0.0.1 alone, so neither address before it
        # answers, and ::1 may have no socket at all.
        def finds(_host, _port):
            return [found for ip in ('::1', '127.0.0.2', '127.0.0.1')
                    for found in socket.getaddrinfo(ip, port, type=socket.SOCK_STREAM,
                                                    flags=socket.AI_NUMERICHOST)]

        proxylink._lookup = finds
        self.addCleanup(setattr, proxylink, '_lookup', system)
        st = self.attach_station(proxy='http://proxy.example:%d' % port)
        self.until('attached', 3000, attached_of(st))
        h, _ = bound_acme(st)
        self.assertEqual(201, self.must(h, 'http://api.test/x')['status'])

    def test_a_probe_answered_on_a_closing_connection_fails_at_its_deadline(self):
        # A byte comes sooner than the socket's own timeout, so only the
        # deadline ends the read, on the socket the answer took.
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(trickle=['/v1/health'], closes=True)
        st = self.attach_station(proxy=fake.url)
        self.until('solo', 3000, solo_of(st))
        self.assertEqual(['proxy absent (not found: timed out); running solo'], warns(st))
        self.until('the probe cut', 3000, lambda: fake.was_cut('/v1/health'))

    def test_a_registration_that_stalls_detaches_at_its_deadline(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(stall=['/v1/register'])
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        bound_acme(st)
        self.until('solo', 7000, solo_of(st))
        self.assertIn('proxy absent (lost: timed out); running solo', warns(st))
        self.until('the registration cut', 3000, lambda: fake.was_cut('/v1/register'))

    def test_a_callers_cancellation_leaves_the_link_attached(self):
        # The SDK's transport runs to its end, and the pipeline reads a set
        # signal after it: a forward the signal outlived is no lost proxy.
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(hold=[1])
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, direct = bound_acme(st)
        self.until('a session', 3000, sessions_of(st))

        signal = threading.Event()
        done = []
        sender = threading.Thread(target=lambda: done.append(
            h.send('http://api.test/x', {'signal': signal})))
        sender.start()
        self.until('the forward', 3000, lambda: 0 < len(fake.calls('/v1/forward')))
        signal.set()
        fake.release()
        sender.join(10)
        self.assertEqual(1, len(done))
        res, err = done[0]
        self.assertIsNone(res)
        self.assertEqual('request aborted', str(err))
        self.assertEqual('attached', st.status()['mode'])
        self.assertEqual(1, len(st.status()['proxy']['sessions']))
        self.assertEqual(201, self.must(h, 'http://api.test/x')['status'])
        self.assertEqual(0, len(direct), 'nothing goes around the proxy')
        self.assertEqual([], [w for w in warns(st) if w.startswith('proxy absent')])

    def test_a_text_body_travels_as_the_sdk_sends_it(self):
        # The SDK's own send names no content type it was not given.
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake()
        st = self.attach_station(proxy=fake.url)
        self.until('attached', 3000, attached_of(st))
        h, _ = bound_acme(st)
        self.must(h, 'http://api.test/form', {'method': 'POST', 'body': 'a=1'})
        env = env_of(fake.calls('/v1/forward')[0])
        self.assertEqual('a=1', env['body'])
        self.assertNotIn('content-type', env['headers'])

    def test_an_approval_given_after_registering_takes_effect_at_the_next_operation(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=lambda n: {
            'state': 'pending', 'resolve': 'library', 'ttlSeconds': 300,
        } if 1 == n else {
            'state': 'approved', 'resolve': 'proxy', 'ttlSeconds': 300,
            'grant': 'g2', 'grantTtlSeconds': 900})
        st = self.attach_station(proxy=fake.url, sdk=VIA_PROXY)
        h, _ = bound_acme(st)
        self.until('a session', 3000, sessions_of(st))
        self.assertEqual(201, self.must(h, 'http://api.test/x')['status'])
        self.assertEqual('g2', fake.calls('/v1/forward')[0].get('Station-Grant'))

    def test_a_session_polls_its_policy_from_the_bindings_version_and_registers_again_once_it_moves(self):
        self.with_token(ATTACH_TOKEN)
        polled = []
        approved = threading.Event()

        def policy(instance, version, n):
            polled.append((instance, version))
            if 1 == n and approved.wait(5):
                return {'version': 2}
            return None
        fake = self.start_fake(binding=lambda n: {
            'state': 'pending' if 1 == n else 'approved', 'resolve': 'library',
            'ttlSeconds': 300, 'version': n}, policy=policy)
        st = self.attach_station(proxy=fake.url)
        bound_acme(st)
        self.until('a poll', 3000, lambda: 1 == len(polled))
        self.assertEqual(['pending'], states(st))
        approved.set()
        self.until('a poll from the version that moved', 3000, lambda: 2 == len(polled))
        self.assertEqual([('acme', 1), ('acme', 2)], polled)
        self.assertEqual(['approved'], states(st))
        self.until('the session the old policy bound is ended', 3000, ended(fake, 's1'))
        self.assertEqual([], fake.cuts())
        started = time.monotonic()
        st.close()
        self.assertLess(time.monotonic() - started, 1, 'close waits on no poll')
        self.until('close ended the held poll', 1000, lambda: 1 == len(fake.cuts()))
        self.assertEqual(['/v1/policy/acme'], fake.cuts())

    def test_a_policy_that_moves_while_its_instance_registers_registers_it_again(self):
        self.with_token(ATTACH_TOKEN)
        polled = []

        def policy(instance, version, n):
            polled.append(version)
            return {'version': 2} if 1 == n else None
        fake = self.start_fake(binding=lambda n: {
            'state': 'pending' if 1 == n else 'approved', 'resolve': 'library',
            'ttlSeconds': 300, 'version': n}, policy=policy)
        st = self.attach_station(proxy=fake.url)
        link = st._link
        register = link._register

        # The registering worker lingers after publishing its session, while
        # the poll that session started is answered.
        def lingers(*args):
            s = register(*args)
            time.sleep(0.3)
            return s
        link._register = lingers
        bound_acme(st)
        self.until('a poll from the version that moved', 3000, lambda: 2 == len(polled))
        self.assertEqual([1, 2], polled)
        self.assertEqual(['approved'], states(st))
        self.assertEqual(2, len(fake.calls('/v1/register')))
        self.until('the session the old policy bound is ended', 3000, ended(fake, 's1'))

    def test_a_poll_answered_at_the_same_version_is_held_again_and_one_that_fails_waits_for_the_heartbeat(self):
        for how, failed in (('refused', {'status': 500}), ('cut short', {'cut': True})):
            with self.subTest(how):
                self.with_token(ATTACH_TOKEN)
                polled = []

                def policy(instance, version, n):
                    polled.append(version)
                    return {'version': version} if 3 > n else failed if 3 == n else None
                fake = self.start_fake(binding=always({
                    'state': 'approved', 'resolve': 'library', 'ttlSeconds': 300,
                    'version': 4}), policy=policy)
                st = self.attach_station(proxy=fake.url)
                bound_acme(st)
                self.until('three polls', 3000, lambda: 3 == len(polled))
                time.sleep(0.4)
                self.assertEqual([4, 4, 4], polled,
                                 'nothing polls again before the heartbeat')
                self.assertEqual(1, len(fake.calls('/v1/register')),
                                 'an unmoved version registers nothing')
                self.assertEqual('attached', st.status()['mode'],
                                 'a failed poll is not a lost proxy')
                st.close()

    # Each is JSON to some library, and to JSON.parse none.
    def test_a_registration_that_is_not_json_is_refused_and_a_polls_answer_waits_for_the_heartbeat(self):
        for what, spoil in (('NaN', lambda text: text[:-1] + ',"x":NaN}'),
                            ('a comment', lambda text: text + '/**/'),
                            ('a leading zero', lambda text: text[:-1] + ',"x":01}')):
            with self.subTest(what):
                self.with_token(ATTACH_TOKEN)

                def spoils(at):
                    return lambda path, text: spoil(text) if path.startswith(at) else text
                refusing = self.start_fake(raw=spoils('/v1/register'))
                st = self.attach_station(proxy=refusing.url)
                self.until('attached', 3000, attached_of(st))
                bound_acme(st)
                self.until('solo', 3000, solo_of(st))
                self.assertEqual(
                    ['proxy absent (register refused: status 200); running solo'], warns(st))
                st.close()

                moving = self.start_fake(binding=always({
                    'state': 'approved', 'resolve': 'library', 'ttlSeconds': 300,
                    'version': 4}), policy=lambda instance, version, n: {'version': 5},
                    raw=spoils('/v1/policy/'))
                st = self.attach_station(proxy=moving.url)
                bound_acme(st)
                self.until('a poll', 3000, lambda: 0 < len(moving.calls('/v1/policy/acme')))
                time.sleep(0.3)
                self.assertEqual((1, 1), (len(moving.calls('/v1/register')),
                                          len(moving.calls('/v1/policy/acme'))))
                self.assertEqual('attached', st.status()['mode'])
                st.close()

    def test_the_heartbeat_starts_a_refused_poll_again(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always({
            'state': 'approved', 'resolve': 'library', 'ttlSeconds': 0.6,
            'version': 1}), policy=lambda instance, version, n: {'status': 500})
        st = self.attach_station(proxy=fake.url)
        bound_acme(st)
        self.until('three polls', 2000,
                   lambda: 3 <= len(fake.calls('/v1/policy/acme')))

    def test_losing_the_proxy_ends_the_held_poll(self):
        self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always({
            'state': 'approved', 'resolve': 'library', 'ttlSeconds': 300,
            'version': 1}), forward=lambda env, headers, n: (
                401, [], '{"error":{"code":"station_token_allow","message":"no"}}'))
        st = self.attach_station(proxy=fake.url)
        h, _ = bound_acme(st)
        self.until('a poll', 3000, lambda: 1 == len(fake.calls('/v1/policy/acme')))
        self.must(h, 'http://api.test/x')
        self.assertEqual('solo', st.status()['mode'])
        self.until('the poll is cut', 1000, lambda: 1 == len(fake.cuts()))
        self.assertEqual(['/v1/policy/acme'], fake.cuts())

    def test_a_poll_cancelled_before_its_request_is_out_is_cut_once_it_is(self):
        cut = []
        exchange = types.SimpleNamespace(cut=lambda: cut.append(True))
        early = proxylink._Poll()
        early.cancel()
        self.assertEqual([], cut)
        early.started(exchange)
        self.assertEqual([True], cut)
        late = proxylink._Poll()
        late.started(exchange)
        self.assertEqual([True], cut)
        late.cancel()
        self.assertEqual([True, True], cut)

    def test_a_held_poll_keeps_no_program_open(self):
        home = self.with_token(ATTACH_TOKEN)
        fake = self.start_fake(binding=always({
            'state': 'approved', 'resolve': 'library', 'ttlSeconds': 300,
            'version': 1}))
        # Bound, and kept alive by its stdin alone until the test lets it go.
        program = '\n'.join([
            'import os, sys',
            'sys.path.insert(0, sys.argv[1])',
            'import attachkit',
            'os.environ["HOME"] = sys.argv[3]',
            'st = attachkit.Station({"proxy": sys.argv[2], "config": {',
            '    "station": 1, "profiles": {"default": {}}}})',
            'attachkit.bound_acme(st)',
            'sys.stdin.read()',
        ])
        child = subprocess.Popen(
            [sys.executable, '-c', program, os.path.dirname(os.path.abspath(__file__)),
             fake.url, home],
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
        try:
            self.until('a poll', 5000, lambda: 1 == len(fake.calls('/v1/policy/acme')))
            child.stdin.close()
            self.assertEqual(0, child.wait(3), 'the program ended with its poll held')
        finally:
            child.kill()
            child.wait()


def states(st):
    return [s['state'] for s in st.status()['proxy']['sessions']]


def ended(fake, sid):
    return lambda: any('DELETE' == c.method and sid == c.get('Station-Session')
                       for c in fake.calls('/v1/session'))


class AcmeSDK:
    """A generated py SDK in miniature: features from `extend`, inited
    with the station entry of the feature list the station composed."""

    config = sdk_config('acme')

    def __init__(self, options):
        self.options = dict(options)
        self.mode = 'live'
        self.features = []
        self.direct = []
        self.utility = FakeUtility(self._direct)
        ctx = FakeCtx(self, self.utility, self.options, self.config)
        fopts = next((f for f in self.options.get('feature') or []
                      if 'station' == f.get('name')), {})
        for f in self.options.get('extend') or []:
            self.features.append(f)
            f.init(ctx, fopts)

    def _direct(self, fctx, fullurl, fetchdef):
        self.direct.append(fullurl)
        return {'status': 200, 'headers': {}, 'body': 'direct'}, None


# --- app_name: the pyproject.toml the canonical's package.json stands for ---

class TestAppName(unittest.TestCase):

    def test_app_name(self):
        top = tempfile.mkdtemp(prefix='station-app-')
        self.addCleanup(shutil.rmtree, top, True)

        def put(rel, text):
            file = os.path.join(top, rel)
            os.makedirs(os.path.dirname(file), exist_ok=True)
            with open(file, 'w', encoding='utf-8') as handle:
                handle.write(text)
        for folder in ('repo/.git', 'repo/a/b/c', 'bare/.git', 'bare/src'):
            os.makedirs(os.path.join(top, folder))
        put('repo/pyproject.toml', '[project]\nname = "outer"\nversion = "1"\n')
        put('repo/a/pyproject.toml', '# [project]\n# name = "commented"\n')
        put('repo/a/b/pyproject.toml', '[tool.x]\nname = "a-tool"\n')
        put('repo/inner/pyproject.toml',
            '[ project ]\nname = "inner"  # the application\n')
        put('repo/quoted/pyproject.toml', "[project]\nname = 'single-quoted'\n")
        put('pyproject.toml', '[project]\nname = "beyond-the-repository"\n')

        for root, main, want in (
                ('repo/inner', '/srv/main.py', 'inner'),
                ('repo/quoted', '/srv/main.py', 'single-quoted'),
                ('repo/a/b/c', '/srv/main.py', 'outer'),
                ('bare/src', '/srv/main.py', 'main.py'),
                ('bare/src', '', '')):
            self.assertEqual(want, app_name(os.path.join(top, root), main),
                             root + ' ' + repr(main))


if __name__ == '__main__':
    unittest.main()
