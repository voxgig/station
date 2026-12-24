# RUN: python3 -m unittest discover -s tests
#
# Focused unit tests for the py port: the ambient contract, the secret
# broker's miss-vs-error distinction and exact-value scrub, the event
# ring, and the binding path (wrap position, placeholder planting,
# copy-on-inject, mock non-injection, hosts policy) against a faithful
# miniature of the py SDK's seams. Integration against a REAL generated
# SDK lives in the consumer validation flow, not here.

import decimal
import functools
import importlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import traceback
import types
import unittest

import isolate  # noqa: F401

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_HERE, '..'))

try:
    import voxgig_sekreto  # noqa: F401
except ImportError:
    # plugin as well as sekreto, and plugin first: sekreto's provider kinds
    # moved onto voxgig/plugin (sekreto 43eb579), so importing sekreto now
    # imports plugin - a sekreto on the path with no plugin beside it
    # raises ModuleNotFoundError rather than resolving.
    for name in ('plugin', 'sekreto'):
        for cand in (os.environ.get(name.upper() + '_HOME'),
                     os.path.join(_HERE, '..', '..', '..', name),
                     os.path.join(_HERE, '..', '..', '..', '..', name),
                     '/workspace/' + name, '/home/user/' + name):
            if cand and os.path.isdir(os.path.join(cand, 'python')):
                sys.path.insert(0, os.path.abspath(os.path.join(cand, 'python')))
                break

from voxgig_station import (  # noqa: E402
    BLOCK_DEFAULTS,
    MERGE_SENSITIVE,
    PROFILE_DEFAULTS,
    Station,
    StationError,
    adapter_feature,
    camelify,
    check_features,
    check_package,
    config_shape,
    factory_for,
    factory_from_module,
    feature_binding,
    load_config,
    load_sync,
    normalize_config,
    normalize_descriptor,
    placeholder_for,
    provide,
    provided,
    reset_factories,
)
from voxgig_station import proxylink  # noqa: E402
from voxgig_station.descriptor import (  # noqa: E402
    canonical_serialize,
    json_text,
    text_of,
)
from voxgig_station.events import EventBuffer  # noqa: E402
from voxgig_station.profile import parse_config  # noqa: E402
from voxgig_station.secrets import SecretBroker  # noqa: E402
from voxgig_station.structhome import structmod  # noqa: E402


CONFIG = {
    'main': {'name': 'GnarlyPets', 'slug': 'gnarly-pets',
             'version': '0.0.1', 'target': 'py'},
    'feature': {'test': {}},
    'options': {
        'base': 'http://localhost:8903',
        'auth': {'prefix': 'Bearer'},
        'entity': {'pet': {}},
    },
    'entity': {'pet': {'name': 'pet', 'fields': [], 'op': {
        'load': {'points': [{'method': 'GET', 'orig': '/api/pet/:pet_id',
                             'parts': ['api', 'pet', ':pet_id']}]}}}},
}


class FakeUtility:
    def __init__(self, fetcher):
        self.fetcher = fetcher


class FakeClient:
    def __init__(self, mode='live'):
        self.mode = mode
        self.features = []


class FakeCtx:
    """The slice of the py SDK context the binding touches."""

    def __init__(self, client, utility, options, config=CONFIG):
        self.client = client
        self.utility = utility
        self.options = options
        self.config = config
        self.op = None
        self.entity = None
        self.result = None


def base_fetcher(log):
    def fetch(fctx, fullurl, fetchdef):
        log.append({'url': fullurl, 'fetchdef': fetchdef})
        return {'status': 200, 'statusText': 'OK',
                'headers': {'content-length': '2'},
                'json': lambda: [], 'body': '[]'}, None
    return fetch


def bind(station, mode='live', options=None, config=CONFIG, log=None,
         fetcher=None):
    log = [] if log is None else log
    client = FakeClient(mode)
    utility = FakeUtility(fetcher or base_fetcher(log))
    options = {'apikey': ''} if options is None else options
    ctx = FakeCtx(client, utility, options, config)
    adapter = adapter_feature(station, None)
    client.features.append(adapter)
    adapter.init(ctx, {'active': True})
    return ctx, log


class TestAmbient(unittest.TestCase):

    def setUp(self):
        Station.reset()

    def tearDown(self):
        Station.reset()

    def test_open_is_idempotent(self):
        a = Station.open({'config': None})
        b = Station.open({'config': None})
        self.assertIs(a, b)
        self.assertIs(a, Station.current())

    def test_open_conflict_is_an_error(self):
        Station.open({'config': None})
        with self.assertRaises(StationError) as caught:
            Station.open({'config': None, 'profile': 'prod'})
        self.assertEqual('station_open_conflict', caught.exception.code)

    def test_current_never_creates(self):
        self.assertIsNone(Station.current())

    def test_close_drops_the_ambient(self):
        st = Station.open({'config': None})
        st.close()
        self.assertIsNone(Station.current())

    def test_isolated_instance_stays_isolated(self):
        st = Station({'config': None})
        self.assertIsNone(Station.current())
        st.close()


class TestSecretBroker(unittest.TestCase):

    def test_miss_is_station_secret_no_value(self):
        broker = SecretBroker([{'kind': 'env'}])
        with self.assertRaises(StationError) as caught:
            broker.value('pets', 'no_such_secret_xyz.apikey')
        self.assertEqual('station_secret_no_value', caught.exception.code)

    def test_store_error_is_station_secret_error(self):
        class Angry:
            def lookup(self, name):
                raise RuntimeError('vault sealed')

            def describe(self):
                return 'angry'
        broker = SecretBroker([Angry()])
        with self.assertRaises(StationError) as caught:
            broker.value('pets', 'a.apikey')
        self.assertEqual('station_secret_error', caught.exception.code)
        self.assertIn('vault sealed', str(caught.exception))

    def test_scrub_has_no_length_floor(self):
        os.environ['T_APIKEY'] = 'ab'
        try:
            broker = SecretBroker([{'kind': 'env'}])
            self.assertEqual('ab', broker.value('t', 't.apikey'))
            # sekreto's own redact() keeps a 4-char floor; the station
            # scrub is absolute (design station.md 7 as revised).
            self.assertEqual('x [redacted] y', broker.scrub('x ab y'))
        finally:
            del os.environ['T_APIKEY']

    def test_hoist_overrides_resolution(self):
        broker = SecretBroker([{'kind': 'env'}])
        broker.hoist('pets', 'resident-key')
        self.assertEqual('resident-key', broker.value('pets', 'missing.apikey'))
        self.assertEqual('[redacted]', broker.scrub('resident-key'))

    def test_a_held_value_inside_another_held_values_encoded_form(self):
        for held in (['%', 'secret!'], ['secret!', '%']):
            with self.subTest(held=held):
                broker = SecretBroker([])
                for i, value in enumerate(held):
                    broker.hoist('k%d' % i, value)
                self.assertEqual('token=[redacted]',
                                 broker.scrub('token=secret%21'))

    def test_forms_that_overlap_in_the_text_are_redacted_as_one_span(self):
        broker = SecretBroker([])
        broker.hoist('a', 'ab!')
        broker.hoist('b', '!c')
        self.assertEqual('x=[redacted]&y=[redacted]',
                         broker.scrub('x=ab%21c&y=!c'))

    def test_sekretos_own_redact_cannot_hide_an_encoded_form(self):
        os.environ['SCRUB_APIKEY'] = 'abcd'
        try:
            broker = SecretBroker([{'kind': 'env'}])
            self.assertEqual('abcd', broker.value('scrub', 'scrub.apikey'))
            broker.hoist('other', 'abcd!x')
            self.assertEqual('k=[redacted]', broker.scrub('k=abcd%21x'))
        finally:
            del os.environ['SCRUB_APIKEY']


class TestSecretRefresh(unittest.TestCase):

    @staticmethod
    def heldstore(answers):
        # A store whose first answer waits for release; later ones come at once.
        entered = threading.Event()
        released = threading.Event()
        calls = []

        class Held:
            def describe(self):
                return 'held'

            def lookup(self, name):
                calls.append(name)
                answer = answers[min(len(calls), len(answers)) - 1]
                if 1 == len(calls):
                    entered.set()
                    released.wait(5)
                return answer
        return Held(), entered, released, calls

    def test_a_refresh_drops_what_the_broker_cached(self):
        store, _, released, calls = self.heldstore(['one', 'two'])
        released.set()
        broker = SecretBroker([store])
        self.assertEqual('one', broker.value('p', 'held.apikey'))
        self.assertEqual('one', broker.value('p', 'held.apikey'))
        self.assertEqual(1, len(calls))
        broker.refresh()
        self.assertEqual('two', broker.value('p', 'held.apikey'))
        self.assertEqual(2, len(calls))

    def test_a_lookup_a_refresh_overtook_answers_and_caches_nothing(self):
        store, entered, released, calls = self.heldstore(['old', 'new'])
        broker = SecretBroker([store])
        got = []
        worker = threading.Thread(
            target=lambda: got.append(broker.value('p', 'held.apikey')))
        worker.start()
        self.assertTrue(entered.wait(5))
        broker.refresh()
        released.set()
        worker.join(5)
        self.assertEqual(['old'], got)
        self.assertEqual('new', broker.value('p', 'held.apikey'))
        self.assertEqual('new', broker.value('p', 'held.apikey'))
        self.assertEqual(2, len(calls), 'the broker caches what it read after the refresh')
        self.assertEqual('[redacted] [redacted]', broker.scrub('old new'))


class TestEventBuffer(unittest.TestCase):

    def test_ring_drops_oldest(self):
        buffer = EventBuffer(3)
        for i in range(5):
            buffer.emit({'t': i, 'kind': 'station'})
        self.assertEqual([2, 3, 4], [e['t'] for e in buffer.events()])
        self.assertEqual({'buffered': 3, 'dropped': 2}, buffer.status())

    def test_tap_and_untap(self):
        buffer = EventBuffer()
        seen = []
        untap = buffer.tap(seen.append)
        buffer.emit({'t': 1, 'kind': 'station'})
        untap()
        buffer.emit({'t': 2, 'kind': 'station'})
        self.assertEqual(1, len(seen))

    def test_throwing_tap_never_fails_emit(self):
        buffer = EventBuffer()

        def bad(ev):
            raise RuntimeError('tap broke')
        buffer.tap(bad)
        buffer.emit({'t': 1, 'kind': 'station'})
        self.assertEqual(1, len(buffer.events()))


