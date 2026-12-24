// What station hands an SDK's constructor (design §3.6, the `construct`
// corpus section). Nothing is written into an SDK's options after this.
//
// A port of typescript/src/construct.ts, which is canonical.

// The names any sdkgen SDK has used for a credential option.
const CREDENTIAL_OPTIONS = ['apikey', 'token', 'username', 'password', 'secret']

function credentialOptions(auth) {
  return null != auth && auth.active ? (auth.credential || []).map((c) => c.option) : []
}

// Auth is switched off where the options' `auth` is null or not active.
function switchedOff(opts) {
  return ismap(opts) && (null === opts.auth || (ismap(opts.auth) && false === opts.auth.active))
}

// The credential options taken out of `opts`, the options without them,
// and, for a known API key or bearer token, the placeholder at each.
function strip(auth, known, opts, placeholder) {
  const ids = credentialOptions(auth)
  const signs = 'hmac' === auth?.kind
  const names = known
    ? Array.from(new Set([...CREDENTIAL_OPTIONS, ...ids])).sort()
      .filter((name) => !(signs && ids.includes(name)))
    : CREDENTIAL_OPTIONS

  let options = ismap(opts) ? opts : {}
  const taken = {}
  for (const name of names) {
    const out = takeOut(options, name.split('.'))
    if (out.had) {
      options = out.map
      taken[name] = out.value
    }
  }

  let calleropts = options
  for (const name of [...CREDENTIAL_OPTIONS, 'key', ...(known ? ids : [])]) {
    calleropts = takeOut(calleropts, name.split('.')).map
  }

  if (known && null != auth && auth.active && !switchedOff(opts) &&
    ('apikey' === auth.kind || 'bearer' === auth.kind)) {
    for (const id of ids) { options = putIn(options, id.split('.'), placeholder) }
  }

  return { options, calleropts, taken }
}

function rungOf(auth, switched, resolve) {
  if (null == auth || !auth.active || 'hmac' === auth.kind || switched) { return 'none' }
  return 'proxy' === resolve ? 'R2' : 'R1'
}

// What became of the values construction took out, once the instance's
// auth is known, and which credential options the SDK still holds.
function classify(auth, taken, options, placeholder, rung) {
  const ids = credentialOptions(auth)
  const hoisted = {}
  const dropped = []
  for (const name of Object.keys(taken).sort()) {
    const value = taken[name]
    if ('string' !== typeof value || '' === value || placeholder === value) { continue }
    if ('none' !== rung && ids.includes(name)) { hoisted[name] = value }
    else { dropped.push(name) }
  }
  const kept = ids.filter((id) => {
    const value = getpath(options, id.split('.'))
    return 'string' === typeof value && '' !== value && placeholder !== value
  }).sort()
  return { hoisted, dropped, kept }
}

// Where the transport wrap puts the placeholder the SDK did not.
function placeOf(auth, opts, rung) {
  if ('none' === rung || null == auth) { return false }
  const own = ismap(opts?.auth) ? opts.auth : {}
  const where = String(auth.in ?? 'header').toLowerCase()
  const at = 'query' === where || 'cookie' === where ? where : 'header'
  const name = nonempty(own.name) ? own.name : nonempty(auth.name) ? auth.name : 'Authorization'
  return {
    in: at,
    name: 'header' === at ? name.toLowerCase() : name,
    prefix: 'string' === typeof own.prefix ? own.prefix : String(auth.prefix ?? ''),
  }
}

// The whole construction step, as the corpus states it.
function construct(spec, placeholder) {
  const { options, calleropts, taken } = strip(spec.auth, spec.known, spec.opts, placeholder)
  const rung = rungOf(spec.auth, switchedOff(spec.opts), spec.resolve)
  const { hoisted, dropped, kept } = classify(spec.auth, taken, options, placeholder, rung)
  return {
    calleropts, dropped, hoisted, kept, options,
    place: placeOf(spec.auth, options, rung),
    rung,
  }
}

function takeOut(map, keys) {
  const [key, ...rest] = keys
  if (!ismap(map) || !Object.prototype.hasOwnProperty.call(map, key)) {
    return { map, had: false }
  }
  if (0 === rest.length) {
    const { [key]: value, ...others } = map
    return { map: others, had: true, value }
  }
  const inner = takeOut(map[key], rest)
  if (!inner.had) { return { map, had: false } }
  const out = { ...map }
  if (ismap(inner.map) && 0 === Object.keys(inner.map).length) { delete out[key] }
  else { out[key] = inner.map }
  return { map: out, had: true, value: inner.value }
}

function putIn(map, keys, value) {
  const [key, ...rest] = keys
  const base = ismap(map) ? map : {}
  return { ...base, [key]: 0 === rest.length ? value : putIn(base[key], rest, value) }
}

function optionValue(options, id) {
  return getpath(options, id.split('.'))
}

function getpath(map, keys) {
  let at = map
  for (const key of keys) {
    if (!ismap(at) || !Object.prototype.hasOwnProperty.call(at, key)) { return undefined }
    at = at[key]
  }
  return at
}

// A plain map: a class instance's fields are not options.
function ismap(v) {
  if (null == v || 'object' !== typeof v || Array.isArray(v)) { return false }
  const proto = Object.getPrototypeOf(v)
  return null === proto || Object.prototype === proto
}

function nonempty(v) {
  return 'string' === typeof v && '' !== v
}

module.exports = {
  CREDENTIAL_OPTIONS,
  classify,
  construct,
  credentialOptions,
  optionValue,
  placeOf,
  rungOf,
  strip,
  switchedOff,
}
