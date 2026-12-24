# The secret broker (design station.md 5): sekreto resolves, station
# places. The broker holds resolved values privately - they never enter
# options, events, or captures; the SDK sees only the placeholder.
#
# A port of typescript/src/secrets.ts, which is canonical. Synchronous
# throughout - the py SDK pipeline is synchronous, and so is sekreto's
# python port.

import base64
import re
import threading
from urllib.parse import quote, unquote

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


def basic_composite(first, second):
    """A Basic credential's one value: the Base64 of the first, a colon
    and the second."""
    return base64.b64encode(
        (first + ':' + second).encode('utf-8')).decode('ascii')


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


def holds(url, headers, placeholder):
    """Whether the placeholder is where `substitute` would find it."""
    if '' == placeholder:
        return False
    for v in (headers or {}).values():
        if isinstance(v, str) and placeholder in v:
            return True
    q = url.find('?')
    hash_at = url.find('#')
    if -1 == q or (-1 != hash_at and hash_at < q):
        return False
    end = len(url) if -1 == hash_at else hash_at
    return any(0 < _match_at(url, i, end, placeholder) for i in range(q + 1, end))


def fill(place, placeholder, url, defurl, headers):
    """The placeholder where the SDK placed no credential, by the proxy's
    rules (`fillCredential`): a request that holds one keeps what it holds.
    The headers are a copy."""
    out = dict(headers or {})
    filled = {'url': url, 'headers': out}
    if defurl is not None:
        filled['defurl'] = defurl
    if not place or holds(url, out, placeholder) or \
            (isinstance(defurl, str) and holds(defurl, None, placeholder)):
        return filled

    if 'query' == place['in']:
        filled['url'] = _fill_query(url, place['name'], placeholder)
        if isinstance(defurl, str):
            filled['defurl'] = _fill_query(defurl, place['name'], placeholder)
        return filled

    if 'cookie' == place['in']:
        pair = place['name'] + '=' + placeholder
        at = next((h for h in out if 'cookie' == h.lower()), None)
        if at is None:
            out['cookie'] = pair
            return filled
        jar = out[at] if isinstance(out[at], str) else ''
        if any(c.strip().split('=')[0] == place['name'] for c in jar.split(';')):
            return filled
        out[at] = pair if '' == jar else jar + '; ' + pair
        return filled

    name = place['name'].lower()
    same = [h for h in out if name == h.lower()]
    if any(isinstance(out[h], str) and '' != out[h] for h in same):
        return filled
    for h in same:
        del out[h]
    out[name] = placeholder if '' == place['prefix'] else \
        place['prefix'] + ' ' + placeholder
    return filled


# A URL holding a parameter of that name, as a form decoder reads it, keeps it.
def _fill_query(url, name, placeholder):
    hash_at = url.find('#')
    end = len(url) if -1 == hash_at else hash_at
    q = url.find('?', 0, end)
    if -1 != q:
        for pair in url[q + 1:end].split('&'):
            if name == _form_decode(pair.split('=', 1)[0]):
                return url
    sep = '?' if -1 == q else '' if q == end - 1 else '&'
    return url[:end] + sep + encode_query_value(name) + '=' + \
        encode_query_value(placeholder) + url[end:]


_ESCAPE_OK = re.compile(r'%[0-9A-Fa-f]{2}')


# A key with a malformed escape names no parameter, as Go's ParseQuery
# skips it.
def _form_decode(text):
    if len(_ESCAPE_OK.findall(text)) != text.count('%'):
        return None
    try:
        return unquote(text.replace('+', ' '), errors='strict')
    except UnicodeDecodeError:
        return None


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
        # Resident credentials construction took out, by instance and
        # position (design station.md 3.6).
        self._overrides = {}
        self._cache = {}
        self._refreshes = 0
        # Every value this broker ever held, for the exact-value scrub.
        self._held = []
        self._lock = threading.Lock()

    def hoist(self, instance, value, index=0):
        with self._lock:
            held = self._overrides.setdefault(instance, [])
            held.extend([None] * (index + 1 - len(held)))
            held[index] = value
        self.hold(value)

    def hoisted(self, instance, index=0):
        with self._lock:
            return self._override(instance, index) is not None

    def hold(self, value):
        """A value the scrub keeps out of events and errors, never placed."""
        with self._lock:
            if isinstance(value, str) and '' != value and value not in self._held:
                self._held.append(value)

    def _override(self, instance, index):
        held = self._overrides.get(instance) or []
        return held[index] if index < len(held) else None

    def value(self, instance, name, index=0):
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
            override = self._override(instance, index)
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
        self.hold(value)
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
