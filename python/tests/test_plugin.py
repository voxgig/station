import os
import unittest

from test_station import cfg, pad_factory

from voxgig_station import (
    Station,
    StationError,
    config_shape,
    provide,
    reset_factories,
    resolve_order,
    resolve_profile,
)
from voxgig_station.profile import BLOCK_SHAPE


class Greeter:
    def __init__(self, name):
        self.name = name

    def hello(self):
        return 'hi ' + self.name


class TestPluginOrder(unittest.TestCase):

    def test_a_name_outside_the_ref_grammar_orders_like_any_other(self):
        rows = resolve_order({
            'two words': {'order': {'after': 'Cache!'}},
            'Cache!': {},
            'retry': {'order': {'before': 'two words'}},
        })
        self.assertEqual(['Cache!', 'retry', 'two words'], [r['name'] for r in rows])

        with self.assertRaises(StationError) as caught:
            resolve_order({'x y': {'order': {'after': 'z!'}},
                           'z!': {'order': {'after': 'x y'}}})
        self.assertEqual('station_feature_order: feature ordering constraints '
                         'form a cycle among [x y, z!]', str(caught.exception))

    def test_a_band_orders_by_its_value_and_keeps_it(self):
        rows = resolve_order({
            'far': {'order': {'band': 1e12}},
            'test': {},
            'station': {},
            'retry': {'order': {'band': 0.5}},
            'cache': {'order': {'band': -3}},
            'log': {},
        })
        self.assertEqual([('cache', -3), ('log', 0), ('retry', 0.5),
                          ('station', 100), ('test', 200), ('far', 1e12)],
                         [(r['name'], r['band']) for r in rows])


class TestPluginLadder(unittest.TestCase):

    def setUp(self):
        Station.reset()
        reset_factories()
        provide('pad', pad_factory())
        os.environ['PAD_APIKEY'] = 'pad-key'

    def tearDown(self):
        Station.reset()
        reset_factories()
        os.environ.pop('PAD_APIKEY', None)

    def test_a_code_supplied_block_hands_the_sdk_its_values_as_given(self):
        agent = Greeter('live')
        calls = []
        st = Station({'profile': 'live', 'config': cfg(profiles={
            'default': {'api': {'pad': {'options': {'agent': Greeter('base')}}}},
            'live': {'sdk': {'pad': {'options': {
                'agent': agent,
                'count': lambda: calls.append(1),
                'nested': {'agent': agent},
            }}}},
        })})
        options = st.sdk('pad').options
        self.assertIs(agent, options['agent'])
        self.assertIs(agent, options['nested']['agent'])
        options['count']()
        self.assertEqual([1], calls)
        self.assertEqual('hi live', options['agent'].hello())
        st.close()

    def test_a_profile_resolved_without_validation_refuses_a_key_no_ref_can_be(self):
        for kind, key in (('sdk', 'bad key'), ('api', 'a b')):
            with self.assertRaises(StationError) as caught:
                resolve_profile({'station': 1, 'profiles': {
                    'default': {kind: {key: {}}}}}, 'default')
            self.assertTrue(str(caught.exception).startswith(
                'station_instance_api: profile "default" ' + kind + ' "' + key + '"'),
                str(caught.exception))

    def test_every_map_valued_block_key_replaces_and_only_those(self):
        block = config_shape()['profiles']['`$CHILD`']['sdk']['`$CHILD`']

        def mapish(v):
            if isinstance(v, str):
                return '`$MAP`' == v
            if isinstance(v, dict):
                return True
            return (isinstance(v, list) and 2 < len(v) and '`$NOF`' == v[0]
                    and any(mapish(alt) for alt in v[2:]))

        maps = sorted(k for k in block if mapish(block[k]))
        # Plugin merges a map deeply unless the shape says otherwise, so a
        # map-valued key missing here would widen an overlay silently.
        self.assertEqual(maps, sorted(BLOCK_SHAPE))
        for k in maps:
            self.assertEqual({'$MERGE': 'replace'}, BLOCK_SHAPE[k], k)


if __name__ == '__main__':
    unittest.main()
