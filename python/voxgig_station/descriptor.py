# The descriptor normalizer and canonical serializer (design station.md 4).
#
# A port of typescript/src/descriptor.ts, which is canonical.

import json
import math
import re

from voxgig_sekreto import validname

from .error import StationError

_ENVTOKEN_RE = re.compile(r'[^A-Z0-9]+')


def envtoken(name):
    """The ONLY way to build an env-var token in station, mirroring sdkgen's
    packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
    `secretname` corpus section pins the round-trip against sekreto's
    envkey() and sdkgen's envName() - the one place three grammars meet."""
    return _ENVTOKEN_RE.sub('_', str(name or '').upper()).strip('_')


def secretname_default(slug, index=None):
    """The default sekreto name for a plugin (design station.md 5.1):
    envtoken(slug) lowercased, plus '.apikey'. sekreto's envkey() then
    yields exactly the env var the SDK's README documents:
    gnarly_pets.apikey -> GNARLY_PETS_APIKEY. A second credential,
    Basic's password, takes '.secret'."""
    return envtoken(slug).lower() + ('.secret' if 1 == index else '.apikey')


def written_secret(secret, index):
    """The name a block's `secret` writes at a credential position, or
    None: it names credentials by position, and a string is a list of
    one."""
    if isinstance(secret, (list, tuple)):
        name = secret[index] if index < len(secret) else None
    else:
        name = secret if 0 == index else None
    return name if isinstance(name, str) and '' != name else None


SECRET_ORDINALS = ('first', 'second')


def check_secret(secret, where):
    """A profile's `secret` and the station feature's option are checked
    alike: one name, or a list of at most two, each a name sekreto
    accepts."""
    if not isinstance(secret, (list, tuple)):
        if not validname(secret):
            raise StationError(
                'station_secret_name',
                where + 'secret name rejected by sekreto: ' + json_text(secret))
        return
    if len(SECRET_ORDINALS) < len(secret):
        raise StationError(
            'station_config_invalid',
            where + 'secret lists ' + str(len(secret)) + ' secret names, but '
            'an instance has at most two credentials (§5.1)')
    for i, name in enumerate(secret):
        if not validname(name):
            raise StationError(
                'station_secret_name',
                where + SECRET_ORDINALS[i] + ' secret name rejected by sekreto: ' +
                json_text(name))


def secret_option(ref, option):
    """The station feature's own `secret` option: unset when None or '',
    its default, and otherwise checked, since the SDK passes any value
    through."""
    if option is None or '' == option:
        return None
    check_secret(option, 'instance "' + ref + '" feature "station" option "secret": ')
    return option


def secretname_of(ref, index, secret=None, option=None):
    """The option replaces the block's `secret` whole wherever it is set."""
    governing = secret_option(ref, option)
    name = written_secret(secret if governing is None else governing, index)
    return secretname_default(ref, index) if name is None else name


def parse_json(text):
    """What JSON.parse reads. json.loads also takes NaN and Infinity, and
    int() refuses a text of more than 4300 digits."""
    try:
        return json.loads(text, parse_constant=_no_constant, parse_int=_integer)
    except RecursionError:
        raise ValueError('nested too deeply') from None


def _no_constant(name):
    raise ValueError('not JSON: ' + name)


def _integer(text):
    return int(text) if len(text) <= 4300 else float(text)


def _double(value):
    # The double nearest the number, as JSON.parse reads its text.
    try:
        return float(value)
    except OverflowError:
        return math.inf if value > 0 else -math.inf


def number_text(value):
    """Number::toString's text of the double nearest the number, which
    JSON.stringify writes for a finite one. repr's digits are the fewest
    that read back as the double."""
    num = _double(value)
    if math.isnan(num):
        return 'NaN'
    if math.isinf(num):
        return 'Infinity' if 0 < num else '-Infinity'
    sign = '-' if num < 0 else ''
    # From repr's text: decimal arithmetic would round to the caller's context.
    mantissa, _, exp = repr(abs(num)).partition('e')
    whole, _, frac = mantissa.partition('.')
    figures = (whole + frac).lstrip('0')
    point = len(whole) + int(exp or 0) - (len(whole + frac) - len(figures))
    digits = figures.rstrip('0')
    if not digits:
        return '0'
    k = len(digits)
    if k <= point <= 21:
        return sign + digits + '0' * (point - k)
    if 0 < point <= 21:
        return sign + digits[:point] + '.' + digits[point:]
    if -6 < point <= 0:
        return sign + '0.' + '0' * -point + digits
    return (sign + digits[0] + ('.' + digits[1:] if 1 < k else '') +
            ('e+' if 0 < point else 'e-') + str(abs(point - 1)))


def text_of(value):
    """What String(value) gives in JavaScript, for a value JSON can hold."""
    if value is None:
        return 'null'
    if isinstance(value, bool):
        return 'true' if value else 'false'
    if isinstance(value, (int, float)):
        return number_text(value)
    if isinstance(value, (list, tuple)):
        return ','.join('' if one is None else text_of(one) for one in value)
    return '[object Object]' if isinstance(value, dict) else str(value)


