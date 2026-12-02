
import Crypto from 'node:crypto'
import Fs from 'node:fs'
import Http from 'node:http'
import Https from 'node:https'
import Os from 'node:os'
import Path from 'node:path'
import { Readable } from 'node:stream'

// The library's half of the wire (design §8, docs/design/station-attach.md):
// discovery, the proof-of-token handshake, one session per instance, event
// batches, and the /v1/forward envelope.

export const PROTOCOL = '1'
export const DEFAULT_URL = 'http://127.0.0.1:8299'
export const PROBE_TIMEOUT = 1000
export const ATTACH_WAIT = 3000
export const CALL_TIMEOUT = 5000
// The proxy's own upstream timeout is 30s; this bounds the headers only.
export const FORWARD_TIMEOUT = 35000
export const FLUSH_DELAY = 250
export const QUEUE_MAX = 1000
export const CLOSE_WAIT = 1000
export const BACKOFF_MIN = 1000
export const BACKOFF_MAX = 30000

export type ProxyBinding = {
  state: string
  capture?: string
  resolve?: string
  ttlSeconds?: number
  hosts?: string[]
  secret?: string
  grant?: string
  grantTtlSeconds?: number
}

export type ProxySession = {
  id: string
  ref: string
  // The declared instance the proxy's own config names; a create() clone
  // runs under another ref (§6.1).
  instance: string
  binding: ProxyBinding
  at: number
}

export type Envelope = {
  url: string
  method: string
  headers: Record<string, string | string[]>
  body: string
}

export type ForwardOutcome =
  | { kind: 'response', res: Response, status: number, bytes: number }
  | { kind: 'refused', code: string, message: string }
  | { kind: 'lost', delivered: boolean, message: string }

type Answer = {
  status: number
  raw: string[]
  body: Buffer
}

export function tokenPath(): string {
  return Path.join(Os.homedir(), '.voxgig', 'station', 'token')
}

export function proof(token: string, nonce: string): string {
  return Crypto.createHmac('sha256', token).update(nonce).digest('hex')
}

/** §8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback. */
export function discover(proxy: string): string {
  if ('auto' !== proxy && 'require' !== proxy) { return proxy }
  const env = process.env.VOXGIG_STATION_URL
  return null != env && '' !== env ? env : DEFAULT_URL
}

function readToken(): string | null {
  try {
    const text = Fs.readFileSync(tokenPath(), 'utf8').trim()
    return '' === text ? null : text
  }
  catch (_e) {
    return null
  }
}

// Refused before a byte left the process, so a direct send cannot repeat it.
const UNDELIVERED = new Set(['ECONNREFUSED', 'ENOTFOUND', 'EHOSTUNREACH', 'ENETUNREACH', 'EADDRNOTAVAIL'])

export class ProxyLink {
  state: 'probing' | 'attached' | 'solo' | 'closed' = 'probing'
  cause = ''
  readonly url: string
  private base: URL | null = null
  private token: string | null
  private probing: Promise<boolean> | null = null
  private everAttached = false
  private nextProbe = 0
  private backoff = BACKOFF_MIN

  private known = new Map<string, { descriptor: any, instance: string }>()
  private sessions = new Map<string, ProxySession>()
  private registering = new Map<string, Promise<ProxySession | null>>()

  private queue: string[] = []
  private queueRef: (string | undefined)[] = []
  private drops = 0
  private flushing: Promise<void> | null = null
  private flushTimer: NodeJS.Timeout | null = null
  private beatTimer: NodeJS.Timeout | null = null
  private beatEvery = 0

  constructor(
    private mode: 'auto' | 'require',
    url: string,
    private warn: (cause: string) => void,
  ) {
    this.url = url
    this.token = readToken()
    try { this.base = new URL(url) } catch (_e) { this.base = null }

    if (null == this.base || ('http:' !== this.base.protocol && 'https:' !== this.base.protocol)) {
      this.solo('not found: "' + url + '" is not an http(s) URL', false)
    }
    else if (null == this.token) {
      this.solo('not found', false)
    }
    else {
      this.probing = this.probe()
    }
  }

  isAttached(): boolean {
    return 'attached' === this.state
  }

  /** Attached within the wait? A probe that already failed answers at once. */
  async attached(wait: number): Promise<boolean> {
    this.maybeReprobe()
    if ('attached' === this.state) { return true }
    if (null == this.probing) { return false }
    return race(this.probing, wait, false)
  }

  /** An instance to register once attached; registering starts now if it is. */
  bind(ref: string, descriptor: any, instance = ref): void {
    this.known.set(ref, { descriptor, instance })
    if ('attached' === this.state) { void this.session(ref) }
  }

  /** A lost proxy is probed again, with backoff, without making anyone wait. */
  poke(): void {
    this.maybeReprobe()
  }

