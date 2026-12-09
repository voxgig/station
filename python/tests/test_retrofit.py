# RUN: python3 -m unittest discover -s tests -p test_retrofit.py
#
# An SDK generated without the station feature, as connect() and adopt()
# retrofit it, against a server whose first answer is a 503. A port of
# ruby/test/retrofit_test.rb.

import os
import sys
import unittest

import isolate  # noqa: F401

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _HERE)

import test_quickstart as qs  # noqa: E402

from voxgig_station import Station  # noqa: E402

SDK_DIR = os.path.join(qs.SDK_ROOT, 'taskpad-plain-sdk', 'py')
HAVE_SDK = (os.path.isfile(os.path.join(SDK_DIR, 'taskpad_sdk', '__init__.py'))
            and os.path.isfile(qs.SERVER_JS))

PORT = 8946
BASE = 'http://localhost:' + str(PORT)

# A server of its own for the case that needs no 503, whichever runs first.
CLEAN_PORT = 8956
CLEAN_BASE = 'http://localhost:' + str(CLEAN_PORT)

TaskpadSDK = None
_servers = []


def setUpModule():
    global TaskpadSDK
    if not HAVE_SDK:
        return
    sys.path.insert(0, SDK_DIR)
    for name in [n for n in sys.modules if 'taskpad_sdk' == n.split('.')[0]]:
        del sys.modules[name]
    from taskpad_sdk import TaskpadSDK as sdk
    TaskpadSDK = sdk
    _servers.append(qs.serve(PORT, '1'))
    _servers.append(qs.serve(CLEAN_PORT))


def tearDownModule():
    for proc in _servers:
        qs.stop(proc)
    if HAVE_SDK:
        sys.path.remove(SDK_DIR)


BY_NAME_APP = '''
import json, sys
import voxgig_station as station
st = station.Station.open({'config': {
    'station': 1, 'profiles': {'default': {'sdk': {
        'taskpad': {'package': 'taskpad_sdk', 'base': sys.argv[1]}}}}}})
todos = st.sdk('taskpad').Todo().list()
http = [e for e in st.events() if 'http' == e['kind']]
print(json.dumps({'provided': station.provided(),
                  'slug': station.factory_for('taskpad')['descriptor']['slug'],
                  'count': len(todos),
                  'status': [e['http']['status'] for e in http]}))
st.close()
'''


def trace(st):
    return [[e['kind'], e['http']['status'] if 'http' == e['kind']
             else e['op']['outcome']]
            for e in st.events() if e['kind'] in ('http', 'op')]


class RetrofitPy(unittest.TestCase):

    def setUp(self):
        if not HAVE_SDK:
            if os.environ.get('STATION_REQUIRE_SDKS'):
                self.fail('STATION_REQUIRE_SDKS is set but there is no '
                          'generated py SDK - run `make fixtures`')
            self.skipTest('no generated py SDK without the station feature')
        Station.reset()
        os.environ['TASKPAD_APIKEY'] = qs.APIKEY

    def tearDown(self):
        Station.reset()
        os.environ.pop('TASKPAD_APIKEY', None)

    def test_live_with_retry_station_wraps_the_wire_and_sees_each_attempt(self):
        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {
            'base': BASE, 'feature': {'retry': {'active': True}}})

        names = [f.get_name() for f in pad.features if 'base' != f.get_name()]
        self.assertEqual(['station', 'retry'], names)

        self.assertTrue(0 < len(pad.Todo().list()))

        self.assertEqual([['http', 503], ['http', 200], ['op', 'ok']], trace(st))
        corrs = {e['corr'] for e in st.events() if e['kind'] in ('http', 'op')}
        self.assertEqual(1, len(corrs))

        st.close()

    # The ordered array form: position is init order, so station takes its
    # pinned place first rather than the caller's.
    def test_the_array_form_of_options_feature_binds_with_retry_outside_station(self):
        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {
            'base': CLEAN_BASE, 'feature': [{'name': 'retry', 'active': True}]})

        names = [f.get_name() for f in pad.features if 'base' != f.get_name()]
        self.assertEqual(['station', 'retry'], names)

        self.assertTrue(0 < len(pad.Todo().list()))
        self.assertEqual([['http', 200], ['op', 'ok']], trace(st))

        st.close()

    def test_sdk_builds_an_sdk_that_registers_nothing_from_its_package_key(self):
        got = qs.run_app(BY_NAME_APP, SDK_DIR, CLEAN_BASE)
        self.assertEqual(['taskpad'], got['provided'])
        self.assertEqual('taskpad', got['slug'])
        self.assertTrue(0 < got['count'])
        self.assertEqual([200], got['status'])


if __name__ == '__main__':
    unittest.main()
