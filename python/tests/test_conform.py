# RUN: python3 -m unittest discover -s tests
# RUN-SOME: python3 -m unittest discover -s tests -k secretname
#
# The station conformance suite: the pure-contract half of the design's
# station.md 13 corpus, from spec/station.json, through voxgig/omni -
# the same file every port runs. Sections that need live SDK machinery
# (event correlation) live in the integration suites
# against real generated SDKs; the corpus carries what a port can prove
# with no SDK present.

import json
import os
import sys
import unittest

import isolate  # noqa: F401

_HERE = os.path.dirname(os.path.abspath(__file__))


def _sibling(name):
    """A sibling multi-port checkout (omni, sekreto), not yet published."""
    cands = [
        os.environ.get(name.upper() + '_HOME'),
        os.path.join(_HERE, '..', '..', '..', name),
        os.path.join(_HERE, '..', '..', '..', '..', name),
        '/workspace/' + name,
        '/home/user/' + name,
    ]
    for cand in cands:
        if cand and os.path.isdir(os.path.join(cand, 'python')):
            return os.path.abspath(cand)
    raise FileNotFoundError('station: voxgig/' + name + ' not found - set ' +
                            name.upper() + '_HOME')


# omni and sekreto are sibling checkouts, not published packages (yet).
# struct is one too, but the library finds it itself (structhome.py): it
# is a RUNTIME dependency, not a test one.
_HERE_TESTS = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_sibling('omni'), 'python'))
if 'voxgig_sekreto' not in sys.modules:
    try:
        import voxgig_sekreto  # noqa: F401
    except ImportError:
        # voxgig/plugin BEFORE sekreto: sekreto's provider kinds moved onto
        # it (sekreto 43eb579), so importing sekreto now imports plugin, and
        # a sekreto on the path with no plugin beside it raises
        # ModuleNotFoundError rather than resolving.
        sys.path.insert(0, os.path.join(_sibling('plugin'), 'python'))
        sys.path.insert(0, os.path.join(_sibling('sekreto'), 'python'))

from voxgig_omni import NULLMARK, makeRunner  # noqa: E402

from voxgig_sekreto import envkey  # noqa: E402

from voxgig_station import (  # noqa: E402
    Station,
    adapter_feature,
    block_of,
    canonical_serialize,
    check_features,
    check_pin,
    envtoken,
    feature_sources,
    instance_options,
    instance_ref,
    is_known_code,
    merge_features,
    normalize_config,
    normalize_descriptor,
    parse_config,
    placeholder_for,
    resolve_order,
    resolve_profile,
    validate_config,
)
from voxgig_station.attach import (  # noqa: E402
    BACKOFF_MIN,
    after,
    answer_of,
    aside,
    envelope_of,
    forward_headers,
    next_backoff,
    opening,
    placed,
    probe_request,
    reprobes,
    route,
    verdict,
    wire_headers,
)
from voxgig_station.allow import allow_check  # noqa: E402
from voxgig_station.construct import construct  # noqa: E402
from voxgig_station.descriptor import secretname_of  # noqa: E402
from voxgig_station.secrets import fill, substitute  # noqa: E402
# omnihome lives beside the tests, NOT in voxgig_station: `[tool.setuptools]
# packages = ["voxgig_station"]` ships that whole directory, so a PyPI
# consumer of voxgig-station was receiving a module whose only job is to
# locate a voxgig/omni checkout on disk. The typescript and javascript
# ports already keep theirs out of the package with a `files` negation;
# python had no equivalent. Omni register 4.13.
sys.path.insert(0, _HERE_TESTS)
from omnihome import specfile  # noqa: E402


def denull(v):
    """Spec nulls arrive as omni's NULLMARK sentinel; restore them so the
    subject sees what the spec means."""
    if NULLMARK == v:
        return None
    if isinstance(v, list):
        return [denull(x) for x in v]
    if isinstance(v, dict):
        return {k: denull(x) for k, x in v.items()}
    return v


def _secretname(vin):
    secretname = secretname_of(vin['slug'], vin.get('index') or 0,
                               denull(vin.get('secret')), denull(vin.get('option')))
    return {
        'envtoken': envtoken(vin['slug']),
        'secretname': secretname,
        'envkey': envkey(secretname),
    }


