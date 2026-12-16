// The library's half of the wire (design §8, docs/design/station-attach.md):
// discovery, the proof-of-token handshake, one session per instance, event
// batches, and the /v1/forward envelope.
//
// A port of typescript/src/attach.ts, which is canonical.

const Crypto = require('node:crypto')
const Fs = require('node:fs')
const Http = require('node:http')
const Https = require('node:https')
const Os = require('node:os')
const Path = require('node:path')
const { Readable } = require('node:stream')

const { isKnownCode } = require('./error')
const { encodeQueryValue, substitute } = require('./secrets')

const PROTOCOL = '1'
const DEFAULT_URL = 'http://127.0.0.1:8299'
const PROBE_TIMEOUT = 1000
const ATTACH_WAIT = 3000
const CALL_TIMEOUT = 5000
// The proxy's own upstream timeout is 30s; a relayed body may run past this.
const FORWARD_TIMEOUT = 35000
// The proxy holds a long-poll for 25s by default.
const POLL_TIMEOUT = 35000
const FLUSH_DELAY = 250
const QUEUE_MAX = 1000
const CLOSE_WAIT = 1000
const BACKOFF_MIN = 1000
const BACKOFF_MAX = 30000

function tokenPath() {
  return Path.join(Os.homedir(), '.voxgig', 'station', 'token')
}

function proof(token, nonce) {
  return Crypto.createHmac('sha256', token).update(nonce).digest('hex')
}

/** The `app` a registration names: the nearest package.json's `name` up
 * from the application root, within its repository, else the main
 * script's file name. */
function appName(root, main = process.argv[1]) {
  for (let dir = Path.resolve(root); ; dir = Path.dirname(dir)) {
    const name = packageName(Path.join(dir, 'package.json'))
    if (null != name) { return name }
    if (Fs.existsSync(Path.join(dir, '.git')) || Path.dirname(dir) === dir) { break }
  }
  return Path.basename(main ?? '')
}

// The decisions below are pure, so the corpus's `degrade`, `envelope` and
// `redact` sections run them as they are.

// §8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.
function discover(proxy, env) {
  if ('auto' !== proxy && 'require' !== proxy) { return proxy }
  return null != env && '' !== env ? env : DEFAULT_URL
}

// station-attach.md §1: where the link starts, before any probe answers.
function opening(proxy, env, token) {
  if ('off' === proxy) { return { link: 'off' } }
  const url = discover(proxy, env)
  if (null == httpBase(url)) {
    return { link: 'solo', url, cause: 'not found: "' + url + '" is not an http(s) URL' }
  }
  return token ? { link: 'probing', url } : { link: 'solo', url, cause: 'not found' }
}

// station-attach.md §1: the probe carries a nonce for the proof, and no token.
function probeRequest(token, nonce) {
  const path = '/v1/health?nonce=' + nonce
  return { method: 'GET', path, headers: wireHeaders(token, path, {}) }
}

// station-attach.md §1: the link after the probe's answer, or after none.
function verdict(token, nonce, health) {
  if (null == health) { return { link: 'solo', cause: 'not found' } }
  if (401 === health.status || 403 === health.status) {
    return { link: 'solo', cause: 'auth failed' }
  }
  if ('station_protocol' === wireError(health.body)?.code) {
    return { link: 'solo', cause: 'protocol ' + PROTOCOL + ' not accepted' }
  }
  const got = health.proof ?? ''
  if (!/^[0-9a-f]{64}$/.test(got) ||
    !Crypto.timingSafeEqual(Buffer.from(got), Buffer.from(proof(token, nonce)))) {
    return { link: 'solo', cause: 'proof-of-token failed' }
  }
  return { link: 'attached' }
}

// station-attach.md §1 and §4: how one operation goes, by the link's state.
function route(proxy, link, rung, live) {
  if ('attached' === link) { return { then: live ? 'forward' : 'direct' } }
  if ('require' !== proxy && !(live && 'R2' === rung)) { return { then: 'direct' } }
  return 'probing' === link ? { then: 'wait' } : { raise: 'station_no_proxy' }
}

// station-attach.md §7: an operation the envelope cannot carry.
function aside(proxy, rung) {
  return strict(proxy, rung) ? { raise: 'station_no_proxy' } : { then: 'direct', warn: true }
}