def _textor(value):
    # The text of a field for which 0 and false are none.
    return '' if value in (None, False, 0) else text_of(value)


def _legacy_slug(name):
    # Best-effort slug from a camel name, for SDKs whose embedded config
    # predates main.slug (design station.md 4 legacy sentinels). The hyphen
    # caveat is real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT
    # 'voxgig-solardemo' - callers surface a warning event when this path
    # is taken.
    return str(name or '').lower()


def _nonempty(v):
    return isinstance(v, str) and '' != v


def _param_of(part):
    # A path parameter is written `:name`, or `{name}` as sdkgen writes it.
    if not isinstance(part, str):
        return None
    if part.startswith(':'):
        return part[1:]
    if part.startswith('{') and part.endswith('}'):
        return part[1:-1]
    return None


def _kind_of(type_):
    # A type is a backticked struct sentinel, or a `$ONE` list of them.
    if isinstance(type_, str):
        return type_[2:-1] if type_.startswith('`$') and type_.endswith('`') else type_
    if (isinstance(type_, list) and 2 == len(type_) and '`$ONE`' == type_[0]
            and isinstance(type_[1], list)):
        return '|'.join(_kind_of(t) for t in type_[1])
    return ''


def normalize_descriptor(config, active_features=None):
    """Normalize a generated SDK's embedded config into descriptor v1
    (design station.md 4). The config is the one every SDK carries
    (config main / feature / options / entity); the descriptor is a VIEW
    over it. Returns (descriptor, warnings)."""
    warnings = []
    config = config if isinstance(config, dict) else {}
    main = config.get('main') or {}
    options = config.get('options') or {}

    name = _textor(main.get('name'))
    slug = '' if main.get('slug') is None else text_of(main['slug'])
    if '' == slug:
        slug = _legacy_slug(name)
        warnings.append(
            'descriptor: legacy config has no main.slug; derived "' + slug +
            '" from the camel name - hyphens in the original name are lost')

    version = text_of(main['version']) if main.get('version') is not None else '0.0.0'
    target = text_of(main['target']) if main.get('target') is not None else 'unknown'

    server = []
    svr = options.get('server') or {}
    if isinstance(svr, dict) and isinstance(svr.get('variable'), dict):
        svr = svr['variable']
    for k in sorted(svr.keys()):
        server.append({'name': k, 'value': text_of(svr[k])})

    auth = _auth_of(config, slug)

    entities = {}
    entdefs = config.get('entity') or {}
    for ename in sorted(entdefs.keys()):
        e = entdefs[ename] or {}
        fields = {}
        for f in e.get('fields') or []:
            if isinstance(f, dict) and f.get('name') is not None:
                kind = f.get('kind')
                field = {'kind': kind if _nonempty(kind) else _kind_of(f.get('type'))}
                if True is f.get('req'):
                    field['req'] = True
                fields[text_of(f['name'])] = field
        ops = {}
        opdefs = e.get('op') or {}
        for opname in sorted(opdefs.keys()):
            op = opdefs[opname] or {}
            points = []
            for p in op.get('points') or []:
                if p is None:
                    continue
                point = {
                    'method': _textor(p.get('method')),
                    'path': _textor(p.get('orig')) or _textor(p.get('path')),
                    'params': [name for name in map(_param_of, p.get('parts') or [])
                               if name is not None],
                }
                if p.get('select') is not None:
                    point['select'] = p['select']
                points.append(point)
            ops[opname] = {'points': points}
        entities[ename] = {'fields': fields, 'ops': ops}

    # The features list gains `options` and `transport` (design
    # station.md 7.4), because it was throwing away what the SDK already
    # embeds - `config.feature[name].options` is the feature's own
    # declared key set WITH TYPED DEFAULTS, which with `optspec` (typed
    # keys with no default) and `strict` is the schema 8.5 validates
    # against, and `transport` is the role 8.4 orders by.
    #
    # Both are already inside the SDK; the descriptor stops discarding
    # them. ADDITIVE, so descriptor v1 consumers are unaffected.
    #
    # `transport` is CARRIED rather than inferred: the obvious signal, an
    # empty `hook: {}`, is wrong for station, which both wraps AND
    # dispatches hooks. Absent until sdkgen emits it, and 8.4's role
    # checks degrade to nothing until then rather than guessing.
    features = []
    fdefs = config.get('feature') or {}
    factive = active_features or {}
    for fname in sorted(fdefs.keys()):
        fao = factive.get(fname)
        fdef = fdefs.get(fname) or {}
        row = {
            'name': fname,
            'active': isinstance(fao, dict) and True is fao.get('active'),
        }
        if isinstance(fdef, dict):
            if isinstance(fdef.get('options'), dict):
                row['options'] = fdef['options']
            if isinstance(fdef.get('optspec'), dict):
                row['optspec'] = fdef['optspec']
            if isinstance(fdef.get('strict'), bool):
                row['strict'] = fdef['strict']
            transport = fdef.get('transport')
            if transport is not None and '' != text_of(transport):
                row['transport'] = text_of(transport)
        features.append(row)

    descriptor = {
        'station': 1,
        'name': name,
        'slug': slug,
        'envtoken': envtoken(slug),
        'version': version,
        'target': target,
        'base': _textor(options.get('base')),
        'server': server,
        'auth': auth,
        'entities': entities,
        'features': features,
    }

    return descriptor, warnings