  async session(ref: string, wait = ATTACH_WAIT): Promise<ProxySession | null> {
    const have = this.sessions.get(ref)
    if (null != have) { return have }
    let pending = this.registering.get(ref)
    if (null == pending) {
      pending = this.register(ref)
      this.registering.set(ref, pending)
      void pending.then(() => this.registering.delete(ref))
    }
    return race(pending, wait, null)
  }

  /** A fresh session and grant (§3.4: a grant renews only by re-registering). */
  async renew(ref: string): Promise<ProxySession | null> {
    const old = this.sessions.get(ref)
    this.sessions.delete(ref)
    if (null != old) { void this.end(old.id) }
    return this.session(ref)
  }

  ageing(s: ProxySession): boolean {
    const ttl = s.binding.grantTtlSeconds
    return null != ttl && 0 < ttl && Date.now() - s.at > ttl * 1000 * 2 / 3
  }

  async forward(s: ProxySession, corr: string | undefined, env: Envelope,
    extra: { grant?: string, redact?: string[], signal?: AbortSignal }): Promise<ForwardOutcome> {
    const headers: Record<string, string> = {
      'Station-Session': s.id,
      'Station-Plugin': s.instance,
      'Content-Type': 'application/json',
    }
    if (null != corr && '' !== corr) { headers['Station-Corr'] = corr }
    if (null != extra.grant) { headers['Station-Grant'] = extra.grant }
    if (null != extra.redact && 0 < extra.redact.length) {
      headers['Station-Redact'] = extra.redact.join(', ')
    }

    let res: Http.IncomingMessage
    try {
      res = await this.request('POST', '/v1/forward', headers, JSON.stringify(env),
        FORWARD_TIMEOUT, extra.signal)
    }
    catch (e: any) {
      return { kind: 'lost', delivered: !UNDELIVERED.has(e?.code), message: describe(e) }
    }

    const statusText = header(res.rawHeaders, 'station-status')
    if (null == statusText) {
      const body = await collect(res)
      const err = wireError(body)
      if (null == err) {
        return { kind: 'lost', delivered: true, message: 'proxy answered ' + res.statusCode + ' without an upstream status' }
      }
      return { kind: 'refused', code: err.code, message: err.message }
    }

    const status = parseInt(statusText, 10)
    const out = new Headers()
    const raw = res.rawHeaders
    let bytes = 0
    for (let i = 0; i + 1 < raw.length; i += 2) {
      const name = raw[i].toLowerCase()
      if (!name.startsWith('station-up-')) { continue }
      const upname = name.substring('station-up-'.length)
      try { out.append(upname, raw[i + 1]) } catch (_e) { }
      if ('content-length' === upname) { bytes = parseInt(raw[i + 1], 10) || 0 }
    }

    if (!(200 <= status && status <= 599)) {
      res.resume()
      return { kind: 'refused', code: 'station_upstream', message: 'upstream status ' + statusText + ' cannot be carried' }
    }
    const empty = 204 === status || 205 === status || 304 === status
    if (empty) { res.resume() }
    const body: any = empty ? null : Readable.toWeb(res)
    return { kind: 'response', res: new Response(body, { status, headers: out }), status, bytes }
  }

  /** Lost after attaching (§14): solo now, and probe again with backoff. */
  lose(cause: string): void {
    if ('attached' !== this.state) { return }
    this.sessions.clear()
    this.registering.clear()
    this.solo(cause, true)
  }

  queueEvent(ev: any, ref: string | undefined): void {
    if ('closed' === this.state) { return }
    if ('solo' === this.state && !this.everAttached && 'require' !== this.mode) { return }
    let line: string
    try { line = JSON.stringify(ev) } catch (_e) { return }
    this.queue.push(line)
    this.queueRef.push(ref)
    while (this.queue.length > QUEUE_MAX) {
      this.queue.shift()
      this.queueRef.shift()
      this.drops++
    }
    this.scheduleFlush()
  }

  status(): any {
    return {
      url: this.url,
      state: this.state,
      ...('' === this.cause ? {} : { cause: this.cause }),
      sessions: Array.from(this.sessions.values()).map((s) => ({
        instance: s.ref, state: s.binding.state, resolve: s.binding.resolve ?? 'library',
      })).sort((a, b) => a.instance < b.instance ? -1 : a.instance > b.instance ? 1 : 0),
      events: { queued: this.queue.length, dropped: this.drops },
    }
  }

  async close(): Promise<void> {
    if ('closed' === this.state) { return }
    const was = this.state
    this.stopTimers()
    if ('attached' === was) {
      const work = (async () => {
        await this.flush()
        await Promise.all(Array.from(this.sessions.values()).map((s) => this.end(s.id)))
      })()
      await race(work.then(() => true), CLOSE_WAIT, false)
    }
    this.state = 'closed'
    this.sessions.clear()
  }