// station-attach.md §5 and §6: what is left to do after a forward that did not answer.
function after(proxy, rung, attempt, outcome) {
  const strictly = strict(proxy, rung)
  if ('lost' in outcome) {
    return strictly
      ? { detach: true, raise: 'station_no_proxy' }
      : { detach: true, then: outcome.lost.delivered ? 'transport' : 'direct' }
  }
  const code = outcome.refused
  if (0 === attempt && ('station_no_session' === code || 'station_grant_expired' === code)) {
    return { then: 'renew' }
  }
  if ('station_upstream' === code) { return { then: 'transport' } }
  if (isKnownCode(code)) { return { raise: code } }
  if ('station_forward_invalid' === code || 'station_register_invalid' === code) {
    return { raise: 'station_protocol' }
  }
  return strictly ? { detach: true, raise: 'station_no_proxy' } : { detach: true, then: 'direct' }
}

// station-attach.md §6: under auto, a link that never attached is not probed again.
function reprobes(proxy, ever) {
  return ever || 'require' === proxy
}

// The reprobe backoff of station-attach.md §6.
function nextBackoff(wait) {
  return Math.min(wait * 2, BACKOFF_MAX)
}

// station-attach.md §4 and §7: an attached operation's headers, and what
// Station-Redact and Station-Credential carry.
function placed(rung, url, headers, placeholder, value, carries) {
  const urls = carried(carries, 'url')
  if ('R1' === rung) {
    const sent = substitute(url, headers, placeholder, value)
    const query = sent.url !== url
    if (query && !urls) { return { gap: 'url' } }
    const names = redactNames(Object.keys(sent.headers).filter((h) => sent.headers[h] !== headers[h]))
    return query
      ? { headers: sent.headers, redact: names, credential: value }
      : { headers: sent.headers, redact: names }
  }
  if ('R2' === rung && !urls && substitute(url, null, placeholder, '\u0000').url !== url) {
    return { gap: 'url' }
  }
  return { headers: { ...headers }, redact: [] }
}

// station-attach.md §4: protocol 1's envelope, or null for a body it cannot carry.
function envelopeOf(url, method, headers, body, carries) {
  const sent = envelopeBody(body, carried(carries, 'body'))
  if (null == sent) { return null }
  return {
    url,
    method: String(method || 'GET').toUpperCase(),
    headers: envelopeHeaders(headers),
    body: sent,
  }
}

// station-attach.md §2: does the binding say the proxy carries this?
function carried(carries, what) {
  return Array.isArray(carries) && carries.includes(what)
}

// station-attach.md §4: the headers one POST /v1/forward adds.
function forwardHeaders(session, instance, corr, grant, redact, credential) {
  const headers = {
    'station-session': session,
    'station-plugin': instance,
    'content-type': 'application/json',
  }
  if (null != corr && '' !== corr) { headers['station-corr'] = corr }
  if (null != grant) { headers['station-grant'] = grant }
  const names = redactNames(redact ?? [])
  if (0 < names.length) { headers['station-redact'] = names.join(', ') }
  if (null != credential) { headers['station-credential'] = encodeQueryValue(credential) }
  return headers
}

// §8.1: every call names the protocol, and every call but the probe carries the token.
function wireHeaders(token, path, headers) {
  const all = { ...headers, 'station-protocol': PROTOCOL }
  if (!path.startsWith('/v1/health')) { all.authorization = 'Bearer ' + token }
  return all
}

// station-attach.md §4 and §5: the proxy's answer to a forward, from its raw headers.
function answerOf(raw, body) {
  const statusText = header(raw, 'station-status')
  if (null == statusText) {
    const err = wireError(body)
    return null == err ? { lost: { delivered: true } } : { refused: err.code, message: err.message }
  }
  const status = /^[0-9]+$/.test(statusText) ? parseInt(statusText, 10) : NaN
  if (!(200 <= status && status <= 599)) {
    return { refused: 'station_upstream', message: 'upstream status ' + statusText + ' cannot be carried' }
  }
  const headers = []
  for (let i = 0; i + 1 < raw.length; i += 2) {
    const name = raw[i].toLowerCase()
    if (name.startsWith('station-up-')) {
      headers.push([name.substring('station-up-'.length), raw[i + 1]])
    }
  }
  return { response: { status, headers, empty: 204 === status || 205 === status || 304 === status } }
}

