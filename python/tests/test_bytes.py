# RUN: python3 -m unittest discover -s tests -p test_bytes.py
#
# typescript/test/event.test.ts's 'http-event bytes', against the bodies a
# py SDK's fetcher returns: text it has read in full, or a raw reader it
# has not. go/bytes_test.go is the suite this one ports.

import io
import time
import unittest

from attachkit import Harness, http_events

from voxgig_station import Station


class Chunks:
    """Each part its own read; a whole read takes what is left."""

    def __init__(self, parts):
        self.parts = [p.encode('utf-8') for p in parts]
        self.closed = False

    def read(self, size=-1):
        if not self.parts:
            return b''
        if size is None or 0 > size:
            out = b''.join(self.parts)
            self.parts = []
            return out
        out, rest = self.parts[0][:size], self.parts[0][size:]
        if rest:
            self.parts[0] = rest
        else:
            self.parts.pop(0)
        return out

    def close(self):
        self.closed = True


def answering(answer):
    seen = [0]

    def fetcher(fctx, fullurl, fetchdef):
        seen[0] += 1
        return answer(seen[0]), None
    return fetcher


def numbered(n):
    """n x's then 10n y's, each part its own read."""
    return {'status': 500 + n, 'headers': {},
            'body': Chunks(['x' * n, 'y' * (10 * n)])}


def read_all(body):
    out = b''
    while True:
        data = body.read(64)
        if not data:
            return out
        out += data


def read_once(body):
    return body.read(64)