def _feature(vin):
    """design 8's pure half (10.1): the three-level merge with its depth
    boundary, the 8.4 order resolution, and the 8.5 option checker. ONE
    DRIVER, THREE ENTRY SHAPES - `check` selects the checker, `merged`
    the resolver, anything else the merge - because a port that guessed
    from looser cues would run the wrong subject on a mistyped entry."""
    if vin.get('check') is not None:
        faults = check_features(denull(vin['check']),
                                {'features': denull(vin['features'])})
        keys = ('code', 'feature', 'key') + (
            ('message',) if vin.get('message') else ())
        return [{k: f[k] for k in keys if k in f} for f in faults]
    if vin.get('merged') is not None:
        ordered = resolve_order(denull(vin['merged']))
        check_pin(ordered)
        return [o['name'] for o in ordered]
    return merge_features(feature_sources(
        denull(vin.get('base')), denull(vin.get('overlay')),
        vin.get('api'), vin.get('ref')))


def _instance(vin):
    profile = resolve_profile(denull(vin['config']), vin['profile'])
    if vin.get('ref') is None:
        return profile
    return instance_options(block_of(profile, vin['ref']),
                            denull(vin.get('opts')))


def _degrade(vin):
    d = denull(vin)
    if 'open' in d:
        o = d['open']
        return opening(o['proxy'], o.get('env'), o['token'])
    if 'probe' in d:
        return probe_request(d['probe']['token'], d['probe']['nonce'])
    if 'handshake' in d:
        h = d['handshake']
        return verdict(h['token'], h['nonce'], h.get('health'))
    if 'route' in d:
        r = d['route']
        return route(r['proxy'], r['link'], r['rung'], r['live'])
    if 'aside' in d:
        return aside(d['aside']['proxy'], d['aside']['rung'])
    if 'after' in d:
        a = d['after']
        return after(a['proxy'], a['rung'], a['attempt'], a)
    if 'reprobe' in d:
        return reprobes(d['reprobe']['proxy'], d['reprobe']['ever'])
    waits = []
    wait = BACKOFF_MIN
    while len(waits) < d['backoff']:
        waits.append(wait)
        wait = next_backoff(wait)
    return waits


def _envelope(vin):
    d = denull(vin)
    if 'answer' in d:
        a = d['answer']
        return answer_of([text for pair in a['headers'] for text in pair],
                         a.get('body'))
    r = d['request']
    body = r.get('body')
    if isinstance(body, dict):
        body = bytes.fromhex(body['hex'])
    sent = envelope_of(r['url'], r.get('method'), r['headers'], body,
                       r.get('carries'))
    if sent is None:
        return {'gap': 'body'}
    forward = forward_headers(r['session'], r['instance'], r.get('corr'),
                              r.get('grant'), r.get('redact'),
                              r.get('credential'))
    return {'headers': wire_headers(r['token'], '/v1/forward', forward),
            'envelope': sent}


def _redact(vin):
    d = denull(vin)
    value = d.get('value')
    return placed(d['rung'], d['url'], d['headers'], d['placeholder'],
                  '' if value is None else value, d.get('carries'))


class _Fake:
    """The slice of an SDK's client, context or operation the binding reads."""

    def __init__(self, **fields):
        self.__dict__.update(fields)


# One instance of a fake SDK, solo: one request through its transport, or
# one operation through its hooks. The events of that kind, less clock and
# corr.
def _event(vin):
    d = denull(vin)
    station = Station({'config': None})
    client = _Fake(mode='test', features=[])
    utility = _Fake(fetcher=lambda fctx, fullurl, fetchdef: (
        {'status': 200, 'headers': {'content-length': '0'}}, None))
    config = {'main': {'name': d['plugin'], 'slug': d['plugin'],
                       'version': '1.0.0', 'target': 'py'},
              'feature': {}, 'options': {}, 'entity': {}}
    ctx = _Fake(client=client, utility=utility, options={'apikey': ''},
                config=config, op=None, entity=None, result=None)
    adapter = adapter_feature(station, None)
    client.features.append(adapter)
    adapter.init(ctx, {'active': True})

    kind = 'op' if d.get('http') is None else 'http'
    if 'http' == kind:
        utility.fetcher(ctx, d['http']['url'],
                        {'method': d['http']['method'], 'headers': {}})
    else:
        op = d['op']
        opctx = _Fake(op=_Fake(entity=op['entity'], name=op['name']),
                      entity=None, result=None)
        for stage in op['stages']:
            hook, _, outcome = stage.partition(':')
            if outcome:
                opctx.result = _Fake(ok='ok' == outcome, err=None)
            getattr(adapter, hook)(opctx)

    shown = []
    for e in station.events():
        if kind != e['kind']:
            continue
        if 'http' == kind:
            body = {'http': {k: e['http'][k]
                             for k in ('method', 'host', 'path', 'status')}}
        else:
            body = {'op': {k: e['op'][k] for k in ('entity', 'op', 'outcome')}}
        shown.append({'kind': e['kind'], 'plugin': e['plugin'],
                      'api': e['api'], **body})
    station.close()
    return shown