_KINDS = ('apikey', 'bearer', 'basic', 'hmac')


def _auth_of(config, slug):
    # sdkgen writes `auth.name` and `auth.in` only where they differ from
    # a header named Authorization, and its newer configs `in` on the
    # scheme alone.
    given = (config.get('options') or {}).get('auth')
    opts = given if isinstance(given, dict) else {}
    active = given is not None and opts.get('active') is not False
    auth = {
        'active': active,
        'prefix': _textor(opts.get('prefix')),
        'secretname': secretname_default(slug),
        'credential': [],
    }
    if not active:
        return auth

    primary = _primary_scheme(config) or {}
    if _nonempty(opts.get('name')):
        auth['name'] = opts['name']
    scheme_auth = primary.get('auth') if isinstance(primary.get('auth'), dict) else {}
    where = opts['in'] if _nonempty(opts.get('in')) else scheme_auth.get('in')
    if _nonempty(where):
        auth['in'] = where

    auth['kind'] = _credential_kind(primary.get('kind'), opts, where)

    needs = config.get('needs')
    if isinstance(needs, list) and 0 < len(needs):
        names = [text_of(n) for n in needs[:2]]
    else:
        names = ['apikey', 'secret'] if 'basic' == auth['kind'] else ['apikey']
    auth['credential'] = [{'option': option,
                           'secretname': secretname_default(slug, i)}
                          for i, option in enumerate(names)]
    return auth


def _primary_scheme(config):
    # The scheme whose `needs` are the config's, else the first.
    schemes = config.get('schemes')
    schemes = [s for s in schemes if isinstance(s, dict)] \
        if isinstance(schemes, list) else []
    needs = config.get('needs')
    for scheme in schemes:
        if isinstance(scheme.get('needs'), list) and scheme['needs'] == needs:
            return scheme
    return schemes[0] if schemes else None


def _credential_kind(declared, opts, where):
    if declared in _KINDS:
        return declared
    if opts.get('basic') is True:
        return 'basic'
    if 'bearer' == str(opts.get('prefix') or '').lower() \
            and (where is None or 'header' == where):
        return 'bearer'
    return 'apikey'


# A surrogate pair held as two characters, or a surrogate with no partner.
_SURROGATES = re.compile('[\ud800-\udbff][\udc00-\udfff]|[\ud800-\udfff]')


def _paired(text, lone):
    """The text with each pair as the character it names, and each
    surrogate with no partner as `lone` gives it."""
    return _SURROGATES.sub(
        lambda found: lone(found[0]) if 1 == len(found[0]) else
        found[0].encode('utf-16', 'surrogatepass').decode('utf-16'), text)


def _json_string(text):
    return _paired(json.dumps(text, ensure_ascii=False),
                   lambda unit: '\\u%04x' % ord(unit))


def json_text(value, default=None):
    """JSON.stringify's text; `default` gives a value it has none for."""
    if isinstance(value, dict):
        return '{' + ','.join(
            _json_string(str(k)) + ':' + json_text(v, default)
            for k, v in value.items()) + '}'
    if isinstance(value, (list, tuple)):
        return '[' + ','.join(json_text(v, default) for v in value) + ']'
    if value is None or isinstance(value, (bool, int, float, str)):
        return canonical_serialize(value)
    return json.dumps(value, ensure_ascii=False, default=default)


def canonical_serialize(value):
    """Canonical serialization (design station.md 4): UTF-8, object keys
    sorted bytewise, no insignificant whitespace, minimal JSON escaping.
    The proxy dedupes registrations by a hash of this, so every language
    must produce identical bytes - the `canonical` corpus section carries
    the adversarial cases."""
    if value is None or value is True or value is False:
        return json.dumps(value)
    if isinstance(value, str):
        return _json_string(value)
    if isinstance(value, (int, float)):
        return number_text(value) if math.isfinite(_double(value)) else 'null'
    if isinstance(value, (list, tuple)):
        return '[' + ','.join(canonical_serialize(v) for v in value) + ']'
    if isinstance(value, dict):
        # Bytewise sort: compare UTF-8 byte sequences, in which node
        # writes a surrogate with no partner as U+FFFD.
        keys = sorted(value.keys(), key=lambda k: _paired(
            str(k), lambda _: '\ufffd').encode('utf-8'))
        return '{' + ','.join(
            _json_string(str(k)) + ':' + canonical_serialize(value[k])
            for k in keys) + '}'
    return 'null'