// R2 and `require` never send around the proxy.
function strict(proxy, rung) {
  return 'require' === proxy || 'R2' === rung
}

function httpBase(url) {
  try {
    const base = new URL(url)
    return 'http:' === base.protocol || 'https:' === base.protocol ? base : null
  }
  catch (_e) {
    return null
  }
}

// The proxy reads the names case-insensitively; one spelling and order keeps ports alike.
function redactNames(names) {
  return Array.from(new Set(names.map((n) => n.toLowerCase()))).sort()
}

// Text travels as a JSON string, and so do bytes that are UTF-8, byte order
// mark included; other bytes only as base64.
function envelopeBody(body, bytesCarried) {
  if (null == body) { return '' }
  if ('string' === typeof body) { return body }
  if (body instanceof URLSearchParams) { return body.toString() }
  if (body instanceof ArrayBuffer || ArrayBuffer.isView(body)) {
    const bytes = body instanceof ArrayBuffer
      ? new Uint8Array(body)
      : new Uint8Array(body.buffer, body.byteOffset, body.byteLength)
    try {
      return new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes)
    }
    catch (_e) {
      return bytesCarried ? { base64: Buffer.from(bytes).toString('base64') } : null
    }
  }
  return null
}

// The proxy's client negotiates compression itself and hands back plain bytes.
function envelopeHeaders(headers) {
  const out = {}
  for (const k of Object.keys(headers)) {
    const v = headers[k]
    if (null == v || 'accept-encoding' === k.toLowerCase()) { continue }
    out[k] = Array.isArray(v) ? v.map(String) : String(v)
  }
  return out
}

function packageName(file) {
  try {
    const name = JSON.parse(Fs.readFileSync(file, 'utf8'))?.name
    return 'string' === typeof name && '' !== name ? name : null
  }
  catch (_e) {
    return null
  }
}

