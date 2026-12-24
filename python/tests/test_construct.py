# RUN: python3 -m unittest discover -s tests -p test_construct.py
#
# A port of typescript/test/construct.test.ts, which is canonical.

import base64
import json
import os
import sys
import types
import unittest

import isolate  # noqa: F401

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_HERE, '..'))

try:
    import voxgig_sekreto  # noqa: F401
except ImportError:
    for name in ('plugin', 'sekreto'):
        for cand in (os.path.join(_HERE, '..', '..', '..', name),
                     os.path.join(_HERE, '..', '..', '..', '..', name),
                     '/workspace/' + name, '/home/user/' + name):
            if os.path.isdir(os.path.join(cand, 'python')):
                sys.path.insert(0, os.path.abspath(os.path.join(cand, 'python')))
                break

from voxgig_station import (  # noqa: E402
    Station,
    StationError,
    feature_binding,
    provide,
    reset_factories,
)

VALUE = 'sk-live 1'
ENCODED = 'sk-live%201'


def table_sdk(slug, extra, auth):
    """An SDK that reads its options once, when it is constructed (design
    3.6), so a feature that writes them later reaches nothing. Its auth
    step places what it read, as `auth` says."""
    config = dict({
        'main': {'slug': slug, 'name': slug, 'version': '1.0.0', 'target': 'py'},
        'options': {'auth': {'prefix': 'Bearer'}, 'server': {}},
        'entity': {},
    }, **extra)
    wire = []

    class SDK:
        def __init__(self, options):
            options = options or {}
            feature = options.get('feature')
            extend = options.get('extend') or []
            rest = {k: v for k, v in options.items()
                    if k not in ('feature', 'extend')}
            self.features = [types.SimpleNamespace(name='station')]
            self.mode = 'live'
            self._table = json.loads(json.dumps(rest))

            def fetcher(_f, url, fetchdef):
                wire.append({'url': url, 'headers': fetchdef.get('headers')})
                return {'status': 200}, None

            self.ctx = types.SimpleNamespace(
                client=self, config=config,
                options=dict(rest, feature=feature),
                utility=types.SimpleNamespace(fetcher=fetcher),
                op=None, entity=None, result=None)
            own = next((f for f in extend if 'station' == f.name), None)
            if own is not None:
                own.init(self.ctx, _station_entry(feature))

        def table(self):
            return self._table

        def call(self, op=None):
            placed = auth(self._table)
            url = 'https://api.example.com/v1/notes' + \
                ('' if placed.get('query') is None else '?' + placed['query'])
            headers = dict({'accept': 'application/json'},
                           **(placed.get('headers') or {}))
            return self.ctx.utility.fetcher(
                types.SimpleNamespace(client=self, op=op), url,
                {'method': 'GET', 'url': url, 'headers': headers})

    return SDK, config, wire


def lob_basic():
    """A Basic SDK whose own auth step places nothing."""
    return table_sdk('lob', {
        'needs': ['username', 'password'],
        'options': {'auth': {'prefix': 'Basic'}, 'server': {}},
        'schemes': [{'kind': 'basic', 'name': 'BasicAuth',
                     'needs': ['username', 'password'],
                     'auth': {'prefix': 'Basic'}}],
    }, lambda table: {})


def _station_entry(feature):
    if isinstance(feature, list):
        return next((dict(f) for f in feature
                     if isinstance(f, dict) and 'station' == f.get('name')), {})
    return (feature or {}).get('station') or {}


def bearer(table):
    if table.get('apikey') is None:
        return {}
    return {'headers': {'authorization': 'Bearer ' + table['apikey']}}


def warns(st, plugin):
    return [e['meta']['warn'] for e in st.events()
            if 'station' == e['kind'] and plugin == e.get('plugin') and
            'warn' in (e.get('meta') or {})]


class Frozen(dict):
    """A map that refuses every write."""

    def _refuse(self, *_a, **_k):
        raise TypeError('frozen')

    __setitem__ = __delitem__ = _refuse
    clear = pop = popitem = setdefault = update = _refuse


