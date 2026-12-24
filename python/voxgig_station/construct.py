# What station hands an SDK's constructor (design station.md 3.6, the
# `construct` corpus section). Nothing is written into an SDK's options
# after this.
#
# A port of typescript/src/construct.ts, which is canonical.

# The names any sdkgen SDK has used for a credential option.
CREDENTIAL_OPTIONS = ('apikey', 'token', 'username', 'password', 'secret')


def credential_options(auth):
    if not isinstance(auth, dict) or not auth.get('active'):
        return []
    return [c.get('option') for c in auth.get('credential') or []]


def switched_off(opts):
    """Auth is switched off where the options' `auth` is None or not active."""
    if not _ismap(opts) or 'auth' not in opts:
        return False
    auth = opts['auth']
    return auth is None or (_ismap(auth) and auth.get('active') is False)


def strip(auth, known, opts, placeholder):
    """The credential options taken out of `opts`, the options without
    them, and, for a known API key or bearer token, the placeholder at each.
    Returns (options, calleropts, taken); `taken` holds every credential
    option taken out, whatever its value."""
    ids = credential_options(auth)
    signs = isinstance(auth, dict) and 'hmac' == auth.get('kind')
    if known:
        names = [name for name in sorted(set(CREDENTIAL_OPTIONS) | set(ids))
                 if not (signs and name in ids)]
    else:
        names = list(CREDENTIAL_OPTIONS)

    options = opts if _ismap(opts) else {}
    taken = {}
    for name in names:
        options, had, value = _take_out(options, name.split('.'))
        if had:
            taken[name] = value

    calleropts = options
    for name in list(CREDENTIAL_OPTIONS) + ['key'] + (ids if known else []):
        calleropts = _take_out(calleropts, name.split('.'))[0]

    if known and isinstance(auth, dict) and auth.get('active') \
            and not switched_off(opts) and auth.get('kind') in ('apikey', 'bearer'):
        for option in ids:
            options = _put_in(options, option.split('.'), placeholder)

    return options, calleropts, taken


def rung_of(auth, switched, resolve=None):
    if not isinstance(auth, dict) or not auth.get('active') \
            or 'hmac' == auth.get('kind') or switched:
        return 'none'
    return 'R2' if 'proxy' == resolve else 'R1'


def classify(auth, taken, options, placeholder, rung):
    """What became of the values construction took out, once the
    instance's auth is known, and which credential options the SDK still
    holds. Returns (hoisted, dropped, kept)."""
    ids = credential_options(auth)
    hoisted = {}
    dropped = []
    for name in sorted(taken):
        value = taken[name]
        if not isinstance(value, str) or '' == value or placeholder == value:
            continue
        if 'none' != rung and name in ids:
            hoisted[name] = value
        else:
            dropped.append(name)
    kept = sorted(option for option in ids
                  if _nonempty(option_value(options, option))
                  and placeholder != option_value(options, option))
    return hoisted, dropped, kept


def place_of(auth, opts, rung):
    """Where the transport wrap puts the placeholder the SDK did not."""
    if 'none' == rung or not isinstance(auth, dict):
        return False
    own = opts.get('auth') if _ismap(opts) else None
    own = own if _ismap(own) else {}
    where = str(auth.get('in') if auth.get('in') is not None else 'header').lower()
    at = where if where in ('query', 'cookie') else 'header'
    name = own['name'] if _nonempty(own.get('name')) else \
        auth['name'] if _nonempty(auth.get('name')) else 'Authorization'
    prefix = own['prefix'] if isinstance(own.get('prefix'), str) else \
        str(auth.get('prefix') if auth.get('prefix') is not None else '')
    return {
        'in': at,
        'name': name.lower() if 'header' == at else name,
        'prefix': prefix,
    }


def construct(spec, placeholder):
    """The whole construction step, as the corpus states it."""
    auth = spec.get('auth')
    opts = spec.get('opts')
    options, calleropts, taken = strip(auth, spec.get('known'), opts, placeholder)
    rung = rung_of(auth, switched_off(opts), spec.get('resolve'))
    hoisted, dropped, kept = classify(auth, taken, options, placeholder, rung)
    return {
        'calleropts': calleropts,
        'dropped': dropped,
        'hoisted': hoisted,
        'kept': kept,
        'options': options,
        'place': place_of(auth, options, rung),
        'rung': rung,
    }


def option_value(options, option):
    at = options
    for key in option.split('.'):
        if not _ismap(at) or key not in at:
            return None
        at = at[key]
    return at


def _take_out(amap, keys):
    """(map, had, value): the map without the path, as a copy."""
    key, rest = keys[0], keys[1:]
    if not _ismap(amap) or key not in amap:
        return amap, False, None
    if not rest:
        return {k: v for k, v in amap.items() if k != key}, True, amap[key]
    inner, had, value = _take_out(amap[key], rest)
    if not had:
        return amap, False, None
    out = dict(amap)
    if _ismap(inner) and 0 == len(inner):
        del out[key]
    else:
        out[key] = inner
    return out, True, value


def _put_in(amap, keys, value):
    key, rest = keys[0], keys[1:]
    base = amap if _ismap(amap) else {}
    out = dict(base)
    out[key] = _put_in(base.get(key), rest, value) if rest else value
    return out


def _ismap(v):
    return isinstance(v, dict)


def _nonempty(v):
    return isinstance(v, str) and '' != v
