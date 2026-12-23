// A port of typescript/src/descriptor.ts, which is canonical.

const { validname } = require('@voxgig/sekreto-js')

const { StationError } = require('./error')

// The ONLY way to build an env-var token in station, mirroring sdkgen's
// packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
// `secretname` corpus section pins the round-trip against sekreto's
// envkey() and sdkgen's envName() - the one place three grammars meet.
function envtoken(name) {
  return String(name || '')
    .toUpperCase().replace(/[^A-Z0-9]+/g, '_').replace(/^_+|_+$/g, '')
}

// The default sekreto name for a plugin (design §5.1): envtoken(slug)
// lowercased, plus '.apikey'. sekreto's envkey() then yields exactly the
// env var the SDK's README documents: gnarly_pets.apikey -> GNARLY_PETS_APIKEY.
// A second credential, Basic's password, takes '.secret'.
function secretnameDefault(slug, index) {
  return envtoken(slug).toLowerCase() + (1 === index ? '.secret' : '.apikey')
}

// A block's `secret` names credentials by position; a string is a list of one.
function writtenSecret(secret, index) {
  const name = Array.isArray(secret) ? secret[index] : 0 === index ? secret : undefined
  return 'string' === typeof name && '' !== name ? name : undefined
}

const SECRET_ORDINALS = ['first', 'second']

// A profile's `secret` and the station feature's option are checked alike:
// one name, or a list of at most two, each a name sekreto accepts.
function checkSecret(secret, where) {
  if (!Array.isArray(secret)) {
    if (!validname(secret)) {
      throw new StationError('station_secret_name',
        where + 'secret name rejected by sekreto: ' + JSON.stringify(secret))
    }
    return
  }
  if (SECRET_ORDINALS.length < secret.length) {
    throw new StationError('station_config_invalid',
      where + 'secret lists ' + secret.length + ' secret names, but an ' +
      'instance has at most two credentials (§5.1)')
  }
  secret.forEach((name, i) => {
    if (!validname(name)) {
      throw new StationError('station_secret_name',
        where + SECRET_ORDINALS[i] + ' secret name rejected by sekreto: ' +
        JSON.stringify(name))
    }
  })
}

// The station feature's own `secret` option: unset when null or '', its
// default, and otherwise checked, since the SDK passes any value through.
function secretOption(ref, option) {
  if (null == option || '' === option) { return undefined }
  checkSecret(option, 'instance "' + ref + '" feature "station" option "secret": ')
  return option
}

// The option replaces the block's whole wherever it is set.
function secretnameOf(ref, index, secret, option) {
  return writtenSecret(secretOption(ref, option) ?? secret, index) ??
    secretnameDefault(ref, index)
}

// Best-effort slug from a camel name, for SDKs whose embedded config
// predates main.slug (design §4 legacy sentinels). The hyphen caveat is
// real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT 'voxgig-solardemo' -
// callers surface a warning event when this path is taken.
function legacySlug(name) {
  return String(name || '').toLowerCase()
}

// Normalize a generated SDK's embedded config into descriptor v1
// (design §4). The config is the one every SDK carries (Config.main /
// .feature / .options / .entity); the descriptor is a VIEW over it.
// Returns the descriptor plus any legacy warnings.
function normalizeDescriptor(config, activeFeatures) {
  const warnings = []
  const main = config?.main || {}
  const options = config?.options || {}

  const name = String(main.name || '')
  let slug = main.slug
  if (null == slug || '' === slug) {
    slug = legacySlug(name)
    warnings.push('descriptor: legacy config has no main.slug; derived "' +
      slug + '" from the camel name - hyphens in the original name are lost')
  }

  const version = null != main.version ? String(main.version) : '0.0.0'
  const target = null != main.target ? String(main.target) : 'unknown'

  const server = []
  const svr = ismap(options.server?.variable) ? options.server.variable : (options.server || {})
  for (const k of Object.keys(svr).sort()) {
    server.push({ name: k, value: String(svr[k]) })
  }

  const auth = authOf(config, slug)

  const entities = {}
  const entdefs = config?.entity || {}
  for (const ename of Object.keys(entdefs).sort()) {
    const e = entdefs[ename] || {}
    const fields = {}
    for (const f of e.fields || []) {
      if (null != f && null != f.name) {
        const field = { kind: nonempty(f.kind) ? f.kind : kindOf(f.type) }
        if (true === f.req) { field.req = true }
        fields[f.name] = field
      }
    }
    const ops = {}
    const opdefs = e.op || {}
    for (const opname of Object.keys(opdefs).sort()) {
      const op = opdefs[opname] || {}
      const points = []
      for (const p of op.points || []) {
        if (null == p) { continue }
        const point = {
          method: String(p.method || ''),
          path: String(p.orig || p.path || ''),
          params: (p.parts || []).map(paramOf).filter((s) => null != s),
        }
        if (null != p.select) { point.select = p.select }
        points.push(point)
      }
      ops[opname] = { points }
    }
    entities[ename] = { fields, ops }
  }

  // §7.4: the features list gains `options` and `transport`, because
  // it was throwing away what the SDK already embeds -
  // `config.feature[name].options` is the feature's own declared key
  // set WITH TYPED DEFAULTS, which with `optspec` (typed keys with no
  // default) and `strict` is the schema §8.5 validates against, and
  // `transport` is the role §8.4 orders by.
  //
  // Both are already inside the SDK; the descriptor stops discarding
  // them. ADDITIVE, so descriptor v1 consumers are unaffected.
  //
  // `transport` is carried rather than inferred: the obvious signal, an
  // empty `hook: {}`, is wrong for station, which both wraps AND
  // dispatches hooks. Absent until sdkgen emits it (§11 items 6-7), and
  // §8.4's role checks degrade to nothing until then rather than
  // guessing.
  const features = []
  const fdefs = config?.feature || {}
  const factive = activeFeatures || {}
  for (const fname of Object.keys(fdefs).sort()) {
    const fdef = fdefs[fname] || {}
    const row = { name: fname, active: true === factive[fname]?.active }
    if (null != fdef.options && 'object' === typeof fdef.options) {
      row.options = fdef.options
    }
    if (null != fdef.optspec && 'object' === typeof fdef.optspec &&
      !Array.isArray(fdef.optspec)) {
      row.optspec = fdef.optspec
    }
    if ('boolean' === typeof fdef.strict) {
      row.strict = fdef.strict
    }
    if (null != fdef.transport && '' !== fdef.transport) {
      row.transport = String(fdef.transport)
    }
    features.push(row)
  }

  const descriptor = {
    station: 1,
    name, slug,
    envtoken: envtoken(slug),
    version, target,
    base: String(options.base || ''),
    server, auth, entities, features,
  }

  return { descriptor, warnings }
}