class TestBinding(unittest.TestCase):

    def setUp(self):
        Station.reset()
        os.environ['GNARLY_PETS_APIKEY'] = 'live-key-77'

    def tearDown(self):
        Station.reset()
        os.environ.pop('GNARLY_PETS_APIKEY', None)

    def test_placeholder_injected_and_nothing_written(self):
        st = Station({'config': None})
        ctx, log = bind(st)

        self.assertEqual({'apikey': ''}, ctx.options)

        fetchdef = {'method': 'GET',
                    'headers': {'authorization': 'Bearer [station:gnarly-pets]'}}
        res, err = ctx.utility.fetcher(ctx, 'http://localhost:8903/api/pet', fetchdef)
        self.assertIsNone(err)
        self.assertEqual(200, res['status'])

        # Injection on the wire; copy-on-inject keeps the caller's
        # fetchdef (the object graph reachable from ctx/spec/ctrl)
        # holding only the placeholder (design station.md 5.3).
        self.assertEqual('Bearer live-key-77',
                         log[0]['fetchdef']['headers']['authorization'])
        self.assertEqual('Bearer [station:gnarly-pets]',
                         fetchdef['headers']['authorization'])

        http = [e for e in st.events() if 'http' == e['kind']]
        self.assertEqual(1, len(http))
        self.assertEqual(200, http[0]['http']['status'])
        st.close()

    def test_a_query_placed_credential_reaches_the_wire_encoded(self):
        os.environ['GNARLY_PETS_APIKEY'] = 'tok!en 1'
        st = Station({'config': None})
        ctx, log = bind(st)

        url = ('http://localhost:8903/api/pet?fields=id%2Cname'
               '&apikey=%5Bstation%3Agnarly-pets%5D')
        fetchdef = {'url': url, 'method': 'GET', 'headers': {}}
        _res, err = ctx.utility.fetcher(ctx, url, fetchdef)
        self.assertIsNone(err)

        sent = ('http://localhost:8903/api/pet?fields=id%2Cname'
                '&apikey=tok%21en%201')
        self.assertEqual(sent, log[0]['url'])
        self.assertEqual(sent, log[0]['fetchdef']['url'])
        self.assertEqual(url, fetchdef['url'])
        dump = json.dumps(st.events())
        self.assertNotIn('tok%21en%201', dump)
        self.assertNotIn('tok!en 1', dump)
        st.close()

    def test_a_transport_error_quoting_the_url_is_scrubbed(self):
        os.environ['GNARLY_PETS_APIKEY'] = 'tok!en 1'
        url = ('http://localhost:8903/api/pet'
               '?apikey=%5Bstation%3Agnarly-pets%5D')

        # The generated py SDK's error shape: str() reads `msg`.
        class SdkError(Exception):
            def __init__(self, msg):
                super().__init__(msg)
                self.msg = msg

            def __str__(self):
                return self.msg

        def returns_text(fctx, fullurl, fetchdef):
            return None, 'failed: GET ' + fullurl

        def returns_sdk_error(fctx, fullurl, fetchdef):
            return None, SdkError('failed: GET ' + fullurl)

        def raises(fctx, fullurl, fetchdef):
            raise RuntimeError('failed: GET ' + fullurl)

        for fetcher in (returns_text, returns_sdk_error, raises):
            with self.subTest(fetcher.__name__):
                st = Station({'config': None})
                ctx, _log = bind(st, fetcher=fetcher)
                try:
                    _res, err = ctx.utility.fetcher(
                        ctx, url, {'url': url, 'method': 'GET', 'headers': {}})
                except RuntimeError as e:
                    err = e
                self.assertNotIn('tok%21en%201', str(err))
                self.assertIn('[redacted]', str(err))
                self.assertNotIn('tok%21en%201', json.dumps(st.events()))
                st.close()

    def test_an_error_quoting_only_the_fetchdef_url_is_scrubbed(self):
        os.environ['GNARLY_PETS_APIKEY'] = 'tok!en 1'
        url = 'http://localhost:8903/api/pet'
        defurl = url + '?apikey=%5Bstation%3Agnarly-pets%5D'

        def returns_text(fctx, fullurl, fetchdef):
            return None, 'failed: GET ' + fetchdef['url']

        def raises(fctx, fullurl, fetchdef):
            raise RuntimeError('failed: GET ' + fetchdef['url'])

        for fetcher in (returns_text, raises):
            with self.subTest(fetcher.__name__):
                st = Station({'config': None})
                ctx, _log = bind(st, fetcher=fetcher)
                try:
                    _res, err = ctx.utility.fetcher(
                        ctx, url,
                        {'url': defurl, 'method': 'GET', 'headers': {}})
                except RuntimeError as e:
                    err = e
                self.assertNotIn('tok%21en%201', str(err))
                self.assertIn('[redacted]', str(err))
                st.close()

    def test_a_transport_error_cause_chain_is_scrubbed(self):
        os.environ['GNARLY_PETS_APIKEY'] = 'tok!en 1'
        url = ('http://localhost:8903/api/pet'
               '?apikey=%5Bstation%3Agnarly-pets%5D')

        # urllib3's shape: the message and a `url` attribute quote it.
        class MaxRetryError(Exception):
            def __init__(self, url):
                super().__init__('Max retries exceeded with url: ' + url)
                self.url = url

        # Its message is built from a field no scrub rewrites.
        class Opaque(Exception):
            def __init__(self, url):
                super().__init__()
                self.parts = [url]

            def __str__(self):
                return 'GET ' + self.parts[0]

        # requests' shape: the inner error is an arg, and the context.
        def wrapped(fctx, fullurl, fetchdef):
            try:
                raise MaxRetryError(fullurl)
            except MaxRetryError as e:
                raise ConnectionError(e)

        def opaque_cause(fctx, fullurl, fetchdef):
            raise RuntimeError('fetch failed') from Opaque(fullurl)

        def opaque(fctx, fullurl, fetchdef):
            raise Opaque(fullurl)

        def send(fetcher):
            st = Station({'config': None})
            ctx, _log = bind(st, fetcher=fetcher)
            try:
                ctx.utility.fetcher(
                    ctx, url, {'url': url, 'method': 'GET', 'headers': {}})
            except Exception as e:
                shown = ''.join(traceback.format_exception(e))
                self.assertNotIn('tok%21en%201', shown)
                self.assertNotIn('tok!en 1', shown)
                return e
            finally:
                st.close()
            self.fail('no transport error')

        err = send(wrapped)
        self.assertIsInstance(err, ConnectionError)
        self.assertIn('[redacted]', err.args[0].url)
        self.assertIs(err.args[0], err.__context__)

        err = send(opaque_cause)
        self.assertEqual('fetch failed', str(err))
        self.assertIsNone(err.__cause__)

        err = send(opaque)
        self.assertNotIsInstance(err, Opaque)
        self.assertIn('[redacted]', str(err))
        self.assertIsNone(err.__context__)

    def test_an_op_event_carries_the_corr_prepoint_opened(self):
        st = Station({'config': None})
        ctx, _log = bind(st, mode='test')
        adapter = ctx.client.features[-1]

        opctx = types.SimpleNamespace(
            op=types.SimpleNamespace(entity='note', name='load'),
            result=types.SimpleNamespace(ok=True, err=None), entity=None)
        adapter.PrePoint(opctx)
        adapter.PreDone(opctx)

        op = [e for e in st.events() if 'op' == e['kind']]
        self.assertEqual(opctx._station['corr'], op[0]['corr'])
        st.close()

    def test_no_injection_into_mock_transports(self):
        st = Station({'config': None})
        ctx, log = bind(st, mode='test')
        fetchdef = {'method': 'GET',
                    'headers': {'authorization': 'Bearer [station:gnarly-pets]'}}
        ctx.utility.fetcher(ctx, 'http://localhost:8903/api/pet', fetchdef)
        self.assertEqual('Bearer [station:gnarly-pets]',
                         log[0]['fetchdef']['headers']['authorization'])
        st.close()

    def test_http_event_userinfo_runs_to_the_last_at(self):
        cases = [
            ('https://u:p@ss@h/x', 'h', '/x'),
        ]
        st = Station({'config': None})
        ctx, _log = bind(st, mode='test')
        for url, _host, _path in cases:
            ctx.utility.fetcher(ctx, url, {'method': 'GET', 'headers': {}})
        http = [e['http'] for e in st.events() if 'http' == e['kind']]
        self.assertEqual([(host, path) for _url, host, path in cases],
                         [(h['host'], h['path']) for h in http])
        st.close()

    def test_http_event_keeps_no_userinfo_of_a_url_reported_whole(self):
        from voxgig_station.station import without_userinfo
        self.assertEqual('https://h x/y', without_userinfo('https://u:s3cret@h x/y'))
        self.assertEqual('https://h:99999/x', without_userinfo('https://u:p@h:99999/x'))
        self.assertEqual('https://h x/y@z', without_userinfo('https://h x/y@z'))
        self.assertEqual('/a@b', without_userinfo('/a@b'))

        st = Station({'config': None})
        ctx, _log = bind(st, mode='test')
        for url in ('https://u:s3cret@h x/y', 'https://u:p@h:99999/x'):
            ctx.utility.fetcher(ctx, url, {'method': 'GET', 'headers': {}})
        shown = json.dumps([e['http'] for e in st.events() if 'http' == e['kind']])
        self.assertNotIn('s3cret', shown)
        self.assertNotIn('u:p@', shown)
        st.close()

    def test_missing_secret_fails_on_the_op_path(self):
        del os.environ['GNARLY_PETS_APIKEY']
        st = Station({'config': None})
        ctx, log = bind(st)
        res, err = ctx.utility.fetcher(
            ctx, 'http://localhost:8903/api/pet', {'method': 'GET', 'headers': {}})
        self.assertIsNone(res)
        self.assertEqual('station_secret_no_value', err.code)
        self.assertEqual(0, len(log), 'nothing reached the wire')
        errs = [e for e in st.events() if 'error' == e['kind']]
        self.assertEqual(1, len(errs))
        self.assertEqual('station_secret_no_value', errs[0]['err']['code'])
        st.close()

    def test_wrap_order_guard_counts_by_name(self):
        st = Station({'config': None})
        client = FakeClient()
        utility = FakeUtility(base_fetcher([]))
        ctx = FakeCtx(client, utility, {'apikey': ''})

        # A stray inert feature FIRST (the py factory's BaseFeature
        # fallback shape), then the adapter appended after it: station is
        # not immediately outside the base transport, and the guard must
        # say so by name rather than trust indexes.
        class Stray:
            name = 'base'
        adapter = adapter_feature(st, None)
        client.features = [Stray(), adapter]
        with self.assertRaises(StationError) as caught:
            adapter.init(ctx, {'active': True})
        self.assertEqual('station_wrap_order', caught.exception.code)
        st.close()

    def test_second_arrival_is_inert_and_double_wrap_refused(self):
        st = Station({'config': None})
        ctx, _log = bind(st)

        # Second arrival on the SAME client: inert no-op (design
        # station.md 3.1), not an error, and no second wrap.
        binding = feature_binding(ctx, {'active': True, 'station': st})
        self.assertIsNone(binding)
        self.assertEqual(1, len(st.plugins()))

        # A genuinely second client of the same slug is refused.
        client2 = FakeClient()
        utility2 = FakeUtility(base_fetcher([]))
        ctx2 = FakeCtx(client2, utility2, {'apikey': ''})
        adapter2 = adapter_feature(st, None)
        client2.features.append(adapter2)
        with self.assertRaises(StationError) as caught:
            adapter2.init(ctx2, {'active': True})
        self.assertEqual('station_bound_twice', caught.exception.code)
        st.close()

    def test_as_is_a_tag_on_the_imperative_path(self):
        # design 6.1, imperative half: the api comes from the SDK being
        # passed, so `as` yields `<api>$<tag>` and multi-instance works
        # without a config file.
        st = Station({'config': None})
        bind(st)
        log = []
        client = FakeClient()
        utility = FakeUtility(base_fetcher(log))
        ctx = FakeCtx(client, utility, {'apikey': ''})
        adapter = adapter_feature(st, None)
        client.features.append(adapter)
        adapter.init(ctx, {'active': True, 'as': 'test'})

        self.assertEqual(['gnarly-pets', 'gnarly-pets$test'],
                         sorted(p['name'] for p in st.plugins()))
        # 7.2: distinct placeholders, or the injection seam cannot tell
        # which credential a header wants.
        client.mode = 'test'
        ctx.utility.fetcher(ctx, 'http://localhost:8903/api/pet',
                            {'method': 'GET', 'headers': {}})
        self.assertEqual('Bearer [station:gnarly-pets$test]',
                         log[0]['fetchdef']['headers']['authorization'])
        # 5.1: the derived secret name follows the INSTANCE.
        tagged = [p for p in st.plugins()
                  if 'gnarly-pets$test' == p['name']][0]
        self.assertEqual('gnarly_pets_test.apikey', tagged['secretname'])
        st.close()

    def test_a_wrong_api_is_refused_on_the_imperative_path(self):
        st = Station({'config': None})
        client = FakeClient()
        utility = FakeUtility(base_fetcher([]))
        ctx = FakeCtx(client, utility, {'apikey': ''})
        adapter = adapter_feature(st, None)
        client.features.append(adapter)
        with self.assertRaises(StationError) as caught:
            adapter.init(ctx, {'active': True, 'as': 'other$test'})
        self.assertEqual('station_instance_api', caught.exception.code)
        st.close()

    def test_connect_keeps_as_and_instance_out_of_the_sdk_options(self):
        built = []

        class ClosedSDK:
            def __init__(self, options):
                built.append(options)

        st = Station({'config': None})
        st.connect(ClosedSDK, {'as': 'spare', 'base': 'http://x'})
        self.assertEqual(['base', 'extend', 'feature'], sorted(built[-1]))
        self.assertEqual('spare', built[-1]['feature']['station']['as'])

        st.connect(ClosedSDK, {'instance': 'gnarly-pets$spare'})
        self.assertEqual(['extend', 'feature'], sorted(built[-1]))
        self.assertEqual('gnarly-pets$spare',
                         built[-1]['feature']['station']['instance'])
        st.close()

    def test_the_sdks_own_options_allow_are_left_as_they_were(self):
        st = Station({'config': {
            'station': 1,
            'profiles': {'default': {'sdk': {'gnarly-pets': {'policy': {
                'allow': {'op': ['load', 'list'], 'method': ['GET']}}}}}},
        }})
        ctx, _log = bind(st, options={'apikey': '', 'allow': {
            'op': 'create,load,list', 'method': 'GET,POST'}})
        self.assertEqual({'op': 'create,load,list', 'method': 'GET,POST'},
                         ctx.options['allow'])
        st.close()

    def test_an_entity_op_the_policy_does_not_admit_is_refused_at_prepoint(self):
        st = Station({'config': {
            'station': 1,
            'profiles': {'default': {'sdk': {'gnarly-pets': {'policy': {
                'allow': {'op': ['load', 'pet.list']}}}}}},
        }})
        client = FakeClient()
        client.features = [types.SimpleNamespace(name='station')]
        ctx = FakeCtx(client, FakeUtility(base_fetcher([])), {'apikey': ''})
        binding = feature_binding(ctx, {'active': True, 'station': st})

        def opctx(entity, name, reqmatch=None):
            return types.SimpleNamespace(
                op=types.SimpleNamespace(entity=entity, name=name, input='match'),
                reqmatch=reqmatch or {}, out={}, entity=None, result=None)

        refused = opctx('pet', 'create')
        binding.PrePoint(refused)
        self.assertEqual('station_op_allow', refused.out['point'].code)
        self.assertEqual('station_op_allow: operation "pet.create" denied by '
                         'the allow.op policy of plugin "gnarly-pets"',
                         str(refused.out['point']))

        for entity, name in (('pet', 'load'), ('pet', 'list')):
            admitted = opctx(entity, name)
            binding.PrePoint(admitted)
            self.assertNotIn('point', admitted.out, entity + '.' + name)

        acted = opctx('pet', 'create', {'$action': 'adopt'})
        binding.PrePoint(acted)
        self.assertEqual('station_op_allow: operation "pet.create:adopt" denied '
                         'by the allow.op policy of plugin "gnarly-pets"',
                         str(acted.out['point']))

        self.assertEqual(['station_op_allow', 'station_op_allow'],
                         [e['err']['code'] for e in st.events()
                          if 'error' == e['kind']])
        st.close()

    def test_each_request_meets_the_policy_in_the_transport_in_test_mode_too(self):
        st = Station({'config': {
            'station': 1,
            'profiles': {'default': {'sdk': {'gnarly-pets': {'policy': {
                'allow': {'op': ['pet.load', 'direct'], 'method': ['get']}}}}}},
        }})
        log = []
        ctx, _log = bind(st, mode='test', log=log)

        def send(op, method):
            fctx = types.SimpleNamespace(
                client=ctx.client,
                op=None if op is None else types.SimpleNamespace(**op))
            return ctx.utility.fetcher(fctx, 'https://api.x.com/v1',
                                       {'method': method, 'headers': {}})

        self.assertEqual(200, send({'entity': 'pet', 'name': 'load'}, 'GET')[0]['status'])
        self.assertEqual(200, send({'entity': '_', 'name': 'direct'}, 'GET')[0]['status'])
        self.assertEqual('station_op_allow',
                         send({'entity': 'pet', 'name': 'remove'}, 'GET')[1].code)
        self.assertEqual('station_method_allow',
                         send({'entity': '_', 'name': 'direct'}, 'POST')[1].code)
        self.assertEqual('station_method_allow', send(None, 'DELETE')[1].code)
        self.assertEqual(2, len(log))
        st.close()

    def test_an_api_level_allow_reaches_a_tagged_instance(self):
        st = Station({'config': {
            'station': 1,
            'profiles': {'default': {'api': {'gnarly-pets': {'policy': {
                'allow': {'method': ['GET']}}}}}},
        }})
        client = FakeClient()
        client.features = [types.SimpleNamespace(name='station')]
        ctx = FakeCtx(client, FakeUtility(base_fetcher([])), {'apikey': ''})
        feature_binding(ctx, {'active': True, 'station': st, 'as': 'eu'})
        _res, err = ctx.utility.fetcher(
            types.SimpleNamespace(client=client), 'https://api.x.com/v1',
            {'method': 'POST', 'headers': {}})
        self.assertEqual('station_method_allow: method "POST" denied by the '
                         'allow.method policy of plugin "gnarly-pets$eu"', str(err))
        st.close()

    def test_hosts_policy_denies_off_list_egress(self):
        st = Station({'config': {
            'station': 1,
            'profiles': {'default': {'sdk': {
                'gnarly-pets': {'policy': {'hosts': ['api.other.example']}},
            }}},
        }})
        ctx, log = bind(st)
        res, err = ctx.utility.fetcher(
            ctx, 'http://localhost:8903/api/pet', {'method': 'GET', 'headers': {}})
        self.assertEqual('station_host_allow', err.code)
        self.assertEqual(0, len(log))
        st.close()

    def test_hosts_policy_compares_the_hostname_url_hostname_reads(self):
        # An IPv6 host keeps its brackets, and neither a port nor the
        # userinfo, a raw `@` in its password among it, reaches the host.
        cases = [
            ('[::1]', 'http://[::1]:8080/x', True),
            ('[::1]', 'http://[::2]:8080/x', False),
            ('api.test', 'https://api.test:443/x', True),
            ('api.test', 'https://evil.test:443/x', False),
            ('api.test', 'https://u:p@ss@api.test/x', True),
            ('api.test', 'https://api.test:x@evil.test/x', False),
            ('api.test', 'https://API.TEST/x', True),
            ('api.test', 'https://EVIL.TEST/x', False),
        ]
        for host, url, allowed in cases:
            with self.subTest(host=host, url=url):
                st = Station({'config': {
                    'station': 1,
                    'profiles': {'default': {'sdk': {
                        'gnarly-pets': {'policy': {'hosts': [host]}},
                    }}},
                }})
                ctx, log = bind(st)
                _res, err = ctx.utility.fetcher(
                    ctx, url, {'method': 'GET', 'headers': {}})
                self.assertEqual(None if allowed else 'station_host_allow',
                                 getattr(err, 'code', err))
                self.assertEqual(1 if allowed else 0, len(log))
                st.close()

    def _mode_station(self, policy):
        return Station({'config': {
            'station': 1,
            'profiles': {'default': {'sdk': {'gnarly-pets': {'policy': policy}}}},
        }})

    def _mode_request(self, st, mode='live'):
        ctx, log = bind(st, mode=mode)
        _res, err = ctx.utility.fetcher(
            ctx, 'http://localhost:8903/api/pet', {'method': 'GET', 'headers': {}})
        return err, log

    def test_policy_mode_block_refuses_with_its_own_code(self):
        st = self._mode_station({'mode': 'block'})
        err, log = self._mode_request(st)
        self.assertEqual('station_blocked', getattr(err, 'code', err))
        self.assertIn('mode "block"', str(err))
        self.assertEqual(0, len(log))
        errs = [e for e in st.events() if 'error' == e['kind']]
        self.assertEqual(['station_blocked'], [e['err']['code'] for e in errs])
        st.close()

    def test_policy_mode_block_wins_over_hosts_that_admit_the_host(self):
        st = self._mode_station({'mode': 'block', 'hosts': ['localhost']})
        err, log = self._mode_request(st)
        self.assertEqual('station_blocked', getattr(err, 'code', err))
        self.assertEqual(0, len(log))
        st.close()

    def test_policy_modes_that_need_a_proxy_fail_station_no_proxy(self):
        for mode in ('record', 'replay', 'mock'):
            with self.subTest(mode=mode):
                st = self._mode_station({'mode': mode})
                err, log = self._mode_request(st)
                self.assertEqual('station_no_proxy', getattr(err, 'code', err))
                self.assertEqual(0, len(log))
                st.close()

    def test_policy_mode_live_or_absent_passes_and_only_live_is_gated(self):
        for policy, mode in (({'mode': 'live'}, 'live'), ({}, 'live'),
                             ({'mode': 'block'}, 'test')):
            with self.subTest(policy=policy, mode=mode):
                st = self._mode_station(policy)
                err, log = self._mode_request(st, mode)
                self.assertIsNone(err)
                self.assertEqual(1, len(log))
                st.close()

    def test_hosts_policy_sends_manual_redirects(self):
        st = Station({'config': {
            'station': 1,
            'profiles': {'default': {'sdk': {
                'gnarly-pets': {'policy': {'hosts': ['localhost']}},
            }}},
        }})
        ctx, log = bind(st)
        ctx.utility.fetcher(ctx, 'http://localhost:8903/api/pet',
                            {'method': 'GET', 'headers': {}})
        self.assertEqual('manual', log[0]['fetchdef']['redirect'])
        st.close()

    def test_a_credential_the_binding_finds_is_the_sdks_and_scrubbed(self):
        st = Station({'config': None})
        ctx, log = bind(st, options={'apikey': 'resident-9'})
        self.assertEqual({'apikey': 'resident-9'}, ctx.options)
        warns = [e['meta']['warn'] for e in st.events()
                 if 'station' == e['kind'] and 'gnarly-pets' == e.get('plugin')
                 and 'warn' in (e.get('meta') or {})]
        self.assertEqual(1, len(warns))
        self.assertIn('[apikey]', warns[0])
        self.assertIn('through station', warns[0])

        # The SDK places what it holds; station places nothing over it.
        fetchdef = {'method': 'GET',
                    'headers': {'authorization': 'Bearer resident-9'}}
        ctx.utility.fetcher(ctx, 'http://localhost:8903/api/pet', fetchdef)
        self.assertEqual('Bearer resident-9',
                         log[0]['fetchdef']['headers']['authorization'])
        self.assertEqual('[redacted]', st.redact('resident-9'))
        st.close()

    def test_require_proxy_fails_operations_not_construction(self):
        st = Station({'config': None, 'proxy': 'require'})
        ctx, log = bind(st)
        res, err = ctx.utility.fetcher(
            ctx, 'http://localhost:8903/api/pet', {'method': 'GET', 'headers': {}})
        self.assertEqual('station_no_proxy', err.code)
        self.assertEqual(0, len(log))
        st.close()

    def test_no_station_open_is_an_inert_noop(self):
        client = FakeClient()
        utility = FakeUtility(base_fetcher([]))
        ctx = FakeCtx(client, utility, {'apikey': ''})
        binding = feature_binding(ctx, {'active': True})
        self.assertIsNone(binding)

    def test_auth_inactive_still_observes(self):
        config = {'main': {'name': 'Solardemo', 'slug': 'solardemo',
                           'version': '1.0.0', 'target': 'py'},
                  'feature': {}, 'entity': {},
                  'options': {'base': 'http://localhost:1', 'entity': {}}}
        st = Station({'config': None})
        ctx, log = bind(st, options={}, config=config)
        self.assertEqual('none', st.plugins()[0]['rung'])
        self.assertNotIn('apikey', ctx.options)
        ctx.utility.fetcher(ctx, 'http://localhost:1/api/x',
                            {'method': 'GET', 'headers': {}})
        self.assertEqual(1, len([e for e in st.events() if 'http' == e['kind']]))
        st.close()


