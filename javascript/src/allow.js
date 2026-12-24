// The allowlist, as station enforces it (design §16, the `allow` corpus
// section): the keys a generated SDK checks against its own `allow.op`.
//
// A port of typescript/src/allow.ts, which is canonical.

const { StationError } = require('./error')

const RAW = ['direct', 'graphql']

function allowCheck(policy, op, method) {
  if (null == policy || 'object' !== typeof policy || Array.isArray(policy)) { return 'ok' }
  if (null != op && Array.isArray(policy.op)) {
    const admitted = entries(policy.op)
    if (!opKeys(op).some((key) => admitted.has(key.toUpperCase()))) { return 'station_op_allow' }
  }
  if (null != method && Array.isArray(policy.method)) {
    if (!entries(policy.method).has(method.toUpperCase())) { return 'station_method_allow' }
  }
  return 'ok'
}

// The keys an operation is admitted by, most specific first. Raw access
// is admitted by its own name alone.
function opKeys(op) {
  if (null == op.entity && RAW.includes(op.name)) { return [op.name] }
  const keys = []
  if (null != op.entity) {
    const base = op.entity + '.' + op.name
    if (null != op.action) { keys.push(base + ':' + op.action) }
    keys.push(base)
  }
  return [...keys, op.name, '*']
}

// The operation a context names, if it names one.
function opOf(ctx) {
  const op = ctx?.op
  const name = op?.name
  if (!named(name)) { return undefined }
  const req = 'data' === op.input ? ctx.reqdata : ctx.reqmatch
  const action = req?.$action
  return {
    ...(named(op.entity) ? { entity: op.entity } : {}),
    name,
    ...('string' === typeof action && '' !== action ? { action } : {}),
  }
}

function allowRefusal(code, plugin, op, method) {
  return 'station_op_allow' === code
    ? new StationError(code, 'operation "' + opKeys(op)[0] +
      '" denied by the allow.op policy of plugin "' + plugin + '"')
    : new StationError(code, 'method "' + String(method).toUpperCase() +
      '" denied by the allow.method policy of plugin "' + plugin + '"')
}

function entries(list) {
  return new Set(list.filter((e) => 'string' === typeof e)
    .map((e) => e.trim().toUpperCase()).filter((e) => '' !== e))
}

// An SDK names no entity as '' or, in older ones, '_'.
function named(v) {
  return 'string' === typeof v && '' !== v && '_' !== v
}

module.exports = {
  allowCheck,
  allowRefusal,
  opKeys,
  opOf,
}
