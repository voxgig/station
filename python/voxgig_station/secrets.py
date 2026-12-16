# The secret broker (design station.md 5): sekreto resolves, station
# places. The broker holds resolved values privately - they never enter
# options, events, or captures; the SDK sees only the placeholder.
#
# A port of typescript/src/secrets.ts, which is canonical. Synchronous
# throughout - the py SDK pipeline is synchronous, and so is sekreto's
# python port.

import threading
from urllib.parse import quote

from voxgig_sekreto import Sekreto, SekretoError
from voxgig_sekreto.plugins import ALL as SEKRETO_PLUGINS

from .error import StationError

_HEXDIGITS = frozenset('0123456789abcdefABCDEF')


def placeholder_for(name):
    """Keyed by INSTANCE (design station.md 7.2). Two live instances of
    one api must have distinct placeholders or the injection seam cannot
    tell which credential a header wants. For an untagged instance this
    is the api slug, so the single-instance case is unchanged."""
    return '[station:' + name + ']'


def encode_query_value(value):
    """Every UTF-8 byte outside RFC 3986's unreserved set becomes
    upper-case %XX."""
    return quote(value, safe='')


def _match_at(text, at, end, placeholder):
    i = at
    for ch in placeholder:
        if i < end and text[i] == ch:
            i += 1
            continue
        hexpair = text[i + 1:i + 3]
        if i + 3 <= end and '%' == text[i] and _HEXDIGITS.issuperset(hexpair) \
                and int(hexpair, 16) == ord(ch):
            i += 3
            continue
        return -1
    return i - at


def substitute(url, headers, placeholder, value):
    """The placeholder becomes the value in header values and in the URL
    query, where an SDK percent-encodes it (any hex case) and the value
    is encoded in turn. The path and fragment are never touched; the
    headers are a copy."""
    out = dict(headers or {})
    if '' == placeholder:
        return {'url': url, 'headers': out}

    for h, v in list(out.items()):
        if isinstance(v, str) and placeholder in v:
            out[h] = v.replace(placeholder, value)

    q = url.find('?')
    hash_at = url.find('#')
    if -1 == q or (-1 != hash_at and hash_at < q):
        return {'url': url, 'headers': out}
    end = len(url) if -1 == hash_at else hash_at
    encoded = encode_query_value(value)
    query = []
    i = q + 1
    while i < end:
        n = _match_at(url, i, end, placeholder)
        if 0 < n:
            query.append(encoded)
            i += n
        else:
            query.append(url[i])
            i += 1
    return {'url': url[:q + 1] + ''.join(query) + url[end:], 'headers': out}


def _redact_values(text, values):
    """Every form of every value is matched against the original text and
    the union of the matches redacted, so no replacement can hide another
    form."""
    forms = set()
    for value in values:
        if '' != value:
            forms.add(value)
            forms.add(encode_query_value(value))

    def reach(at):
        end = at
        for form in forms:
            if at + len(form) > end and text.startswith(form, at):
                end = at + len(form)
        return end

    out = []
    i = 0
    while i < len(text):
        stop = reach(i)
        if stop == i:
            out.append(text[i])
            i += 1
            continue
        j = i + 1
        while j < stop:
            stop = max(stop, reach(j))
            j += 1
        out.append('[redacted]')
        i = stop
    return ''.join(out)


class SecretBroker:
    def __init__(self, providers):
        # ALL, because a control surface does not get to choose the chain:
        # the profile does, at run time, and station must honour any kind a
        # station.json names. sekreto moved its provider kinds onto
        # voxgig/plugin (sekreto 43eb579), leaving only
        # dotenv/env/file/memory built in, so without this a profile naming
        # `hashicorp` - or `minivault` - fails at open() with "unknown
        # provider kind". This is the case sekreto's own plugins package
        # documents as its reason to exist. The broker's cache is the only
        # one, so refresh() reaches a lookup in flight.
        self._sekreto = Sekreto({'plugins': SEKRETO_PLUGINS, 'providers': providers,
                                 'cache': False})
        # Values hoisted by adopt() from resident options.apikey
        # (design station.md 3.1).
        self._overrides = {}
        self._cache = {}
        self._refreshes = 0
        # Every value this broker ever held, for the exact-value scrub.
        self._held = []
        self._lock = threading.Lock()

    def hoist(self, instance, value):
        with self._lock:
            self._overrides[instance] = value
            self._held.append(value)

    def hoisted(self, instance):
        with self._lock:
            return instance in self._overrides

    def value(self, instance, name):
        """Resolve the value for an instance's secret name. Misses and
        store errors keep sekreto's distinction (design station.md 5.2):
        a miss is station_secret_no_value, a store that could not answer
        is station_secret_error with sekreto's message intact - and never
        a retry against a weaker store (sekreto owns the chain).

        OVERRIDES ARE KEYED BY INSTANCE; THE RESOLUTION CACHE IS KEYED BY
        SECRET NAME (design 5.3). A hoisted credential belongs to the one
        instance it was resident in, but a resolved VALUE belongs to the
        name it was resolved for - so several instances sharing one
        api-level `secret` cost one lookup rather than one each, and
        every client an auto-tagged create() produces shares the declared
        instance's entry instead of re-resolving per request. Keying the
        cache by instance instead is the defect this replaces: at 26
        instances over 20 apis it turns one store round-trip into 26."""
        with self._lock:
            override = self._overrides.get(instance)
            if override is not None:
                return override

            cached = self._cache.get(name)
            if cached is not None:
                return cached
            refreshes = self._refreshes

        try:
            value = self._sekreto.get(name)
        except SekretoError as e:
            if 'unknown secret' in str(e):
                raise StationError(
                    'station_secret_no_value',
                    'no store had "' + name + '" for plugin "' + instance + '"')
            raise StationError('station_secret_error', str(e))
        except Exception as e:
            raise StationError('station_secret_error', str(e))

        with self._lock:
            if refreshes == self._refreshes:
                self._cache[name] = value
            self._held.append(value)
        return value

    def scrub(self, text):
        """Exact-value scrub, deliberately WITHOUT sekreto's four-character
        readability floor (design station.md 7 as revised): on boundaries
        where the promise is absolute, every held value is scrubbed
        whatever its length. sekreto's own redact() runs after, covering
        values resolved by the underlying instance that station never
        held; run first, its raw-value replacement could split an encoded
        form."""
        with self._lock:
            held = list(self._held)
        text = text if isinstance(text, str) else ''
        return self._sekreto.redact(_redact_values(text, held))

    def refresh(self):
        """Drop caches so the next resolve asks the stores again (rotation
        support rides on sekreto's refresh, design station.md 5.3)."""
        refresh = getattr(self._sekreto, 'refresh', None)
        if callable(refresh):
            refresh()
        with self._lock:
            self._refreshes += 1
            self._cache.clear()