# --- the declarative front door (design station.md 6) ---

# A generated py SDK in miniature: the constructor takes one options
# map, builds its features from `extend`, and inits them against a ctx
# carrying client/utility/options/config. Enough of the real seam for
# the binding to run, and no more (the real thing is exercised in the
# consumer validation flow).
PAD_CONFIG = {
    'main': {'name': 'Pad', 'slug': 'pad', 'version': '2.0.0', 'target': 'py'},
    'feature': {
        'retry': {'options': {'retries': 1, 'wait': 100}, 'strict': True},
        'ratelimit': {'options': {'rate': 1, 'burst': 1}},
        'test': {},
    },
    'options': {'base': 'http://localhost:9', 'auth': {'prefix': 'Bearer'},
                'entity': {}},
    'entity': {},
}


def byname(feature):
    """What a generated SDK reads from sdkgen's list form: entries by name."""
    if not isinstance(feature, list):
        return feature or {}
    return {f['name']: {k: v for k, v in f.items() if 'name' != k} for f in feature}


class FakeSDK:
    def __init__(self, options):
        self.options = dict(options)
        self.mode = 'live'
        self.features = []
        self.log = []
        self.utility = FakeUtility(base_fetcher(self.log))
        ctx = FakeCtx(self, self.utility, self.options, self.config)
        fopts = byname(self.options.get('feature')).get('station') or {}
        for f in self.options.get('extend') or []:
            self.features.append(f)
            f.init(ctx, fopts)

    config = PAD_CONFIG