class TestHttpEventBytes(unittest.TestCase):

    def off_station(self):
        st = Station({'proxy': 'off', 'config': {'station': 1, 'profiles': {
            'default': {'secrets': {'providers': [
                {'kind': 'memory', 'values': {'VAULT_APIKEY': 'v'}}]}}}}})
        self.addCleanup(st.close)
        return st

    def sizes(self, st):
        return [(e['http']['status'], e['http']['bytes']) for e in http_events(st)]

    def body_of(self, h, opctx=None):
        res, err = h.fetch('https://h/x', {'method': 'GET'}, opctx)
        self.assertIsNone(err)
        body = res['body']
        self.assertTrue(callable(getattr(body, 'read', None)), repr(body))
        return body

    def test_bytes_of_a_body_with_no_length_are_counted_as_the_sdk_reads_it(self):
        st = self.off_station()
        h = Harness(st, 'vault', answering(lambda n: {
            'status': 200, 'headers': {},
            'body': Chunks(['{"a":', '"café"', '}'])}))

        body = self.body_of(h)
        self.assertEqual([], self.sizes(st), 'not before the body ends')
        time.sleep(0.2)
        self.assertEqual('{"a":"café"}', read_all(body).decode('utf-8'))
        self.assertEqual([(200, 13)], self.sizes(st),
                         'twelve characters, one of them two bytes')
        took = http_events(st)[0]['http']['durationMs']
        self.assertLess(took, 150, 'timed to the headers, not the body')

    def test_bytes_of_a_declared_content_length_are_reported_at_once(self):
        st = self.off_station()
        h = Harness(st, 'vault', answering(lambda n: {
            'status': 201, 'headers': {'content-length': '7'},
            'body': Chunks(['{"a":1}'])}))

        self.body_of(h)
        self.assertEqual([(201, 7)], self.sizes(st), 'the body unread')

    def test_bytes_of_text_read_in_full_are_its_length_and_the_mocks_are_none(self):
        st = self.off_station()
        h = Harness(st, 'vault', answering(lambda n: {
            'status': 200, 'headers': {}, 'body': 'café'} if 1 == n else {
            'status': 200, 'body': b'not-used'}))

        for _ in range(2):
            _, err = h.fetch('https://h/x', {'method': 'GET'})
            self.assertIsNone(err)
        self.assertEqual([(200, 5), (200, 0)], self.sizes(st),
                         "bytes, not characters; and the mock's body is no response's")

    def test_bytes_are_counted_however_the_sdk_reads_the_body(self):
        st = self.off_station()
        text = b'one\ntwo\nthree\nfour\nfive\n'
        h = Harness(st, 'vault', answering(lambda n: {
            'status': 200, 'headers': {}, 'body': io.BytesIO(text)}))

        body = self.body_of(h)
        got = body.readline()
        into = bytearray(4)
        got += into[:body.readinto(into)]
        got += body.read1(3)
        got += b''.join(body.readlines(1))
        self.assertEqual([], self.sizes(st), 'not before the end')
        for line in body:
            got += line
        self.assertEqual(text, got)
        self.assertEqual([(200, len(text))], self.sizes(st))

    def test_a_body_a_with_block_leaves_is_counted_at_its_close(self):
        st = self.off_station()
        h = Harness(st, 'vault', answering(numbered))

        with self.body_of(h) as body:
            read_once(body)
        self.assertEqual([(501, 1)], self.sizes(st))
        self.assertTrue(body._inner.closed, 'the close reaches the body')

    def test_a_whole_read_ends_the_body_and_an_empty_one_does_not(self):
        st = self.off_station()
        h = Harness(st, 'vault', answering(numbered))

        body = self.body_of(h)
        self.assertEqual(b'', body.read(0))
        self.assertEqual([], self.sizes(st), 'a read of nothing ends nothing')
        self.assertEqual(b'x' + b'y' * 10, body.read())
        self.assertEqual([(501, 11)], self.sizes(st), 'at the whole read')

    def test_bytes_of_a_body_left_unread_are_reported_at_the_next_request_or_the_end(self):
        st = self.off_station()
        h = Harness(st, 'vault', answering(numbered))
        opctx = h.op()
        h.begin(opctx)

        self.body_of(h, opctx)
        self.assertEqual([], self.sizes(st), 'unread')
        second = self.body_of(h, opctx)
        self.assertEqual([(501, 0)], self.sizes(st), 'the next request ends the first')
        read_all(second)
        read_once(self.body_of(h, opctx))
        self.assertEqual([(501, 0), (502, 22)], self.sizes(st), 'the second at its end')

        h.done(opctx, 'note', 'load')
        self.assertEqual([(501, 0), (502, 22), (503, 3)], self.sizes(st),
                         'what was read, nothing ahead of it')
        kinds = [e['kind'] for e in st.events()][-2:]
        self.assertEqual(['http', 'op'], kinds,
                         "the response's event goes before its operation's")

    def test_bytes_of_a_body_closed_part_read_are_what_was_read(self):
        st = self.off_station()
        h = Harness(st, 'vault', answering(numbered))
        opctx = h.op()
        h.begin(opctx)

        body = self.body_of(h, opctx)
        read_once(body)
        body.close()
        self.assertEqual([(501, 1)], self.sizes(st), 'at the close')
        self.assertTrue(body._inner.closed, 'the close reaches the body')
        h.done(opctx, 'note', 'load')
        self.assertEqual([(501, 1)], self.sizes(st), 'once')

    def test_close_reports_every_body_still_unread_inside_an_operation_or_outside(self):
        st = self.off_station()
        h = Harness(st, 'vault', answering(numbered))
        opctx = h.op()
        h.begin(opctx)

        first = self.body_of(h)
        second = self.body_of(h)
        read_once(first)
        self.assertEqual([], self.sizes(st),
                         'outside an operation, the next request ends nothing')
        read_all(second)
        self.body_of(h, opctx)
        self.assertEqual([(502, 22)], self.sizes(st), 'the second at its end')

        st.close()
        want = [(502, 22), (501, 1), (503, 0)]
        self.assertEqual(want, self.sizes(st), 'what was read by then')
        read_all(first)
        h.done(opctx, 'note', 'load')
        self.assertEqual(want, self.sizes(st), 'each once')


if __name__ == '__main__':
    unittest.main()
