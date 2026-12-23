import { validname } from '@voxgig/sekreto'

import { StationError } from './error'
import {
  CredentialKind, Descriptor, DescriptorAuth, DescriptorEntity, DescriptorPoint,
} from './types'

export function envtoken(name: any): string {
  return String(name || '')
    .toUpperCase().replace(/[^A-Z0-9]+/g, '_').replace(/^_+|_+$/g, '')
}

// The default sekreto name for a plugin (design §5.1): envtoken(slug)
// lowercased, plus '.apikey'. sekreto's envkey() then yields exactly the
// env var the SDK's README documents: gnarly_pets.apikey -> GNARLY_PETS_APIKEY.
// A second credential, Basic's password, takes '.secret'.
export function secretnameDefault(slug: string, index?: number): string {
  return envtoken(slug).toLowerCase() + (1 === index ? '.secret' : '.apikey')
}

// A block's `secret` names credentials by position; a string is a list of one.
export function writtenSecret(secret: unknown, index: number): string | undefined {
  const name = Array.isArray(secret) ? secret[index] : 0 === index ? secret : undefined
  return 'string' === typeof name && '' !== name ? name : undefined
}

export const SECRET_ORDINALS = ['first', 'second']

// A profile's `secret` and the station feature's option are checked alike:
// one name, or a list of at most two, each a name sekreto accepts.
export function checkSecret(secret: unknown, where: string): void {
  if (!Array.isArray(secret)) {
    if (!validname(secret as string)) {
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
  secret.forEach((name: unknown, i: number) => {
    if (!validname(name as string)) {
      throw new StationError('station_secret_name',
        where + SECRET_ORDINALS[i] + ' secret name rejected by sekreto: ' +
        JSON.stringify(name))
    }
  })
}

// The station feature's own `secret` option: unset when null or '', its
// default, and otherwise checked, since the SDK passes any value through.
export function secretOption(ref: string, option: unknown): unknown {
  if (null == option || '' === option) { return undefined }
  checkSecret(option, 'instance "' + ref + '" feature "station" option "secret": ')
  return option
}

// The option replaces the block's whole wherever it is set.
export function secretnameOf(
  ref: string, index: number, secret?: unknown, option?: unknown
): string {
  return writtenSecret(secretOption(ref, option) ?? secret, index) ??
    secretnameDefault(ref, index)
}

function legacySlug(name: string): string {
  return String(name || '').toLowerCase()
}

// Normalize a generated SDK's embedded config into descriptor v1
// (design §4). The config is the one every SDK carries (Config.main /
// .feature / .options / .entity); the descriptor is a VIEW over it.
// Returns the descriptor plus any legacy warnings.
export function normalizeDescriptor(config: any, activeFeatures?: Record<string, any>):
  { descriptor: Descriptor, warnings: string[] } {

  const warnings: string[] = []
  const main = config?.main || {}
  const options = config?.options || {}

  const name = String(main.name || '')
  let slug: string = main.slug
  if (null == slug || '' === slug) {
    slug = legacySlug(name)
    warnings.push('descriptor: legacy config has no main.slug; derived "' +
      slug + '" from the camel name - hyphens in the original name are lost')
  }

  const version = null != main.version ? String(main.version) : '0.0.0'
  const target = null != main.target ? String(main.target) : 'unknown'

  const server: { name: string, value: string }[] = []
  const svr = ismap(options.server?.variable) ? options.server.variable : (options.server || {})
  for (const k of Object.keys(svr).sort()) {
    server.push({ name: k, value: String(svr[k]) })
  }

  const auth = authOf(config, slug)

  const entities: Record<string, DescriptorEntity> = {}
  const entdefs = config?.entity || {}
  for (const ename of Object.keys(entdefs).sort()) {
    const e = entdefs[ename] || {}
    const fields: DescriptorEntity['fields'] = {}
    for (const f of e.fields || []) {
      if (null != f && null != f.name) {
        const field: DescriptorEntity['fields'][string] =
          { kind: nonempty(f.kind) ? f.kind : kindOf(f.type) }
        if (true === f.req) { field.req = true }
        fields[f.name] = field
      }
    }
    const ops: Record<string, { points: DescriptorPoint[] }> = {}
    const opdefs = e.op || {}
    for (const opname of Object.keys(opdefs).sort()) {
      const op = opdefs[opname] || {}
      const points: DescriptorPoint[] = []
      for (const p of op.points || []) {
        if (null == p) { continue }
        const point: DescriptorPoint = {
          method: String(p.method || ''),
          path: String(p.orig || p.path || ''),
          params: (p.parts || []).map(paramOf).filter((s: string | null) => null != s),
        }
        if (null != p.select) { point.select = p.select }
        points.push(point)
      }
      ops[opname] = { points }
    }
    entities[ename] = { fields, ops }
  }

  const features: Descriptor['features'] = []
  const fdefs = config?.feature || {}
  const factive = activeFeatures || {}
  for (const fname of Object.keys(fdefs).sort()) {
    const fdef = fdefs[fname] || {}
    const row: any = { name: fname, active: true === factive[fname]?.active }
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

  const descriptor: Descriptor = {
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
// header named Authorization, and its newer configs `in` on the scheme alone.
function authOf(config: any, slug: string): DescriptorAuth {
  const opts = config?.options?.auth
  const active = ismap(opts) && false !== opts.active
  const auth: DescriptorAuth = {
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
  const options: string[] = Array.isArray(needs) && 0 < needs.length
    ? needs.slice(0, 2).map(String)
    : 'basic' === auth.kind ? ['apikey', 'secret'] : ['apikey']
  auth.credential = options.map((option, i) => ({ option, secretname: secretnameDefault(slug, i) }))
  return auth
}

// The scheme whose `needs` are the config's, else the first.
function primaryScheme(config: any): any {
  const schemes = Array.isArray(config?.schemes) ? config.schemes.filter(ismap) : []
  const needs = JSON.stringify(config?.needs)
  return schemes.find((s: any) => Array.isArray(s.needs) && JSON.stringify(s.needs) === needs) ??
    schemes[0]
}

const KINDS: CredentialKind[] = ['apikey', 'bearer', 'basic', 'hmac']

function credentialKind(declared: any, opts: any, where: any): CredentialKind {
  if (KINDS.includes(declared)) { return declared }
  if (true === opts.basic) { return 'basic' }
  if ('bearer' === String(opts.prefix || '').toLowerCase() && (null == where || 'header' === where)) {
    return 'bearer'
  }
  return 'apikey'
}

function ismap(v: any): boolean {
  return null != v && 'object' === typeof v && !Array.isArray(v)
}

function nonempty(v: any): v is string {
  return 'string' === typeof v && '' !== v
}

// A path parameter is written `:name`, or `{name}` as sdkgen writes it.
function paramOf(part: any): string | null {
  if ('string' !== typeof part) { return null }
  if (part.startsWith(':')) { return part.slice(1) }
  if (part.startsWith('{') && part.endsWith('}')) { return part.slice(1, -1) }
  return null
}

// A type is a backticked struct sentinel, or a `$ONE` list of them.
function kindOf(type: any): string {
  if ('string' === typeof type) {
    return type.startsWith('`$') && type.endsWith('`') ? type.slice(2, -1) : type
  }
  if (Array.isArray(type) && 2 === type.length && '`$ONE`' === type[0] && Array.isArray(type[1])) {
    return type[1].map(kindOf).join('|')
  }
  return ''
}

const UTF8 = new TextEncoder()

function bytecompare(a: string, b: string): number {
  const ab = UTF8.encode(a), bb = UTF8.encode(b)
  const n = ab.length < bb.length ? ab.length : bb.length
  for (let i = 0; i < n; i++) {
    if (ab[i] !== bb[i]) { return ab[i] - bb[i] }
  }
  return ab.length - bb.length
}

export function canonicalSerialize(value: any): string {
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
    keys.sort(bytecompare)
    return '{' + keys.map((k) =>
      JSON.stringify(k) + ':' + canonicalSerialize(value[k])).join(',') + '}'
  }
  return 'null'
}