def pad_factory():
    return {'construct': FakeSDK, 'config': PAD_CONFIG}


def cfg(sdk=None, api=None, feature=None, profiles=None):
    """A station.json in code."""
    if profiles is None:
        default = {}
        if sdk is not None:
            default['sdk'] = sdk
        if api is not None:
            default['api'] = api
        if feature is not None:
            default['feature'] = feature
        profiles = {'default': default}
    return {'station': 1, 'profiles': profiles}


class TestFactoryTable(unittest.TestCase):

    def setUp(self):
        reset_factories()

    def tearDown(self):
        reset_factories()

    def test_provide_normalizes_the_descriptor_at_provide_time(self):
        entry = provide('pad', pad_factory())
        self.assertEqual('pad', entry['descriptor']['slug'])
        self.assertEqual(['pad'], provided())
        # The feature schema is there BEFORE anything is constructed -
        # which is what lets check() validate without a client.
        retry = [f for f in entry['descriptor']['features']
                 if 'retry' == f['name']][0]
        self.assertEqual({'retries': 1, 'wait': 100}, retry['options'])

    def test_the_same_pair_twice_is_a_noop(self):
        factory = pad_factory()
        first = provide('pad', factory)
        self.assertIs(first, provide('pad', factory))
        self.assertIs(first, provide('pad', dict(factory)))

    def test_a_different_factory_is_a_conflict(self):
        provide('pad', pad_factory())
        with self.assertRaises(StationError) as caught:
            provide('pad', {'construct': lambda o: None, 'config': PAD_CONFIG})
        self.assertEqual('station_factory_conflict', caught.exception.code)

    def test_station_provide_fills_the_one_table(self):
        Station.provide('pad', pad_factory())
        self.assertIsNotNone(factory_for('pad'))


class TestLoader(unittest.TestCase):

    def test_only_module_names_are_accepted(self):
        self.assertEqual('acme_sdk', check_package('pad', 'acme_sdk'))
        for bad in ('', '.', './pkg', '/abs/pkg', '~/pkg',
                    'pkg/../../escape', 'https://x/y', 'pkg\\win'):
            with self.assertRaises(StationError, msg=bad) as caught:
                check_package('pad', bad)
            self.assertEqual('station_sdk_load', caught.exception.code)

    def test_camelify(self):
        self.assertEqual('StripeEu', camelify('stripe-eu'))
        self.assertEqual('VoxgigSolardemo', camelify('voxgig_solardemo'))

    def test_factory_from_module_finds_the_fixed_alias_first(self):
        class Alias(FakeSDK):
            pass

        class Derived(FakeSDK):
            pass

        class Mod:
            SDK = Alias
            PadSDK = Derived
            config = PAD_CONFIG
        factory = factory_from_module('pad', Mod)
        # The fixed alias is the same identifier in every generated
        # package; the derived name is the SECOND attempt.
        self.assertIsInstance(factory['construct']({}), Alias)
        self.assertIs(PAD_CONFIG, factory['config'])
        # ...and an explicit `export` is the third and wins over both.
        self.assertIsInstance(
            factory_from_module('pad', Mod, 'PadSDK')['construct']({}), Derived)

    def test_factory_from_module_falls_back_to_the_derived_name(self):
        class Derived(FakeSDK):
            pass

        class Mod:
            PadSDK = Derived
            CONFIG = PAD_CONFIG
        factory = factory_from_module('pad', Mod)
        self.assertIsInstance(factory['construct']({}), Derived)
        self.assertIs(PAD_CONFIG, factory['config'])

    def test_a_config_module_is_read_through_its_shared_config(self):
        sub = types.ModuleType('pad_sdk.config')
        sub.shared_config = lambda: PAD_CONFIG

        class Mod:
            SDK = FakeSDK
            config = sub
        self.assertIs(PAD_CONFIG, factory_from_module('pad', Mod)['config'])

    def test_no_constructor_names_what_was_tried(self):
        class Mod:
            config = PAD_CONFIG
        with self.assertRaises(StationError) as caught:
            factory_from_module('pad', Mod, 'Nope')
        self.assertEqual('station_sdk_load', caught.exception.code)
        self.assertIn('tried [Nope, SDK, PadSDK]', str(caught.exception))

    def test_a_constructor_without_a_config_is_refused(self):
        class Mod:
            SDK = FakeSDK
        with self.assertRaises(StationError) as caught:
            factory_from_module('pad', Mod)
        self.assertEqual('station_sdk_load', caught.exception.code)
        self.assertIn('`config` singleton', str(caught.exception))


# A package on sys.path, written at test time: the loader's one job is
# to import a module BY NAME, so proving it needs a real importable
# module and nothing else.
_RETRO_SDK = """
CONFIG = {'main': {'name': 'Pad', 'slug': 'pad', 'version': '1.0.0',
                   'target': 'py'},
          'feature': {}, 'options': {}, 'entity': {}}


class SDK:
    # A pre-station SDK in miniature: it consumes no `extend`, which is
    # exactly the retrofit case factory_from_module exists for.
    def __init__(self, options):
        self.options = options


config = CONFIG
"""

_SELF_SDK = """
from voxgig_station import provide

CONFIG = {'main': {'name': 'Pad', 'slug': 'pad', 'version': '9.9.9',
                   'target': 'py'},
          'feature': {}, 'options': {}, 'entity': {}}


class SDK:
    def __init__(self, options):
        self.options = options


provide('pad', {'construct': SDK, 'config': CONFIG})
"""


# A package in the shape sdkgen generates: the constructor in the
# package, the config in a `config` submodule behind shared_config(),
# imported only when a client is built.
_GEN_SDK = {
    '__init__.py': """
class PadSDK:
    def __init__(self, options):
        from pad_gen_sdk.config import shared_config
        self.config = shared_config()
        self.options = options
""",
    'config.py': """
_shared = None


def shared_config():
    global _shared
    if _shared is None:
        _shared = {'main': {'name': 'Pad', 'slug': 'pad',
                            'version': '2.0.0', 'target': 'py'},
                   'feature': {}, 'options': {}, 'entity': {}}
    return _shared
""",
}

_BADCONFIG_SDK = {
    '__init__.py': """
class PadSDK:
    def __init__(self, options):
        self.options = options
""",
    'config.py': """
import no_such_module_beside_pad_config
""",
}


class TestLoaderImport(unittest.TestCase):
    """py IS A LOADER LANGUAGE (design 6.3): a module can be imported by
    name at runtime, so `api.<slug>.package` closes the loop."""

    def setUp(self):
        Station.reset()
        reset_factories()
        self._dir = tempfile.mkdtemp()
        sys.path.insert(0, self._dir)
        for name, src in (('pad_retro_sdk', _RETRO_SDK),
                          ('pad_self_sdk', _SELF_SDK)):
            with open(os.path.join(self._dir, name + '.py'), 'w') as handle:
                handle.write(src)
        for name, files in (('pad_gen_sdk', _GEN_SDK),
                            ('pad_badconfig_sdk', _BADCONFIG_SDK)):
            os.mkdir(os.path.join(self._dir, name))
            for fname, src in files.items():
                with open(os.path.join(self._dir, name, fname), 'w') as handle:
                    handle.write(src)

    def tearDown(self):
        Station.reset()
        reset_factories()
        if self._dir in sys.path:
            sys.path.remove(self._dir)
        for name in ('pad_retro_sdk', 'pad_self_sdk', 'pad_gen_sdk',
                     'pad_gen_sdk.config', 'pad_badconfig_sdk',
                     'pad_badconfig_sdk.config'):
            sys.modules.pop(name, None)
        shutil.rmtree(self._dir, ignore_errors=True)

    def test_a_module_that_self_registers_needs_no_exports(self):
        self.assertTrue(load_sync('pad', 'pad_self_sdk'))
        # Path 1: the factory is the one the module registered itself.
        self.assertEqual('9.9.9', factory_for('pad')['descriptor']['version'])

    def test_a_retrofit_module_is_read_through_its_exports(self):
        self.assertTrue(load_sync('pad', 'pad_retro_sdk'))
        self.assertEqual('1.0.0', factory_for('pad')['descriptor']['version'])
        # Already registered: a second call is a lookup, not an import.
        self.assertTrue(load_sync('pad', 'pad_retro_sdk'))

    def test_a_generated_package_is_read_through_its_config_submodule(self):
        self.assertNotIn('pad_gen_sdk.config', sys.modules)
        self.assertTrue(load_sync('pad', 'pad_gen_sdk'))
        self.assertEqual('2.0.0', factory_for('pad')['descriptor']['version'])

    def test_a_config_submodule_already_imported_is_not_the_config(self):
        importlib.import_module('pad_gen_sdk.config')
        self.assertIsInstance(
            importlib.import_module('pad_gen_sdk').config, types.ModuleType)
        self.assertTrue(load_sync('pad', 'pad_gen_sdk'))
        self.assertEqual('2.0.0', factory_for('pad')['descriptor']['version'])

    def test_a_config_submodule_that_fails_to_import_says_so(self):
        with self.assertRaises(StationError) as caught:
            load_sync('pad', 'pad_badconfig_sdk')
        self.assertEqual('station_sdk_load', caught.exception.code)
        self.assertIn('config could not be read', str(caught.exception))
        self.assertIn('no_such_module_beside_pad_config',
                      str(caught.exception))

    def test_an_unimportable_package_says_so(self):
        with self.assertRaises(StationError) as caught:
            load_sync('pad', 'no_such_pad_sdk')
        self.assertEqual('station_sdk_load', caught.exception.code)
        self.assertIn('could not be imported', str(caught.exception))

    def test_the_declarative_path_loads_a_configured_package(self):
        st = Station({'config': cfg(
            api={'pad': {'package': 'pad_retro_sdk'}},
            sdk={'pad': {}})})
        client = st.sdk('pad')
        # The instance name reaches the constructor the same way it does
        # on the imperative path, so registration has one spelling.
        self.assertEqual(
            'pad', byname(client.options['feature'])['station']['instance'])
        st.close()

    def test_load_preloads_the_declared_packages(self):
        st = Station({'config': cfg(sdk={
            'pad': {'package': 'pad_self_sdk'},
            'pad$off': {'active': False, 'secret': 'pad_off.apikey',
                        'package': 'no_such_pad_sdk'},
        })})
        # Inactive instances are skipped, so the unimportable one is not
        # reached: warm/load reach for what is meant to run.
        st.load()
        self.assertEqual(['pad'], provided())
        st.close()