# One request through a fake SDK's transport, its credentials hoisted by
# position: what the inner transport is handed, and what the SDK's own
# fetchdef and options hold after the request.
def _inject(vin):
    d = denull(vin)
    station = Station({'config': None})
    client = _Fake(mode=d['mode'], features=[])
    sent = {}

    def inner(fctx, fullurl, fetchdef):
        sent.update(json.loads(json.dumps({
            'url': fullurl, 'defurl': fetchdef.get('url'),
            'headers': fetchdef.get('headers')})))
        return {'status': 200, 'headers': {'content-length': '0'}}, None

    utility = _Fake(fetcher=inner)
    config = dict(d['config'])
    config.update({'main': {'name': d['plugin'], 'slug': d['plugin'],
                            'version': '1.0.0', 'target': 'py'},
                   'feature': {}, 'entity': {}})
    sdkoptions = json.loads(json.dumps(d['options']))
    ctx = _Fake(client=client, utility=utility, options=sdkoptions,
                config=config, op=None, entity=None, result=None)
    for i, value in enumerate(d['held']):
        station._hoist(d['plugin'], value, i)
    adapter = adapter_feature(station, None)
    client.features.append(adapter)
    adapter.init(ctx, {'active': True})

    fetchdef = dict(d['fetchdef'])
    fetchdef['headers'] = dict(fetchdef['headers'])
    utility.fetcher(_Fake(client=client), d['url'], fetchdef)
    station.close()
    return {'sent': sent,
            'kept': {'headers': fetchdef['headers'], 'options': sdkoptions,
                     'url': fetchdef['url']}}


# A fake SDK whose features init in the order given, each wrapping the
# transport the one before it left, then each request as one operation:
# what reached the wire, and the http and op events station saw.
def _order(vin):
    d = denull(vin)
    station = Station({'config': None})
    names = d['features']
    statuses = d['statuses']
    sent = [0]

    def answer(status):
        return {'status': status, 'headers': {'content-length': '0'}}, None

    def wire(fctx, fullurl, fetchdef):
        status = statuses[sent[0]] if sent[0] < len(statuses) else 200
        sent[0] += 1
        return answer(status)

    def retry(inner):
        def fetcher(fctx, fullurl, fetchdef):
            res, err = inner(fctx, fullurl, fetchdef)
            for _ in range(2):
                if err is not None or 503 != res['status']:
                    break
                res, err = inner(fctx, fullurl, fetchdef)
            return res, err
        return fetcher

    def cache(inner):
        memo = {}

        def fetcher(fctx, fullurl, fetchdef):
            if fullurl not in memo:
                memo[fullurl] = inner(fctx, fullurl, fetchdef)
            return memo[fullurl]
        return fetcher

    client = _Fake(mode='test' if 'test' in names else 'live', features=[])
    utility = _Fake(fetcher=wire)
    config = {'main': {'name': d['plugin'], 'slug': d['plugin'],
                       'version': '1.0.0', 'target': 'py'},
              'feature': {}, 'options': {}, 'entity': {}}
    ctx = _Fake(client=client, utility=utility, options={'apikey': ''},
                config=config, op=None, entity=None, result=None)
    adapter = adapter_feature(station, None)
    client.features.extend(
        adapter if 'station' == name else _Fake(name=name) for name in names)
    for name in names:
        if 'station' == name:
            try:
                adapter.init(ctx, {'active': True})
            except Exception:
                station.close()
                raise
        elif 'test' == name:
            utility.fetcher = lambda fctx, fullurl, fetchdef: answer(200)
        elif 'retry' == name:
            utility.fetcher = retry(utility.fetcher)
        elif 'cache' == name:
            utility.fetcher = cache(utility.fetcher)

    for _ in range(d['requests']):
        opctx = _Fake(client=client, op=_Fake(entity='note', name='list'),
                      entity=None, result=None)
        adapter.PrePoint(opctx)
        res, _ = utility.fetcher(opctx, 'https://api.example.com/v1/notes',
                                 {'method': 'GET', 'headers': {}})
        opctx.result = _Fake(ok=res['status'] < 400, err=None)
        adapter.PreDone(opctx)

    events = [{'kind': 'http', 'status': e['http']['status']}
              if 'http' == e['kind'] else
              {'kind': 'op', 'outcome': e['op']['outcome']}
              for e in station.events() if e['kind'] in ('http', 'op')]
    station.close()
    return {'sent': sent[0], 'events': events}


