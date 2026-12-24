import { Sekreto, SekretoError, envkey } from '@voxgig/sekreto'
import { allplugins } from '@voxgig/sekreto/plugins'

import { StationError } from './error'
import { Place } from './types'

// The secret broker (design §5): sekreto resolves, station places. The
// broker holds resolved values privately - they never enter options,
// events, or captures; the SDK sees only the placeholder.

export function placeholderFor(slug: string): string {
  return '[station:' + slug + ']'
}

/** A Basic credential's one value: the Base64 of the first, a colon and the second. */
export function basicComposite(first: string, second: string): string {
  return Buffer.from(first + ':' + second, 'utf8').toString('base64')
}

const UNRESERVED = /^[A-Za-z0-9\-._~]$/
const HEXPAIR = /^[0-9A-Fa-f]{2}$/

// Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX.
export function encodeQueryValue(value: string): string {
  let out = ''
  for (const byte of Buffer.from(value, 'utf8')) {
    const ch = String.fromCharCode(byte)
    out += byte < 0x80 && UNRESERVED.test(ch)
      ? ch
      : '%' + byte.toString(16).toUpperCase().padStart(2, '0')
  }
  return out
}

function matchAt(text: string, at: number, end: number, placeholder: string): number {
  let i = at
  for (const ch of placeholder) {
    if (i < end && text[i] === ch) { i++; continue }
    const hex = text.substring(i + 1, i + 3)
    if (i + 3 <= end && '%' === text[i] && HEXPAIR.test(hex) &&
      parseInt(hex, 16) === ch.charCodeAt(0)) {
      i += 3
      continue
    }
    return -1
  }
  return i - at
}

// The placeholder becomes the value in header values and in the URL query,
// where an SDK percent-encodes it (any hex case) and the value is encoded in
// turn. The path and fragment are never touched; the headers are a copy.
export function substitute(url: string, headers: Record<string, any> | null | undefined,
  placeholder: string, value: string): { url: string, headers: Record<string, any> } {
  const out: Record<string, any> = { ...(headers || {}) }
  if ('' === placeholder) { return { url, headers: out } }

  for (const h of Object.keys(out)) {
    const v = out[h]
    if ('string' === typeof v && v.includes(placeholder)) {
      out[h] = v.split(placeholder).join(value)
    }
  }

  const q = url.indexOf('?')
  const hash = url.indexOf('#')
  if (-1 === q || (-1 !== hash && hash < q)) { return { url, headers: out } }
  const end = -1 === hash ? url.length : hash
  const encoded = encodeQueryValue(value)
  let query = ''
  for (let i = q + 1; i < end;) {
    const n = matchAt(url, i, end, placeholder)
    if (0 < n) {
      query += encoded
      i += n
    }
    else {
      query += url[i]
      i++
    }
  }
  return { url: url.substring(0, q + 1) + query + url.substring(end), headers: out }
}

/** Whether the placeholder is where `substitute` would find it. */
export function holds(url: string, headers: Record<string, any> | null | undefined,
  placeholder: string): boolean {
  if ('' === placeholder) { return false }
  for (const v of Object.values(headers || {})) {
    if ('string' === typeof v && v.includes(placeholder)) { return true }
  }
  const q = url.indexOf('?')
  const hash = url.indexOf('#')
  if (-1 === q || (-1 !== hash && hash < q)) { return false }
  const end = -1 === hash ? url.length : hash
  for (let i = q + 1; i < end; i++) {
    if (0 < matchAt(url, i, end, placeholder)) { return true }
  }
  return false
}

/** The placeholder where the SDK placed no credential, by the proxy's
 * rules (`fillCredential`): a request that holds one keeps what it holds.
 * The headers are a copy. */
export function fill(place: Place | false | null | undefined, placeholder: string, url: string,
  defurl: string | undefined, headers: Record<string, any> | null | undefined):
  { url: string, defurl?: string, headers: Record<string, any> } {
  const out: Record<string, any> = { ...(headers || {}) }
  const filled = { url, headers: out, ...(undefined === defurl ? {} : { defurl }) }
  if (null == place || false === place || holds(url, out, placeholder) ||
    ('string' === typeof defurl && holds(defurl, null, placeholder))) {
    return filled
  }

  if ('query' === place.in) {
    filled.url = fillQuery(url, place.name, placeholder)
    if ('string' === typeof defurl) { filled.defurl = fillQuery(defurl, place.name, placeholder) }
    return filled
  }

  if ('cookie' === place.in) {
    const pair = place.name + '=' + placeholder
    const at = Object.keys(out).find((h) => 'cookie' === h.toLowerCase())
    if (null == at) { out.cookie = pair; return filled }
    const jar = 'string' === typeof out[at] ? out[at] : ''
    if (jar.split(';').some((c: string) => c.trim().split('=')[0] === place.name)) { return filled }
    out[at] = '' === jar ? pair : jar + '; ' + pair
    return filled
  }

  const name = place.name.toLowerCase()
  const same = Object.keys(out).filter((h) => name === h.toLowerCase())
  if (same.some((h) => 'string' === typeof out[h] && '' !== out[h])) { return filled }
  for (const h of same) { delete out[h] }
  out[name] = '' === place.prefix ? placeholder : place.prefix + ' ' + placeholder
  return filled
}