class TestDeclarative(unittest.TestCase):

    def setUp(self):
        Station.reset()
        reset_factories()
        provide('pad', pad_factory())
        os.environ['PAD_APIKEY'] = 'pad-key'

    def tearDown(self):
        Station.reset()
        reset_factories()
        os.environ.pop('PAD_APIKEY', None)
        os.environ.pop('PAD_PROD_APIKEY', None)

    def test_sdk_constructs_once_and_caches(self):
        st = Station({'config': cfg(sdk={'pad': {}})})
        first = st.sdk('pad')
        self.assertIs(first, st.sdk('pad'))
        self.assertEqual(['pad'], [p['name'] for p in st.plugins()])
        self.assertEqual('pad', st.plugins()[0]['api'])
        self.assertEqual('pad.apikey', st.plugins()[0]['secretname'])
        st.close()

    def test_an_undeclared_name_names_what_is_declared(self):
        st = Station({'config': cfg(sdk={'pad': {}, 'pad$eu': {}})})
        with self.assertRaises(StationError) as caught:
            st.sdk('pad$nope')
        self.assertEqual('station_no_instance', caught.exception.code)
        self.assertIn('declared: [pad, pad$eu]', str(caught.exception))
        st.close()

    def test_inactive_is_declared_but_barred(self):
        st = Station({'config': cfg(sdk={'pad': {'active': False}})})
        with self.assertRaises(StationError) as caught:
            st.sdk('pad')
        self.assertEqual('station_instance_inactive', caught.exception.code)
        # ...and still visible in instances().
        row = st.instances()[0]
        self.assertEqual(False, row['active'])
        self.assertEqual(False, row['live'])
        st.close()

    def test_close_warns_of_what_no_instance_used(self):
        billing = dict(PAD_CONFIG, main=dict(PAD_CONFIG['main'], name='Billing', slug='billing'))

        class BillingSDK(FakeSDK):
            config = billing

        st = Station({'config': cfg(
            api={'pad': {'base': 'http://s'}, 'dap': {'base': 'http://t'},
                 'pets': {}, 'billing': {}},
            sdk={'pad$eu': {}, 'pad$us': {}, 'pad$ca': {},
                 'pets$off': {'active': False}})})
        st.sdk('pad$eu')
        st.create('pad$ca')
        st.connect(BillingSDK)
        before = len(st.events())
        st.close()
        warns = [e['meta']['warn'] for e in st.events()[before:]
                 if 'station' == e['kind'] and 'warn' in (e.get('meta') or {})]
        self.assertEqual([
            'declared instance "pad$us" was never built',
            'api block "dap" is referenced by no instance',
        ], warns)

    def test_no_factory_names_the_remedies(self):
        reset_factories()
        st = Station({'config': cfg(sdk={'pad': {}})})
        with self.assertRaises(StationError) as caught:
            st.sdk('pad')
        self.assertEqual('station_no_factory', caught.exception.code)
        self.assertIn('Station.provide("pad", ...)', str(caught.exception))
        st.close()

    def test_create_auto_tags_and_the_tag_stands_for_the_declaration(self):
        st = Station({'config': cfg(sdk={
            'pad$prod': {'policy': {'hosts': ['api.pad.example']},
                         'secret': 'pad_prod.apikey'}})})
        one = st.create('pad$prod')
        two = st.create('pad$prod')
        self.assertIsNot(one, two)
        self.assertEqual(['pad$1', 'pad$2'],
                         sorted(p['name'] for p in st.plugins()))

        # THE ALIAS IS RECORDED, NOT THE FIELDS: the auto-tagged client
        # keeps the declared instance's whole block, allowlist included.
        self.assertEqual('pad$prod', st.declared_ref('pad$1'))
        self.assertEqual(['api.pad.example'],
                         st.block_for('pad$1')['policy']['hosts'])
        # ...and its secret follows the DECLARED instance, so every
        # per-request client shares one broker cache entry.
        self.assertEqual('pad_prod.apikey',
                         [p for p in st.plugins()
                          if 'pad$1' == p['name']][0]['secretname'])
        st.close()

    def test_auto_tag_skips_a_declared_tag(self):
        st = Station({'config': cfg(sdk={'pad$prod': {}, 'pad$1': {}})})
        self.assertEqual('pad$2', st.auto_tag('pad$prod'))
        st.close()

    def test_two_instances_of_one_api_get_distinct_placeholders(self):
        st = Station({'config': cfg(sdk={
            'pad': {}, 'pad$eu': {'secret': 'pad_eu.apikey'}})})
        st.sdk('pad')
        st.sdk('pad$eu')
        self.assertEqual('[station:pad]', st.sdk('pad').options['apikey'])
        self.assertEqual('[station:pad$eu]',
                         st.sdk('pad$eu').options['apikey'])
        st.close()

    def test_the_composed_features_are_init_ordered_with_station_placed(self):
        st = Station({'config': cfg(sdk={'pad': {'feature': {
            'retry': {'retries': 3},
            'ratelimit': {'order': {'after': 'retry'}},
        }}})})
        client = st.sdk('pad')
        listed = client.options['feature']
        fmap = byname(listed)
        # Init order, innermost first: ratelimit inside retry. `station`
        # is composed by options(), after the user merge, in its place.
        self.assertEqual(['station', 'ratelimit', 'retry'], [f['name'] for f in listed])
        self.assertEqual({'active': True, 'retries': 3}, fmap['retry'])
        # RESERVED_KEYS never reach the SDK's options.
        self.assertNotIn('order', fmap['ratelimit'])
        st.close()

    def test_a_constraint_the_alphabet_disagrees_with_decides_the_order(self):
        st = Station({'config': cfg(sdk={'pad': {'feature': {
            'retry': {},
            'ratelimit': {'order': {'before': 'retry'}},
        }}})})
        names = [f['name'] for f in st.sdk('pad').options['feature']]
        # ratelimit outside retry, so retry initialises first; a dict would
        # have been sorted by name, putting ratelimit inside.
        self.assertEqual(['station', 'retry', 'ratelimit'], names)
        st.close()

    def test_create_feature_overrides_are_the_last_source_of_the_merge(self):
        st = Station({'config': cfg(sdk={'pad': {'feature': {
            'retry': {'retries': 2}}}})})
        tuned = st.create('pad', {'feature': {'retry': {'retries': 5},
                                              'ratelimit': {'order': {'before': 'retry'}}}})
        self.assertEqual({'active': True, 'retries': 5},
                         byname(tuned.options['feature'])['retry'])
        self.assertEqual(['station', 'retry', 'ratelimit'],
                         [f['name'] for f in tuned.options['feature']])
        listed = st.create('pad', {'feature': [{'name': 'retry', 'retries': 7}]})
        self.assertEqual(7, byname(listed.options['feature'])['retry']['retries'])
        st.close()

    def test_create_holds_the_calls_own_order_against_stations_pin(self):
        st = Station({'config': cfg(sdk={'pad$t': {}})})
        for feature in ({'retry': {'order': {'after': 'station'}}},
                        [{'name': 'ratelimit', 'order': {'band': 150}}]):
            with self.assertRaises(StationError) as caught:
                st.create('pad$t', {'feature': feature})
            self.assertEqual('station_feature_order', caught.exception.code)
        kept = st.create('pad$t', {'feature': [
            {'name': 'retry', 'active': True},
            {'name': 'ratelimit', 'order': {'before': 'station'}}]})
        self.assertEqual(['station', 'ratelimit', 'retry'],
                         [f['name'] for f in kept.options['feature']])
        st.close()

    def test_create_checks_the_calls_own_features_before_constructing(self):
        built = []

        def construct(options):
            built.append(options)
            return FakeSDK(options)

        reset_factories()
        provide('pad', {'construct': construct, 'config': PAD_CONFIG})
        st = Station({'config': cfg(sdk={'pad$t': {}})})
        with self.assertRaises(StationError) as caught:
            st.create('pad$t', {'feature': {'ratelimt': {'active': True}}})
        self.assertEqual('station_feature_unknown', caught.exception.code)
        with self.assertRaises(StationError) as caught:
            st.create('pad$t', {'feature': [{'name': 'retry', 'retires': 5}]})
        self.assertEqual('station_feature_option', caught.exception.code)
        self.assertEqual([], built)
        # station's own entry is the adapter's to read, and PAD_CONFIG does
        # not declare it.
        st.create('pad$t', {'feature': {'retry': {'retries': 3},
                                        'station': {'active': True}}})
        self.assertEqual(1, len(built))
        st.close()

    def test_features_of_answers_an_auto_tagged_client_from_its_declaration(self):
        st = Station({'config': cfg(
            api={'pad': {'feature': {'retry': {'active': True, 'retries': 1}}}},
            sdk={'pad$eu': {'feature': {'retry': {'retries': 4}}}})})
        client = st.create('pad$eu')
        self.assertEqual(4, byname(client.options['feature'])['retry']['retries'])
        got = st.features_of('pad$1')
        self.assertEqual(4, got['merged']['retry']['retries'])
        self.assertEqual('default.sdk', got['from']['retry']['retries'])
        self.assertEqual('default.api', got['from']['retry']['active'])
        st.close()

    def test_an_unknown_feature_option_fails_the_build(self):
        st = Station({'config': cfg(sdk={'pad': {'feature': {
            'retry': {'retires': 5}}}})})
        with self.assertRaises(StationError) as caught:
            st.sdk('pad')
        self.assertEqual('station_feature_option', caught.exception.code)
        self.assertIn('declares no option "retires"', str(caught.exception))
        st.close()

    def test_options_hands_a_named_instance_its_declared_options(self):
        notes = {'base': 'http://127.0.0.1:9',
                 'options': {'headers': {'x-api-version': '2022-06-28'},
                             'prefix': '/v1'}}
        st = Station({'config': cfg(sdk={'notes': notes}), 'proxy': 'off'})
        named = st.options('notes', {'suffix': '.json'})
        named.pop('feature')
        self.assertEqual({'base': 'http://127.0.0.1:9',
                          'headers': {'x-api-version': '2022-06-28'},
                          'prefix': '/v1', 'suffix': '.json'}, named)
        unnamed = st.options({'suffix': '.json'})
        unnamed.pop('feature')
        self.assertEqual({'suffix': '.json'}, unnamed)
        st.close()

    def test_options_keeps_the_list_form_with_station_in_its_pinned_place(self):
        st = Station({'config': cfg(sdk={'notes': {},
                                         'notes$eu': {'options': {'prefix': '/eu'}}}),
                      'proxy': 'off'})

        def names(feature):
            return [f['name'] for f in feature]

        bare = st.options({'feature': [{'name': 'retry', 'active': True}]})['feature']
        self.assertEqual(['station', 'retry'], names(bare))
        self.assertTrue(bare[0]['active'])

        tested = st.options({'feature': [{'name': 'test', 'active': True},
                                         {'name': 'retry', 'active': True}]})['feature']
        self.assertEqual(['test', 'station', 'retry'], names(tested))

        moved = st.options({'feature': [{'name': 'retry', 'active': True},
                                        {'name': 'station', 'instance': 'notes$eu'},
                                        {'name': 'test', 'active': True}]})
        self.assertEqual(['retry', 'test', 'station'], names(moved['feature']))
        self.assertEqual('notes$eu', moved['feature'][2]['instance'])
        self.assertEqual('/eu', moved['prefix'], 'the instance is read from the list')
        st.close()

    def test_options_names_the_instance_from_a_top_level_instance_or_as(self):
        blocks = {'gnarly-pets': {'options': {'headers': {'x-api-version': '1'}}},
                  'gnarly-pets$eu': {'options': {'prefix': '/eu'}}}
        for named in ({'instance': 'gnarly-pets$eu'}, {'as': 'gnarly-pets$eu'}):
            st = Station({'config': cfg(sdk=blocks), 'proxy': 'off'})
            built = st.options(dict(named, suffix='.json'))
            sdkopts = {k: v for k, v in built.items() if 'feature' != k}
            self.assertEqual({'prefix': '/eu', 'suffix': '.json'}, sdkopts)

            client = FakeClient()
            client.features.append(adapter_feature(st, None))
            ctx = FakeCtx(client, FakeUtility(base_fetcher([])), dict(built))
            feature_binding(ctx, built['feature']['station'])
            self.assertEqual(['gnarly-pets$eu'], [p['name'] for p in st.plugins()])
            st.close()

    def test_connect_and_adopt_hand_a_named_instance_its_options(self):
        notes = {'base': 'http://127.0.0.1:9',
                 'options': {'headers': {'x-api-version': '2022-06-28'},
                             'prefix': '/v1'}}
        st = Station({'config': cfg(sdk={'notes': notes}), 'proxy': 'off'})
        seen = []

        class NotesSDK:
            def __init__(self, o):
                seen.append({k: v for k, v in o.items()
                             if k not in ('feature', 'extend')})

        st.connect(NotesSDK, {'instance': 'notes'})
        st.adopt(NotesSDK, {'instance': 'notes'})
        st.connect(NotesSDK, {'feature': {'station': {'instance': 'notes'}}})
        want = {'base': 'http://127.0.0.1:9',
                'headers': {'x-api-version': '2022-06-28'}, 'prefix': '/v1'}
        self.assertEqual([want, want, want], seen)

        # The caller wins per top-level key, as in build().
        st.connect(NotesSDK, {'as': 'notes$', 'headers': {'x-caller': 'yes'},
                              'suffix': '.json'})
        self.assertEqual({'base': 'http://127.0.0.1:9',
                          'headers': {'x-caller': 'yes'}, 'prefix': '/v1',
                          'suffix': '.json'}, seen[3])
        st.close()

    def test_an_unnamed_connect_warns_that_options_cannot_reach(self):
        st = Station({'config': cfg(sdk={'pad': {
            'base': 'http://127.0.0.1:9',
            'options': {'headers': {'x-api-version': '1'}}}})})
        client = st.connect(FakeSDK, {'prefix': '/mine'})
        self.assertNotIn('headers', client.options)
        warns = [e['meta']['warn'] for e in st.events()
                 if 'pad' == e.get('plugin') and 'warn' in (e.get('meta') or {})]
        self.assertEqual(1, len(warns))
        self.assertIn('[base, headers]', warns[0])
        self.assertIn('{ instance: "pad" }', warns[0])
        st.close()

    def test_sdk_takes_the_test_feature_options_its_optspec_declares(self):
        config = dict(PAD_CONFIG)
        config['main'] = dict(PAD_CONFIG['main'], slug='joplin', name='Joplin')
        config['feature'] = {'test': {
            'options': {'active': False},
            'optspec': {'entity': '`$MAP`', 'net': '`$MAP`'},
            'strict': False, 'transport': 'base'}}

        class JoplinSDK(FakeSDK):
            pass
        JoplinSDK.config = config
        provide('joplin', {'construct': JoplinSDK, 'config': config})

        for test in ({'active': True, 'entity': {'note': {}}},
                     {'active': True, 'net': {'offline': True}}):
            st = Station({'config': cfg(sdk={'joplin': {'feature': {'test': test}}})})
            st.sdk('joplin')
            st.close()

        st = Station({'config': cfg(sdk={'joplin': {'feature': {
            'test': {'entity': 'note'}}}})})
        with self.assertRaises(StationError) as caught:
            st.sdk('joplin')
        self.assertIn('expects map, but found string', str(caught.exception))
        st.close()

    def test_an_unknown_feature_fails_the_build(self):
        st = Station({'config': cfg(sdk={'pad': {'feature': {
            'nosuch': {'x': 1}}}})})
        with self.assertRaises(StationError) as caught:
            st.sdk('pad')
        self.assertEqual('station_feature_unknown', caught.exception.code)
        st.close()

    def test_features_of_carries_provenance(self):
        st = Station({'profile': 'prod', 'config': cfg(profiles={
            'default': {
                'feature': {'retry': {'retries': 1}},
                'sdk': {'pad': {'feature': {'retry': {'wait': 5}}}},
            },
            'prod': {'feature': {'retry': {'retries': 9}}},
        })})
        got = st.features_of('pad')
        # PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, per key. NO
        # `active` IS SYNTHESIZED: features_of reads the RAW config, and
        # a tuning-only mention must not switch a feature on.
        self.assertEqual({'retries': 9, 'wait': 5}, got['merged']['retry'])
        self.assertEqual('prod.feature', got['from']['retry']['retries'])
        self.assertEqual('default.sdk', got['from']['retry']['wait'])
        # The implicit station row is for ORDERING ONLY.
        self.assertIn('station', got['ordered'])
        self.assertNotIn('station', got['merged'])
        st.close()

    def test_policy_budget_composes_into_ratelimit(self):
        st = Station({'config': cfg(sdk={'pad': {
            'policy': {'budget': {'rps': 5, 'concurrency': 2}},
            'feature': {'ratelimit': {'rate': 99}},
        }})})
        got = st.features_of('pad')
        # POLICY WINS on the keys it sets; other tuning survives beside it.
        self.assertEqual({'active': True, 'rate': 5, 'burst': 2},
                         got['merged']['ratelimit'])
        self.assertEqual('policy.budget', got['from']['ratelimit']['rate'])
        st.close()

    def test_features_filters_rows_and_narrows_them(self):
        st = Station({'config': cfg(sdk={
            'pad': {'feature': {'retry': {'retries': 2}}},
            'pad$eu': {'secret': 'pad_eu.apikey'},
        })})
        rows = st.features({'feature': 'retry'})
        self.assertEqual(['pad'], [r['instance'] for r in rows])
        self.assertEqual(['retry'], list(rows[0]['merged'].keys()))
        self.assertEqual(['retry'], rows[0]['ordered'])
        # The string form is the loose instance-or-api shorthand.
        self.assertEqual(['pad', 'pad$eu'],
                         [r['instance'] for r in st.features('pad')])
        st.close()

    def test_check_reports_ok_and_failed(self):
        st = Station({'config': cfg(sdk={
            'pad': {},
            'pad$bad': {'secret': 'pad_bad.apikey',
                        'feature': {'retry': {'retires': 1}}},
            'pad$off': {'active': False, 'secret': 'pad_off.apikey'},
        })})
        got = st.check()
        self.assertEqual(['pad'], got['ok'])
        self.assertEqual(['pad$bad'], [f['name'] for f in got['failed']])
        self.assertEqual('station_feature_option', got['failed'][0]['code'])
        st.close()

    def test_warm_dedupes_by_secret_name_and_misses_the_unknown(self):
        os.environ['PAD_APIKEY'] = 'pad-key'
        st = Station({'config': cfg(
            api={'pad': {'secret': 'pad.apikey'}},
            sdk={'pad': {}, 'pad$eu': {}})})

        # ONE RESOLUTION PER DISTINCT SECRET NAME: two instances sharing
        # one api-level `secret` must cost one round-trip, which is the
        # thing the method exists for.
        asked = []
        inner = st._broker.value

        def counted(instance, secretname):
            asked.append(secretname)
            return inner(instance, secretname)
        st._broker.value = counted

        got = st.warm()
        self.assertEqual(['pad', 'pad$eu'], got['warmed'])
        self.assertEqual([], got['missed'])
        self.assertEqual(['pad.apikey'], asked)

        # A name nobody declared or registered is a MISS, never a lookup.
        del asked[:]
        self.assertEqual({'warmed': [], 'missed': ['pad$typo']},
                         st.warm(['pad$typo']))
        self.assertEqual([], asked)
        st.close()

    def test_warm_asks_for_the_first_name_a_list_of_secret_names_writes(self):
        st = Station({'config': cfg(
            api={'pad': {'secret': ['shared.key', 'shared.pass']}},
            sdk={'pad$a': {}, 'pad$b': {'secret': []}})})
        asked = []

        def value(_instance, secretname):
            asked.append(secretname)
            return 'sk'
        st._broker.value = value

        self.assertEqual(['pad$a', 'pad$b'], st.warm()['warmed'])
        self.assertEqual(['pad_b.apikey', 'shared.key'], sorted(asked))
        st.close()

    def test_warm_answers_a_hoisted_credential_for_its_own_instance_alone(self):
        def warm(values, names):
            st = Station({'config': cfg(profiles={'default': {
                'secrets': {'providers': [{'kind': 'memory', 'values': values}]},
                'api': {'pad': {'secret': 'shared.key'}},
                'sdk': {'pad$a': {}, 'pad$b': {}},
            }}), 'proxy': 'off'})
            st.adopt(FakeSDK, {'as': 'a', 'apikey': 'sk-resident-a'})
            out = st.warm(names)
            st.close()
            return out

        self.assertEqual({'warmed': ['pad$a'], 'missed': ['pad$b']},
                         warm({}, ['pad$a', 'pad$b']))
        self.assertEqual({'warmed': ['pad$a'], 'missed': ['pad$b']},
                         warm({}, ['pad$b', 'pad$a']))
        self.assertEqual({'warmed': ['pad$a', 'pad$b'], 'missed': []},
                         warm({'SHARED_KEY': 'sk-shared'}, ['pad$a', 'pad$b']))

    def test_a_memory_stores_number_is_its_text_and_a_null_falls_through(self):
        st = Station({'config': cfg(profiles={'default': {'secrets': {'providers': [
            {'kind': 'memory', 'values': {'PAD_APIKEY': 1e-7, 'ODD_APIKEY': None}},
            {'kind': 'memory', 'values': {'PAD_APIKEY': 'weaker', 'ODD_APIKEY': 'odd-key'}},
        ]}}}), 'proxy': 'off'})
        self.assertEqual('1e-7', st._broker.value('pad', 'pad.apikey'))
        self.assertEqual('odd-key', st._broker.value('odd', 'odd.apikey'))
        self.assertEqual('k=[redacted]', st._broker.scrub('k=1e-7'))
        st.close()

    def test_an_empty_chain_asks_no_store(self):
        os.environ['PAD_APIKEY'] = 'from-env'
        try:
            st = Station({'config': cfg(profiles={'default': {'secrets': {'providers': []}}}),
                          'proxy': 'off'})
            with self.assertRaises(StationError) as caught:
                st._broker.value('pad', 'pad.apikey')
            self.assertEqual('station_secret_no_value', caught.exception.code)
            st.close()
        finally:
            del os.environ['PAD_APIKEY']

    def test_a_store_that_cannot_be_read_fails_the_lookup_and_an_absent_one_is_a_miss(self):
        with tempfile.TemporaryDirectory() as tmp:
            for at in ('/folder/PAD_APIKEY', '/folder/.env', '/locked/deep'):
                os.makedirs(tmp + at)
            os.symlink(tmp + '/loop', tmp + '/loop')
            open(tmp + '/plain', 'w').close()
            os.chmod(tmp + '/locked', 0)
            # Root enters any folder.
            locked = [] if os.path.exists(tmp + '/locked/deep') else ['/locked', '/locked/deep']
            unread = ['/loop', '/loop/deep', '/folder'] + locked
            try:
                for at in unread + ['/absent/deep', '/plain', '/plain/deep']:
                    for store in ({'kind': 'file', 'dir': tmp + at},
                                  {'kind': 'dotenv', 'file': tmp + at + '/.env'},
                                  {'kind': 'dotenv', 'file': tmp + at}):
                        broker = SecretBroker([
                            store, {'kind': 'memory', 'values': {'PAD_APIKEY': 'weaker'}}])
                        try:
                            got = broker.value('pad', 'pad.apikey')
                        except StationError as err:
                            self.assertIn('provider cannot read', str(err))
                            got = err.code
                        want = 'station_secret_error' if at in unread else 'weaker'
                        self.assertEqual(want, got, store)
            finally:
                os.chmod(tmp + '/locked', 0o700)

    def test_a_memory_store_reads_a_map_the_application_fills_in_after_open(self):
        values = {'PAD_APIKEY': None}
        st = Station({'config': cfg(profiles={'default': {'secrets': {'providers': [
            {'kind': 'memory', 'values': values}]}}}), 'proxy': 'off'})
        values['PAD_APIKEY'] = 'filled'
        self.assertEqual('filled', st._broker.value('pad', 'pad.apikey'))
        st.close()

    def test_an_ordering_may_not_move_the_station_pin(self):
        # The implicit `station` row is what makes this rejectable: with
        # no row there is nothing to pin and the constraint would be
        # treated as vacuous (6.6).
        st = Station({'config': cfg(sdk={'pad': {'feature': {
            'retry': {'order': {'after': 'station'}}}}})})
        with self.assertRaises(StationError) as caught:
            st.features_of('pad')
        self.assertEqual('station_feature_order', caught.exception.code)
        self.assertIn('pinned innermost', str(caught.exception))
        st.close()

    def test_a_feature_cycle_is_refused(self):
        st = Station({'config': cfg(sdk={'pad': {'feature': {
            'retry': {'order': {'after': 'ratelimit'}},
            'ratelimit': {'order': {'after': 'retry'}},
        }}})})
        with self.assertRaises(StationError) as caught:
            st.sdk('pad')
        self.assertEqual('station_feature_order', caught.exception.code)
        self.assertIn('form a cycle among [ratelimit, retry]',
                      str(caught.exception))
        st.close()

    def test_instances_is_every_declared_one(self):
        st = Station({'config': cfg(sdk={'pad$eu': {}, 'pad': {}})})
        st.sdk('pad')
        rows = st.instances()
        self.assertEqual(['pad', 'pad$eu'], [r['name'] for r in rows])
        self.assertEqual([True, False], [r['live'] for r in rows])
        self.assertEqual(['R1', 'none'], [r['rung'] for r in rows])
        st.close()

    def test_a_malformed_config_fails_open_with_every_error(self):
        with self.assertRaises(StationError) as caught:
            Station({'config': cfg(sdk={'a': {'bass': 1}, 'b': {'tuba': 2}})})
        self.assertEqual('station_config_invalid', caught.exception.code)
        self.assertIn('sdk.a: bass', str(caught.exception))
        self.assertIn('sdk.b: tuba', str(caught.exception))

    def test_repo_scoped_reads_the_explicit_option_first(self):
        # An in-code config is repo-scoped by construction...
        self.assertTrue(Station({'config': cfg()}).repo_scoped)
        # ...and the explicit option still wins, or the rule is
        # untestable for every caller that passes a config in code.
        st = Station({'config': cfg(sdk={'pad': {'package': 'nope_pkg'}}),
                      'repo_scoped': False})
        self.assertFalse(st.repo_scoped)
        self.assertIsNone(
            st.loader_package('pad', st.instances()[0]['block']))
        warns = [e for e in st.events()
                 if 'ignoring `package`' in str((e.get('meta') or {}).get('warn', ''))]
        self.assertEqual(1, len(warns))
        st.close()

    def test_load_false_leaves_the_loader_inert(self):
        st = Station({'config': cfg(sdk={'pad': {'package': 'nope_pkg'}}),
                      'load': False})
        self.assertIsNone(
            st.loader_package('pad', st.instances()[0]['block']))
        st.load()
        st.close()