  private solo(cause: string, lost: boolean): void {
    this.state = 'solo'
    this.cause = cause
    this.stopTimers()
    if (lost || 'require' === this.mode) {
      this.nextProbe = Date.now() + this.backoff
      this.backoff = Math.min(this.backoff * 2, BACKOFF_MAX)
    }
    this.warn(cause)
  }

  private maybeReprobe(): void {
    if ('solo' !== this.state || null == this.token || null == this.base) { return }
    if (!this.everAttached && 'require' !== this.mode) { return }
    if (Date.now() < this.nextProbe) { return }
    this.state = 'probing'
    this.probing = this.probe()
  }

  // Nothing the far end sends may reject this: nobody awaits it under auto.
  private probe(): Promise<boolean> {
    return this.probeOnce().catch((e) => this.failed('not found: ' + describe(e)))
  }

  private async probeOnce(): Promise<boolean> {
    const nonce = Crypto.randomBytes(32).toString('hex')
    let res: Http.IncomingMessage
    try {
      res = await this.request('GET', '/v1/health?nonce=' + nonce, {}, null, PROBE_TIMEOUT)
    }
    catch (e: any) {
      return this.failed(UNDELIVERED.has(e?.code) ? 'not found' : 'not found: ' + describe(e))
    }
    const body = await collect(res)
    if (401 === res.statusCode || 403 === res.statusCode) {
      return this.failed('auth failed')
    }
    const err = wireError(body)
    if ('station_protocol' === err?.code) {
      return this.failed('protocol ' + PROTOCOL + ' not accepted')
    }
    const got = header(res.rawHeaders, 'station-proof') ?? ''
    const want = proof(this.token!, nonce)
    if (!/^[0-9a-f]{64}$/.test(got) ||
      !Crypto.timingSafeEqual(Buffer.from(got), Buffer.from(want))) {
      return this.failed('proof-of-token failed')
    }
    if ('closed' === this.state) { return false }

    this.state = 'attached'
    this.cause = ''
    this.everAttached = true
    this.backoff = BACKOFF_MIN
    for (const ref of this.known.keys()) { void this.session(ref) }
    this.startBeat()
    this.scheduleFlush()
    return true
  }

  private failed(cause: string): false {
    if ('closed' !== this.state) { this.solo(cause, false) }
    return false
  }

  private async register(ref: string): Promise<ProxySession | null> {
    if ('attached' !== this.state) {
      if (null == this.probing || !(await this.probing)) { return null }
    }
    const known = this.known.get(ref)
    if (null == known) { return null }
    const body = JSON.stringify({
      descriptor: known.descriptor,
      process: { pid: process.pid, lang: 'typescript' },
      instance: known.instance,
    })
    let res: Http.IncomingMessage
    try {
      res = await this.request('POST', '/v1/register', { 'Content-Type': 'application/json' },
        body, CALL_TIMEOUT)
    }
    catch (e: any) {
      this.lose('lost: ' + describe(e))
      return null
    }
    const text = (await collect(res)).toString('utf8')
    let parsed: any = null
    try { parsed = JSON.parse(text) } catch (_e) { }
    if (200 !== res.statusCode || 'string' !== typeof parsed?.session) {
      const err = wireError(Buffer.from(text))
      this.lose('register refused: ' + (err?.code ?? 'status ' + res.statusCode))
      return null
    }
    const s: ProxySession = {
      id: parsed.session, ref, instance: known.instance, binding: parsed.binding || {}, at: Date.now(),
    }
    if ('attached' !== this.state) { return null }
    this.sessions.set(ref, s)
    this.startBeat()
    this.scheduleFlush()
    return s
  }

  private async end(id: string): Promise<void> {
    try {
      const res = await this.request('DELETE', '/v1/session', { 'Station-Session': id }, null, CLOSE_WAIT)
      res.resume()
    }
    catch (_e) { }
  }

  private scheduleFlush(): void {
    if (null != this.flushTimer || 'attached' !== this.state || 0 === this.queue.length) { return }
    this.flushTimer = setTimeout(() => {
      this.flushTimer = null
      void this.flush()
    }, FLUSH_DELAY)
    this.flushTimer.unref()
  }

  private async flush(): Promise<void> {
    if (null != this.flushing) { return this.flushing }
    this.flushing = this.sendQueued().finally(() => { this.flushing = null })
    return this.flushing
  }

  private async sendQueued(): Promise<void> {
    if ('attached' !== this.state || 0 === this.sessions.size) { return }
    const any = this.sessions.values().next().value as ProxySession
    const batches = new Map<string, string[]>()
    const keep: string[] = []
    const keepRef: (string | undefined)[] = []
    for (let i = 0; i < this.queue.length; i++) {
      const ref = this.queueRef[i]
      const s = null == ref ? any : this.sessions.get(ref) ?? (this.known.has(ref) ? null : any)
      if (null == s) {
        keep.push(this.queue[i])
        keepRef.push(ref)
        continue
      }
      const batch = batches.get(s.id) ?? []
      batch.push(this.queue[i])
      batches.set(s.id, batch)
    }
    this.queue = keep
    this.queueRef = keepRef
    await Promise.all(Array.from(batches.entries()).map(([id, lines]) => this.post(id, lines)))
  }

