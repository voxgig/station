# The station library core (design D1): fully functional in-process with
# no other component running, and attached to the local proxy (D2) when
# one answers (design station.md 8, docs/design/station-attach.md).
#
# A port of typescript/src/Station.ts, which is canonical. Synchronous
# throughout: the py SDK pipeline is synchronous and its transport seam
# returns (response, err) tuples, so the middleware does too - and so do
# `load()` and `warm()`, which are async in ts/js (see the README).

import json
import os
import re
import threading
import time
import weakref
from urllib.parse import urlsplit

from .allow import allow_check, allow_refusal, op_of
from .attach import (
    ATTACH_WAIT,
    after,
    app_name,
    aside,
    carried,
    envelope_of,
    placed,
    route,
)
from .construct import (
    classify,
    credential_options,
    option_value,
    place_of,
    rung_of,
    strip,
    switched_off,
)
from .descriptor import (
    canonical_serialize,
    normalize_descriptor,
    secret_option,
    secretname_of,
    text_of,
)
from .error import StationError
from .ref import NAME_RULE, TAG_RULE, check_instance_name, check_instance_tag
from .events import EventBuffer
from .factory import factory_for, provide
from .feature import (
    check_features,
    check_pin,
    compose_features,
    feature_map,
    feature_sources,
    merge_features,
    resolve_order,
)
from .loader import load_sync
from .profile import (
    block_of,
    config_scope,
    instance_options,
    load_config,
    refapi,
    resolve_profile,
    select_profile,
)
from .proxylink import ProxyLink
from .readable import Readable
from .secrets import (
    SecretBroker, basic_composite, fill, holds, placeholder_for, substitute,
)
from .shape import normalize_config, validate_config


def _now_ms():
    return int(time.time() * 1000)


def _first_non_empty(*vals):
    for v in vals:
        if v is not None and '' != v:
            return v
    return None


_DEFAULT_PORTS = {'http': 80, 'https': 443}


def _station_of(feature):
    """The caller's own station options, from a feature map or sdkgen's
    ordered list."""
    if isinstance(feature, list):
        for entry in feature:
            if isinstance(entry, dict) and 'station' == entry.get('name'):
                return {k: v for k, v in entry.items() if 'name' != k}
        return {}
    own = (feature or {}).get('station') if isinstance(feature, dict) else None
    return dict(own) if isinstance(own, dict) else {}


def _with_station(feature, own):
    """A list is init order as given, so station takes its pinned place
    itself: straight after `test`, else first."""
    entry = _station_of(feature)
    entry.update(own)
    if not isinstance(feature, list):
        fmap = dict(feature or {})
        fmap['station'] = entry
        return fmap
    rest = [f for f in feature
            if not (isinstance(f, dict) and 'station' == f.get('name'))]
    at = next((i + 1 for i, f in enumerate(rest)
               if isinstance(f, dict) and 'test' == f.get('name')), 0)
    rest.insert(at, dict({'name': 'station'}, **entry))
    return rest


_AUTHORITY_RE = re.compile(r'[a-zA-Z][a-zA-Z0-9+.-]*://[^/?#]*')


def _policy_hostname(url):
    """The hosts policy's key, as URL.hostname reads it: an IPv6 host keeps
    its brackets."""
    try:
        host = urlsplit(url).hostname or ''
    except ValueError:
        return ''
    return '[' + host + ']' if ':' in host else host


def _exc_text(exc):
    """str() of an exception, which a broken __str__ can make raise."""
    try:
        return str(exc)
    except Exception:
        return type(exc).__name__


def without_userinfo(text):
    """A URL reported whole loses its userinfo first: a value the broker
    never held, so no scrub can find it in the event."""
    if not isinstance(text, str):
        return text
    head = _AUTHORITY_RE.match(text)
    at = head.group(0).rfind('@') if head else -1
    if -1 == at:
        return text
    return text[:text.index('://') + 3] + text[at + 1:]


def _url_host(u):
    # netloc would carry the userinfo and an explicit default port, both of
    # which the canonical URL.host drops.
    host = u.hostname or ''
    if ':' in host:
        host = '[' + host + ']'
    if u.port is not None and u.port != _DEFAULT_PORTS.get(u.scheme):
        host += ':' + str(u.port)
    return host


def _live(fctx):
    return 'live' == getattr(getattr(fctx, 'client', None), 'mode', None)


def _corr_of(fctx):
    st = getattr(fctx, '_station', None)
    return st.get('corr') if isinstance(st, dict) else None


def _streams(fctx):
    """Whether the SDK's own transport hands this body over unread, as its
    fetcher decides: a raw response."""
    point = getattr(fctx, 'point', None)
    response = point.get('response') if isinstance(point, dict) else None
    return isinstance(response, dict) and 'raw' == response.get('kind')


def _header_value(headers, name):
    if not isinstance(headers, dict):
        return None
    for key, value in headers.items():
        if isinstance(key, str) and name == key.lower():
            return value
    return None


def _declared_length(value):
    try:
        return int(value)
    except (TypeError, ValueError):
        return 0


def _utf8_length(data):
    if isinstance(data, str):
        return len(data.encode('utf-8', 'surrogatepass'))
    if isinstance(data, (bytes, bytearray, memoryview)):
        return len(data)
    return 0


def _read_length(got):
    """The bytes a read returned, the lines readlines() did, or the count
    readinto() wrote."""
    if isinstance(got, int) and not isinstance(got, bool):
        return got
    if isinstance(got, list):
        return sum(_utf8_length(line) for line in got)
    return _utf8_length(got)


class _CountedBody(Readable):
    """The body as the SDK reads it, by whichever method, counted; its event
    goes at the end, an error, close(), or whichever settles it first.
    Nothing is read ahead."""

    def __init__(self, inner, send):
        self._inner = inner
        self._send = send
        self._mu = threading.Lock()
        self._bytes = 0
        self._done = False

    def _take(self, name, arg, ended):
        take = getattr(self._inner, name)
        try:
            got = take(arg)
        except BaseException:
            self.finish()
            raise
        with self._mu:
            self._bytes += _read_length(got)
        if ended(got):
            self.finish()
        return got

    def close(self):
        self.finish()
        close = getattr(self._inner, 'close', None)
        if callable(close):
            close()

    def finish(self):
        with self._mu:
            if self._done:
                return
            self._done = True
            count = self._bytes
        self._send(count)

    def __getattr__(self, name):
        if name.startswith('_'):
            raise AttributeError(name)
        return getattr(self._inner, name)


def _checkref(ref):
    """Validate a ref against the joint grammar and return its CANONICAL
    spelling: a trailing `$` (empty tag) is never kept, so `stripe$` and
    `stripe` are one registry key rather than two."""
    cut = ref.find('$')
    name = ref if -1 == cut else ref[:cut]
    tag = '' if -1 == cut else ref[cut + 1:]
    if not check_instance_name(name):
        raise StationError(
            'station_instance_api',
            'invalid instance name "' + name + '" in ref "' + ref + '": '
            + NAME_RULE + ' (§6.1)')
    if not check_instance_tag(tag):
        raise StationError(
            'station_instance_api',
            'invalid instance tag "' + tag + '" in ref "' + ref + '": '
            + TAG_RULE + ' (§6.1)')
    return name if '' == tag else ref


def _checkapi(api, ref):
    if refapi(ref) != api:
        raise StationError(
            'station_instance_api',
            'instance "' + ref + '" names api "' + refapi(ref) + '", but the '
            'SDK passed is api "' + api + '"; `as` is a tag, not a free name '
            '(§6.1)')
    return ref


def instance_ref(api, fopts):
    """design 6.1: `as` IS A TAG, NOT A FREE NAME.

    The api comes from the SDK being passed, so the resulting ref is
    `<api>$<tag>` and multi-instance works imperatively too. A full ref
    is also accepted and is VALIDATED: its name must equal the SDK's api
    slug, or it is station_instance_api. An `as` that took an arbitrary
    name would reintroduce the second-identity problem the ref re-key
    removed.

    A bare connect(SDK) with no name falls back to the descriptor slug,
    which is today's behaviour and why the single-instance case is
    unchanged to the byte."""
    fopts = fopts or {}
    explicit = _first_non_empty(fopts.get('instance'))
    if explicit is not None:
        return _checkref(_checkapi(api, explicit))

    as_tag = _first_non_empty(fopts.get('as'))
    # The bare fallback is the SLUG - a name, never a ref: a `$` in it is
    # an invalid name, not an implicit tag.
    if as_tag is None:
        if not check_instance_name(api):
            raise StationError(
                'station_instance_api',
                'invalid instance name "' + str(api) + '": ' + NAME_RULE
                + ' (§6.1)')
        return api

    # A full ref is validated against the api; a `$`-LESS STRING IS
    # ALWAYS A TAG and is joined to it. `as: 'stripe'` on api `stripe`
    # yields `stripe$stripe`, not `stripe`: 6.1 says twice and
    # emphatically that `as` is a tag rather than a free name, and a rule
    # with no exceptions is the one that ports the same way twenty times.
    # Someone who wants the untagged instance passes no `as` at all.
    return _checkref(api + '$' + as_tag if -1 == as_tag.find('$')
                     else _checkapi(api, as_tag))


