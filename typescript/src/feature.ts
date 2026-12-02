
import { resolveorder as pluginorder } from '@voxgig/plugin'

import { StationError } from './error'

// ---------------------------------------------------------------------
// §8.3 — the merge
// ---------------------------------------------------------------------

export const RESERVED_KEYS = ['active', 'order']

export function mergefeatures(sources: any[]): { [name: string]: any } {
  const out: { [name: string]: any } = {}
  for (const src of sources) {
    if (!ismap(src)) { continue }
    for (const name of Object.keys(src)) {
      const entry = src[name]
      if (!ismap(entry)) { out[name] = entry; continue }
      out[name] = { ...(ismap(out[name]) ? out[name] : {}), ...entry }
    }
  }
  return out
}

export function featuresources(
  base: any, overlay: any, api: string, ref: string
): any[] {
  return [
    base?.feature,
    base?.api?.[api]?.feature,
    base?.sdk?.[ref]?.feature,
    overlay?.feature,
    overlay?.api?.[api]?.feature,
    overlay?.sdk?.[ref]?.feature,
  ]
}

// ---------------------------------------------------------------------
// §8.4 — activation and order
// ---------------------------------------------------------------------

export const BAND_DEFAULT = 0
export const BAND_STATION = 100
export const BAND_TEST = 200

export function defaultband(name: string): number {
  if ('test' === name) { return BAND_TEST }
  if ('station' === name) { return BAND_STATION }
  return BAND_DEFAULT
}

export type Ordered = { name: string, band: number, entry: any }

export function resolveorder(merged: { [name: string]: any }): Ordered[] {
  const names = Object.keys(merged).filter((n) => active(merged[n]))
  const orderof = (n: string): any =>
    ismap(merged[n]) && ismap(merged[n].order) ? merged[n].order : {}
  const band = (n: string): number =>
    'number' === typeof orderof(n).band ? orderof(n).band : defaultband(n)

  // Plugin orders refs and a feature name need not be one: send positions.
  const pos = new Map<string, number>()
  names.forEach((n, i) => pos.set(n, i))
  const refs = (v: any): string[] =>
    (null == v ? [] : (Array.isArray(v) ? v : [v])).map(String)
      .filter((n) => pos.has(n)).map((n) => 'f' + pos.get(n))
  const nameof = (ref: string): string => names[Number(ref.substring(1))]

  let order: string[]
  try {
    order = pluginorder(names.map((n, i) => ({
      ref: 'f' + i,
      pos: i,
      order: { band: band(n), after: refs(orderof(n).after), before: refs(orderof(n).before) },
    })))
  }
  catch (err: any) {
    if ('plugin_order_cycle' !== err?.code) { throw err }
    const stuck = (err.details?.cycle || []).map(nameof).sort()
    throw new StationError('station_feature_order',
      'feature ordering constraints form a cycle among [' +
      stuck.join(', ') + ']')
  }

  return order.map(nameof).map((n) => ({ name: n, band: band(n), entry: merged[n] }))
}

function active(entry: any): boolean {
  if (!ismap(entry)) { return false !== entry }
  return false !== entry.active
}

export function checkpin(ordered: Ordered[]): void {
  const i = ordered.findIndex((o) => 'station' === o.name)
  if (-1 === i) { return }

  const base = ordered.findIndex((o) => 'test' === o.name)
  // station must be the innermost wrapper: last, or immediately
  // outside the base-transport feature when one is active.
  const want = -1 === base ? ordered.length - 1 : base - 1
  if (i !== want) {
    throw new StationError('station_feature_order',
      'an ordering would move `station` away from immediately outside ' +
      'the base transport; its position is pinned innermost and is not ' +
      'orderable (§8.4)')
  }
}

// ---------------------------------------------------------------------
// §8.5 — the checker, derived from the descriptor
// ---------------------------------------------------------------------

export type FeatureFault = {
  code: string
  feature: string
  key?: string
  message: string
}

