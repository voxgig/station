# station.json loading, profile selection, and profile resolution
# (design station.md 3.5).
#
# A port of typescript/src/profile.ts, which is canonical.

import os

from voxgig_plugin import PluginError, resolve_options

from .descriptor import (
    SECRET_ORDINALS, check_secret, parse_json, secretname_default, text_of, written_secret,
)
from .error import StationError
from .shape import BLOCK_DEFAULTS, checkkeys


def find_config_file(from_dir=None):
    """station.json lookup: cwd upward to the repo root, then
    ~/.voxgig/station.json (design station.md 3.5). A repo root is where
    .git lives; with no repo the walk stops at the filesystem root."""
    directory = os.path.abspath(from_dir or os.getcwd())
    while True:
        candidate = os.path.join(directory, 'station.json')
        if os.path.exists(candidate):
            return candidate
        at_repo_root = os.path.exists(os.path.join(directory, '.git'))
        parent = os.path.dirname(directory)
        if at_repo_root or parent == directory:
            break
        directory = parent
    home = os.path.join(os.path.expanduser('~'), '.voxgig', 'station.json')
    return home if os.path.exists(home) else None


def load_config(from_dir=None):
    file = find_config_file(from_dir)
    if file is None:
        return None
    # RFC 8259 8.1: the text is UTF-8. A byte order mark stays in the
    # text, where the JSON parse refuses it.
    with open(file, 'rb') as handle:
        raw = handle.read()
    try:
        text = raw.decode('utf-8')
    except UnicodeDecodeError:
        raise StationError(
            'station_config_invalid', 'station.json at ' + file + ' is not UTF-8')
    return parse_config(text, file)


def parse_config(text, file=None):
    """A file that is not JSON is a config error, not a raw decode error
    escaping open(). Decoders disagree about an unpaired surrogate escape,
    which I-JSON forbids, so the text is scanned before it is decoded."""
    where = 'station.json' + ('' if file is None else ' at ' + file)
    literal = _unpaired_surrogate(text)
    if literal is not None:
        raise StationError(
            'station_config_invalid',
            where + ' has an unpaired surrogate escape in ' + literal)
    try:
        return parse_json(text)
    except ValueError as e:
        raise StationError(
            'station_config_invalid',
            where + ' is not valid JSON: ' + str(e))


def _unpaired_surrogate(text):
    """The first closed string literal, quotes included, holding a \\u
    escape for a surrogate that is not half of an escaped pair."""
    start = -1
    unpaired = False
    i = 0
    while i < len(text):
        c = text[i]
        if -1 == start:
            if '"' == c:
                start = i
                unpaired = False
        elif '"' == c:
            if unpaired:
                return text[start:i + 1]
            start = -1
        elif '\\' == c:
            unit = _escaped_unit(text, i)
            if _is_high_surrogate(unit) and _is_low_surrogate(
                    _escaped_unit(text, i + 6)):
                i += 11
            elif _is_high_surrogate(unit) or _is_low_surrogate(unit):
                unpaired = True
                i += 5
            else:
                i += 1
        i += 1
    return None


_HEX = frozenset('0123456789abcdefABCDEF')


def _escaped_unit(text, i):
    if '\\u' != text[i:i + 2]:
        return -1
    digits = text[i + 2:i + 6]
    if 4 != len(digits) or not all(d in _HEX for d in digits):
        return -1
    return int(digits, 16)


def _is_high_surrogate(unit):
    return 0xD800 <= unit <= 0xDBFF


def _is_low_surrogate(unit):
    return 0xDC00 <= unit <= 0xDFFF


def config_scope(from_dir=None):
    """Which side of the review boundary the config came from
    (design station.md 6.3).

    `package` and `export` are honoured only from REPO-SCOPED config,
    because a user-level file is outside the repo's review boundary and a
    `package` key arriving from it names code to import. Everything else
    in a user-level config still applies - this narrows one key rather
    than distrusting the file."""
    file = find_config_file(from_dir)
    if file is None:
        return 'none'
    home = os.path.join(os.path.expanduser('~'), '.voxgig', 'station.json')
    return 'user' if file == home else 'repo'