class TestFeatureChecker(unittest.TestCase):
    """design 8.5, derived from the descriptor and never hand-written."""

    def descriptor(self):
        return normalize_descriptor(PAD_CONFIG, None)[0]

    def test_scalars_are_kind_checked(self):
        faults = check_features({'retry': {'retries': 'lots'}},
                                self.descriptor())
        self.assertEqual(1, len(faults))
        self.assertEqual('station_feature_option', faults[0]['code'])
        self.assertIn('expects number, but found string', faults[0]['message'])
        faults = check_features({'retry': {'retries': {'b': 1.0, 'a': repr}}},
                                self.descriptor())
        self.assertIn('found map: {"b":1,"a":"<built-in function repr>"}',
                      faults[0]['message'])

    def test_reserved_keys_are_not_options(self):
        self.assertEqual([], check_features(
            {'retry': {'active': True, 'order': {'band': 3}, 'retries': 2}},
            self.descriptor()))

    def test_a_non_map_entry_is_skipped(self):
        self.assertEqual([], check_features({'retry': False},
                                            self.descriptor()))

    def test_faults_collect_rather_than_throw(self):
        faults = check_features({'zzz': {}, 'aaa': {}}, self.descriptor())
        # Sorted, so the report reads the same in every port.
        self.assertEqual(['aaa', 'zzz'], [f['feature'] for f in faults])

    def test_an_undeclared_key_is_refused_only_when_strict(self):
        faults = check_features({'retry': {'retires': 5}}, self.descriptor())
        self.assertEqual(['retires'], [f['key'] for f in faults])
        self.assertIn('declares [retries, wait]', faults[0]['message'])
        # ratelimit carries no `strict`, which sdkgen reads as false.
        self.assertEqual([], check_features({'ratelimit': {'rat': 5}},
                                            self.descriptor()))

    def test_a_native_callable_is_a_function_option(self):
        descriptor = {'features': [{
            'name': 'retry', 'active': False, 'options': {'active': False},
            'optspec': {'sleep': '`$FUNCTION`', 'label': '`$STRING`'}, 'strict': False,
        }]}
        for sleep in (lambda ms: ms, len, [].append, functools.partial(max, 0)):
            self.assertEqual([], check_features({'retry': {'sleep': sleep}}, descriptor),
                             repr(sleep))
        self.assertEqual(1, len(check_features({'retry': {'sleep': 'fast'}}, descriptor)))
        # A value JSON cannot render is reported, not raised.
        self.assertEqual(1, len(check_features({'retry': {'label': len}}, descriptor)))
        self.assertEqual(1, len(check_features({'retry': {'sleep': {1, 2}}}, descriptor)))

    def test_an_optspec_key_is_declared_and_type_checked(self):
        descriptor = {'features': [{
            'name': 'test', 'active': False, 'options': {'active': False},
            'optspec': {'entity': '`$MAP`', 'net': '`$MAP`'}, 'strict': False,
        }]}
        self.assertEqual([], check_features(
            {'test': {'active': True, 'entity': {'note': {}},
                      'net': {'offline': True}}}, descriptor))
        faults = check_features({'test': {'net': 'offline'}}, descriptor)
        self.assertIn('expects map, but found string', faults[0]['message'])