export function checkfeatures(
  merged: { [name: string]: any }, descriptor: any
): FeatureFault[] {
  const faults: FeatureFault[] = []
  const declared: any[] = descriptor?.features || []
  const byname = new Map<string, any>()
  for (const f of declared) { byname.set(String(f.name), f) }

  for (const name of Object.keys(merged).sort()) {
    const spec = byname.get(name)
    if (null == spec) {
      faults.push({
        code: 'station_feature_unknown',
        feature: name,
        message: 'the SDK has no feature "' + name + '"; it declares [' +
          Array.from(byname.keys()).sort().join(', ') + ']',
      })
      continue
    }

    const entry = merged[name]
    if (!ismap(entry)) { continue }
    const defaults = ismap(spec.options) ? spec.options : {}
    const typed = ismap(spec.optspec) ? spec.optspec : {}

    for (const key of Object.keys(entry).sort()) {
      if (-1 !== RESERVED_KEYS.indexOf(key)) { continue }

      if (!owns(defaults, key) && !owns(typed, key)) {
        // A feature the SDK does not close is $OPEN in its own option
        // spec, so refusing the key would be stricter than the SDK.
        if (true !== spec.strict) { continue }
        faults.push({
          code: 'station_feature_option',
          feature: name,
          key,
          message: 'feature "' + name + '" declares no option "' + key +
            '"; it declares [' + declaredkeys(defaults, typed).join(', ') + ']',
        })
        continue
      }

      // sdkgen widens every declared option to admit null, and a null
      // default constrains nothing.
      if (null == entry[key]) { continue }

      // The type outranks the default: sdkgen's option spec does too.
      const want = owns(typed, key) ? speckinds(typed[key])
        : null == defaults[key] ? null : [kindof(defaults[key])]
      const got = kindof(entry[key])
      if (null != want && -1 === want.indexOf(got)) {
        faults.push({
          code: 'station_feature_option',
          feature: name,
          key,
          message: 'feature "' + name + '" option "' + key + '" expects ' +
            want.join(' or ') + ', but found ' + got + ': ' +
            JSON.stringify(entry[key]),
        })
      }
    }
  }

  return faults
}

function owns(map: any, key: string): boolean {
  return Object.prototype.hasOwnProperty.call(map, key)
}

function declaredkeys(defaults: any, typed: any): string[] {
  return Array.from(new Set([...Object.keys(defaults), ...Object.keys(typed)]))
    .sort()
}

const TOKEN_KIND: { [token: string]: string } = {
  MAP: 'map', LIST: 'list', ARRAY: 'list', STRING: 'string',
  NUMBER: 'number', INTEGER: 'number', DECIMAL: 'number',
  BOOLEAN: 'boolean', FUNCTION: 'function', NULL: 'null', NIL: 'null',
}

const TOKEN_RE = /^`\$([A-Z]+)`$/

/** The kinds an `optspec` type admits, or null when it admits any. */
function speckinds(spec: any): string[] | null {
  if ('string' === typeof spec) {
    const token = TOKEN_RE.exec(spec)
    if (null == token) { return [kindof(spec)] }
    const kind = TOKEN_KIND[token[1]]
    return null == kind ? null : [kind]
  }

  // A value has one kind, so the alternatives bound it only when at least
  // one of them has to admit it.
  if (Array.isArray(spec) && '`$NOF`' === spec[0]) {
    if (leastof(spec[1]) < 1) { return null }
    const kinds: string[] = []
    for (const alt of spec.slice(2)) {
      const some = speckinds(alt)
      if (null == some) { return null }
      for (const k of some) { if (-1 === kinds.indexOf(k)) { kinds.push(k) } }
    }
    return kinds
  }

  if (Array.isArray(spec) && '`$EXACT`' === spec[0]) {
    const kinds: string[] = []
    for (const v of spec.slice(1)) {
      const k = kindof(v)
      if (-1 === kinds.indexOf(k)) { kinds.push(k) }
    }
    return kinds
  }

  return [kindof(spec)]
}

/** Compose the resolved order into the ARRAY FORM the constructor takes.
 * The resolver runs outermost first; the array is init order, innermost
 * first, because each wrapper wraps what the earlier ones left. */
export function composefeatures(ordered: Ordered[]): any[] {
  return ordered.map((o) => {
    const entry = ismap(o.entry) ? o.entry : {}
    const out: any = { name: o.name, active: true }
    for (const k of Object.keys(entry)) {
      if (-1 !== RESERVED_KEYS.indexOf(k)) { continue }
      out[k] = entry[k]
    }
    return out
  }).reverse()
}

/** sdkgen's ordered list form of `options.feature`, or a map, as a map. */
export function featuremap(feature: any): { [name: string]: any } {
  if (!Array.isArray(feature)) { return ismap(feature) ? feature : {} }
  const out: { [name: string]: any } = {}
  for (const f of feature) {
    if (ismap(f) && 'string' === typeof f.name) {
      const { name, ...entry } = f
      out[name] = entry
    }
  }
  return out
}

/** The fewest alternatives a `$NOF` count requires to admit a value. */
function leastof(count: any): number {
  if ('number' === typeof count) { return count }
  return null != count && 'number' === typeof count.min ? count.min : 0
}

function kindof(v: any): string {
  if (null === v || undefined === v) { return 'null' }
  if (Array.isArray(v)) { return 'list' }
  if ('number' === typeof v) { return 'number' }
  if ('object' === typeof v) { return 'map' }
  return typeof v
}

function ismap(v: any): boolean {
  return null != v && 'object' === typeof v && !Array.isArray(v)
}