def named_ref(fopts):
    """The ref a caller names before construction: an explicit instance,
    or an `as` that is a full ref. A bare tag needs the SDK's api, so not."""
    fopts = fopts or {}
    explicit = _first_non_empty(fopts.get('instance'))
    if explicit is not None:
        return _checkref(explicit)

    as_tag = _first_non_empty(fopts.get('as'))
    if as_tag is not None and -1 != as_tag.find('$'):
        return _checkref(as_tag)
    return None


class Station:
    _ambient = None
    _ambient_opts = None
    _ambient_lock = threading.Lock()

    # design 6.2's second path, and the front door the docs name.
    # Delegates to the same process-global table the free function fills;
    # there is one registry, not two.
    @classmethod
    def provide(cls, api, factory):
        provide(api, factory)

    # Ambient instance (design station.md 10.2): open() is the idempotent
    # process-wide singleton; a second open() with conflicting options is
    # an error; Station(opts) stays isolated for tests and multi-tenant
    # hosts. open() is non-blocking - solo involves no network, and the
    # deferred proxy probe must never change that.
    @classmethod
    def open(cls, opts=None):
        key = json.dumps(opts or {}, sort_keys=True, default=str)
        with cls._ambient_lock:
            if cls._ambient is not None:
                if key != cls._ambient_opts:
                    raise StationError(
                        'station_open_conflict',
                        'Station.open() was already called with different options')
                return cls._ambient
            cls._ambient = cls(opts)
            cls._ambient_opts = key
            return cls._ambient

    # The ambient instance, or None - never creates one. The generated
    # station feature binds through this when no explicit handle rides
    # its options (design station.md 3.1: binding is never implicit; only
    # open() creates the ambient instance).
    @classmethod
    def current(cls):
        return cls._ambient

    # Test seam: drop the ambient instance.
    @classmethod
    def reset(cls):
        with cls._ambient_lock:
            cls._ambient = None
            cls._ambient_opts = None

    def __init__(self, opts=None):
        self._opts = opts or {}

        # A caller passing config (even None) skips the file lookup -
        # mirrors the reference's undefined-vs-null distinction.
        if 'config' in self._opts:
            config = self._opts['config']
        else:
            config = load_config(self._opts.get('folder'))

        # design 6.3: EXPLICIT WINS, then an in-code config (the
        # application wrote it, so it is repo-scoped by construction),
        # then where the file was found. Inferring BEFORE reading the
        # explicit option is a real precedence bug: it makes
        # `repo_scoped: False` unsettable for any caller passing a config
        # in code, which is every test of the rule.
        if self._opts.get('repo_scoped') is not None:
            self.repo_scoped = bool(self._opts['repo_scoped'])
        elif 'config' in self._opts:
            self.repo_scoped = True
        else:
            self.repo_scoped = 'user' != config_scope(self._opts.get('folder'))

        # Normalize, then validate (design 4.2). A malformed station.json
        # fails open() with EVERY error at once - an eighteen-instance
        # config must not die because the eighteenth has a typo'd package
        # name.
        #
        # resolve_profile then reads the RAW config, NOT the normalized
        # one. The normalized form is an input to validation and to
        # nothing else: block defaults synthesized before the profile
        # merge would let a one-key overlay overwrite the base's
        # `active: False` and silently re-enable a barred integration
        # (design 3.3, 4.2).
        if config is not None:
            validate_config(normalize_config(config))

        # The raw config, kept for 8.7's provenance: the resolved profile
        # has already collapsed the levels that provenance has to name.
        self.raw = config
        self._profile = resolve_profile(
            config, select_profile(self._opts.get('profile')))
        self._broker = SecretBroker(self._profile['providers'])
        self._buffer = EventBuffer()
        self._registry = {}
        # design 6.1: `sdk(name)` caches; `create()` deliberately does not.
        self._clients = {}
        # An auto-assigned tag to the DECLARED instance it stands for
        # (5.3). Kept beside the registry rather than inside it because
        # the mapping exists before construction, and `block_for` needs
        # it during registration.
        self._alias_of = {}
        # 7.4: the shared per-api descriptor cache - see describe().
        self._descriptor_cache = {}
        # What each construction took out of the options it built, by the
        # handle its activation entry carries, until registration (3.6).
        self._pending = weakref.WeakKeyDictionary()
        self._closed = False
        self._lock = threading.Lock()

        proxy = self._opts.get('proxy')
        proxy = 'auto' if proxy is None else proxy
        self._require_proxy = 'require' == proxy
        self._proxy_mode = proxy if proxy in ('off', 'require') else 'auto'
        self._link = None
        self._warned = set()
        # Counted bodies whose event waits for their end (design 6).
        self._waiting = []

        # The probe runs in the background (2.1); absence degrades to solo
        # with a warning naming the cause (14), and `require` fails each
        # operation instead.
        if 'off' != proxy:
            require = self._require_proxy

            def warn(cause):
                self._emit({
                    't': _now_ms(), 'kind': 'station',
                    'meta': {'warn': 'proxy not attached (' + cause + '); '
                             'every operation fails station_no_proxy until it is'
                             if require else
                             'proxy absent (' + cause + '); running solo'},
                })

            root = self._opts.get('folder') or os.getcwd()
            link = ProxyLink(proxy, warn, app_name(root))
            self._link = link
            self._buffer.tap(lambda ev: link.queue_event(ev, ev.get('plugin')))

    # --- binding forms (design station.md 3.1) ---

    def connect(self, SDK, opts=None):
        """connect(SDK, opts): station constructs the SDK itself,
        activating the adapter with the 3.3 ordering. The activation
        entry plus the extend-supplied instance ride the tolerance added
        to the generated constructor (sdkgen 9.3 change)."""
        return self._construct(SDK, opts)

    def adopt(self, SDK, opts=None):
        """adopt(SDK, opts): the retrofit path - construction-time sugar,
        not post-hoc attachment (design station.md 3.1). In py it is the
        same construction as connect, which takes a resident credential
        out of the options."""
        return self._construct(SDK, opts)

    def _construct(self, SDK, opts=None):
        if self._closed:
            raise StationError('station_no_plugin', 'station is closed')
        opts = opts or {}

        names = {k: opts[k] for k in ('as', 'instance')
                 if opts.get(k) is not None}
        sopts = _station_of(opts.get('feature'))
        sopts.update(names)
        ref = named_ref(sopts)
        client = SDK(self._assemble(ref, names, opts, True))
        if ref is None:
            self._warn_unapplied(client, opts)
        return client

    def _assemble(self, ref, names, given, carry):
        """3.6: what a construction path hands the SDK's constructor. The
        values it takes out wait for the registration that names them."""
        from .adapter import adapter_feature

        merged = given if ref is None else \
            instance_options(self.block_for(ref), given)
        sdkopts = {k: v for k, v in merged.items()
                   if k not in ('as', 'instance')}
        factory = None if ref is None else factory_for(refapi(ref))
        auth = None if factory is None else factory['descriptor']['auth']
        options, calleropts, taken = strip(
            auth, auth is not None, sdkopts,
            '' if ref is None else placeholder_for(ref))
        # vs.clone flattens arbitrary objects, so the carried copy keeps
        # no extend instances.
        calleropts = {k: v for k, v in calleropts.items() if 'extend' != k}

        # A zero-arg callable rides the py SDK's option clone by
        # reference, where an instance would not, and names this
        # construction alone.
        handle = self._handle()
        with self._lock:
            self._pending[handle] = {'taken': taken, 'named': ref is not None}

        own = dict({'active': True, 'station': handle,
                    'calleropts': calleropts}, **names)
        out = dict(options)
        out['feature'] = _with_station(options.get('feature'), own)
        # The carried adapter rides extend for SDKs generated WITHOUT the
        # station feature; when the generated class exists the constructor
        # uses it and skips the extend copy by name.
        if carry:
            out['extend'] = list(options.get('extend') or []) + \
                [adapter_feature(handle, calleropts)]
        return out

    def _warn_unapplied(self, client, given):
        # An unnamed connect learns its api from the SDK's config during
        # construction: too late for the block's options or base to reach it.
        entry = self._bound_entry(client)
        block = None if entry is None else self.block_for(entry['name'])
        if block is None:
            return
        declared = block.get('options')
        declared = list(declared) if isinstance(declared, dict) else []
        if block.get('base') is not None:
            declared.append('base')
        missed = sorted(k for k in declared if k not in given)
        if 0 == len(missed):
            return
        name = entry['name']
        self._emit({
            't': _now_ms(), 'kind': 'station', 'plugin': name,
            'api': entry['api'],
            'meta': {'warn': 'instance "' + name + '" declares options [' +
                     ', '.join(missed) + '] that reach the SDK only when '
                     'the instance is named before construction; pass '
                     '{ instance: "' + name + '" }'},
        })

    def options(self, a=None, b=None):
        """Inverted binding (design station.md 3.1): build the plain
        options map a generated constructor already accepts - the handle,
        the activation entry, and the caller's own opts.

        design 6.1: `options(instance_name?, extra?)`. The name is
        OPTIONAL AND LEADING, so every existing `options({...})` call is
        unchanged - the inverted binding is the static languages' path
        and they need to say which instance they are building without a
        second method."""
        named = isinstance(a, str)
        given = (b if named else a) or {}
        names = {k: given[k] for k in ('as', 'instance')
                 if given.get(k) is not None}
        if named:
            names['instance'] = a
        sopts = _station_of(given.get('feature'))
        sopts.update(names)
        return self._assemble(named_ref(sopts), names, given, False)

    def _handle(self):
        # The options-borne handle: a callable returning this station.
        # feature_binding accepts the instance, the callable, or falls
        # back to the ambient instance.
        return lambda: self

    # --- registration (design station.md 3 item 1, called by the adapter) ---

    def _bound_entry(self, client):
        """The registry entry whose client IS this object, or None. Used
        by feature_binding for idempotency: connect/adopt activate the
        station entry AND ride the carried adapter on extend, so on an
        SDK whose generated config carries a real station feature class
        the same construction reaches feature_binding twice - the second
        arrival must no-op, while a genuinely second client of the same
        instance still fails _register's name check (10.2)."""
        with self._lock:
            for entry in self._registry.values():
                if entry['client'] is client:
                    return entry
        return None

    def block_for(self, name):
        """The profile block that governs an instance - its own if the
        profile declares it, otherwise its API'S.

        resolve_profile builds `profile.sdk` from the declared refs alone
        ("an api block declares no instance, so the ref set comes from
        the two `sdk` maps"), shallow-merging `profile.api[a]` into each.
        That is right for a declared instance and leaves an IMPERATIVE
        one - connect(SDK, {'as': 'test'}), named but never written into
        config - with no block at all. The api-level `secret`, `base` and
        most seriously `policy.hosts` then did not reach it, so a profile
        that denies egress everywhere denied nothing for a tagged client.

        ONE RULE, ONE PLACE: registration and the transport seam both ask
        here, because them disagreeing is how the credential and the
        allowlist came apart in the first place."""
        return block_of(self._profile, self.declared_ref(name))

    def declared_ref(self, name):
        """The DECLARED instance an assigned tag stands for, or the name
        itself. create('stripe$prod') registers under `stripe$1`, and
        every question about that client's configuration - its secret,
        its base, its egress policy - is a question about
        `stripe$prod`."""
        return self._alias_of.get(name, name)

    def _register(self, client, config, options, _calleropts, fopts=None):
        descriptor, warnings = self.describe(
            config, (options or {}).get('feature'))
        api = descriptor['slug']

        # 7.5: station knows the instance name before construction begins
        # and passes it through the feature options. A bare connect(SDK)
        # with no name falls back to the descriptor slug, which is
        # today's behaviour and why the single-instance case is unchanged.
        name = instance_ref(api, fopts)

        with self._lock:
            # 7.1: the check moves to the instance key. Two clients of
            # one api is the NORMAL case now; two bindings of one
            # instance is still the error it was.
            if name in self._registry:
                raise StationError(
                    'station_bound_twice',
                    'instance "' + name + '" is already registered; binding '
                    'one client twice is an error (§10.2)')

            profile_plugin = self.block_for(name)
            auth = descriptor['auth']
            declared = self.declared_ref(name)
            option = secret_option(declared, (fopts or {}).get('secret'))
            rung = rung_of(auth, switched_off(options),
                           (profile_plugin or {}).get('resolve'))
            # A position no name is written for takes the default of the
            # DECLARED name, not the assigned tag, so every per-request
            # client of one instance shares one broker cache entry (5.3).
            secretnames = [] if 'none' == rung else [
                secretname_of(declared, i, (profile_plugin or {}).get('secret'), option)
                for i in range(len(auth['credential']))]
            secretname = secretnames[0] if secretnames else None

            binding = {
                'plugin': name,
                'api': api,
                # 7.2: two live instances of one api MUST have distinct
                # placeholders or the injection seam cannot tell which
                # credential a header wants.
                'placeholder': None if 'none' == rung else placeholder_for(name),
                'secretname': secretname,
                'rung': rung,
            }

            self._registry[name] = {
                'name': name, 'api': api, 'descriptor': descriptor,
                'rung': rung, 'client': client, 'warnings': warnings,
                'secretname': secretname, 'secretnames': secretnames,
                'place': place_of(auth, options, rung),
            }
        if self._link is not None:
            self._link.bind(name, descriptor, declared)

        for w in warnings:
            self._emit({'t': _now_ms(), 'kind': 'station', 'plugin': name,
                        'api': api, 'meta': {'warn': w}})
        self._settle_credentials(name, api, auth, options, rung, fopts)
        self._emit({
            't': _now_ms(), 'kind': 'construct', 'plugin': name, 'api': api,
            'meta': {'name': descriptor['name'],
                     'version': descriptor['version'], 'rung': rung},
        })

        return binding, profile_plugin

    def describe(self, config, _feature=None):
        """7.4: THE DESCRIPTOR IS SHARED, because it describes the api
        rather than any use of it. normalize_descriptor runs once per api
        and every instance of that api holds a reference to the same
        object - at 26 instances over 20 apis that is 20 normalizations,
        not 26, and the canonical serialization the proxy dedupes
        registrations by is computed once per api too.

        Normalized with NO per-instance features, so the shared value
        holds only API-stable metadata - which is what factory.py already
        does at provide time. Per-instance activation is
        features_of(name)'s answer; a cache keyed by slug but built from
        the first instance's feature map would make descriptor_of()
        construction-order-dependent."""
        slug = text_of(((config or {}).get('main') or {}).get('slug') or '')
        if '' != slug:
            hit = self._descriptor_cache.get(slug)
            if hit is not None:
                return hit
        out = normalize_descriptor(config, None)
        self._descriptor_cache[out[0]['slug']] = out
        return out

    def _hoist(self, name, value, index=0):
        self._broker.hoist(name, value, index)

    def _settle_credentials(self, name, api, auth, options, rung, fopts):
        """What construction took out, now that the instance is known, and
        what the SDK's options still hold: one warning for each (3.6)."""
        pending = self._pending_of((fopts or {}).get('station'))
        placeholder = placeholder_for(name)
        hoisted, dropped, kept = classify(
            auth, (pending or {}).get('taken') or {}, options, placeholder, rung)
        ids = credential_options(auth)

        def warn(text):
            self._emit({'t': _now_ms(), 'kind': 'station', 'plugin': name,
                        'api': api, 'meta': {'warn': text}})

        took = list(hoisted)
        for option in took:
            self._broker.hoist(name, hoisted[option], ids.index(option))
        if took:
            warn('a resident credential [' + ', '.join(took) + '] was hoisted '
                 'out of the SDK\'s options into the broker, for instance "' +
                 name + '", which places it on each request; prefer '
                 'configuring the secret name and letting sekreto resolve it')

        for option in kept:
            self._broker.hold(str(option_value(options, option)))
        # The SDK sends a Basic pair it keeps as one value, which neither
        # half matches.
        if 'basic' == auth.get('kind') and ids and ids[0] in kept:
            second = ''
            if 1 < len(ids) and ids[1] in kept:
                second = str(option_value(options, ids[1]))
            self._broker.hold(basic_composite(
                str(option_value(options, ids[0])), second))
        found = []
        if kept:
            found.append('the SDK\'s options [' + ', '.join(kept) + '] hold a '
                         'credential station did not put there, which the SDK '
                         'places itself and station holds only to scrub' +
                         (', since station does not hold an hmac key'
                          if 'hmac' == auth.get('kind') else ''))
        if dropped:
            found.append('construction took [' + ', '.join(dropped) + '] out '
                         'of the SDK\'s options, and instance "' + name +
                         '" does not use them')
        if not found:
            return
        if pending is None:
            fix = '; construct the SDK through station to have it hold the ' \
                'credential'
        elif pending['named']:
            fix = ''
        else:
            fix = '; pass { instance: "' + name + '" } to name the instance ' \
                'before construction'
        warn('; '.join(found) + fix)

    def _pending_of(self, handle):
        if not callable(handle):
            return None
        with self._lock:
            try:
                return self._pending.get(handle)
            except TypeError:
                return None

    def _refused(self, name, opctx):
        """16: an entity operation the allowlist does not admit, refused
        before its request."""
        policy = ((self.block_for(name) or {}).get('policy') or {}).get('allow')
        op = op_of(opctx)
        if policy is None or op is None or op.get('entity') is None:
            return None
        code = allow_check(policy, op, None)
        if 'ok' == code:
            return None
        err = allow_refusal(code, name, op, None)
        self._emit_err(name, opctx, err)
        return err

    def _credential_of(self, name, entry):
        """A Basic credential is placed as one value, its second empty
        where no store has it (5.3)."""
        names = entry['secretnames']
        first = self._broker.value(name, names[0], 0)
        if 'basic' != entry['descriptor']['auth'].get('kind'):
            return first
        second = ''
        if 1 < len(names):
            try:
                second = self._broker.value(name, names[1], 1)
            except StationError as e:
                if 'station_secret_no_value' != e.code:
                    raise
        composite = basic_composite(first, second)
        self._broker.hold(composite)
        return composite

    def _carries(self, placeholder, url, fetchdef):
        """A request whose SDK placed its own credential needs no value
        (3.6)."""
        fetchdef = fetchdef or {}
        defurl = fetchdef.get('url')
        return holds(url, fetchdef.get('headers'), placeholder) or \
            (isinstance(defurl, str) and holds(defurl, None, placeholder))

    def _filled(self, name, entry, url, fetchdef):
        """5.3: the placeholder where the SDK placed no credential, in the
        copy."""
        if entry is None or 'none' == entry['rung'] or not entry['place']:
            return url, fetchdef
        fetchdef = fetchdef or {}
        defurl = fetchdef.get('url') if isinstance(fetchdef.get('url'), str) \
            else None
        out = fill(entry['place'], placeholder_for(name), url, defurl,
                   fetchdef.get('headers'))
        senddef = dict(fetchdef)
        senddef['headers'] = out['headers']
        if defurl is not None:
            senddef['url'] = out['defurl']
        return out['url'], senddef

    # --- the transport middleware (design station.md 3.3, 5.3) ---

    def _transport(self, name, inner, fctx, fullurl, fetchdef):
        """The wrap installed by the adapter, keyed by INSTANCE. py
        transport contract: a (response, err) tuple, and features may
        also see raised exceptions - both shapes are preserved."""
        self._settle(fctx)
        link = self._link
        with self._lock:
            entry = self._registry.get(name)
        rung = 'none' if entry is None else entry['rung']
        # Mock detection: the py SDK's public mode attribute
        # (design station.md 3.3 - never inject into mock transports).
        live = _live(fctx)
        profile_plugin = self.block_for(name) or {}

        # 16: the allowlist, in every mode, before every other check.
        policy = (profile_plugin.get('policy') or {}).get('allow')
        if policy is not None:
            op = op_of(fctx)
            method = str((fetchdef or {}).get('method') or 'GET')
            code = allow_check(policy, op, method)
            if 'ok' != code:
                err = allow_refusal(code, name, op, method)
                self._emit_err(name, fctx, err)
                return None, err

        # Fail-closed means traffic (design station.md 2.1): under
        # `require` every operation waits, bounded, for attachment - the
        # operation path, never the constructor.
        if self._require_proxy and 'raise' in self._routed(rung, live):
            return None, self._no_proxy_require(name, fctx)

        # Policy mode (design station.md 16): `block` is the kill switch,
        # and record, replay and mock need a proxy that serves them, so
        # each fails closed here as `require` does.
        mode = (profile_plugin.get('policy') or {}).get('mode')
        mode = 'live' if mode is None else mode
        if 'live' != mode and live:
            if 'block' == mode:
                err = StationError(
                    'station_blocked',
                    'egress denied: plugin "' + name + '" is policy mode '
                    '"block", the kill switch (§16)')
            else:
                err = StationError(
                    'station_no_proxy',
                    'policy mode "' + str(mode) + '" for plugin "' + name +
                    '" needs ' + (
                        'a proxy that serves it, and the attached one does not'
                        if link is not None and link.is_attached() else
                        'an attached proxy, and none is attached'))
            self._emit_err(name, fctx, err)
            return None, err

        # Egress policy (design station.md 16), solo half: the hosts
        # allowlist is enforced at the seam every request crosses. When a
        # policy is present, redirects come back manual - a 3xx is a
        # response like any other, so a Location off the allowlist cannot
        # pull an automatic credentialed follow-up to an unapproved host
        # (8.2's rule, applied at the library seam).
        hosts = (profile_plugin.get('policy') or {}).get('hosts')
        if hosts is not None and live:
            hostname = _policy_hostname(fullurl)
            if hostname not in hosts:
                err = StationError(
                    'station_host_allow',
                    'egress to "' + hostname + '" denied by the hosts policy '
                    'of plugin "' + name + '"')
                self._emit_err(name, fctx, err)
                return None, err

        senddef = fetchdef
        if hosts is not None and live:
            senddef = dict(senddef or {})
            senddef['redirect'] = 'manual'

        nxt = self._routed(rung, live)
        if 'raise' in nxt:
            return None, (self._no_proxy_require(name, fctx)
                          if self._require_proxy
                          else self._no_proxy_r2(name, fctx))
        if 'forward' == nxt.get('then') and link is not None:
            return self._via_proxy(link, name, entry, inner, fctx, fullurl,
                                   senddef)
        return self._direct(name, entry, inner, fctx, fullurl, senddef)

    def _routed(self, rung, live):
        """A lost proxy is probed again first (station-attach.md 6), and an
        operation that must wait for the probe waits once."""
        link = self._link
        if link is None:
            return route(self._proxy_mode, 'off', rung, live)
        link.poke()
        first = route(self._proxy_mode, link.link_state(), rung, live)
        if 'wait' != first.get('then'):
            return first
        link.attached(ATTACH_WAIT)
        return route(self._proxy_mode, link.link_state(True), rung, live)

    def _no_proxy_require(self, name, fctx):
        err = StationError(
            'station_no_proxy',
            'proxy: "require" is set and no proxy is attached' +
            self._cause_of())
        self._emit_err(name, fctx, err)
        return err

    def _no_proxy_r2(self, name, fctx):
        # 14: an R2 instance never falls back to the library's own chain.
        err = StationError(
            'station_no_proxy',
            'instance "' + name + '" resolves its secret through the proxy '
            '(resolve: proxy), and no proxy is attached' + self._cause_of())
        self._emit_err(name, fctx, err)
        return err

    def _cause_of(self):
        cause = '' if self._link is None else self._link.current_cause()
        return '' if '' == cause else ' (' + cause + ')'

    def _direct(self, name, entry, inner, fctx, fullurl, senddef):
        live = _live(fctx)
        if live and entry is not None and 'R2' == entry['rung']:
            return None, self._no_proxy_r2(name, fctx)
        placeholder = placeholder_for(name)
        filledurl, senddef = self._filled(name, entry, fullurl, senddef)
        sendurl = filledurl
        injected = False

        # Injection: at the last boundary, below every recording feature,
        # and never into mock transports (3.3) - in test/mock modes the
        # placeholder rides through untouched, so real credentials never
        # enter in-memory mock stores. Copy-on-inject: the object graph
        # reachable from ctx/spec/ctrl keeps what the SDK put there (5.3).
        if live and entry is not None and 'R1' == entry['rung'] and \
                self._carries(placeholder, sendurl, senddef):
            try:
                value = self._credential_of(name, entry)
            except Exception as e:
                self._emit_err(name, fctx, e)
                return None, e

            senddef = dict(senddef or {})
            sent = substitute(sendurl, senddef.get('headers'),
                              placeholder, value)
            sendurl = sent['url']
            senddef['headers'] = sent['headers']
            defurl = senddef.get('url')
            if isinstance(defurl, str):
                senddef['url'] = substitute(
                    defurl, None, placeholder, value)['url']
            injected = sendurl != filledurl or senddef.get('url') != defurl

        corr = _corr_of(fctx)
        started = _now_ms()

        failure = None
        try:
            res, err = inner(fctx, sendurl, senddef)
        except Exception as e:
            self._emit_http(name, corr, fullurl, senddef, 0, started, 0)
            self._emit_err(name, fctx, e)
            failure = self._scrubbed(e, injected)
        if failure is not None:
            # Raised in the handler, an equivalent would chain the original.
            raise failure

        if err is not None:
            self._emit_http(name, corr, fullurl, senddef, 0, started, 0)
            self._emit_err(name, fctx, err)
            return res, self._scrubbed(err, injected)

        return self._responded(name, fctx, corr, fullurl, senddef, res,
                               started), None

    def _responded(self, name, fctx, corr, fullurl, senddef, res, started):
        """Without a Content-Length a body the SDK reads as it goes is
        counted as it is read, and the event waits for its end, the
        operation's next request or end, or close() (design 6)."""
        at = _now_ms()
        if not isinstance(res, dict):
            self._emit_http(name, corr, fullurl, senddef, 0, started, 0, at)
            return res
        status = res.get('status')
        status = int(status) if isinstance(status, (int, float)) and \
            not isinstance(status, bool) else 0
        declared = _header_value(res.get('headers'), 'content-length')
        body = res.get('body')
        if declared is not None or not callable(getattr(body, 'read', None)):
            # Text is a body the SDK has read in full; the mocks answer with
            # bytes no response carried.
            nbytes = _declared_length(declared) if declared is not None \
                else _utf8_length(body) if isinstance(body, str) else 0
            self._emit_http(name, corr, fullurl, senddef, status, started,
                            nbytes, at)
            return res

        def send(count):
            with self._lock:
                if counted in self._waiting:
                    self._waiting.remove(counted)
            self._emit_http(name, corr, fullurl, senddef, status, started,
                            count, at)

        counted = _CountedBody(body, send)
        st = getattr(fctx, '_station', None)
        with self._lock:
            self._waiting.append(counted)
            if isinstance(st, dict):
                st.setdefault('pending', []).append(counted)
        out = dict(res)
        out['body'] = counted
        return out

    def _via_proxy(self, link, name, entry, inner, fctx, fullurl, senddef):
        """The envelope (design 8.2, station-attach.md 4). A gap the wire
        cannot carry goes direct with a warning, or refuses where that
        would leak."""
        rung = 'none' if entry is None else entry['rung']
        r2 = 'R2' == rung
        fullurl, senddef = self._filled(name, entry, fullurl, senddef or {})

        def sideways(why):
            if 'raise' in aside(self._proxy_mode, rung):
                err = StationError('station_no_proxy', why)
                self._emit_err(name, fctx, err)
                return None, err
            self._warn_once(name, why + '; it goes directly instead')
            return self._direct(name, entry, inner, fctx, fullurl, senddef)

        session = link.session(name)
        if session is None:
            return sideways('instance "' + name + '" is not registered with '
                            'the proxy' + self._cause_of())

        value = ''
        if 'R1' == rung and self._carries(placeholder_for(name), fullurl, senddef):
            try:
                value = self._credential_of(name, entry)
            except Exception as e:
                self._emit_err(name, fctx, e)
                return None, e

        body = senddef.get('body')
        corr = _corr_of(fctx)
        started = _now_ms()

        # A grant comes only with a registration, so an approval given
        # since the last one shows up only on the next.
        if r2 and session.binding['grant'] is None:
            session = link.renew(name) or session

        attempt = 0
        while True:
            if r2 and link.ageing(session):
                session = link.renew(name) or session

            # What a forward can carry is the binding's to say, and a
            # renewal may change it.
            carries = session.binding['carries']
            put = placed(rung, fullurl, dict(senddef.get('headers') or {}),
                         placeholder_for(name), value, carries)
            if 'gap' in put:
                return sideways(
                    'the credential of "' + name + '" goes in the URL, where '
                    'the proxy ' + ('cannot place it' if r2 else
                                    'would capture it') +
                    ' (station-attach.md §7)')
            env = envelope_of(fullurl, senddef.get('method'), put['headers'],
                              body, carries)
            if env is None:
                return sideways(
                    'the request body of "' + name + '" is ' +
                    ('neither text nor bytes' if carried(carries, 'body')
                     else 'not text') +
                    ', which the proxy cannot carry (station-attach.md §7)')
            secret = 0 < len(put['redact']) or 'credential' in put

            if r2 and session.binding['grant'] is None:
                state = session.binding['state']
                err = StationError(
                    'station_no_proxy',
                    'the proxy holds no grant for "' + name + '": it reports '
                    'state "' + state + '" and resolve "' +
                    session.binding['resolve'] + '"' +
                    ('; approve it with `voxgig-station approve ' + name + '`'
                     if 'pending' == state else ''))
                self._emit_err(name, fctx, err)
                return None, err

            out = link.forward(
                session, corr, env,
                grant=session.binding['grant'] if r2 else None,
                redact=put['redact'], credential=put.get('credential'),
                signal=senddef.get('signal'), streams=_streams(fctx))

            if 'response' in out:
                return self._responded(name, fctx, corr, fullurl, senddef,
                                       out['response'], started), None
            # Cancelled as a direct send would be, and the link stays as it is.
            if 'aborted' in out:
                err = RuntimeError('request aborted')
                self._emit_http(name, corr, fullurl, senddef, 0, started, 0)
                self._emit_err(name, fctx, err)
                return None, err
            # The upstream answered, and its body was cut short, as a direct
            # read may be.
            if 'failed' in out:
                self._emit_http(name, corr, fullurl, senddef, 0, started, 0)
                self._emit_err(name, fctx, out['failed'])
                return None, self._scrubbed(out['failed'], secret)

            nxt = after(self._proxy_mode, rung, attempt, out)
            if 'renew' == nxt.get('then'):
                fresh = link.renew(name)
                if fresh is not None:
                    session = fresh
                    attempt += 1
                    continue
                nxt = after(self._proxy_mode, rung, attempt + 1, out)
            if nxt.get('detach'):
                link.lose('lost: ' + out['message'] if 'lost' in out
                          else 'refused: ' + out['refused'])
            if 'direct' == nxt.get('then'):
                return self._direct(name, entry, inner, fctx, fullurl, senddef)

            if 'lost' in out:
                self._emit_http(name, corr, fullurl, senddef, 0, started, 0)
                if 'raise' in nxt:
                    err = StationError(
                        'station_no_proxy',
                        'the proxy was lost during the operation (' +
                        out['message'] + ')')
                    self._emit_err(name, fctx, err)
                    return None, err
                err = ConnectionError('proxy lost during the operation: ' +
                                      out['message'])
                self._emit_err(name, fctx, err)
                return None, self._scrubbed(err, secret)

            message = self.redact(out['message'])
            if 'raise' not in nxt:
                self._emit_http(name, corr, fullurl, senddef, 0, started, 0)
                err = RuntimeError(message)
                self._emit_err(name, fctx, err)
                return None, err
            if nxt.get('detach'):
                text = 'the proxy refused the operation (' + out['refused'] + \
                    ': ' + message + ')'
            elif nxt['raise'] == out['refused']:
                text = message
            else:
                text = 'the proxy refused a request this library built: ' + \
                    message
            err = StationError(nxt['raise'], text)
            self._emit_err(name, fctx, err)
            return None, err

    def _warn_once(self, name, warn):
        with self._lock:
            if (name, warn) in self._warned:
                return
            self._warned.add((name, warn))
        self._emit({'t': _now_ms(), 'kind': 'station', 'plugin': name,
                    'api': refapi(name), 'meta': {'warn': warn}})

    def _settle(self, fctx):
        """The events of responses an operation has not read to the end."""
        st = getattr(fctx, '_station', None)
        if not isinstance(st, dict):
            return
        with self._lock:
            pending = st.pop('pending', [])
        for body in pending:
            body.finish()

    def _scrubbed(self, err, placed):
        """A transport error may quote its URL, which carries a
        query-placed value, and so may any exception behind it. Each is
        scrubbed in place; one that still reads unclean is cut off its
        holder, and a head that does comes back as an equivalent."""
        if not placed:
            return err
        if isinstance(err, str):
            return self.redact(err)
        if isinstance(err, BaseException) and not self._scrub_exc(err, {}):
            return RuntimeError(self.redact(_exc_text(err)))
        return err

    def _scrub_exc(self, exc, seen):
        """Its string args and attributes, its notes, and every exception
        it holds: in args or attributes, or as its cause or context."""
        if id(exc) in seen:
            return seen[id(exc)]
        seen[id(exc)] = True
        exc.args = tuple(self._scrub_held(a, seen) for a in exc.args)
        for key, val in list(vars(exc).items()):
            clean = self._scrub_held(val, seen)
            if clean is not val:
                try:
                    setattr(exc, key, clean)
                except (AttributeError, TypeError):
                    pass
        notes = getattr(exc, '__notes__', None)
        if isinstance(notes, list):
            exc.__notes__ = [self._scrub_held(n, seen) for n in notes]
        for link in ('__cause__', '__context__'):
            held = getattr(exc, link)
            if held is not None and not self._scrub_exc(held, seen):
                setattr(exc, link, None)
        text = _exc_text(exc)
        seen[id(exc)] = self.redact(text) == text
        return seen[id(exc)]

    def _scrub_held(self, val, seen):
        if isinstance(val, str):
            clean = self.redact(val)
            return val if clean == val else clean
        if isinstance(val, BaseException) and not self._scrub_exc(val, seen):
            return self.redact(_exc_text(val))
        return val

    def _emit_http(self, name, corr, fullurl, fetchdef, status, started, nbytes,
                   at=None):
        host = ''
        path = without_userinfo(fullurl)
        try:
            # urlsplit, not urlparse: urlparse cuts ;params off the path.
            # A relative reference is reported whole, like an unparseable URL.
            u = urlsplit(fullurl)
            if u.scheme and u.netloc:
                host = _url_host(u)
                path = u.path or '/'
        except Exception:
            path = without_userinfo(fullurl)
        ev = {
            't': started, 'kind': 'http', 'plugin': name, 'api': refapi(name),
            'http': {
                'method': (fetchdef or {}).get('method') or 'GET',
                'host': host, 'path': path, 'status': status,
                'durationMs': (_now_ms() if at is None else at) - started,
                'bytes': nbytes,
            },
        }
        if corr is not None:
            ev['corr'] = corr
        self._emit(ev)

    def _emit_err(self, name, fctx, err):
        st = getattr(fctx, '_station', None) or {}
        ev = {
            # 7.3's grouping contract: `plugin` is the INSTANCE and `api`
            # is what groups its siblings. Construction events carrying
            # both while runtime events carried only one is grouping that
            # works exactly until it is used.
            't': _now_ms(), 'kind': 'error', 'plugin': name,
            'api': refapi(name),
            'err': {
                'code': getattr(err, 'code', None),
                # The scrub keeps an upstream echo of a credential out of
                # the event stream (design station.md 7 as revised:
                # exact-value, no length floor).
                'message': self.redact(str(err)),
            },
        }
        if st.get('corr') is not None:
            ev['corr'] = st.get('corr')
        self._emit(ev)

    def _op_event(self, name, ctx, outcome):
        """Op events from the hook bridge (design station.md 3 item 3).
        PrePoint opens the operation; its first terminal stage alone emits."""
        st = getattr(ctx, '_station', None)
        if not isinstance(st, dict) or st.get('closed'):
            return
        st['closed'] = True
        self._settle(ctx)
        op = getattr(ctx, 'op', None)
        # The py SDK's Operation uses '_' as its no-entity/no-op sentinel;
        # the descriptor's spelling is the entity's own name.
        entity = getattr(op, 'entity', None)
        if entity in (None, '', '_'):
            ent = getattr(ctx, 'entity', None)
            get_name = getattr(ent, 'get_name', None)
            entity = get_name() if callable(get_name) else ''
        opname = getattr(op, 'name', None)
        if opname in (None, '_'):
            opname = ''
        ev = {
            't': _now_ms(), 'kind': 'op', 'plugin': name, 'api': refapi(name),
            'op': {
                'entity': str(entity),
                'op': str(opname),
                'outcome': outcome,
                'durationMs': (_now_ms() - st['start'])
                if st.get('start') is not None else 0,
            },
        }
        if st.get('corr') is not None:
            ev['corr'] = st.get('corr')
        self._emit(ev)

    # --- the query/observe surface (design station.md 3.2, 6) ---

    def plugins(self):
        """One entry per LIVE INSTANCE (6.1), and EXHAUSTIVE:
        auto-tagged entries are not collapsed here, because inspection,
        health reporting and cleanup all need to enumerate the clients
        create() produced, which is exactly when you most want them.
        Truncation is a presentation decision and belongs to status()."""
        with self._lock:
            return [{
                'name': e['name'],
                'api': e['api'],
                # Retained: it is the api, which is what `slug` always
                # meant here, and dropping it would break every consumer
                # for no gain while the two are equal for untagged
                # instances.
                'slug': e['api'],
                'descriptor': e['descriptor'],
                'rung': e['rung'],
                'secretname': e['secretname'],
                'warnings': list(e['warnings']),
            } for e in self._registry.values()]

    # --- the declarative front door (design station.md 6) ---

    def sdk(self, name):
        """The instance, constructed on first call and CACHED: same name
        -> same object. That caching is what makes "get it where you need
        it" a real instruction - call it in a request handler, in a
        worker, in a test, and the first call pays construction while the
        rest are a map lookup. SYNCHRONOUS (6.3)."""
        cached = self._clients.get(name)
        if cached is not None:
            return cached
        client = self._build(name, None)
        self._clients[name] = client
        return client

    def create(self, name, overrides=None):
        """An UNCACHED client from the same resolved config plus
        overrides, for the case that genuinely wants a distinct one - a
        per-request credential scope, a test double. Deliberately the
        longer name.

        It registers under an AUTO-ASSIGNED TAG, because registration
        keys on the instance name and station_bound_twice fires on a
        second binding of one name: a second create('stripe') would
        otherwise throw, which is exactly the per-request case this
        exists for. The tag is the lowest unused positive integer, so an
        auto-tagged instance is an ORDINARY instance rather than a
        parallel identity scheme.

        The SECRET NAME does not follow the assigned tag: it resolves
        from the DECLARED instance the tag was assigned under, so every
        client of one instance shares one broker cache entry (5.3)."""
        return self._build(name, self.auto_tag(name), overrides)

    def auto_tag(self, name):
        """The lowest positive integer tag not already taken, by a LIVE
        instance or a DECLARED one.

        THE REGISTRY ALONE IS NOT ENOUGH: a profile may declare
        `stripe$1`, and until something constructs it the registry says
        false - so create('stripe$prod') would take that identity,
        instances() would report the declared `stripe$1` as live with the
        wrong client, and a later sdk('stripe$1') would fail
        station_bound_twice against a binding that was never its own.
        Declaration reserves the name whether or not it has been built."""
        api = refapi(name)
        n = 1
        while True:
            ref = api + '$' + str(n)
            with self._lock:
                live = ref in self._registry
            if not live and self._profile['sdk'].get(ref) is None:
                return ref
            n += 1

    def _build(self, name, assigned=None, overrides=None):
        """The shared construction path behind sdk() and create()."""
        if self._closed:
            raise StationError('station_no_plugin', 'station is closed')

        block = self._profile['sdk'].get(name)
        if block is None:
            raise StationError(
                'station_no_instance',
                'no declared instance "' + str(name) + '"; declared: [' +
                ', '.join(sorted(self._profile['sdk'].keys())) + ']')
        if False is block.get('active'):
            raise StationError(
                'station_instance_inactive',
                'instance "' + name + '" is declared with `active: false`, '
                'which bars it from running while keeping it visible in '
                'instances()')

        api = refapi(name)
        entry = self.resolve_factory(api, block)

        # 8.5 VALIDATES HERE, not only in check(). The schema arrives
        # with the factory, so the moment a factory is resolved is the
        # first moment validation is possible - and running it in
        # check() alone left two gaps: production sdk() silently ignored
        # an unknown option like `retry.retires`, and check() itself
        # missed the case where the factory is discovered by the LOADER
        # (its pre-check sees no registered factory, then sdk() loads and
        # constructs unvalidated). One call here closes both, because
        # EVERY path to a constructor comes through this line. It checks
        # the call's own features too, as they reach the constructor
        # beside the rest.
        extra = dict(feature_map((overrides or {}).get('feature')))
        own = extra.pop('station', None)
        merged = merge_features([self.features_of(name)['merged'], extra])
        faults = check_features(merged, entry['descriptor'])
        if 0 < len(faults):
            raise StationError(faults[0]['code'],
                               '; '.join(f['message'] for f in faults))

        # 8.4: compose the merged features into the ORDERED ARRAY FORM
        # and hand it to the constructor. A dict would not carry the
        # order: the generated make_options sorts one by name. Per-call
        # features are the last source of the 8.3 merge (3.3 step 9), so
        # the resolver orders them with the rest.
        #
        # Station's own entry is composed AFTER the user merge and always
        # wins (8.4), which is why `station` is dropped here and added by
        # options(): a config file that can switch off the component
        # reading it is not a surface, it is a trap. `feature.station` is
        # already station_feature_reserved at validation, so this is the
        # second half of one rule rather than a second rule. A caller's
        # own per-call entry rides through to options(), as on connect().
        for_order = dict(merged)
        for_order['station'] = {'active': True}
        ordered = resolve_order(for_order)
        check_pin(ordered)
        feature = compose_features(
            [o for o in ordered if 'station' != o['name']])
        if isinstance(own, dict):
            feature.append({**own, 'name': 'station'})

        opts = instance_options(block, overrides)
        opts['feature'] = feature

        # 5.3: THE ALIAS IS RECORDED, NOT THE FIELDS. Carrying the
        # declared `secret` through the feature options and stopping
        # there leaves `policy`, `base` and everything else behind, so an
        # auto-tagged client silently loses its declared instance's HOSTS
        # ALLOWLIST and falls back to the wider api-level one. Recording
        # what the tag STANDS FOR is one rule that every lookup already
        # goes through.
        #
        # Only when the tag was ASSIGNED - a caller naming its own is
        # naming an instance, not aliasing one.
        if assigned is not None and assigned != name:
            self._alias_of[assigned] = name

        # The carried adapter rides `extend`, as on connect, for the 3.1
        # retrofit case: an SDK generated before the station feature. The
        # instance name reaches the adapter as on the imperative path (7.5).
        names = {'instance': assigned if assigned is not None else name}
        sopts = _station_of(feature)
        sopts.update(names)
        return entry['construct'](
            self._assemble(named_ref(sopts), names, opts, True))

    def resolve_factory(self, api, block):
        """6.2's three paths, in order of preference: self-registration,
        Station.provide, then the loader."""
        direct = factory_for(api)
        if direct is not None:
            return direct

        pkg = self.loader_package(api, block)
        if pkg is not None:
            load_sync(api, pkg, (block or {}).get('export'))
            loaded = factory_for(api)
            if loaded is not None:
                return loaded

        raise StationError(
            'station_no_factory',
            'no factory for api "' + api + '"; either import a generated '
            'package that self-registers, call Station.provide("' + api +
            '", ...), or set `api.' + api + '.package` so the loader can '
            'import it')

    def loader_package(self, api, block):
        """`package` is honoured only from repo-scoped config (6.3), and
        a user-level one is IGNORED WITH A WARNING rather than imported -
        it names code to load and sits outside the repo's review
        boundary."""
        pkg = (block or {}).get('package')
        if pkg is None or '' == pkg:
            return None
        if False is self._opts.get('load'):
            return None

        if not self.repo_scoped:
            self._emit({
                't': _now_ms(), 'kind': 'station', 'plugin': api, 'api': api,
                'meta': {
                    'warn': 'ignoring `package` for api "' + api + '": it '
                            'came from a user-level station.json, which is '
                            'outside the repo\'s review boundary; everything '
                            'else in that config still applies',
                },
            })
            return None
        return pkg

    def load(self):
        """Preload every declared active instance's package into the
        factory table.

        py-specific: SYNCHRONOUS, and never required. ts/js need
        `await station.load()` because an ESM-only package cannot be
        loaded from a synchronous `sdk()`; py has one module system, so
        `sdk()` loads whatever `load()` would have. It is kept because
        loading the fleet at startup - where an import error is one
        failure at a moment somebody is watching - is worth having."""
        if False is self._opts.get('load'):
            return
        for name in sorted(self._profile['sdk'].keys()):
            block = self._profile['sdk'][name]
            if False is block.get('active'):
                continue
            api = refapi(name)
            if factory_for(api) is not None:
                continue
            pkg = self.loader_package(api, block)
            if pkg is None:
                continue
            load_sync(api, pkg, block.get('export'))

    def features_of(self, name):
        """The merged, ordered feature set for one instance, WITH
        PROVENANCE (design 8.7): which config level set each value.

        Provenance is the half that makes a fleet view usable rather than
        merely correct - at 26 instances "why is retry off here" is the
        question, and a merged map alone cannot answer it."""
        ref = self.declared_ref(name)
        api = refapi(ref)
        profiles = (self.raw or {}).get('profiles') or {}
        base = profiles.get('default') or {}
        overlay = {} if 'default' == self._profile['name'] \
            else (profiles.get(self._profile['name']) or {})

        levels = [
            'default.feature', 'default.api', 'default.sdk',
            self._profile['name'] + '.feature',
            self._profile['name'] + '.api',
            self._profile['name'] + '.sdk',
        ]
        sources = feature_sources(base, overlay, api, ref)

        # Last writer per (feature, key) wins, and the level that wrote
        # it is what `from` records.
        provenance = {}
        for i, src in enumerate(sources):
            if not isinstance(src, dict):
                continue
            for fname, entry in src.items():
                if not isinstance(entry, dict):
                    continue
                at = provenance.setdefault(fname, {})
                for k in entry:
                    at[k] = levels[i]

        merged = merge_features(sources)

        # Policy budget (design 16): rps/concurrency ceilings ride "the
        # SDK `ratelimit` feature, configured by station". Composed HERE,
        # into the merged map every consumer reads, rather than patched
        # in at construction alone - so _build() orders it with the
        # ordinary constraint-and-band rules, check()'s 8.5 pass
        # validates it against the SDK's own declaration (a budget on an
        # SDK with no ratelimit feature is station_feature_unknown, not a
        # setting that quietly did nothing), and the 8.7 fleet view
        # answers "is ratelimit on?" truthfully.
        #
        # `rps` maps to the token bucket's refill `rate` (per second -
        # the same unit); `concurrency` to its capacity `burst`, the
        # number of requests that can be in flight from a full bucket.
        # POLICY WINS over a `feature.ratelimit` config entry on the keys
        # it sets - it is enforcement, not a default - and other tuning
        # keys survive beside it.
        policy = (self.block_for(name) or {}).get('policy') or {}
        budget = policy.get('budget')
        if isinstance(budget, dict):
            prior = merged.get('ratelimit')
            entry = dict(prior) if isinstance(prior, dict) else {}
            entry['active'] = True
            at = provenance.setdefault('ratelimit', {})
            at['active'] = 'policy.budget'
            if budget.get('rps') is not None:
                entry['rate'] = budget['rps']
                at['rate'] = 'policy.budget'
            if budget.get('concurrency') is not None:
                entry['burst'] = budget['concurrency']
                at['burst'] = 'policy.budget'
            merged = dict(merged)
            merged['ratelimit'] = entry

        # THE IMPLICIT STATION ENTRY, added for ORDERING ONLY. `station`
        # is never in `merged` - `feature.station` is reserved and
        # rejected at validation (8.4) - so without it check_pin finds no
        # station row and is a PERMANENT NO-OP: a constraint like
        # `retry.order.after: 'station'` would be treated as vacuous
        # rather than rejected, and the reported order would omit the one
        # feature whose position is supposedly pinned.
        #
        # Added here rather than into `merged`, which stays the user's
        # own merge result.
        for_order = dict(merged)
        for_order['station'] = {'active': True}
        ordered = resolve_order(for_order)
        check_pin(ordered)
        return {'ordered': [o['name'] for o in ordered],
                'merged': merged, 'from': provenance}

    def features(self, filter=None):
        """The fleet feature view: instance x feature, effective options,
        and which config level set each (8.7).

        8.7's documented shape is an OBJECT, and only the object form can
        express the question the view exists for: `{'feature': 'debug'}`
        - "is debug on anywhere?", the one that is twenty greps today.
        The string form is kept as shorthand for "this instance or this
        api"."""
        loose = isinstance(filter, str)
        f = {'instance': filter, 'api': filter} if loose \
            else dict(filter or {})

        rows = []
        for r in self.instances():
            if loose:
                keep = f['instance'] is None or \
                    r['name'] == f['instance'] or r['api'] == f['api']
            else:
                keep = True
                # Both narrow when both are given: an `instance` that
                # matches does not excuse the row from the `api` filter.
                if f.get('instance') is not None and \
                        r['name'] != f['instance'] and \
                        r['api'] != f['instance']:
                    keep = False
                if f.get('api') is not None and r['api'] != f['api']:
                    keep = False
            if not keep:
                continue
            row = {'instance': r['name'], 'api': r['api']}
            row.update(self.features_of(r['name']))
            rows.append(row)

        # `feature` filters the ROWS, not the instances: an instance that
        # does not carry the named feature is not part of the answer, and
        # the rows that remain are narrowed to it so the view answers
        # "where is debug on, and with what" rather than "here is
        # everything, go and look".
        want = None if loose else f.get('feature')
        if want is None:
            return rows
        return [{
            'instance': row['instance'],
            'api': row['api'],
            'ordered': [n for n in row['ordered'] if n == want],
            'merged': {want: row['merged'][want]},
            'from': {want: row['from'].get(want) or {}},
        } for row in rows if row['merged'].get(want) is not None]

    def check(self):
        """Eagerly resolve and construct every ACTIVE instance - for CI
        (6.6). The point is to turn availability errors, which are
        deliberately deferred to first use, into ONE failure at a moment
        somebody is watching."""
        ok = []
        failed = []
        for row in self.instances():
            if not row['active']:
                continue
            try:
                # 8.5 runs FIRST and needs no construction: the schema
                # arrives with the factory, not with a live client, so a
                # feature typo is a CI failure rather than a setting that
                # quietly did nothing in production.
                entry = factory_for(row['api'])
                if entry is not None:
                    faults = check_features(
                        self.features_of(row['name'])['merged'],
                        entry['descriptor'])
                    if 0 < len(faults):
                        failed.append({
                            'name': row['name'], 'code': faults[0]['code'],
                            'message': '; '.join(f['message'] for f in faults),
                        })
                        continue
                self.sdk(row['name'])
                ok.append(row['name'])
            except Exception as e:
                failed.append({'name': row['name'],
                               'code': getattr(e, 'code', None),
                               'message': str(e)})
        return {'ok': ok, 'failed': failed}

    def warm(self, names=None):
        """Batch-resolve secrets for ACTIVE instances (5.5).

        With no argument it warms the active ones only, because reaching
        for a credential belonging to a disabled integration is the wrong
        default. warm(names) warms exactly what it is given, inactive
        included, because an explicit name is an explicit request.

        py-specific: SERIAL over the DEDUPLICATED secret names, where
        ts/js resolve them concurrently. This port is synchronous
        throughout and sekreto's py port is too, so there is no await to
        overlap; the deduplication is what the method exists for either
        way - the broker's resolution cache is keyed by SECRET NAME
        (5.3), so several instances sharing one api-level `secret` cost
        one round-trip rather than one each."""
        if names is not None:
            wanted = list(names)
        else:
            wanted = [r['name'] for r in self.instances() if r['active']]

        plan = []
        warmed = []
        missed = []
        for name in wanted:
            # THE REGISTRY IS THE AUTHORITY: a registered instance
            # already carries the resolved name, in-code `secret` feature
            # option included (design 9). A NAME NOBODY DECLARED OR
            # REGISTERED IS A MISS, not a lookup - a wider fallback would
            # let a typo like `stripe$prodd` derive a secret name and
            # call the provider, so a nonexistent instance could be
            # reported `warmed` off a shared api-level credential.
            # Registered OR declared, and nothing else.
            with self._lock:
                entry = self._registry.get(name)
            if entry is None and self._profile['sdk'].get(name) is None:
                missed.append(name)
                continue
            # R2 runs no chain here: warm means the proxy holds a grant
            # for it.
            if (entry is not None and 'R2' == entry['rung']) or \
                    'proxy' == (self.block_for(name) or {}).get('resolve'):
                link = self._link
                s = link.session(name) if link is not None and \
                    entry is not None and link.attached(ATTACH_WAIT) else None
                (warmed if s is not None and s.binding['grant'] is not None
                 else missed).append(name)
                continue
            # A hoisted credential answers for its own instance alone, so
            # it stays out of the lookup a secret name shares.
            if self._broker.hoisted(name):
                warmed.append(name)
                continue
            secretname = (entry or {}).get('secretname')
            if secretname is None:
                secretname = secretname_of(self.declared_ref(name), 0,
                                           (self.block_for(name) or {}).get('secret'))
            plan.append((name, secretname))

        # One resolution per distinct secret name; the per-instance
        # results are mapped back afterwards so the reported shape is
        # unchanged.
        bysecret = {}
        for name, secretname in plan:
            bysecret.setdefault(secretname, []).append(name)

        for secretname, snames in bysecret.items():
            try:
                self._broker.value(snames[0], secretname)
                warmed.extend(snames)
            except Exception:
                missed.extend(snames)

        return {'warmed': sorted(warmed), 'missed': sorted(missed)}

    def instances(self):
        """Every DECLARED instance (6.1) - a different question from
        plugins(), and the answers differ routinely: a lazily-started
        instance is `active: True` and not yet live."""
        sdk = self._profile['sdk']
        out = []
        for name in sorted(sdk.keys()):
            with self._lock:
                entry = self._registry.get(name)
            out.append({
                'name': name,
                'api': refapi(name),
                # `active: False` means BARRED FROM RUNNING - a
                # declaration that stays in the file and here while being
                # refused a client.
                'active': False is not sdk[name].get('active'),
                'live': entry is not None,
                'rung': entry['rung'] if entry is not None else 'none',
                'block': sdk[name],
            })
        return out

    def descriptor_of(self, name):
        """7.4: accepts an INSTANCE name and returns its api's descriptor
        - one object shared by every instance of that api."""
        with self._lock:
            entry = self._registry.get(name)
            known = list(self._registry.keys())
        if entry is None:
            raise StationError(
                'station_no_plugin',
                'unknown plugin "' + str(name) + '"; known: [' +
                ', '.join(known) + ']')
        return entry['descriptor']

    def canonical_descriptor(self, name):
        return canonical_serialize(self.descriptor_of(name))

    def events(self):
        return self._buffer.events()

    def tap(self, fn):
        return self._buffer.tap(fn)

    def status(self):
        link = self._link
        out = {
            'mode': 'attached' if link is not None and link.is_attached()
            else 'solo',
            'profile': self._profile['name'],
            # 7.1: the registry is keyed by INSTANCE, so a status page
            # that projects only `slug` shows two indistinguishable rows
            # for `stripe$test` and `stripe$live` and omits the names it
            # is keyed by - an operator cannot tell which one is
            # unhealthy. `slug` stays for compatibility; `name` and `api`
            # are what answer the question.
            'plugins': [{'name': p['name'], 'api': p['api'],
                         'slug': p['slug'], 'rung': p['rung']}
                        for p in self.plugins()],
            'events': self._buffer.status(),
        }
        if link is not None:
            out['proxy'] = link.status()
        return out

    def redact(self, text):
        return self._broker.scrub(text)

    def refresh_secrets(self):
        self._broker.refresh()

    def close(self):
        """The events of bodies still unread, a warning for what no instance
        used, then the proxy's sessions end, bounded."""
        if self._closed:
            return
        with self._lock:
            waiting = list(self._waiting)
        for body in waiting:
            body.finish()
        for warn in self._unused():
            self._emit({'t': _now_ms(), 'kind': 'station', 'meta': {'warn': warn}})
        self._closed = True
        if Station._ambient is self:
            Station.reset()
        if self._link is not None:
            self._link.close()

    def _unused(self):
        """What validation cannot see: a declared instance nothing built,
        and an api block whose free-form key no instance shares."""
        with self._lock:
            registered = list(self._registry.keys())
        out = []
        built = set(self.declared_ref(name) for name in registered)
        apis = set(refapi(name) for name in registered)
        for ref in sorted(self._profile['sdk'].keys()):
            apis.add(refapi(ref))
            if ref not in built and \
                    False is not self._profile['sdk'][ref].get('active'):
                out.append('declared instance "' + ref + '" was never built')
        for slug in sorted(self._profile['api'].keys()):
            if slug not in apis:
                out.append('api block "' + slug + '" is referenced by no instance')
        return out

    def _emit(self, ev):
        self._buffer.emit(ev)