def select_profile(opt_profile=None):
    """Profile selection: VOXGIG_STATION_PROFILE, else the open() option,
    else 'default' (design station.md 3.5 - env vars rank above
    station.json but below open() opts; profile NAME selection follows
    the same order with open() opts winning)."""
    if opt_profile is not None and '' != opt_profile:
        return opt_profile
    env = os.environ.get('VOXGIG_STATION_PROFILE')
    if env is not None and '' != env:
        return env
    return 'default'


def refapi(ref):
    """The api half of a ref is the substring before the first `$`, and
    an untagged ref IS an api slug (design 3.4). LEXICAL, and that is the
    point: under the old free-form identity which api an instance used
    was itself a merged value, so a port that got the phasing wrong
    silently picked another api's defaults."""
    ref = str(ref)
    at = ref.find('$')
    return ref if -1 == at else ref[:at]


# §3.3: a block merges shallow, one key at a time, and plugin merges
# maps deeply unless the shape says otherwise. So every map-valued block
# key replaces, and a test holds this list to the grammar.
BLOCK_SHAPE = {
    'options': {'$MERGE': 'replace'},
    'policy': {'$MERGE': 'replace'},
    'agent': {'$MERGE': 'replace'},
    'feature': {'$MERGE': 'replace'},
}


def _blocks(src):
    if not isinstance(src, dict):
        return None
    return {k: {'options': v} for k, v in src.items() if isinstance(v, dict)}


def _sortedkeys(*maps):
    keys = set()
    for m in maps:
        if isinstance(m, dict):
            keys.update(m.keys())
    return sorted(keys)


def resolve_profile(config, profile_name):
    """Merge the base profile ('default') with the selected overlay, on
    plugin's option ladder: each `api` block is a definition default and
    each `sdk` block an instance, in the base and then in the overlay.

    Design 3.3's total order for the two block levels, lowest first:

      base.api[<api>] + base.sdk[<ref>] + overlay.api[<api>] + overlay.sdk[<ref>]

    PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE FLAT
    LEFT-TO-RIGHT MERGE. It must not be reorganized into "collapse each
    namespace, then put instance over api" - that lets every instance
    value beat every api value, so a production `api.stripe.policy` would
    fail to override a default profile's `sdk.stripe$test.policy`,
    silently keeping the wider allowlist in production.

    `secrets.providers` replaces wholesale, never merges (3.5, 5.2).
    Returns a plain dict {name, providers, api, sdk}."""
    config = config if isinstance(config, dict) else {}
    profiles = config.get('profiles') or {}
    base = profiles.get('default') or {}
    overlay = {} if 'default' == profile_name else (profiles.get(profile_name) or {})

    providers = _providers_of(overlay)
    if providers is None:
        providers = _providers_of(base)
    if providers is None:
        providers = [{'kind': 'env'}]
    if isinstance(providers, (list, tuple)):
        providers = [_text_values(provider) for provider in providers]

    # Plugin raises its own error on a key outside the ref grammar, and a
    # profile resolved without validation must still refuse it as station.
    faults = checkkeys(config)
    if 0 < len(faults):
        raise StationError('station_instance_api', '; '.join(faults))

    pname = '' if 'default' == profile_name else profile_name

    def ladder(ref, instances):
        try:
            return resolve_options({
                'ref': ref,
                'shape': BLOCK_SHAPE,
                'profile': pname,
                'doc': {
                    'default': _blocks(base.get('api')),
                    'instance': _blocks(base.get('sdk')) if instances else None,
                    'profile': {pname: {
                        'default': _blocks(overlay.get('api')),
                        'instance': _blocks(overlay.get('sdk')) if instances else None,
                    }},
                },
            })
        except PluginError as err:
            raise StationError('station_instance_api', str(err)) from None

    # The api-level defaults in effect for this profile. A REPORT, not an
    # input to the instance merge below.
    api = {}
    for slug in _sortedkeys(base.get('api'), overlay.get('api')):
        api[slug] = ladder(slug, False)

    # An api block declares no instance of its own (3.1), so the ref set
    # comes from the two `sdk` maps alone.
    sdk = {}
    for ref in _sortedkeys(base.get('sdk'), overlay.get('sdk')):
        merged = ladder(ref, True)

        # Defaults are applied ONCE, to the fully merged instance. Had
        # the overlay block carried a synthesized `active: True` into the
        # merge, a one-key environment override would silently re-enable
        # an integration the base declared inactive.
        for k, mk in BLOCK_DEFAULTS.items():
            if k not in merged:
                merged[k] = mk()

        sdk[ref] = merged

    _checksecrets(sdk, profile_name)

    return {'name': profile_name, 'providers': providers,
            'api': api, 'sdk': sdk}