class TestConfigShape(unittest.TestCase):
    """Guards on the config grammar as DATA (design 4.3, 10.1). These
    assert properties of the shape file itself, not of any config that
    runs through it - the sdkgen discipline for data that must be
    duplicated."""

    def test_normalize_never_mutates_the_input(self):
        raw = {'station': 1, 'profiles': {'default': {
            'sdk': {'pad': {'feature': {'retry': {'retries': 3}}}}}}}
        before = json.dumps(raw, sort_keys=True)
        out = normalize_config(raw)
        self.assertEqual(before, json.dumps(raw, sort_keys=True))
        # ...and the copy really did materialize the defaults.
        self.assertEqual(True, out['profiles']['default']['sdk']['pad']['active'])
        self.assertEqual(True, out['profiles']['default']['sdk']['pad']
                         ['feature']['retry']['active'])

    def test_a_non_map_is_returned_untouched(self):
        # validate rejects it with a message that names the path; the
        # normalizer never coerces and never drops.
        self.assertEqual([1], normalize_config([1]))

    def test_every_call_gets_a_fresh_copy(self):
        # struct's validate CONSUMES the spec it walks, so two configs
        # validated against one parsed constant would not be validated
        # against the same grammar.
        first = config_shape()
        first['profiles'] = 'eaten'
        self.assertNotEqual('eaten', config_shape()['profiles'])

    def test_the_package_carries_the_spec_file_byte_for_byte(self):
        with open(os.path.join(_HERE, '..', '..', 'spec',
                               'config-shape.json'), 'rb') as handle:
            spec = handle.read()
        with open(os.path.join(_HERE, '..', 'voxgig_station',
                               'config-shape.json'), 'rb') as handle:
            carried = handle.read()
        self.assertEqual(spec, carried, 'run make sync-shape')

    def test_the_shape_loads_with_no_checkout_beside_the_package(self):
        # The package alone, with no spec/ above it, as an installed
        # station sits; its dependencies on the path, as pip puts them.
        import voxgig_plugin
        import voxgig_sekreto
        deps = [os.path.dirname(os.path.dirname(os.path.abspath(m.__file__)))
                for m in (structmod(), voxgig_sekreto, voxgig_plugin)]
        work = tempfile.mkdtemp()
        try:
            site = os.path.join(work, 'site')
            shutil.copytree(os.path.join(_HERE, '..', 'voxgig_station'),
                            os.path.join(site, 'voxgig_station'),
                            ignore=shutil.ignore_patterns('__pycache__'))
            env = {k: v for k, v in os.environ.items()
                   if k not in ('STRUCT_HOME', 'SEKRETO_HOME', 'PLUGIN_HOME')}
            env['PYTHONPATH'] = os.pathsep.join([site] + deps)
            code = (
                'import json, voxgig_station\n'
                'from voxgig_station import Station, StationError\n'
                'try:\n'
                '    Station({"config": {"station": 1, "profiles": {"default":'
                ' {"sdk": {"pad": {"actve": True}}}}}})\n'
                '    code = None\n'
                'except StationError as e:\n'
                '    code = e.code\n'
                'print(json.dumps([voxgig_station.__file__, code]))\n')
            out = subprocess.run([sys.executable, '-c', code], cwd=work,
                                 env=env, capture_output=True, text=True)
            self.assertEqual(0, out.returncode, out.stderr)
            where, code = json.loads(out.stdout)
            self.assertTrue(where.startswith(site), where)
            self.assertEqual('station_config_invalid', code)
        finally:
            shutil.rmtree(work)

    def test_the_two_block_specs_are_identical(self):
        profile = config_shape()['profiles']['`$CHILD`']
        self.assertEqual(profile['api']['`$CHILD`'], profile['sdk']['`$CHILD`'],
                         'the api and sdk block specs are one concept '
                         'written twice as data; they must not drift')

    def test_exactly_one_block_default_is_merge_sensitive(self):
        self.assertEqual(['active'], MERGE_SENSITIVE)
        for k in MERGE_SENSITIVE:
            self.assertIn(k, BLOCK_DEFAULTS,
                          k + ' is merge-sensitive but has no default')
        # Containers are safe early; a scalar is not. `active` is the
        # only scalar in either table, which is WHY it is the only entry
        # above.
        for label, table in (('profile', PROFILE_DEFAULTS),
                             ('block', BLOCK_DEFAULTS)):
            for k, mk in table.items():
                v = mk()
                container = isinstance(v, (dict, list))
                self.assertTrue(
                    container or k in MERGE_SENSITIVE,
                    label + ' default `' + k + '` is a scalar but is not '
                    'listed in MERGE_SENSITIVE - a scalar default '
                    'synthesized before the profile merge overwrites the '
                    'base\'s real value (3.3)')

    def test_only_the_feature_entries_are_open(self):
        open_at = []

        def walk(node, path):
            if isinstance(node, list):
                for i, v in enumerate(node):
                    walk(v, path + '.' + str(i))
                return
            if not isinstance(node, dict):
                return
            if True is node.get('`$OPEN`'):
                open_at.append(path)
            for k, v in node.items():
                walk(v, path + '.' + k)

        walk(config_shape(), '')
        self.assertEqual([
            '.profiles.`$CHILD`.api.`$CHILD`.feature.`$CHILD`',
            '.profiles.`$CHILD`.feature.`$CHILD`',
            '.profiles.`$CHILD`.sdk.`$CHILD`.feature.`$CHILD`',
        ], sorted(open_at))

