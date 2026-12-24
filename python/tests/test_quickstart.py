# RUN: python3 -m unittest discover -s tests -p test_quickstart.py
#
# The station.md 11 walkthroughs against a real generated py SDK and the
# taskpad test server. A port of ruby/test/quickstart_test.rb. Without a
# generated SDK it skips, unless STATION_REQUIRE_SDKS is set.

import json
import os
import pprint
import subprocess
import sys
import time
import unittest
import urllib.error
import urllib.request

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

import voxgig_plugin  # noqa: E402
import voxgig_sekreto  # noqa: E402,F811

from voxgig_station import Station  # noqa: E402

SDK_ROOT = os.environ.get('STATION_TEST_SDKS', '/home/user/voxgig-sdk')
SDK_DIR = os.path.join(SDK_ROOT, 'taskpad-sdk', 'py')
SERVER_JS = os.path.abspath(
    os.path.join(_HERE, '..', '..', 'test', 'api', 'taskpad', 'server.js'))

HAVE_SDK = (os.path.isfile(os.path.join(SDK_DIR, 'taskpad_sdk', '__init__.py'))
            and os.path.isfile(SERVER_JS))

APIKEY = 'taskpad-key-101'
PORT = 8936
BASE = 'http://localhost:' + str(PORT)
PLACEHOLDER = '[station:taskpad]'

TaskpadSDK = None
_server = None