# A text through the scrub, the held values hoisted; or one request
# through a fake SDK's transport, its credential hoisted before it binds,
# that fails quoting the URLs it was handed, and a header where one is
# named, or answers: the error the SDK sees, the http and error events,
# and whether every event reads clean.
def _scrub(vin):
    d = denull(vin)
    station = Station({'config': None})
    if 'text' in d:
        for i, value in enumerate(d['held']):
            station._hoist('held%d' % i, value)
        out = station.redact(d['text'])
        station.close()
        return out
    answer = d['answer']

    def inner(fctx, fullurl, fetchdef):
        if answer.get('fail'):
            quote = answer.get('quote')
            quoted = '' if quote is None else \
                ' %s: %s' % (quote, fetchdef['headers'][quote])
            return None, RuntimeError(
                'failed: GET %s (%s)%s' % (fullurl, fetchdef.get('url'), quoted))
        return {'status': answer['status'], 'body': answer['body'],
                'headers': {'content-length': str(len(answer['body']))}}, None

    client = _Fake(mode='live', features=[])
    utility = _Fake(fetcher=inner)
    config = {'feature': {}, 'options': {'server': {}, 'auth': {'prefix': 'Bearer'}},
              **d.get('config', {}),
              'main': {'name': d['plugin'], 'slug': d['plugin'],
                       'version': '1.0.0', 'target': 'py'},
              'entity': {}}
    ctx = _Fake(client=client, utility=utility,
                options=d.get('options', {'feature': {}}),
                config=config, op=None, entity=None, result=None)
    if 'apikey' in d:
        station._hoist(d['plugin'], d['apikey'])
    adapter = adapter_feature(station, None)
    client.features.append(adapter)
    adapter.init(ctx, {'active': True})

    err = None
    try:
        _res, failure = utility.fetcher(ctx, d['url'], d['fetchdef'])
        if failure is not None:
            err = str(failure)
    except Exception as e:
        err = str(e)
    every = json.dumps(station.events(), default=str)
    out = {'events': [{'kind': 'http', 'status': e['http']['status']}
                      if 'http' == e['kind'] else
                      {'kind': 'error', 'message': e['err']['message']}
                      for e in station.events() if e['kind'] in ('http', 'error')],
           'clean': every == station.redact(every)}
    if err is not None:
        out['err'] = err
    station.close()
    return out


# One request through a fake SDK's transport with no proxy anywhere, the
# instance's block in the station's profile, as the operation `op` where it
# is given: how many requests reached the wire, the error the SDK gets back,
# and the http and error events.
def _solo(vin):
    d = denull(vin)
    station = Station({'proxy': d['proxy'], 'config': {
        'station': 1,
        'profiles': {'default': {'sdk': {d['plugin']: d.get('block', {})}}}}})
    sent = []

    def inner(fctx, fullurl, fetchdef):
        sent.append(fullurl)
        return {'status': 200}, None

    client = _Fake(mode=d['mode'], features=[])
    utility = _Fake(fetcher=inner)
    options = {'server': {}, 'auth': {'prefix': 'Bearer'}} if d.get('auth') else {'server': {}}
    config = {'main': {'name': d['plugin'], 'slug': d['plugin'],
                       'version': '1.0.0', 'target': 'py'},
              'feature': {}, 'options': options, 'entity': {}}
    ctx = _Fake(client=client, utility=utility, options={},
                config=config, op=None, entity=None, result=None)
    adapter = adapter_feature(station, None)
    client.features.append(adapter)
    adapter.init(ctx, {'active': True})

    op = d.get('op')
    fctx = _Fake(client=client, op=None if op is None else _Fake(**op))
    err = None
    try:
        _res, failure = utility.fetcher(fctx, d['url'], {'method': 'GET', 'headers': {}})
        if failure is not None:
            err = str(failure)
    except Exception as e:
        err = str(e)
    out = {'sent': len(sent),
           'events': [{'kind': 'http', 'status': e['http']['status']}
                      if 'http' == e['kind'] else
                      {'kind': 'error', 'code': e['err']['code'],
                       'message': e['err']['message']}
                      for e in station.events() if e['kind'] in ('http', 'error')]}
    if err is not None:
        out['err'] = err
    station.close()
    return out