class TestLoadConfig(unittest.TestCase):

    def setUp(self):
        self._dir = tempfile.mkdtemp()
        self._file = os.path.join(self._dir, 'station.json')

    def tearDown(self):
        shutil.rmtree(self._dir, ignore_errors=True)

    def _write(self, text):
        with open(self._file, 'w', encoding='utf-8') as handle:
            handle.write(text)

    def test_malformed_json_names_the_file(self):
        self._write('{ "station": 1, ')
        with self.assertRaises(StationError) as caught:
            load_config(self._dir)
        self.assertEqual('station_config_invalid', caught.exception.code)
        self.assertIn(self._file, str(caught.exception))

    def test_an_unpaired_surrogate_escape_is_refused(self):
        self._write('{ "station": 1, "profiles": { "x\\ud800": {} } }')
        with self.assertRaises(StationError) as caught:
            load_config(self._dir)
        self.assertEqual('station_config_invalid', caught.exception.code)
        self.assertEqual(
            'station_config_invalid: station.json at ' + self._file +
            ' has an unpaired surrogate escape in "x\\ud800"',
            str(caught.exception))

    # The corpus is JSON text, so it cannot carry these bytes.
    def test_station_json_is_read_as_utf8_and_refused_when_it_is_not(self):
        def doc(note):
            return (b'{ "station": 1, "profiles": { "default": { "sdk": '
                    b'{ "joplin": { "options": { "note": "' + note + b'" } } } } } }')

        def write(raw):
            with open(self._file, 'wb') as handle:
                handle.write(raw)

        write(doc('\u00e9\U0001F600'.encode('utf-8')))
        note = load_config(self._dir)['profiles']['default']['sdk']['joplin']['options']['note']
        self.assertEqual(['\u00e9', '\U0001F600'], list(note))

        not_utf8 = {
            'stray': b'\xe9', 'overlong': b'\xc0\xaf', 'surrogate': b'\xed\xa0\x80',
            'outofrange': b'\xf4\x90\x80\x80', 'truncated': b'\xf0\x9f\x98',
        }
        for shape, raw in not_utf8.items():
            with self.subTest(shape):
                write(doc(raw))
                with self.assertRaises(StationError) as caught:
                    load_config(self._dir)
                self.assertEqual('station_config_invalid: station.json at ' + self._file +
                                 ' is not UTF-8', str(caught.exception))

        write(b'\xef\xbb\xbf' + doc(b'ok'))
        with self.assertRaises(StationError) as caught:
            load_config(self._dir)
        self.assertIn(' is not valid JSON: ', str(caught.exception))

    def test_well_formed_json_still_loads(self):
        self._write('{ "station": 1 }')
        self.assertEqual({'station': 1}, load_config(self._dir))

    def test_a_text_is_json_if_json_parse_takes_it(self):
        # JSON.parse's answers, each text it takes beside JSON.stringify's
        # text of what it read.
        taken = [
            ('0', '0'), ('-0', '0'), ('-1.50', '-1.5'), ('1E5', '100000'), ('1e+05', '100000'),
            ('0.5e-0', '0.5'), ('0e0', '0'), ('1e400', 'null'), ('-1.5e-400', '0'),
            ('9007199254740993.0', '9007199254740992'), ('0.1', '0.1'),
            ('1234.5678e-2', '12.345678'), ('1.5e99999999999999999999', 'null'),
            ('1.25e-99999999999999999999', '0'), ('0.0e99999999999999999999', '0'),
            ('\t\r\n null \n', 'null'), ('[ ]', '[]'), ('{\r\n}', '{}'),
            ('"/* 1 // 2"', '"/* 1 // 2"'), (r'"\"\\\/\b\f\n\r\t\u00E9"', r'"\"\\/\b\f\n\r\té"'),
            ('"\x7f\u2028\uffff"', '"\x7f\u2028\uffff"'), (r'"a\u0000b"', r'"a\u0000b"'),
            ('{"a":1,"b":2,"a":3}', '{"a":3,"b":2}'), ('1' + '0' * 5000, 'null'),
        ]
        for text, out in taken:
            with self.subTest(text=text):
                self.assertEqual(out, canonical_serialize(parse_config(text)))

        refused = [
            '+1', '01', '-01', '00', '1.', '.5', '-.5', '1.e5', '1e', '1e+', '1e+-5', '1e5.5', '-',
            '--1', '1-2', '1.2.3', '0x10', '1_000', '1,5', 'NaN', 'Infinity', '-Infinity', 'nul',
            'nulls', 'True', '"a\tb"', '"a\nb"', '"a\r\nb"', '"\0"', '"\x1f"', r'"\v"', r'"\x41"',
            r'"\'"', r'"\0"', r'"\u12"', r'"\u12G4"', r'"\u+123"', r'"\u 123"', '"a', r'"\"', "'a'",
            '[1,]', '[,1]', '[1 2]', '[1', '[1}', '{"a":1,}', '{,}', '{"a":}', '{"a"}', '{"a" 1}',
            '{a:1}', '{1:2}', '1 // c', '/* c */1', '1 1', '\xa01', '\x0b1', '\ufeff1', '1\0', '',
            ' ', '[' * 100000,
        ]
        for text in refused:
            with self.subTest(text=text), self.assertRaises(StationError) as caught:
                parse_config(text)
            self.assertEqual('station_config_invalid', caught.exception.code)


class TestCanonicalNumber(unittest.TestCase):
    # Each text is node's JSON.stringify of the number, or its String().

    def test_a_number_is_written_as_the_canonical_writes_it(self):
        nan = float('nan')
        inf = float('inf')
        cases = [
            (9223372036854775807.0, '9223372036854776000'),
            (-9223372036854775808.0, '-9223372036854776000'),
            (9007199254740991.0, '9007199254740991'),
            (4611686018427387904.0, '4611686018427388000'),
            (18446744073709551615.0, '18446744073709552000'),
            (1e19, '10000000000000000000'),
            (1e20, '100000000000000000000'),
            (1e21, '1e+21'),
            (9.5e21, '9.5e+21'),
            (1.5e300, '1.5e+300'),
            (1.7976931348623157e308, '1.7976931348623157e+308'),
            (5e-324, '5e-324'),
            (2.0 ** -44, '5.684341886080802e-14'),
            (1e-7, '1e-7'),
            (-2.5e-10, '-2.5e-10'),
            (0.000001, '0.000001'),
            (0.1 + 0.2, '0.30000000000000004'),
            (123456.789, '123456.789'),
            (-123.456, '-123.456'),
            (1.5, '1.5'),
            (100.0, '100'),
            (0.0, '0'),
            (-0.0, '0'),
            (inf, 'null'),
            (-inf, 'null'),
            (nan, 'null'),
            (2 ** 63 - 1, '9223372036854776000'),
            (-2 ** 63, '-9223372036854776000'),
            (2 ** 64 - 1, '18446744073709552000'),
            (2 ** 53 + 1, '9007199254740992'),
            (10 ** 400, 'null'),
            (100, '100'),
        ]
        for num, text in cases:
            self.assertEqual(text, canonical_serialize(num), text)

        doc = parse_config('{ "least": 5e-324, "limit": 9223372036854775807, "over": 1e400, '
                           '"past": 18446744073709551615, "huge": 99999999999999999999999 }')
        self.assertEqual('{"huge":1e+23,"least":5e-324,"limit":9223372036854776000,'
                         '"over":null,"past":18446744073709552000}', canonical_serialize(doc))

        strings = [(inf, 'Infinity'), (-inf, '-Infinity'), (nan, 'NaN'),
                   (2 ** 63, '9223372036854776000'), (0.1 + 0.2, '0.30000000000000004'),
                   (1234567.5, '1234567.5'), (1e21, '1e+21'), (100.0, '100'),
                   (-10 ** 400, '-Infinity')]
        for num, text in strings:
            self.assertEqual(text, text_of(num), 'header ' + text)
            self.assertEqual(text, proxylink._version_text(num), 'version ' + text)

        # The link writes JSON.stringify's text, in the order it was given.
        self.assertEqual('{"t":1e+21,"none":null,"big":9223372036854776000,"list":[0.000001,null]}',
                         json_text({'t': 1e21, 'none': nan, 'big': 2 ** 63,
                                    'list': [1e-6, -inf]}))

        descriptor = normalize_descriptor({
            'main': {'name': 'Pad', 'slug': 'pad', 'version': 100.0, 'target': 1e21},
            'options': {'server': {'port': 2 ** 63}},
        })[0]
        self.assertEqual(('100', '1e+21', '9223372036854776000'),
                         (descriptor['version'], descriptor['target'],
                          descriptor['server'][0]['value']))

    # A pair may be held as two characters. Node sorts a surrogate with no
    # partner as U+FFFD, so the two here are equal and keep their order.
    def test_a_surrogate_with_no_partner_is_escaped(self):
        for text in ('a\ud800b\udc00\U0001f600', 'a\ud800b\udc00\ud83d\ude00'):
            self.assertEqual('"a\\ud800b\\udc00\U0001f600"', canonical_serialize(text))
            self.assertEqual(b'["a\\ud800b\\udc00\xf0\x9f\x98\x80"]',
                             proxylink._json_bytes([text]))
        self.assertEqual(
            '{"\ue000":5,"\\udfff":3,"\\ud800":4,"\uffff":2,"\U0001f600":1}',
            canonical_serialize({'\ud83d\ude00': 1, '\uffff': 2, '\udfff': 3,
                                 '\ud800': 4, '\ue000': 5}))

    def test_a_number_is_written_alike_under_any_decimal_context(self):
        with decimal.localcontext() as ctx:
            ctx.prec = 6
            ctx.traps[decimal.Inexact] = True
            self.assertEqual('123456.789', canonical_serialize(123456.789))
            self.assertEqual('0.30000000000000004', text_of(0.1 + 0.2))
            self.assertEqual('{"amount":123456.789,"big":9223372036854776000}',
                             json_text({'amount': 123456.789, 'big': 2 ** 63}))



if __name__ == '__main__':
    unittest.main()