def serve(port, fail='0'):
    proc = subprocess.Popen(
        ['node', SERVER_JS],
        env=dict(os.environ, TASKPAD_APIKEY=APIKEY, TASKPAD_PORT=str(port),
                 TASKPAD_FAIL=fail),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(40):
        try:
            urllib.request.urlopen('http://localhost:%d/api/todo' % port)
            break
        except urllib.error.HTTPError:
            break
        except OSError:
            time.sleep(0.1)
    return proc


def stop(proc):
    if proc is not None:
        proc.terminate()
        proc.wait()


def setUpModule():
    global TaskpadSDK, _server
    if not HAVE_SDK:
        return
    sys.path.insert(0, SDK_DIR)
    from taskpad_sdk import TaskpadSDK as sdk
    TaskpadSDK = sdk
    _server = serve(PORT)


def tearDownModule():
    stop(_server)
    if HAVE_SDK:
        sys.path.remove(SDK_DIR)


def libs(sdk_dir):
    return os.pathsep.join([
        os.path.dirname(os.path.dirname(os.path.abspath(voxgig_plugin.__file__))),
        os.path.dirname(os.path.dirname(os.path.abspath(voxgig_sekreto.__file__))),
        os.path.abspath(os.path.join(_HERE, '..')),
        sdk_dir,
    ])


def run_app(app, sdk_dir, *args):
    out = subprocess.run(
        [sys.executable, '-c', app] + list(args),
        env=dict(os.environ, TASKPAD_APIKEY=APIKEY, PYTHONPATH=libs(sdk_dir)),
        capture_output=True, text=True, check=False)
    if 0 != out.returncode:
        raise AssertionError(out.stderr)
    return json.loads(out.stdout)


def need_sdk(test):
    if HAVE_SDK:
        return
    if os.environ.get('STATION_REQUIRE_SDKS'):
        test.fail('STATION_REQUIRE_SDKS is set but there is no generated py '
                  'SDK - run `make fixtures`')
    test.skipTest('no generated py SDK checkout (set STATION_TEST_SDKS)')


BY_NAME_APP = '''
import json, sys
import voxgig_station as station
mode, base = sys.argv[1:3]
if 'import' == mode:
    import taskpad_sdk
before = station.provided()
block = {'base': base}
if 'key' == mode:
    block['package'] = 'taskpad_sdk'
st = station.Station.open({'config': {
    'station': 1, 'profiles': {'default': {'sdk': {'taskpad': block}}}}})
todos = st.sdk('taskpad').Todo().list()
http = [e for e in st.events() if 'http' == e['kind']]
print(json.dumps({'before': before, 'after': station.provided(),
                  'count': len(todos),
                  'status': [e['http']['status'] for e in http]}))
st.close()
'''


def options_of(pad):
    """sdkgen 5.0 names the accessor `options`, a property; earlier SDKs
    `options_map()`."""
    om = getattr(pad, 'options_map', None)
    return om() if callable(om) else pad.options


def kinds(st, kind):
    return [e for e in st.events() if kind == e['kind']]


class QuickstartPy(unittest.TestCase):

    def setUp(self):
        need_sdk(self)
        Station.reset()
        os.environ.pop('TASKPAD_APIKEY', None)

    def tearDown(self):
        Station.reset()
        os.environ.pop('TASKPAD_APIKEY', None)

    def test_two_lines_secret_from_the_documented_env_var(self):
        os.environ['TASKPAD_APIKEY'] = APIKEY

        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {'base': BASE})

        todos = pad.Todo().list()
        self.assertIsInstance(todos, list)
        self.assertTrue(0 < len(todos))

        http = kinds(st, 'http')
        op = kinds(st, 'op')
        self.assertEqual(1, len(http))
        self.assertEqual(1, len(op))
        self.assertIsNotNone(http[0]['corr'])
        self.assertEqual(http[0]['corr'], op[0]['corr'])
        self.assertEqual(200, http[0]['http']['status'])
        self.assertEqual('todo', op[0]['op']['entity'])
        self.assertEqual('list', op[0]['op']['op'])
        self.assertEqual('ok', op[0]['op']['outcome'])

        st.close()

    def test_options_and_prepare_never_hold_the_key_r1(self):
        os.environ['TASKPAD_APIKEY'] = APIKEY

        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {'base': BASE})

        # The key is out of app code's way: options() never exposes the
        # value, prepare() output is safe to hand to an agent (5.3, 11).
        self.assertNotIn(APIKEY, repr(options_of(pad)))
        fetchdef = pad.prepare({'path': '/api/todo', 'method': 'GET'})
        self.assertNotIn(APIKEY, str(fetchdef))

        # And the wire still gets the real value, which the transport places.
        self.assertIsInstance(pad.Todo().list(), list)
        self.assertNotIn(APIKEY, json.dumps(st.events()))

        st.close()

    def test_a_named_instance_is_constructed_with_the_placeholder_r1(self):
        os.environ['TASKPAD_APIKEY'] = APIKEY

        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {'instance': 'taskpad', 'base': BASE})

        self.assertEqual(PLACEHOLDER, options_of(pad)['apikey'])
        fetchdef = pad.prepare({'path': '/api/todo', 'method': 'GET'})
        self.assertIn(PLACEHOLDER, str(fetchdef['headers']))
        self.assertNotIn(APIKEY, str(fetchdef))

        self.assertIsInstance(pad.Todo().list(), list)
        self.assertNotIn(APIKEY, json.dumps(st.events()))

        st.close()

    def test_adopt_hoists_a_resident_credential(self):
        st = Station.open({'config': None})
        pad = st.adopt(TaskpadSDK, {'apikey': APIKEY, 'base': BASE})

        self.assertNotIn(APIKEY, repr(options_of(pad)),
                         'the SDK never holds the key')
        self.assertIsInstance(pad.Todo().list(), list)

        warns = [e for e in kinds(st, 'station')
                 if 'hoisted' in str((e.get('meta') or {}).get('warn', ''))]
        self.assertEqual(1, len(warns))

        st.close()

    def test_missing_secret_is_station_secret_no_value_on_the_op_path(self):
        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {'base': BASE})

        with self.assertRaises(Exception) as thrown:
            pad.Todo().list()
        self.assertIn('station_secret_no_value', str(thrown.exception))

        errs = kinds(st, 'error')
        self.assertEqual(1, len(errs))
        self.assertEqual('station_secret_no_value', errs[0]['err']['code'])

        st.close()

    def test_the_generated_feature_passes_a_list_of_secret_names_through_to_station(self):
        def open_station():
            return Station.open({'config': {'station': 1, 'profiles': {'default': {
                'secrets': {'providers': [{'kind': 'memory', 'values': {'A_B': APIKEY}}]},
            }}}})
        secret = ['a.b', 'c.d']

        st = open_station()
        pad = st.connect(TaskpadSDK, {'base': BASE, 'feature': {'station': {'secret': secret}}})
        self.assertEqual(secret, options_of(pad)['feature']['station']['secret'])
        self.assertEqual('a.b', st.plugins()[0]['secretname'])
        self.assertTrue(0 < len(pad.Todo().list()))
        st.close()

        Station.reset()
        refused = open_station()
        with self.assertRaises(Exception) as thrown:
            refused.connect(TaskpadSDK, {'base': BASE, 'feature': {'station': {'secret': 3}}})
        self.assertTrue(str(thrown.exception).startswith(
            'station_secret_name: instance "taskpad" feature "station" option "secret": '),
            str(thrown.exception))
        refused.close()

    def test_descriptor_carries_slug_version_target_from_the_embedded_config(self):
        os.environ['TASKPAD_APIKEY'] = APIKEY

        st = Station.open({'config': None})
        st.connect(TaskpadSDK, {'base': BASE})

        d = st.descriptor_of('taskpad')
        self.assertEqual('taskpad', d['slug'])
        self.assertEqual('TASKPAD', d['envtoken'])
        self.assertEqual('py', d['target'])
        self.assertEqual('0.0.1', d['version'])
        self.assertEqual('taskpad.apikey', d['auth']['secretname'])
        self.assertEqual(['todo'], list(d['entities'].keys()))
        self.assertIsNotNone(d['entities']['todo']['ops']['list'])

        self.assertTrue(st.canonical_descriptor('taskpad').startswith('{"auth":'))

        st.close()

    def test_test_feature_stays_mocked_no_injection_into_mock_transports(self):
        os.environ['TASKPAD_APIKEY'] = APIKEY

        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {'feature': {'test': {
            'active': True,
            'entity': {'todo': {'t9': {'id': 't9', 'title': 'mock'}}}}}})

        got = pad.Todo().load({'id': 't9'}).data_get()
        self.assertEqual('mock', got['title'])

        self.assertEqual(1, len(kinds(st, 'http')))
        self.assertNotIn(APIKEY, json.dumps(st.events()))

        st.close()

    def test_a_failed_operation_emits_one_op_event(self):
        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {'feature': {'test': {
            'active': True, 'entity': {'todo': {}}}}})

        with self.assertRaises(Exception):
            pad.Todo().load({'id': 'nope'})

        op = kinds(st, 'op')
        self.assertEqual([['load', 'err']],
                         [[e['op']['op'], e['op']['outcome']] for e in op])

        st.close()

    def test_inverted_binding_new_sdk_of_station_options(self):
        os.environ['TASKPAD_APIKEY'] = APIKEY

        st = Station.open({'config': None})
        pad = TaskpadSDK(st.options('taskpad', {'base': BASE}))

        self.assertEqual(PLACEHOLDER, options_of(pad)['apikey'])
        self.assertIsInstance(pad.Todo().list(), list)

        http = kinds(st, 'http')
        op = kinds(st, 'op')
        self.assertEqual(1, len(http))
        self.assertEqual(1, len(op))
        self.assertEqual(http[0]['corr'], op[0]['corr'])
        self.assertEqual('ok', op[0]['op']['outcome'])

        st.close()

    # connect() reaches feature_binding twice, through the generated
    # feature and then the carried adapter; the second must be inert.
    def test_connect_on_the_regenerated_sdk_does_not_double_bind(self):
        os.environ['TASKPAD_APIKEY'] = APIKEY

        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {'base': BASE})

        names = [f.get_name() for f in pad.features]
        self.assertEqual(2, names.count('station'))

        self.assertEqual(1, len(kinds(st, 'construct')))
        self.assertEqual(1, len(st.plugins()))

        self.assertIsInstance(pad.Todo().list(), list)
        self.assertEqual(1, len(kinds(st, 'http')))
        self.assertEqual(1, len(kinds(st, 'op')))

        st.close()

    def test_live_tap_sees_traffic(self):
        os.environ['TASKPAD_APIKEY'] = APIKEY

        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {'base': BASE})

        seen = []
        unsub = st.tap(lambda ev: seen.append(ev['kind']))
        pad.Todo().list()
        unsub()

        self.assertIn('http', seen)
        self.assertIn('op', seen)
        self.assertEqual('solo', st.status()['mode'])
        self.assertEqual([{'name': 'taskpad', 'api': 'taskpad',
                           'slug': 'taskpad', 'rung': 'R1'}],
                         st.status()['plugins'])

        st.close()

    def test_the_options_hold_no_secret_after_a_live_request(self):
        os.environ['TASKPAD_APIKEY'] = APIKEY

        st = Station.open({'config': None})
        pad = st.connect(TaskpadSDK, {'base': BASE})
        pad.Todo().list()

        self.assertNotIn(APIKEY, repr(options_of(pad)))
        self.assertNotIn(APIKEY, pprint.pformat(options_of(pad)))

        st.close()

    # Each by-name run is a fresh process, so nothing this one imported
    # can stand in for the SDK registering itself.
    def test_sdk_builds_the_sdk_the_package_key_names_with_no_import_of_it(self):
        got = run_app(BY_NAME_APP, SDK_DIR, 'key', BASE)
        self.assertEqual([], got['before'])
        self.assertEqual(['taskpad'], got['after'])
        self.assertTrue(0 < got['count'])
        self.assertEqual([200], got['status'])

    def test_an_import_of_the_sdk_registers_it_so_sdk_needs_no_package_key(self):
        got = run_app(BY_NAME_APP, SDK_DIR, 'import', BASE)
        self.assertEqual(['taskpad'], got['before'])
        self.assertTrue(0 < got['count'])
        self.assertEqual([200], got['status'])


if __name__ == '__main__':
    unittest.main()