# One driver per section this port RUNS, keyed by the corpus section
# name - the tests below are REGISTERED from this table, so a section
# listed here cannot silently not run, and the completeness guard closes
# the other direction.
DRIVERS = {
    'secretname': _secretname,

    'placeholder': placeholder_for,

    'substitute': lambda vin: substitute(
        vin['url'], vin['headers'], vin['placeholder'], vin['value']),

    'construct': lambda vin: construct(
        denull(vin), placeholder_for(vin['plugin'])),

    'fill': lambda vin: fill(vin['place'], vin['placeholder'], vin['url'],
                             vin.get('defurl'), vin['headers']),

    'allow': lambda vin: allow_check(
        denull(vin.get('allow')), vin.get('op'), vin.get('method')),

    'descriptor': lambda vin: normalize_descriptor(
        denull(vin['config']), vin['feature'])[0],

    'descriptorwarnings': lambda vin: len(normalize_descriptor(
        denull(vin['config']), vin['feature'])[1]),

    'canonical': lambda vin: canonical_serialize(denull(vin)),

    # Normalize, then validate (design 4.2). The entry is a RAW config
    # in, and either the normalized output or the expected error out -
    # the two steps are one pipeline and a port that splits them is free
    # to validate the wrong form.
    'config': lambda vin: validate_config(normalize_config(
        parse_config(vin) if isinstance(vin, str) else denull(vin))),

    # The 3.3 merge, and the whole of this port's profile contract. A
    # `ref` asks for the options that named instance is constructed with.
    'instance': _instance,

    'feature': _feature,

    # 6.1's `as` rule: pure over (api, opts), so it is corpus-shaped
    # rather than driver-shaped even though it decides a registry key.
    'instanceref': lambda vin: instance_ref(vin['api'], vin['opts']),

    'errors': is_known_code,

    'event': _event,

    'inject': _inject,
    'order': _order,
    'scrub': _scrub,
    'solo': _solo,

    'degrade': _degrade,

    'envelope': _envelope,

    'redact': _redact,
}

# The sections this port deliberately does NOT run, with the reason - an
# entry here is a decision, not an omission.
PENDING = {}


runner = makeRunner(specfile())
R = runner('station')

spec = R['spec']
runset = R['runset']


class TestStationConform(unittest.TestCase):

    def test_sections_covered(self):
        """Section completeness: the sections run plus the explicit
        PENDING list must exactly cover what spec/station.json carries. A
        section added to the corpus and not picked up here fails loudly
        instead of silently not running. Read as RAW JSON, not through
        the runner: the runner resolves a named section and would hide
        one it never resolved."""
        with open(specfile(), encoding='utf-8') as handle:
            raw = json.load(handle)
        present = sorted(raw['primary']['station'].keys())
        covered = sorted(list(DRIVERS.keys()) + list(PENDING.keys()))
        self.assertEqual(present, covered)


def _register(section, driver):
    def run(self):
        self.assertIsNotNone(spec.get(section),
                             'corpus section missing: ' + section)
        runset(spec[section], driver)
    run.__name__ = 'test_' + section
    return run


# REGISTERED FROM THE TABLE, never written out by hand: a section in
# DRIVERS cannot silently fail to execute, because the test either
# exists and runs or the table does not name it - and then
# test_sections_covered catches that instead.
for _section, _driver in DRIVERS.items():
    setattr(TestStationConform, 'test_' + _section, _register(_section, _driver))


if __name__ == '__main__':
    unittest.main()