// sdkgen writes `auth.name` and `auth.in` only where they differ from a
// header named Authorization, and from 5.0.0 on `in` on the scheme alone.
function authOf(config, slug) {
  const opts = config?.options?.auth
  const active = ismap(opts) && false !== opts.active
  const auth = {
    active,
    prefix: ismap(opts) ? String(opts.prefix || '') : '',
    secretname: secretnameDefault(slug),
    credential: [],
  }
  if (!active) { return auth }

  const primary = primaryScheme(config)
  if (nonempty(opts.name)) { auth.name = opts.name }
  const where = nonempty(opts.in) ? opts.in : primary?.auth?.in
  if (nonempty(where)) { auth.in = where }

  auth.kind = credentialKind(primary?.kind, opts, where)

  const needs = config?.needs
  const options = Array.isArray(needs) && 0 < needs.length
    ? needs.slice(0, 2).map(String)
    : 'basic' === auth.kind ? ['apikey', 'secret'] : ['apikey']
  auth.credential = options.map((option, i) => ({ option, secretname: secretnameDefault(slug, i) }))
  return auth
}

// The scheme whose `needs` are the config's, else the first.
function primaryScheme(config) {
  const schemes = Array.isArray(config?.schemes) ? config.schemes.filter(ismap) : []
  const needs = JSON.stringify(config?.needs)
  return schemes.find((s) => Array.isArray(s.needs) && JSON.stringify(s.needs) === needs) ??
    schemes[0]
}

const KINDS = ['apikey', 'bearer', 'basic', 'hmac']

function credentialKind(declared, opts, where) {
  if (KINDS.includes(declared)) { return declared }
  if (true === opts.basic) { return 'basic' }
  if ('bearer' === String(opts.prefix || '').toLowerCase() && (null == where || 'header' === where)) {
    return 'bearer'
  }
  return 'apikey'
}

function ismap(v) {
  return null != v && 'object' === typeof v && !Array.isArray(v)
}

function nonempty(v) {
  return 'string' === typeof v && '' !== v
}

// A path parameter is written `:name`, or `{name}` as sdkgen writes it.
function paramOf(part) {
  if ('string' !== typeof part) { return null }
  if (part.startsWith(':')) { return part.slice(1) }
  if (part.startsWith('{') && part.endsWith('}')) { return part.slice(1, -1) }
  return null
}

// A type is a backticked struct sentinel, or a `$ONE` list of them.
function kindOf(type) {
  if ('string' === typeof type) {
    return type.startsWith('`$') && type.endsWith('`') ? type.slice(2, -1) : type
  }
  if (Array.isArray(type) && 2 === type.length && '`$ONE`' === type[0] && Array.isArray(type[1])) {
    return type[1].map(kindOf).join('|')
  }
  return ''
}

// Canonical serialization (design §4): UTF-8, object keys sorted
// bytewise, no insignificant whitespace, minimal JSON escaping. The
// proxy dedupes registrations by a hash of this, so every language must
// produce identical bytes - the `canonical-serialize` corpus section
// carries the adversarial cases.
function canonicalSerialize(value) {
  if (null === value || 'boolean' === typeof value || 'number' === typeof value) {
    return JSON.stringify(value)
  }
  if ('string' === typeof value) {
    return JSON.stringify(value)
  }
  if (Array.isArray(value)) {
    return '[' + value.map(canonicalSerialize).join(',') + ']'
  }
  if ('object' === typeof value) {
    const keys = Object.keys(value).filter((k) => undefined !== value[k])
    // Bytewise sort: compare UTF-8 byte sequences, not UTF-16 code units.
    keys.sort((a, b) => {
      const ab = Buffer.from(a, 'utf8'), bb = Buffer.from(b, 'utf8')
      return Buffer.compare(ab, bb)
    })
    return '{' + keys.map((k) =>
      JSON.stringify(k) + ':' + canonicalSerialize(value[k])).join(',') + '}'
  }
  return 'null'
}

module.exports = {
  canonicalSerialize,
  envtoken,
  normalizeDescriptor,
  SECRET_ORDINALS,
  checkSecret,
  secretOption,
  secretnameDefault,
  secretnameOf,
  writtenSecret,
}