class TestConstruct(unittest.TestCase):

    def setUp(self):
        reset_factories()

    def tearDown(self):
        reset_factories()
        os.environ.pop('NOTES_APIKEY', None)

    def test_a_known_instance_gets_the_placeholder_and_its_key_is_hoisted(self):
        SDK, config, wire = table_sdk('notes', {}, bearer)
        provide('notes', {'construct': SDK, 'config': config})
        st = Station({'config': None})

        client = st.connect(SDK, {'instance': 'notes', 'apikey': VALUE})
        self.assertEqual('[station:notes]', client.table()['apikey'])
        before = repr(client.ctx.options)
        client.call()
        self.assertEqual(before, repr(client.ctx.options),
                         'nothing is written into the options')

        self.assertEqual(['Bearer ' + VALUE],
                         [w['headers']['authorization'] for w in wire])
        self.assertTrue(any('[apikey]' in w and 'hoisted' in w
                            for w in warns(st, 'notes')))
        self.assertNotIn(VALUE, json.dumps(st.events()))
        st.close()

    def test_an_unnamed_connect_takes_the_key_out_and_the_transport_places_it(self):
        SDK, _config, wire = table_sdk('notes', {}, bearer)
        st = Station({'config': None})

        client = st.connect(SDK, {'apikey': VALUE})
        self.assertNotIn('apikey', client.table(), 'the SDK never holds the key')
        client.call()
        self.assertEqual(['Bearer ' + VALUE],
                         [w['headers']['authorization'] for w in wire])
        st.close()

    def test_sdk_and_options_hand_the_constructor_no_credential_of_the_callers(self):
        os.environ['NOTES_APIKEY'] = VALUE
        SDK, config, wire = table_sdk('notes', {}, bearer)
        provide('notes', {'construct': SDK, 'config': config})
        st = Station({'config': {'station': 1, 'profiles': {'default': {
            'sdk': {'notes': {'base': 'https://eu.example.com'}}}}}})

        built = st.sdk('notes')
        self.assertEqual('[station:notes]', built.table()['apikey'])
        self.assertEqual('https://eu.example.com', built.table()['base'],
                         'the profile base reaches the constructor')
        built.call()

        options = st.options('notes$spare', {'token': 'stray', 'apikey': 'resident'})
        self.assertEqual('[station:notes$spare]', options['apikey'])
        self.assertNotIn('token', options)
        self.assertNotIn('apikey', options['feature']['station']['calleropts'])

        self.assertEqual(['Bearer ' + VALUE],
                         [w['headers']['authorization'] for w in wire])
        st.close()

    def test_sdkgen_5_a_query_scheme_is_filled_where_the_sdk_placed_nothing(self):
        SDK, _config, wire = table_sdk('orbit', {
            'needs': ['apikey'],
            'options': {'auth': {'name': 'key', 'prefix': ''}, 'server': {}},
            'schemes': [{'kind': 'apikey', 'name': 'KeyQuery', 'needs': ['apikey'],
                         'auth': {'in': 'query', 'name': 'key', 'prefix': ''}}],
        }, lambda _t: {})
        st = Station({'config': None})

        client = st.connect(SDK, {'apikey': VALUE})
        client.call()
        self.assertEqual('https://api.example.com/v1/notes?key=' + ENCODED,
                         wire[0]['url'])
        self.assertNotIn('authorization', wire[0]['headers'])
        st.close()

    def test_sdkgen_5_basic_both_values_hoisted_placed_as_one_composite(self):
        def basic(table):
            if table.get('username') is None:
                return {}
            pair = (table['username'] + ':' + table['password']).encode('utf-8')
            return {'headers': {'authorization':
                                'Basic ' + base64.b64encode(pair).decode('ascii')}}

        SDK, config, wire = table_sdk('lob', {
            'needs': ['username', 'password'],
            'options': {'auth': {'prefix': 'Basic'}, 'server': {}},
            'schemes': [{'kind': 'basic', 'name': 'BasicAuth',
                         'needs': ['username', 'password'],
                         'auth': {'prefix': 'Basic'}}],
        }, basic)
        provide('lob', {'construct': SDK, 'config': config})
        st = Station({'config': None})

        client = st.connect(SDK, {'instance': 'lob', 'username': 'alice',
                                  'password': 'open sesame'})
        self.assertEqual([None, None], [client.table().get('username'),
                                        client.table().get('password')])
        client.call()
        self.assertEqual(
            'Basic ' + base64.b64encode(b'alice:open sesame').decode('ascii'),
            wire[0]['headers']['authorization'])
        self.assertEqual('lob.apikey', st.plugins()[0]['secretname'])
        st.close()

    def test_basic_profile_names_both_credentials_by_position_the_option_replaces_them(self):
        def sent(secret, opts=None):
            reset_factories()
            SDK, config, wire = lob_basic()
            provide('lob', {'construct': SDK, 'config': config})
            st = Station({'config': {'station': 1, 'profiles': {'default': {
                'secrets': {'providers': [{'kind': 'memory', 'values': {
                    'LOB_USER': 'alice', 'LOB_PASS': 'open sesame',
                    'LOB_ADMIN': 'root', 'LOB_SECRET': 'derived'}}]},
                'sdk': {'lob': {'secret': secret}},
            }}}})
            client = st.sdk('lob') if opts is None else st.connect(SDK, opts)
            client.call()
            first = st.plugins()[0]['secretname']
            st.close()
            pair = wire[0]['headers']['authorization'][len('Basic '):]
            return [first, base64.b64decode(pair).decode('utf-8')]

        def option(secret):
            return {'instance': 'lob', 'feature': {'station': {'secret': secret}}}

        self.assertEqual(['lob.user', 'alice:open sesame'], sent(['lob.user', 'lob.pass']))
        self.assertEqual(['lob.user', 'alice:derived'], sent(['lob.user']))
        self.assertEqual(['lob.user', 'alice:derived'], sent('lob.user'))
        self.assertEqual(['lob.admin', 'root:derived'],
                         sent(['lob.user', 'lob.pass'], option('lob.admin')))
        self.assertEqual(['lob.user', 'alice:open sesame'],
                         sent(['lob.user', 'lob.pass'], option('')))
        self.assertEqual(['lob.admin', 'root:open sesame'],
                         sent('lob.user', option(['lob.admin', 'lob.pass'])))

    def test_a_station_secret_option_not_a_name_or_a_list_of_names_fails_construction(self):
        SDK, config, _wire = lob_basic()
        provide('lob', {'construct': SDK, 'config': config})
        st = Station({'config': None})
        where = 'instance "lob" feature "station" option "secret": '
        for secret, message in [
            (3, 'station_secret_name: ' + where + 'secret name rejected by sekreto: 3'),
            (['lob.user', 7],
             'station_secret_name: ' + where + 'second secret name rejected by sekreto: 7'),
            (['a.b', 'c.d', 'e.f'],
             'station_config_invalid: ' + where + 'secret lists 3 secret names'),
        ]:
            with self.assertRaises(StationError) as raised:
                st.connect(SDK, {'instance': 'lob', 'feature': {'station': {'secret': secret}}})
            self.assertTrue(str(raised.exception).startswith(message), str(raised.exception))
        # Checked before the rung is chosen, so where auth is switched off too.
        with self.assertRaises(StationError) as raised:
            st.connect(SDK, {'instance': 'lob', 'auth': None,
                             'feature': {'station': {'secret': 3}}})
        self.assertEqual('station_secret_name', raised.exception.code)
        st.close()

    def test_hmac_is_the_sdks_its_key_stays_and_station_places_nothing(self):
        SDK, config, wire = table_sdk('vault', {
            'needs': ['key.id', 'key.secret'],
            'options': {'auth': {'prefix': ''}, 'server': {}},
            'schemes': [{'kind': 'hmac', 'name': 'Signed',
                         'needs': ['key.id', 'key.secret']}],
        }, lambda t: {'headers': {'x-signature':
                                  'signed:' + str((t.get('key') or {}).get('id'))}})
        provide('vault', {'construct': SDK, 'config': config})
        st = Station({'config': None})

        client = st.connect(SDK, {'instance': 'vault',
                                  'key': {'id': 'kid', 'secret': 'ks'}})
        self.assertEqual({'id': 'kid', 'secret': 'ks'}, client.table()['key'])
        client.call()
        self.assertEqual({'accept': 'application/json',
                          'x-signature': 'signed:kid'}, wire[0]['headers'])
        self.assertEqual('none', st.plugins()[0]['rung'])
        self.assertTrue(any('[key.id, key.secret]' in w and 'hmac' in w
                            for w in warns(st, 'vault')))
        self.assertEqual('[redacted]:[redacted]', st.redact('kid:ks'),
                         'the scrub holds a kept key')
        st.close()

    def test_an_unnamed_connect_keeps_a_name_sdkgen_derives_and_says_how_to_fix_it(self):
        SDK, _config, wire = table_sdk('partner', {
            'needs': ['partnerkey'],
            'options': {'auth': {'name': 'X-Partner-Key', 'prefix': ''},
                        'server': {}},
            'schemes': [{'kind': 'apikey', 'name': 'Partner', 'needs': ['partnerkey'],
                         'auth': {'name': 'X-Partner-Key', 'prefix': ''}}],
        }, lambda t: {'headers': {'x-partner-key': t.get('partnerkey')}})
        st = Station({'config': None})

        client = st.connect(SDK, {'partnerkey': VALUE, 'username': 'u'})
        self.assertEqual(VALUE, client.table()['partnerkey'])
        client.call()
        self.assertEqual(VALUE, wire[0]['headers']['x-partner-key'],
                         'the SDK places what it holds')
        said = ' | '.join(warns(st, 'partner'))
        self.assertIn('[partnerkey]', said)
        self.assertIn('[username]', said)
        self.assertIn('pass { instance: "partner" }', said)
        st.close()

    def test_auth_switched_off_places_nothing(self):
        SDK, _config, wire = table_sdk('notes', {}, bearer)
        st = Station({'config': None})

        client = st.connect(SDK, {'auth': {'active': False}})
        client.call()
        self.assertEqual({'accept': 'application/json'}, wire[0]['headers'])
        self.assertEqual('none', st.plugins()[0]['rung'])
        st.close()

    def test_a_frozen_options_map_binds_registration_writes_nothing(self):
        _SDK, config, _wire = table_sdk('notes', {}, bearer)
        st = Station({'config': None})
        client = types.SimpleNamespace(
            features=[types.SimpleNamespace(name='station')], mode='live')
        feature_binding(types.SimpleNamespace(
            client=client,
            utility=types.SimpleNamespace(fetcher=lambda *_a: ({'status': 200}, None)),
            options=Frozen({'apikey': 'resident', 'feature': Frozen({})}),
            config=config, op=None, entity=None, result=None), {'station': st})
        self.assertEqual('notes', st.plugins()[0]['name'])
        self.assertTrue(any('[apikey]' in w and 'through station' in w
                            for w in warns(st, 'notes')))
        st.close()


if __name__ == '__main__':
    unittest.main()