def _checksecrets(sdk, profile_name):
    """A configured secret name sekreto would reject is caught at profile
    load, not first request (14 station_secret_name) - and then the
    DERIVED names are checked for uniqueness, because envtoken is lossy:
    it collapses any run of non-alphanumerics to `_`, so `stripe$test`
    and an untagged instance of a `stripe-test` api both derive
    `stripe_test.apikey` and would silently share one credential.

    Two instances that EXPLICITLY name one secret are not a collision -
    that is the shared-key case the api-level `secret` exists for."""
    refs = sorted(sdk.keys())

    for ref in refs:
        secret = sdk[ref].get('secret')
        if secret is not None:
            check_secret(secret, 'profile "' + profile_name + '" sdk "' + ref + '": ')

    # All first names before any second: a clash of first names reads alike.
    seen = {}
    for index in range(len(SECRET_ORDINALS)):
        for ref in refs:
            written = written_secret(sdk[ref].get('secret'), index)
            derived = written is None
            name = secretname_default(ref, index) if derived else written

            prior = seen.get(name)
            if prior is not None and (derived or prior[2]):
                if prior[0] == ref:
                    raise StationError(
                        'station_secret_collision',
                        'profile "' + profile_name + '": instance "' + ref +
                        '" resolves both its credentials to secret name "' +
                        name + '", so they would be one value; name the '
                        'second explicitly too, as a list (§5.1)')
                raise StationError(
                    'station_secret_collision',
                    'profile "' + profile_name + '": instances ' +
                    _credential_label(prior[0], prior[1]) + ' and ' +
                    _credential_label(ref, index) +
                    ' both resolve to secret name "' + name + '", so they '
                    'would share one credential; name it explicitly on each, '
                    'or at the api level to share it deliberately (§5.1)')
            if prior is None:
                seen[name] = (ref, index, derived)


def _credential_label(ref, index):
    return '"' + ref + '"' + ('' if 0 == index else ' (second credential)')


def block_of(profile, ref):
    """The block that governs an instance: its own, else its api's."""
    block = profile['sdk'].get(ref)
    if block is None:
        block = profile['api'].get(refapi(ref))
    return block


def instance_options(block, opts=None):
    """3.5 for a named instance: the block's `options`, then its `base`
    (steps 3-6), under the caller's options (step 9), per top-level key."""
    out = dict((block or {}).get('options') or {})
    if (block or {}).get('base') is not None:
        out['base'] = block['base']
    out.update(opts or {})
    return out


def _providers_of(profile):
    secrets = profile.get('secrets')
    if not isinstance(secrets, dict):
        return None
    return secrets.get('providers')


# sekreto's memory store hands a value on as the config holds it, and a
# credential is text. A null is no value, and stays one.
def _text_values(provider):
    held = provider.get('values') if isinstance(provider, dict) else None
    if not isinstance(held, dict) or all(v is None or isinstance(v, str) for v in held.values()):
        return provider
    return {**provider, 'values': {
        k: None if v is None else text_of(v) for k, v in held.items()}}