function readToken() {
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

class ProxyLink {
  constructor(proxy, warn, app = '') {
    this.state = 'probing'
    this.cause = ''
    this.warn = warn
    this.app = app
    this.probing = null
    this.everAttached = false
    this.nextProbe = 0
    this.backoff = BACKOFF_MIN

    this.known = new Map()
    this.sessions = new Map()
    this.registering = new Map()

    this.queue = []
    this.queueRef = []
    this.drops = 0
    this.flushing = null
    this.closing = false
    this.flushTimer = null
    this.beatTimer = null
    this.beatEvery = 0

    this.mode = 'require' === proxy ? 'require' : 'auto'
    this.token = readToken()
    const open = opening(proxy, process.env.VOXGIG_STATION_URL, null != this.token)
    this.url = 'off' === open.link ? '' : open.url
    this.base = httpBase(this.url)

    if ('off' === open.link) {
      this.state = 'closed'
    }
    else if ('solo' === open.link) {
      this.solo(open.cause)
    }
    else {
      this.probing = this.probe()
    }
  }

  // The state `route` reads; a probe that outlived its wait counts as failed once settled.
  linkState(settled = false) {
    if ('closed' === this.state) { return 'solo' }
    return settled && 'probing' === this.state ? 'solo' : this.state
  }

  isAttached() {
    return 'attached' === this.state
  }

  // Attached within the wait? A probe that already failed answers at once.
  async attached(wait) {
    this.maybeReprobe()
    if ('attached' === this.state) { return true }
    if (null == this.probing) { return false }
    return race(this.probing, wait, false)
  }

  // An instance to register once attached; registering starts now if it is.
  bind(ref, descriptor, instance = ref) {
    this.known.set(ref, { descriptor, instance })
    if ('attached' === this.state) { void this.session(ref) }
  }

  // A lost proxy is probed again, with backoff, without making anyone wait.
  poke() {
    this.maybeReprobe()
  }

  async session(ref, wait = ATTACH_WAIT) {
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

  // A fresh session and grant (§3.4: a grant renews only by re-registering).
  async renew(ref) {
    const old = this.sessions.get(ref)
    this.sessions.delete(ref)
    if (null != old) {
      old.poll?.abort()
      void this.end(old.id)
    }
    return this.session(ref)
  }

  ageing(s) {
    const ttl = s.binding.grantTtlSeconds
    return null != ttl && 0 < ttl && Date.now() - s.at > ttl * 1000 * 2 / 3
  }

  async forward(s, corr, env, extra) {
    let res
    let body = null
    try {
      res = await this.request('POST', '/v1/forward',
        forwardHeaders(s.id, s.instance, corr, extra.grant, extra.redact, extra.credential),
        JSON.stringify(env), FORWARD_TIMEOUT, extra.signal, relayed)
      if (!relayed(res)) { body = await collect(res) }
    }
    catch (e) {
      // The caller's own signal says nothing about the proxy.
      if (true === extra.signal?.aborted) { return { aborted: extra.signal.reason } }
      return { lost: { delivered: !UNDELIVERED.has(e?.code) }, message: describe(e) }
    }

    const answer = answerOf(res.rawHeaders, body)
    if ('lost' in answer) {
      return { ...answer, message: 'proxy answered ' + res.statusCode + ' without an upstream status' }
    }
    if ('refused' in answer) {
      res.resume()
      return answer
    }

    const { status, headers, empty } = answer.response
    const out = new Headers()
    for (const [name, value] of headers) {
      try { out.append(name, value) } catch (_e) { }
    }
    if (empty) { res.resume() }
    const stream = empty ? null : Readable.toWeb(res)
    return { response: new Response(stream, { status, headers: out }), status }
  }

  // Lost after attaching (§14): solo now, and probe again with backoff.
  lose(cause) {
    if ('attached' !== this.state) { return }
    for (const s of this.sessions.values()) { s.poll?.abort() }
    this.sessions.clear()
    this.registering.clear()
    this.solo(cause)
  }

  queueEvent(ev, ref) {
    if ('closed' === this.state) { return }
    if ('solo' === this.state && !reprobes(this.mode, this.everAttached)) { return }
    let line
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

  status() {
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

  async close() {
    if ('closed' === this.state) { return }
    const was = this.state
    this.closing = true
    this.stopTimers()
    for (const s of this.sessions.values()) { s.poll?.abort() }
    if ('attached' === was) {
      const work = (async () => {
        await this.flush()
        // A registration still in flight ends its own session.
        await Promise.all([
          ...Array.from(this.sessions.values()).map((s) => this.end(s.id)),
          ...Array.from(this.registering.values()),
        ])
      })()
      await race(work.then(() => true), CLOSE_WAIT, false)
    }
    this.state = 'closed'
    this.sessions.clear()
  }

  solo(cause) {
    this.state = 'solo'
    this.cause = cause
    this.stopTimers()
    if (reprobes(this.mode, this.everAttached)) {
      this.nextProbe = Date.now() + this.backoff
      this.backoff = nextBackoff(this.backoff)
    }
    this.warn(cause)
  }

  maybeReprobe() {
    if ('solo' !== this.state || null == this.base) { return }
    if (!reprobes(this.mode, this.everAttached)) { return }
    if (Date.now() < this.nextProbe) { return }
    // A proxy started since the last probe may have written the token, or a new one.
    this.token = readToken()
    if (null == this.token) {
      this.failed('not found')
      return
    }
    this.state = 'probing'
    this.probing = this.probe()
  }

  // Nothing the far end sends may reject this: nobody awaits it under auto.
  probe() {
    return this.probeOnce().catch((e) => this.failed('not found: ' + describe(e)))
  }

  async probeOnce() {
    const nonce = Crypto.randomBytes(32).toString('hex')
    const ask = probeRequest(this.token, nonce)
    let res
    let body
    try {
      res = await this.request(ask.method, ask.path, ask.headers, null, PROBE_TIMEOUT)
      body = await collect(res)
    }
    catch (e) {
      const none = verdict(this.token, nonce, null)
      return this.failed(UNDELIVERED.has(e?.code) ? none.cause : none.cause + ': ' + describe(e))
    }
    const answer = verdict(this.token, nonce, {
      status: res.statusCode ?? 0,
      proof: header(res.rawHeaders, 'station-proof'),
      body: body.toString('utf8'),
    })
    if ('solo' === answer.link) { return this.failed(answer.cause) }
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

  failed(cause) {
    if ('closed' !== this.state) { this.solo(cause) }
    return false
  }

  async register(ref) {
    if ('attached' !== this.state) {
      if (null == this.probing || !(await this.probing)) { return null }
    }
    const known = this.known.get(ref)
    if (null == known) { return null }
    const body = JSON.stringify({
      descriptor: known.descriptor,
      process: { pid: process.pid, lang: 'javascript', app: this.app },
      instance: known.instance,
    })
    let res
    let text
    try {
      res = await this.request('POST', '/v1/register', { 'content-type': 'application/json' },
        body, CALL_TIMEOUT)
      text = (await collect(res)).toString('utf8')
    }
    catch (e) {
      this.lose('lost: ' + describe(e))
      return null
    }
    let parsed = null
    try { parsed = JSON.parse(text) } catch (_e) { }
    if (200 !== res.statusCode || 'string' !== typeof parsed?.session) {
      const err = wireError(text)
      this.lose('register refused: ' + (err?.code ?? 'status ' + res.statusCode))
      return null
    }
    const s = {
      id: parsed.session, ref, instance: known.instance, binding: parsed.binding || {}, at: Date.now(),
    }
    if ('attached' !== this.state || this.closing) {
      if ('attached' === this.state) { await this.postOwn(ref, s.id) }
      await this.end(s.id)
      return null
    }
    this.sessions.set(ref, s)
    this.startBeat()
    this.scheduleFlush()
    this.follow(s)
    return s
  }

  // Held open while the session lives: a version that moves registers the
  // instance again, and a poll that fails waits for the next heartbeat.
  follow(s) {
    const version = s.binding.version
    if (this.closing || 'attached' !== this.state || null != s.poll || 'number' !== typeof version ||
      s !== this.sessions.get(s.ref)) {
      return
    }
    const poll = new AbortController()
    s.poll = poll
    void (async () => {
      let moved
      try {
        const res = await this.request('GET',
          '/v1/policy/' + encodeURIComponent(s.instance) + '?version=' + version, {}, null,
          POLL_TIMEOUT, poll.signal, undefined, true)
        const text = (await collect(res)).toString('utf8')
        const answered = 200 === res.statusCode ? JSON.parse(text)?.version : null
        if ('number' !== typeof answered) { return }
        moved = answered !== version
      }
      catch (_e) {
        return
      }
      finally {
        if (poll === s.poll) { s.poll = undefined }
      }
      if (this.closing || s !== this.sessions.get(s.ref)) { return }
      if (moved) { void this.renew(s.ref) } else { this.follow(s) }
    })()
  }

  async end(id) {
    try {
      const res = await this.request('DELETE', '/v1/session', { 'station-session': id }, null, CLOSE_WAIT)
      res.resume()
    }
    catch (_e) { }
  }

  // The events that waited for this instance's session, which a close ends at once.
  async postOwn(ref, id) {
    const lines = []
    const keep = []
    const keepRef = []
    for (let i = 0; i < this.queue.length; i++) {
      if (ref === this.queueRef[i]) {
        lines.push(this.queue[i])
      }
      else {
        keep.push(this.queue[i])
        keepRef.push(this.queueRef[i])
      }
    }
    this.queue = keep
    this.queueRef = keepRef
    if (0 < lines.length) { await this.post(id, lines) }
  }

  scheduleFlush() {
    if (this.closing || null != this.flushTimer || 'attached' !== this.state || 0 === this.queue.length) {
      return
    }
    this.flushTimer = setTimeout(() => {
      this.flushTimer = null
      void this.flush()
    }, FLUSH_DELAY)
    this.flushTimer.unref()
  }

  async flush() {
    // What was queued behind a batch in flight goes once that batch settles.
    while (null != this.flushing) { await this.flushing }
    this.flushing = this.sendQueued().finally(() => { this.flushing = null })
    return this.flushing
  }

  async sendQueued() {
    if ('attached' !== this.state || 0 === this.sessions.size) { return }
    const any = this.sessions.values().next().value
    const batches = new Map()
    const keep = []
    const keepRef = []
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

  async post(id, lines) {
    try {
      const res = await this.request('POST', '/v1/events', {
        'station-session': id, 'content-type': 'application/x-ndjson',
      }, 0 === lines.length ? '' : lines.join('\n') + '\n', CALL_TIMEOUT)
      res.resume()
      if (404 === res.statusCode) {
        for (const [ref, s] of this.sessions) {
          if (s.id === id) {
            this.sessions.delete(ref)
            s.poll?.abort()
            void this.session(ref)
          }
        }
      }
      if (200 !== res.statusCode) { this.drops += lines.length }
    }
    catch (_e) {
      this.drops += lines.length
    }
  }

  // Every third of the shortest session TTL, so none lapses while idle.
  startBeat() {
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
      for (const s of this.sessions.values()) { this.follow(s) }
      void (async () => {
        await this.flush()
        await Promise.all(Array.from(this.sessions.values()).map((s) => this.post(s.id, [])))
      })()
    }, every)
    this.beatTimer.unref()
  }

  stopTimers() {
    if (null != this.flushTimer) { clearTimeout(this.flushTimer); this.flushTimer = null }
    if (null != this.beatTimer) { clearInterval(this.beatTimer); this.beatTimer = null }
  }

  request(method, path, headers, body, timeout, signal, streams = () => false, background = false) {
    const base = this.base
    const lib = 'https:' === base.protocol ? Https : Http
    const all = wireHeaders(this.token, path, headers)
    const data = null == body ? null : Buffer.from(body, 'utf8')
    if (null != data) { all['content-length'] = data.length }
    const prefix = base.pathname.replace(/\/+$/, '')
    return new Promise((resolve, reject) => {
      let got = null
      const req = lib.request({
        protocol: base.protocol,
        // Node takes an IPv6 literal without its brackets.
        hostname: base.hostname.replace(/^\[(.*)\]$/, '$1'),
        port: base.port || undefined,
        method,
        path: prefix + path,
        headers: all,
        signal,
      }, (res) => {
        got = res
        // A streamed body may outlast the deadline; a buffered one may not.
        if (streams(res)) { clearTimeout(timer) } else { res.once('close', () => clearTimeout(timer)) }
        resolve(res)
      })
      const timer = setTimeout(() => (got ?? req).destroy(new DOMException('timed out', 'TimeoutError')),
        timeout)
      // Holds no program open.
      if (background) {
        timer.unref()
        req.on('socket', (sock) => sock.unref())
      }
      req.on('error', (e) => { clearTimeout(timer); reject(e) })
      req.end(data ?? undefined)
    })
  }
}

function race(work, wait, otherwise) {
  return new Promise((resolve) => {
    const timer = setTimeout(() => resolve(otherwise), wait)
    timer.unref()
    work.then((v) => { clearTimeout(timer); resolve(v) },
      () => { clearTimeout(timer); resolve(otherwise) })
  })
}

function header(raw, name) {
  for (let i = 0; i + 1 < raw.length; i += 2) {
    if (raw[i].toLowerCase() === name) { return raw[i + 1] }
  }
  return null
}

// Only the proxy's own answers are read whole; a relayed one streams to the SDK.
function relayed(res) {
  return null != header(res.rawHeaders, 'station-status')
}

function collect(res) {
  return new Promise((resolve, reject) => {
    const parts = []
    res.on('data', (c) => parts.push(c))
    res.on('end', () => resolve(Buffer.concat(parts)))
    res.on('error', reject)
    res.on('close', () => reject(new Error('answer cut short')))
  })
}

function wireError(body) {
  if (null == body) { return null }
  try {
    const parsed = JSON.parse(body.toString())
    const e = parsed?.error
    if ('string' === typeof e?.code) {
      return { code: e.code, message: 'string' === typeof e.message ? e.message : '' }
    }
  }
  catch (_e) { }
  return null
}

function describe(e) {
  if ('AbortError' === e?.name || 'TimeoutError' === e?.name) { return 'timed out' }
  return null != e?.code ? String(e.code) : String(e?.message ?? e)
}

module.exports = {
  ATTACH_WAIT,
  BACKOFF_MAX,
  BACKOFF_MIN,
  CALL_TIMEOUT,
  CLOSE_WAIT,
  DEFAULT_URL,
  FLUSH_DELAY,
  FORWARD_TIMEOUT,
  POLL_TIMEOUT,
  PROBE_TIMEOUT,
  PROTOCOL,
  QUEUE_MAX,
  ProxyLink,
  after,
  answerOf,
  appName,
  aside,
  carried,
  discover,
  envelopeOf,
  forwardHeaders,
  nextBackoff,
  opening,
  placed,
  probeRequest,
  proof,
  reprobes,
  route,
  tokenPath,
  verdict,
  wireHeaders,
}