  private async post(id: string, lines: string[]): Promise<void> {
    try {
      const res = await this.request('POST', '/v1/events', {
        'Station-Session': id, 'Content-Type': 'application/x-ndjson',
      }, 0 === lines.length ? '' : lines.join('\n') + '\n', CALL_TIMEOUT)
      res.resume()
      if (404 === res.statusCode) {
        for (const [ref, s] of this.sessions) {
          if (s.id === id) { this.sessions.delete(ref); void this.session(ref) }
        }
      }
      if (200 !== res.statusCode) { this.drops += lines.length }
    }
    catch (_e) {
      this.drops += lines.length
    }
  }

  // Every third of the shortest session TTL, so none lapses while idle.
  private startBeat(): void {
    if ('attached' !== this.state) { return }
    let every = 60000
    for (const s of this.sessions.values()) {
      const ttl = s.binding.ttlSeconds
      if (null != ttl && 0 < ttl) { every = Math.min(every, ttl * 1000 / 3) }
    }
    if (null != this.beatTimer) {
      if (every >= this.beatEvery) { return }
      clearInterval(this.beatTimer)
    }
    this.beatEvery = every
    this.beatTimer = setInterval(() => {
      void (async () => {
        await this.flush()
        await Promise.all(Array.from(this.sessions.values()).map((s) => this.post(s.id, [])))
      })()
    }, every)
    this.beatTimer.unref()
  }

  private stopTimers(): void {
    if (null != this.flushTimer) { clearTimeout(this.flushTimer); this.flushTimer = null }
    if (null != this.beatTimer) { clearInterval(this.beatTimer); this.beatTimer = null }
  }

  private request(method: string, path: string, headers: Record<string, string>,
    body: string | null, timeout: number, signal?: AbortSignal): Promise<Http.IncomingMessage> {
    const base = this.base!
    const lib = 'https:' === base.protocol ? Https : Http
    const all: Record<string, string | number> = {
      ...headers,
      'Station-Protocol': PROTOCOL,
    }
    if (!path.startsWith('/v1/health')) { all.Authorization = 'Bearer ' + this.token }
    const data = null == body ? null : Buffer.from(body, 'utf8')
    if (null != data) { all['Content-Length'] = data.length }
    const prefix = base.pathname.replace(/\/+$/, '')
    // The timeout bounds the wait for headers; a streamed body may run on.
    const ac = new AbortController()
    const timer = setTimeout(() => ac.abort(), timeout)
    return new Promise((resolve, reject) => {
      const req = lib.request({
        protocol: base.protocol,
        hostname: base.hostname,
        port: base.port || undefined,
        method,
        path: prefix + path,
        headers: all,
        signal: null == signal ? ac.signal : AbortSignal.any([ac.signal, signal]),
      }, (res) => { clearTimeout(timer); resolve(res) })
      req.on('error', (e) => { clearTimeout(timer); reject(e) })
      req.end(data ?? undefined)
    })
  }
}

function race<T>(work: Promise<T>, wait: number, otherwise: T): Promise<T> {
  return new Promise((resolve) => {
    const timer = setTimeout(() => resolve(otherwise), wait)
    timer.unref()
    work.then((v) => { clearTimeout(timer); resolve(v) },
      () => { clearTimeout(timer); resolve(otherwise) })
  })
}

function header(raw: string[], name: string): string | null {
  for (let i = 0; i + 1 < raw.length; i += 2) {
    if (raw[i].toLowerCase() === name) { return raw[i + 1] }
  }
  return null
}

function collect(res: Http.IncomingMessage): Promise<Buffer> {
  return new Promise((resolve) => {
    const parts: Buffer[] = []
    res.on('data', (c: Buffer) => parts.push(c))
    res.on('end', () => resolve(Buffer.concat(parts)))
    res.on('error', () => resolve(Buffer.concat(parts)))
  })
}

function wireError(body: Buffer): { code: string, message: string } | null {
  try {
    const parsed = JSON.parse(body.toString('utf8'))
    const e = parsed?.error
    if ('string' === typeof e?.code) {
      return { code: e.code, message: 'string' === typeof e.message ? e.message : '' }
    }
  }
  catch (_e) { }
  return null
}

function describe(e: any): string {
  if ('AbortError' === e?.name || 'TimeoutError' === e?.name) { return 'timed out' }
  return null != e?.code ? String(e.code) : String(e?.message ?? e)
}