// A URL holding a parameter of that name, as a form decoder reads it, keeps it.
function fillQuery(url: string, name: string, placeholder: string): string {
  const hash = url.indexOf('#')
  const end = -1 === hash ? url.length : hash
  const q = url.substring(0, end).indexOf('?')
  if (-1 !== q) {
    for (const pair of url.substring(q + 1, end).split('&')) {
      const cut = pair.indexOf('=')
      if (name === formDecode(-1 === cut ? pair : pair.substring(0, cut))) { return url }
    }
  }
  const sep = -1 === q ? '?' : q === end - 1 ? '' : '&'
  return url.substring(0, end) + sep + encodeQueryValue(name) + '=' +
    encodeQueryValue(placeholder) + url.substring(end)
}

// A key with a malformed escape names no parameter, as Go's ParseQuery skips it.
function formDecode(text: string): string | null {
  try {
    return decodeURIComponent(text.replace(/\+/g, ' '))
  }
  catch (_e) {
    return null
  }
}

// Every form of every value is matched against the original text and the
// union of the matches redacted, so no replacement can hide another form.
function redactValues(text: string, values: string[]): string {
  const forms = new Set<string>()
  for (const value of values) {
    if ('' !== value) {
      forms.add(value)
      forms.add(encodeQueryValue(value))
    }
  }
  const reach = (at: number): number => {
    let end = at
    for (const form of forms) {
      if (at + form.length > end && text.startsWith(form, at)) { end = at + form.length }
    }
    return end
  }

  let out = ''
  for (let i = 0; i < text.length;) {
    let stop = reach(i)
    if (stop === i) {
      out += text[i++]
      continue
    }
    for (let j = i + 1; j < stop; j++) {
      stop = Math.max(stop, reach(j))
    }
    out += '[redacted]'
    i = stop
  }
  return out
}

// ES private fields: no serialiser or inspector reaches a held value.
export class SecretBroker {
  #sekreto: Sekreto
  // Resident credentials construction took out, by instance and position (design §3.6).
  #overrides = new Map<string, string[]>()
  #cache = new Map<string, string>()
  #refreshes = 0
  // Every value this broker ever held, for the exact-value scrub.
  #held: string[] = []
  #envprefixes: string[]

  constructor(providers: any[]) {
    // The broker's cache is the only one, so refresh() reaches a lookup in flight.
    this.#sekreto = new Sekreto({ plugins: allplugins, providers, cache: false })
    this.#envprefixes = (providers || []).filter((p) => 'env' === p?.kind).map((p) => p.prefix ?? '')
  }

  hoist(slug: string, value: string, index = 0): void {
    const held = this.#overrides.get(slug) ?? []
    held[index] = value
    this.#overrides.set(slug, held)
    this.hold(value)
  }

  hoisted(slug: string, index = 0): boolean {
    return null != this.#overrides.get(slug)?.[index]
  }

  /** A value the scrub keeps out of events and errors, never placed. */
  hold(value: string): void {
    if ('string' === typeof value && '' !== value && !this.#held.includes(value)) {
      this.#held.push(value)
    }
  }

  async value(slug: string, name: string, index = 0): Promise<string> {
    const override = this.#overrides.get(slug)?.[index]
    if (null != override) { return override }

    const cached = this.#cache.get(name)
    if (null != cached) { return cached }

    const refreshes = this.#refreshes
    let value: string
    try {
      value = await this.#sekreto.get(name)
    }
    catch (e: any) {
      if (e instanceof SekretoError && e.message.includes('unknown secret')) {
        throw new StationError('station_secret_no_value',
          'no store had "' + name + '" for plugin "' + slug + '"')
      }
      throw new StationError('station_secret_error', String(e?.message || e))
    }

    if (refreshes === this.#refreshes) { this.#cache.set(name, value) }
    this.hold(value)
    return value
  }

  // sekreto's redact runs second; run first, it could split an encoded form.
  scrub(text: string): string {
    const raw = 'string' === typeof text ? text : ''
    return this.#sekreto.redact(redactValues(raw, this.#held))
  }

  sources(): string[] {
    return this.#sekreto.sources()
  }

  envkeys(name: string): string[] {
    return this.#envprefixes.map((prefix) => envkey(name, prefix))
  }

  // The first store, in resolution order, that has the name. A store that
  // cannot answer ends the walk, as it ends a lookup (design §5.2), so a
  // weaker store is never reported in its place.
  async answering(slug: string, name: string):
    Promise<{ store?: string, hoisted?: boolean, error?: string }> {
    if (this.hoisted(slug)) { return { hoisted: true } }
    try {
      for (const store of this.#sekreto.stores()) {
        if (await this.#sekreto.hasin(store, name)) { return { store } }
      }
      return {}
    }
    catch (e: any) {
      return { error: String(e?.message || e) }
    }
  }

  // Drop caches so the next resolve asks the stores again (rotation
  // support rides on sekreto's refresh, design §5.3).
  refresh(): void {
    if ('function' === typeof (this.#sekreto as any).refresh) {
      ;(this.#sekreto as any).refresh()
    }
    this.#refreshes++
    this.#cache.clear()
  }
}
