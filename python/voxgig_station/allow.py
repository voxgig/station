# The allowlist, as station enforces it (design station.md 16, the
# `allow` corpus section): the keys a generated SDK checks against its own
# `allow.op`.
#
# A port of typescript/src/allow.ts, which is canonical.

from .error import StationError

_RAW = ('direct', 'graphql')


def allow_check(policy, op=None, method=None):
    if not isinstance(policy, dict):
        return 'ok'
    if op is not None and isinstance(policy.get('op'), list):
        admitted = _entries(policy['op'])
        if not any(key.upper() in admitted for key in op_keys(op)):
            return 'station_op_allow'
    if method is not None and isinstance(policy.get('method'), list):
        if str(method).upper() not in _entries(policy['method']):
            return 'station_method_allow'
    return 'ok'


def op_keys(op):
    """The keys an operation is admitted by, most specific first. Raw
    access is admitted by its own name alone."""
    entity = op.get('entity')
    name = op['name']
    if entity is None and name in _RAW:
        return [name]
    keys = []
    if entity is not None:
        base = entity + '.' + name
        if op.get('action') is not None:
            keys.append(base + ':' + op['action'])
        keys.append(base)
    return keys + [name, '*']


def op_of(ctx):
    """The operation a context names, if it names one."""
    op = _field(ctx, 'op')
    name = _field(op, 'name')
    if not _named(name):
        return None
    req = _field(ctx, 'reqdata' if 'data' == _field(op, 'input') else 'reqmatch')
    action = req.get('$action') if isinstance(req, dict) else None
    out = {'name': name}
    entity = _field(op, 'entity')
    if _named(entity):
        out['entity'] = entity
    if isinstance(action, str) and '' != action:
        out['action'] = action
    return out


def allow_refusal(code, plugin, op=None, method=None):
    if 'station_op_allow' == code:
        return StationError(code, 'operation "' + op_keys(op)[0] +
                            '" denied by the allow.op policy of plugin "' +
                            plugin + '"')
    return StationError(code, 'method "' + str(method).upper() +
                        '" denied by the allow.method policy of plugin "' +
                        plugin + '"')


def _entries(items):
    return {e.strip().upper() for e in items
            if isinstance(e, str) and '' != e.strip()}


# The py SDK names a context's parts as attributes; a test may hand a map.
def _field(obj, key):
    if obj is None:
        return None
    if isinstance(obj, dict):
        return obj.get(key)
    return getattr(obj, key, None)


# An SDK names no entity as '' or, in older ones, '_'.
def _named(v):
    return isinstance(v, str) and v not in ('', '_')
