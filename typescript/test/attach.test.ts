
import ChildProcess from 'node:child_process'
import Crypto from 'node:crypto'
import Dns from 'node:dns'
import Fs from 'node:fs'
import Http from 'node:http'
import Os from 'node:os'
import Path from 'node:path'
import { after, afterEach, before, describe, test } from 'node:test'
import { deepStrictEqual, equal, ok, rejects } from 'node:assert'

import { Station } from '../src/Station'
import { featureBinding } from '../src/adapter'
import { placeholderFor } from '../src/secrets'
import { appName } from '../src/attach'
import { provide, resetFactories } from '../src/factory'

// station-attach.md §8: a fake proxy that speaks the wire and records
// what it is sent, so each test can read the wire back.

const TOKEN = 'token-' + Crypto.randomBytes(8).toString('hex')
const VALUE = 'sk_live_attach_1'

type Seen = { method: string, path: string, headers: Record<string, any>, body: string }
type Answer = { status: number, headers?: [string, string][], body?: string }
type FakeOpts = {
  proof?: 'good' | 'none' | 'wrong' | 'latin1'
  binding?: any | ((n: number) => any)
  forward?: (env: any, headers: Record<string, any>, n: number) => Answer
  // Paths answered with headers and a body that never ends.
  stall?: string[]
  // Forwards, counted from 1, never answered at all.
  hold?: number[]
  // The milliseconds to wait before answering a request, given its path,
  // its body and its count on that path from 1. A stop cuts the wait short.
  delay?: (path: string, body: string, n: number) => number
  // A long-poll's answer, given its instance, the version it holds from
  // and its count from 1: nothing holds it until it is cut.
  policy?: (instance: string, version: number, n: number) =>
    Promise<PolicyAnswer> | PolicyAnswer | undefined
  // What goes out for the JSON an answer would have been, given its path.
  raw?: (path: string, text: string) => string
}
type PolicyAnswer = { version: number } | { status: number } | { cut: true }
type Fake = { url: string, seen: Seen[], cut: string[], stop: () => Promise<void> }

function fakeProxy(opts: FakeOpts = {}, port = 0): Promise<Fake> {
  const seen: Seen[] = []
  const cut: string[] = []
  let sessions = 0
  let forwards = 0
  let polls = 0
  const counts = new Map<string, number>()
  const waits = new Set<NodeJS.Timeout>()
  const server = Http.createServer((req, res) => {
    const parts: Buffer[] = []
    req.on('data', (c) => parts.push(c))
    req.on('end', () => {
      const body = Buffer.concat(parts).toString('utf8')
      const url = new URL(req.url || '/', 'http://x')
      seen.push({ method: req.method || '', path: url.pathname, headers: req.headers, body })
      const n = (counts.get(url.pathname) ?? 0) + 1
      counts.set(url.pathname, n)
      const ms = opts.delay?.(url.pathname, body, n) ?? 0
      if (0 < ms) {
        const wait = setTimeout(() => { waits.delete(wait); answer(req, res, url, body) }, ms)
        return waits.add(wait)
      }
      answer(req, res, url, body)
    })
  })
  const answer = (req: Http.IncomingMessage, res: Http.ServerResponse, url: URL, body: string) => {
    const json = (status: number, v: any, extra: [string, string][] = []) => {
      res.writeHead(status, [['Content-Type', 'application/json'], ...extra].flat() as any)
      const text = JSON.stringify(v)
      if (true === opts.stall?.includes(url.pathname)) {
        res.on('close', () => cut.push(url.pathname))
        return res.write(text.slice(0, 4))
      }
      res.end(opts.raw?.(url.pathname, text) ?? text)
    }

    if ('/v1/health' === url.pathname) {
      const nonce = url.searchParams.get('nonce') || ''
      const mode = opts.proof ?? 'good'
      const extra: [string, string][] = 'none' === mode ? []
        : 'latin1' === mode ? [['Station-Proof', '\u00e9'.repeat(64)]]
          : [['Station-Proof', Crypto.createHmac('sha256', 'good' === mode ? TOKEN : 'not-the-token')
            .update(nonce).digest('hex')]]
      return json(200, { ok: true, protocol: 1 }, extra)
    }
    if ('Bearer ' + TOKEN !== req.headers.authorization || '1' !== req.headers['station-protocol']) {
      return json(401, { error: { code: 'station_token_allow', message: 'no' } })
    }
    if ('/v1/register' === url.pathname) {
      sessions++
      const binding = 'function' === typeof opts.binding ? opts.binding(sessions) : opts.binding
      return json(200, {
        session: 's' + sessions,
        binding: binding ?? { state: 'approved', resolve: 'library', ttlSeconds: 300 },
      })
    }
    if ('/v1/events' === url.pathname) {
      return json(200, { accepted: body.split('\n').filter((l) => '' !== l).length })
    }
    if ('/v1/session' === url.pathname) {
      return json(200, { ok: true, removed: true })
    }
    if (url.pathname.startsWith('/v1/policy/')) {
      const instance = decodeURIComponent(url.pathname.slice('/v1/policy/'.length))
      const a = opts.policy?.(instance, Number(url.searchParams.get('version')), ++polls)
      res.on('close', () => { if (!res.writableEnded) { cut.push(url.pathname) } })
      if (null == a) { return }
      return void Promise.resolve(a).then((v) => {
        if (res.destroyed) { return }
        if ('cut' in v) { return void res.socket?.destroy() }
        if ('status' in v) { return json(v.status, { error: { code: 'station_no_route', message: 'no' } }) }
        json(200, { ref: instance, version: v.version, state: 'approved' })
      })
    }
    if ('/v1/forward' === url.pathname) {
      forwards++
      if (true === opts.hold?.includes(forwards)) { return }
      const env = JSON.parse(body)
      const a = null != opts.forward ? opts.forward(env, req.headers, forwards) : {
        status: 200,
        headers: [['Station-Status', '201'], ['Station-Up-Content-Type', 'application/json'],
          ['Station-Up-X-Rep', 'a'], ['Station-Up-X-Rep', 'b']] as [string, string][],
        body: JSON.stringify({ echo: env.url }),
      }
      res.writeHead(a.status, (a.headers ?? []).flat() as any)
      return res.end(a.body ?? '')
    }
    json(404, { error: { code: 'station_no_route', message: url.pathname } })
  }
  return new Promise((resolve) => {
    server.listen(port, '127.0.0.1', () => {
      const port = (server.address() as any).port
      resolve({
        url: 'http://127.0.0.1:' + port,
        seen,
        cut,
        stop: () => new Promise((done) => {
          for (const wait of waits) { clearTimeout(wait) }
          waits.clear()
          server.closeAllConnections()
          server.close(() => done())
        }),
      })
    })
  })
}

// Constructed with the placeholder station's construction plants.
function liveClient(slug: string, inner: any) {
  const client: any = { _features: [{ name: 'station' }], _mode: 'live' }
  const ctx: any = {
    client,
    utility: { fetcher: inner },
    options: { apikey: placeholderFor(slug), feature: {} },
    config: {
      main: { slug, name: slug, version: '1.0.0' },
      options: { auth: { prefix: 'Bearer ' }, server: {} },
      entity: {},
    },
  }
  return { client, ctx }
}

function bound(st: Station, slug: string, inner?: any) {
  const direct: any[] = []
  const { client, ctx } = liveClient(slug, inner ?? (async (_f: any, url: string, def: any) => {
    direct.push({ url, def })
    return new Response('direct', { status: 200 })
  }))
  featureBinding(ctx, { station: st })
  const send = (url: string, def: any = {}) => ctx.utility.fetcher(
    { client, station$: { corr: 'c1' } }, url,
    { method: 'GET', ...def, headers: { authorization: 'Bearer ' + ctx.options.apikey, ...(def.headers || {}) } })
  return { ctx, send, direct }
}

async function until(check: () => boolean, ms = 3000): Promise<void> {
  const end = Date.now() + ms
  while (!check()) {
    if (Date.now() > end) { throw new Error('condition not met in ' + ms + 'ms') }
    await new Promise((r) => setTimeout(r, 10))
  }
}

// The paths of the http events posted to /v1/events, in the order posted.
function postedPaths(fake: Fake): string[] {
  return fake.seen.filter((s) => '/v1/events' === s.path)
    .flatMap((s) => s.body.split('\n').filter((l) => '' !== l).map((l) => JSON.parse(l)))
    .filter((e) => 'http' === e.kind).map((e) => e.http.path)
}

function warns(st: Station): string[] {
  return st.events().filter((e) => 'station' === e.kind).map((e: any) => e.meta?.warn)
}

let home = ''
const saved = { home: process.env.HOME, url: process.env.VOXGIG_STATION_URL }

function withToken(token: string | null): void {
  home = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'station-attach-'))
  if (null != token) {
    Fs.mkdirSync(Path.join(home, '.voxgig', 'station'), { recursive: true, mode: 0o700 })
    Fs.writeFileSync(Path.join(home, '.voxgig', 'station', 'token'), token + '\n', { mode: 0o600 })
  }
  process.env.HOME = home
}

describe('attach', () => {
  before(() => { process.env.ACME_APIKEY = VALUE })
  after(() => {
    delete process.env.ACME_APIKEY
    process.env.HOME = saved.home
    if (null == saved.url) { delete process.env.VOXGIG_STATION_URL } else { process.env.VOXGIG_STATION_URL = saved.url }
  })
  afterEach(() => {
    if ('' !== home) { Fs.rmSync(home, { recursive: true, force: true }); home = '' }
  })

  test('a proxy that proves the token carries the operation as an envelope', async () => {
    withToken(TOKEN)
    const app = Path.join(home, 'app')
    Fs.mkdirSync(app)
    Fs.writeFileSync(Path.join(app, 'package.json'), '{"name":"attach-app"}')
    const fake = await fakeProxy()
    try {
      const st = new Station({ config: null, proxy: fake.url, folder: app })
      await until(() => 'attached' === st.status().mode)
      const { send, direct } = bound(st, 'acme')
      const res = await send('http://api.test/notes?q=1')

      equal(res.status, 201)
      equal(res.headers.get('x-rep'), 'a, b')
      equal(res.headers.get('content-type'), 'application/json')
      deepStrictEqual(await res.json(), { echo: 'http://api.test/notes?q=1' })
      equal(direct.length, 0, 'nothing went direct')

      const reg = fake.seen.find((s) => '/v1/register' === s.path)!
      const body = JSON.parse(reg.body)
      equal(body.instance, 'acme')
      equal(body.process.lang, 'typescript')
      equal(body.process.app, 'attach-app')
      equal(body.descriptor.slug, 'acme')

      const fwd = fake.seen.find((s) => '/v1/forward' === s.path)!
      equal(fwd.headers['station-session'], 's1')
      equal(fwd.headers['station-plugin'], 'acme')
      equal(fwd.headers['station-corr'], 'c1')
      equal(fwd.headers['station-redact'], 'authorization')
      equal(fwd.headers['station-grant'], undefined)
      const env = JSON.parse(fwd.body)
      deepStrictEqual(env, {
        url: 'http://api.test/notes?q=1', method: 'GET',
        headers: { authorization: 'Bearer ' + VALUE }, body: '',
      })

      const http = st.events().find((e) => 'http' === e.kind) as any
      equal(http.http.status, 201)
      ok(!JSON.stringify(st.events()).includes(VALUE), 'no event carries the value')

      await st.close()
      const ended = fake.seen.filter((s) => '/v1/session' === s.path)
      deepStrictEqual(ended.map((s) => [s.method, s.headers['station-session']]), [['DELETE', 's1']])
      const lines = fake.seen.filter((s) => '/v1/events' === s.path)
        .flatMap((s) => s.body.split('\n').filter((l) => '' !== l).map((l) => JSON.parse(l)))
      ok(lines.some((e) => 'http' === e.kind && 'acme' === e.plugin), 'the events reached the proxy')
      ok(!fake.seen.some((s) => s.path.startsWith('/v1/policy/')), 'a binding without a version starts no poll')
      ok(!fake.seen.some((s) => s.body.includes(VALUE) && '/v1/forward' !== s.path),
        'only the envelope carries the value, and Station-Redact names it')
    }
    finally { await fake.stop() }
  })

  test('without a token file the library is solo at once, warning at construction', async () => {
    withToken(null)
    const st = new Station({ config: null })
    deepStrictEqual(warns(st), ['proxy absent (not found); running solo'])
    equal(st.status().mode, 'solo')
    equal(st.status().proxy.state, 'solo')
    await st.close()
  })

  for (const [proof, cause] of [['wrong', 'proof-of-token failed'], ['none', 'proof-of-token failed']] as const) {
    test('a proxy that cannot prove the token reads as absence (' + proof + ' proof)', async () => {
      withToken(TOKEN)
      const fake = await fakeProxy({ proof })
      try {
        const st = new Station({ config: null, proxy: fake.url })
        await until(() => 'solo' === st.status().proxy.state)
        deepStrictEqual(warns(st), ['proxy absent (' + cause + '); running solo'])
        const { send, direct } = bound(st, 'acme')
        const res = await send('http://api.test/x')
        equal(await res.text(), 'direct')
        equal(direct.length, 1)
        equal(direct[0].def.headers.authorization, 'Bearer ' + VALUE)
        ok(!fake.seen.some((s) => '/v1/health' !== s.path), 'nothing but the probe reached it')
        await st.close()
      }
      finally { await fake.stop() }
    })
  }

  test('require fails each operation with station_no_proxy, naming the cause', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy()
    const url = fake.url
    await fake.stop()
    process.env.VOXGIG_STATION_URL = url
    const st = new Station({ config: null, proxy: 'require' })
    const { send, direct } = bound(st, 'acme')
    const out = await send('http://api.test/x')
    equal(out.code, 'station_no_proxy')
    ok(out.message.includes('(not found)'), out.message)
    equal(direct.length, 0, 'no request leaves the process unproxied')
    await st.close()
    delete process.env.VOXGIG_STATION_URL
  })

  test('require waits for the probe, then sends through the proxy', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy()
    try {
      process.env.VOXGIG_STATION_URL = fake.url
      const st = new Station({ config: null, proxy: 'require' })
      const { send, direct } = bound(st, 'acme')
      const res = await send('http://api.test/x')
      equal(res.status, 201)
      equal(direct.length, 0)
      await st.close()
    }
    finally {
      delete process.env.VOXGIG_STATION_URL
      await fake.stop()
    }
  })

  test('R2 never resolves in process: the placeholder rides with the grant', async () => {
    withToken(TOKEN)
    delete process.env.ACME_APIKEY
    const fake = await fakeProxy({
      binding: { state: 'approved', resolve: 'proxy', ttlSeconds: 300, grant: 'g1', grantTtlSeconds: 900 },
    })
    try {
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' } } } } },
        proxy: fake.url,
      })
      const { send } = bound(st, 'acme')
      const res = await send('http://api.test/x')
      equal(res.status, 201)
      const fwd = fake.seen.find((s) => '/v1/forward' === s.path)!
      equal(fwd.headers['station-grant'], 'g1')
      equal(fwd.headers['station-redact'], undefined)
      equal(JSON.parse(fwd.body).headers.authorization, 'Bearer [station:acme]')
      equal(st.plugins()[0].rung, 'R2')
      const [row] = await st.secrets()
      ok(row.placement.startsWith('proxy (R2)'), row.placement)
      equal(row.resolution, 'resolved by the proxy')
      await st.close()
    }
    finally {
      process.env.ACME_APIKEY = VALUE
      await fake.stop()
    }
  })

  test('R2 without a proxy fails closed, and never falls back to the chain', async () => {
    withToken(null)
    const st = new Station({
      config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' } } } } },
    })
    const { send, direct } = bound(st, 'acme')
    const out = await send('http://api.test/x')
    equal(out.code, 'station_no_proxy')
    ok(out.message.includes('resolve: proxy'), out.message)
    equal(direct.length, 0)
    await st.close()
  })

  test('R2 pending approval at the proxy fails closed, naming the approval', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ binding: { state: 'pending', resolve: 'library', ttlSeconds: 300 } })
    try {
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' } } } } },
        proxy: fake.url,
      })
      const { send } = bound(st, 'acme')
      const out = await send('http://api.test/x')
      equal(out.code, 'station_no_proxy')
      ok(out.message.includes('voxgig-station approve acme'), out.message)
      ok(!fake.seen.some((s) => '/v1/forward' === s.path))
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('the proxy\'s refusals map onto the catalog', async () => {
    withToken(TOKEN)
    const answers: Record<string, Answer> = {
      host: { status: 403, body: JSON.stringify({ error: { code: 'station_host_allow', message: 'egress denied' } }) },
      invalid: { status: 400, body: JSON.stringify({ error: { code: 'station_forward_invalid', message: 'bad envelope' } }) },
      upstream: { status: 502, body: JSON.stringify({ error: { code: 'station_upstream', message: 'upstream request failed: refused' } }) },
    }
    let next = 'host'
    const fake = await fakeProxy({ forward: () => answers[next] })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send } = bound(st, 'acme')

      const host = await send('http://api.test/x')
      equal(host.code, 'station_host_allow')
      equal(host.message, 'station_host_allow: egress denied')

      next = 'invalid'
      const invalid = await send('http://api.test/x')
      equal(invalid.code, 'station_protocol')

      next = 'upstream'
      let thrown: any = null
      try { await send('http://api.test/x') } catch (e) { thrown = e }
      ok(thrown instanceof Error && !(thrown as any).code, String(thrown))
      ok(thrown.message.includes('upstream request failed'))
      equal(st.status().mode, 'attached', 'a refusal is not a lost proxy')
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('an expired grant re-registers once, and the operation goes through', async () => {
    withToken(TOKEN)
    const polled: string[] = []
    const fake = await fakeProxy({
      binding: { state: 'approved', resolve: 'proxy', ttlSeconds: 300, grant: 'g', grantTtlSeconds: 900, version: 1 },
      policy: (instance) => { polled.push(instance); return undefined },
      forward: (_env, _h, n) => 1 === n
        ? { status: 403, body: JSON.stringify({ error: { code: 'station_grant_expired', message: 'expired' } }) }
        : { status: 200, headers: [['Station-Status', '200']], body: 'ok' },
    })
    try {
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' } } } } },
        proxy: fake.url,
      })
      const { send } = bound(st, 'acme')
      const res = await send('http://api.test/x')
      equal(await res.text(), 'ok')
      const fwd = fake.seen.filter((s) => '/v1/forward' === s.path)
      deepStrictEqual(fwd.map((s) => s.headers['station-session']), ['s1', 's2'])
      ok(fake.seen.some((s) => 'DELETE' === s.method && 's1' === s.headers['station-session']),
        'the old session is ended')
      await until(() => 2 === polled.length && 1 === fake.cut.length)
      deepStrictEqual(fake.cut, ['/v1/policy/acme'], 'and its poll, while the new one holds')
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a lost proxy degrades R1 to direct when the envelope never arrived', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy()
    const st = new Station({ config: null, proxy: fake.url })
    await until(() => 'attached' === st.status().mode)
    const { send, direct } = bound(st, 'acme')
    await until(() => 0 < st.status().proxy.sessions.length)
    await fake.stop()

    const res = await send('http://api.test/x')
    equal(await res.text(), 'direct')
    equal(direct.length, 1)
    equal(st.status().mode, 'solo')
    ok(warns(st).some((w) => /^proxy absent \(lost: ECONNREFUSED\)/.test(w)), warns(st).join(' | '))
    await st.close()
  })

  test('a credential in the URL goes directly, with one warning (gap 1)', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy()
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send, ctx, direct } = bound(st, 'acme')
      const url = 'http://api.test/x?key=' + encodeURIComponent(ctx.options.apikey)
      await send(url)
      await send(url)
      equal(direct.length, 2)
      ok(!fake.seen.some((s) => '/v1/forward' === s.path), 'the proxy never saw it')
      equal(warns(st).filter((w) => w?.includes('goes in the URL')).length, 1)
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('an R2 placeholder in the URL fails closed, naming the gap', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({
      binding: { state: 'approved', resolve: 'proxy', ttlSeconds: 300, grant: 'g1', grantTtlSeconds: 900 },
    })
    try {
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' } } } } },
        proxy: fake.url,
      })
      const { send, ctx, direct } = bound(st, 'acme')
      const out = await send('http://api.test/x?key=' + encodeURIComponent(ctx.options.apikey))
      equal(out.code, 'station_no_proxy')
      ok(out.message.includes('goes in the URL'), out.message)
      equal(direct.length, 0)
      ok(!fake.seen.some((s) => '/v1/forward' === s.path))
      await st.close()
    }
    finally { await fake.stop() }
  })

  const CARRIES = { state: 'approved', resolve: 'library', ttlSeconds: 300, carries: ['body', 'url'] }

  test('a credential in the URL rides as Station-Credential to a proxy that carries url', async () => {
    withToken(TOKEN)
    const value = 'sk live/1&é'
    process.env.ACME_APIKEY = value
    const fake = await fakeProxy({ binding: CARRIES })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send, ctx, direct } = bound(st, 'acme')
      const url = 'http://api.test/x?key=' + encodeURIComponent(ctx.options.apikey) + '&q=1'
      const res = await send(url)
      equal(res.status, 201)
      equal(direct.length, 0, 'nothing went direct')

      const fwd = fake.seen.find((s) => '/v1/forward' === s.path)!
      equal(fwd.headers['station-credential'], 'sk%20live%2F1%26%C3%A9')
      equal(fwd.headers['station-redact'], 'authorization')
      const env = JSON.parse(fwd.body)
      equal(env.url, url, 'the envelope keeps the placeholder')
      equal(env.headers.authorization, 'Bearer ' + value)
      deepStrictEqual(warns(st).filter((w) => w?.includes('goes in the URL')), [])
      ok(!JSON.stringify(st.events()).includes('sk%20live'), 'no event carries the value')
      await st.close()
    }
    finally {
      process.env.ACME_APIKEY = VALUE
      await fake.stop()
    }
  })

  test('an R2 placeholder in the URL goes to a proxy that carries url, for it to place', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ binding: { ...CARRIES, resolve: 'proxy', grant: 'g1', grantTtlSeconds: 900 } })
    try {
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' } } } } },
        proxy: fake.url,
      })
      const { send, ctx, direct } = bound(st, 'acme')
      const url = 'http://api.test/x?key=' + encodeURIComponent(ctx.options.apikey)
      const res = await send(url)
      equal(res.status, 201)
      equal(direct.length, 0)
      const fwd = fake.seen.find((s) => '/v1/forward' === s.path)!
      equal(fwd.headers['station-grant'], 'g1')
      equal(fwd.headers['station-credential'], undefined, 'the library holds no value to send')
      equal(JSON.parse(fwd.body).url, url)
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('bytes go as base64 to a proxy that carries body, and a Blob as its bytes and type', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ binding: CARRIES })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send, direct } = bound(st, 'acme')
      const sent = async (def: any) => {
        const before = fake.seen.length
        equal((await send('http://api.test/up', { method: 'PUT', ...def })).status, 201)
        return JSON.parse(fake.seen.slice(before).find((s) => '/v1/forward' === s.path)!.body)
      }

      const bytes = await sent({ body: new Uint8Array([0, 1, 0xfe, 0xff]),
        headers: { 'content-type': 'application/octet-stream' } })
      deepStrictEqual(bytes.body, { base64: 'AAH+/w==' })
      equal(bytes.headers['content-type'], 'application/octet-stream')

      const blob = await sent({ body: new Blob([new Uint8Array([0xff, 0xfe])], { type: 'image/png' }) })
      deepStrictEqual(blob.body, { base64: '//4=' })
      equal(blob.headers['content-type'], 'image/png', 'fetch would take the Blob\'s type')

      const text = await sent({ body: new Blob(['{"a":1}']) })
      equal(text.body, '{"a":1}', 'bytes that are UTF-8 stay text')
      ok(!Object.keys(text.headers).some((h) => 'content-type' === h.toLowerCase()),
        'a Blob with no type adds none')

      const typed = await sent({ body: new Blob(['x'], { type: 'text/plain' }),
        headers: { 'content-type': 'application/json' } })
      equal(typed.headers['content-type'], 'application/json', 'the request\'s own type wins')

      equal(direct.length, 0)
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('bytes go directly, with one warning, past a proxy that does not carry body (gap 2)', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy()
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send, direct } = bound(st, 'acme')
      const body = new Uint8Array([0xff, 0xfe])
      await send('http://api.test/up', { method: 'PUT', body })
      await send('http://api.test/up', { method: 'PUT', body })
      equal(direct.length, 2)
      equal(direct[0].def.body, body, 'the SDK\'s body goes as it was')
      ok(!fake.seen.some((s) => '/v1/forward' === s.path), 'the proxy never saw it')
      equal(warns(st).filter((w) => w?.includes('is not text')).length, 1)
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a stream is carried by no proxy, and goes directly', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ binding: CARRIES })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send, direct } = bound(st, 'acme')
      const body = new ReadableStream({ start(c) { c.enqueue(new Uint8Array([1])); c.close() } })
      await send('http://api.test/up', { method: 'PUT', body, duplex: 'half' })
      equal(direct.length, 1)
      ok(!fake.seen.some((s) => '/v1/forward' === s.path))
      equal(warns(st).filter((w) => w?.includes('neither text nor bytes')).length, 1)
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('what a forward carries follows the binding a renewal brings', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({
      binding: (n: number) => 1 === n ? CARRIES : { state: 'approved', resolve: 'library', ttlSeconds: 300 },
      forward: () => ({ status: 404, body: JSON.stringify({ error: { code: 'station_no_session', message: 'gone' } }) }),
    })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send, ctx, direct } = bound(st, 'acme')
      await until(() => 0 < st.status().proxy.sessions.length)
      const res = await send('http://api.test/x?key=' + encodeURIComponent(ctx.options.apikey))
      equal(await res.text(), 'direct')
      equal(fake.seen.filter((s) => '/v1/forward' === s.path).length, 1,
        'the renewed proxy does not carry url, so the second attempt never reaches it')
      equal(direct.length, 1)
      equal(direct[0].url, 'http://api.test/x?key=' + VALUE)
      equal(warns(st).filter((w) => w?.includes('goes in the URL')).length, 1)
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a status with no body gets an empty one', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({
      forward: () => ({ status: 200, headers: [['Station-Status', '204']], body: '' }),
    })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send } = bound(st, 'acme')
      const res = await send('http://api.test/x', { method: 'DELETE' })
      equal(res.status, 204)
      equal(res.body, null)
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a raw success with no body reaches the SDK as its fetcher gives one', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({
      forward: (env) => ({ status: 200, headers: [['Station-Status', env.url.split('/').pop()]], body: '' }),
    })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send, direct } = bound(st, 'acme')
      for (const status of [204, 205, 304]) {
        const res = await send('http://api.test/raw/' + status)
        equal(res.status, status)
        equal(res.body, null)
        equal(await res.text(), '')
      }
      const http = st.events().filter((e) => 'http' === e.kind).map((e: any) => [e.http.status, e.http.bytes])
      deepStrictEqual(http, [[204, 0], [205, 0], [304, 0]])
      equal(direct.length, 0, 'nothing went direct')
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('warm() never resolves an R2 secret in process', async () => {
    withToken(null)
    const st = new Station({
      config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' }, 'acme$later': { resolve: 'proxy' } } } } },
    })
    bound(st, 'acme')
    deepStrictEqual(await st.warm(['acme', 'acme$later']), { warmed: [], missed: ['acme', 'acme$later'] },
      'the env store holds ACME_APIKEY, so a local resolution would have warmed it')
    await st.close()
  })

  test('an auto-mode station reattaches once the proxy is back', async () => {
    withToken(TOKEN)
    let fake = await fakeProxy()
    const port = Number(new URL(fake.url).port)
    const st = new Station({ config: null, proxy: fake.url })
    await until(() => 'attached' === st.status().mode)
    const { send, direct } = bound(st, 'acme')
    await until(() => 0 < st.status().proxy.sessions.length)
    await fake.stop()
    await send('http://api.test/x')
    equal(st.status().mode, 'solo')

    fake = await fakeProxy({}, port)
    try {
      await new Promise((r) => setTimeout(r, 1100))
      await send('http://api.test/x')
      await until(() => 'attached' === st.status().mode)
      await until(() => 0 < st.status().proxy.sessions.length)
      const res = await send('http://api.test/x')
      equal(res.status, 201)
      equal(direct.length, 2, 'only the operations before reattaching went direct')
      ok(fake.seen.some((s) => '/v1/forward' === s.path))
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a failed reprobe waits out the next backoff before probing again', async () => {
    withToken(TOKEN)
    let fake = await fakeProxy()
    const port = Number(new URL(fake.url).port)
    const st = new Station({ config: null, proxy: fake.url })
    await until(() => 'attached' === st.status().mode)
    const { send } = bound(st, 'acme')
    await until(() => 0 < st.status().proxy.sessions.length)
    await fake.stop()
    await send('http://api.test/x')
    equal(st.status().mode, 'solo')

    fake = await fakeProxy({ proof: 'wrong' }, port)
    const probes = () => fake.seen.filter((s) => '/v1/health' === s.path).length
    try {
      await new Promise((r) => setTimeout(r, 1100))
      await send('http://api.test/x')
      await until(() => 1 === probes() && 'solo' === st.status().proxy.state)
      for (let i = 0; i < 5; i++) { await send('http://api.test/x') }
      await new Promise((r) => setTimeout(r, 100))
      equal(probes(), 1, 'the next probe waits for the doubled backoff')
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('require reads the token file again before each reprobe', async () => {
    withToken(null)
    const fake = await fakeProxy()
    try {
      process.env.VOXGIG_STATION_URL = fake.url
      const st = new Station({ config: null, proxy: 'require' })
      const { send, direct } = bound(st, 'acme')
      equal((await send('http://api.test/x')).code, 'station_no_proxy')

      Fs.mkdirSync(Path.join(home, '.voxgig', 'station'), { recursive: true, mode: 0o700 })
      Fs.writeFileSync(Path.join(home, '.voxgig', 'station', 'token'), TOKEN + '\n', { mode: 0o600 })
      await new Promise((r) => setTimeout(r, 1100))
      const res = await send('http://api.test/x')
      equal(res.status, 201)
      equal(direct.length, 0)
      await st.close()
    }
    finally {
      delete process.env.VOXGIG_STATION_URL
      await fake.stop()
    }
  })

  test('heartbeats keep an idle session inside a short TTL', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ binding: { state: 'approved', resolve: 'library', ttlSeconds: 0.3 } })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      bound(st, 'acme')
      await until(() => 0 < st.status().proxy.sessions.length)
      await until(() => 2 <= fake.seen.filter((s) =>
        '/v1/events' === s.path && '' === s.body && 's1' === s.headers['station-session']).length, 2000)
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('close sends the events queued behind a batch in flight', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({
      delay: (path, body) => '/v1/events' === path && body.includes('/one') ? 400 : 0,
    })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send } = bound(st, 'acme')
      await (await send('http://api.test/one')).text()
      await until(() => postedPaths(fake).includes('/one'))
      await (await send('http://api.test/two')).text()
      await st.close()
      deepStrictEqual(postedPaths(fake), ['/one', '/two'])
    }
    finally { await fake.stop() }
  })

  test('a session that registers while the link closes is ended', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ delay: (path, _body, n) => '/v1/register' === path && 2 === n ? 200 : 0 })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      bound(st, 'acme')
      await until(() => 1 === st.status().proxy.sessions.length)
      bound(st, 'beta')
      await until(() => 2 === fake.seen.filter((s) => '/v1/register' === s.path).length)
      await st.close()
      const ended = fake.seen.filter((s) => '/v1/session' === s.path)
      deepStrictEqual(ended.map((s) => [s.method, s.headers['station-session']]).sort(),
        [['DELETE', 's1'], ['DELETE', 's2']])
    }
    finally { await fake.stop() }
  })

  test('a registration that settles while the link closes posts its instance\'s events, then ends', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ delay: (path, _body, n) => '/v1/register' === path && 2 === n ? 300 : 0 })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      bound(st, 'acme')
      await until(() => 1 === st.status().proxy.sessions.length)
      bound(st, 'beta')
      await until(() => 2 === fake.seen.filter((s) => '/v1/register' === s.path).length)
      const started = Date.now()
      await st.close()
      ok(Date.now() - started < 1000, 'close took ' + (Date.now() - started) + 'ms')
      const under = (path: string) => fake.seen.findIndex((s) =>
        path === s.path && 's2' === s.headers['station-session'])
      const posted = under('/v1/events')
      ok(-1 < posted, fake.seen.map((s) => s.method + ' ' + s.path).join(' '))
      deepStrictEqual(fake.seen[posted].body.split('\n').filter((l) => '' !== l)
        .map((l) => JSON.parse(l)).map((e) => [e.kind, e.plugin]), [['construct', 'beta']])
      ok(posted < under('/v1/session'))
    }
    finally { await fake.stop() }
  })

  test('an event queued while the link closes starts no flush', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ delay: (path) => '/v1/session' === path ? 600 : 0 })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send } = bound(st, 'acme')
      await until(() => 0 < st.status().proxy.sessions.length)
      const closing = st.close()
      await until(() => fake.seen.some((s) => '/v1/session' === s.path))
      await (await send('http://api.test/late')).text()
      await closing
      ok(!postedPaths(fake).includes('/late'), postedPaths(fake).join(' '))
    }
    finally { await fake.stop() }
  })

  test('a create() clone registers as the instance the proxy declares', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({
      binding: { state: 'approved', resolve: 'proxy', ttlSeconds: 300, grant: 'g1', grantTtlSeconds: 900 },
    })
    const config = {
      main: { slug: 'acme', name: 'acme', version: '1.0.0' },
      options: { auth: { prefix: 'Bearer ' }, server: {} }, entity: {},
    }
    class SDK {
      options: any
      _features = [{ name: 'station' }]
      _mode = 'live'
      ctx: any
      constructor(options: any) {
        this.options = options
        const feature = options?.feature
        const fopts = Array.isArray(feature)
          ? feature.find((f: any) => 'station' === f?.name)
          : feature?.station
        this.ctx = { client: this, utility: { fetcher: async () => new Response('direct') }, options: { feature: {} }, config }
        featureBinding(this.ctx, fopts)
      }
      send(url: string): Promise<any> {
        return this.ctx.utility.fetcher({ client: this }, url,
          { method: 'GET', headers: { authorization: 'Bearer ' + this.ctx.options.apikey } })
      }
    }
    provide('acme', { construct: (o: any) => new SDK(o), config })
    try {
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { 'acme$prod': { resolve: 'proxy' } } } } },
        proxy: fake.url,
      })
      const sdk = st.create('acme$prod')
      const res = await sdk.send('http://api.test/x')
      equal(res.status, 201)
      equal(JSON.parse(fake.seen.find((s) => '/v1/register' === s.path)!.body).instance, 'acme$prod')
      equal(fake.seen.find((s) => '/v1/forward' === s.path)!.headers['station-plugin'], 'acme$prod')
      deepStrictEqual(st.plugins().map((p) => p.name), ['acme$1'])
      await st.close()
    }
    finally {
      resetFactories()
      await fake.stop()
    }
  })

  test('a malformed proof reads as absence and never throws', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ proof: 'latin1' })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'solo' === st.status().proxy.state)
      deepStrictEqual(warns(st), ['proxy absent (proof-of-token failed); running solo'])
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a probe whose answer stalls after its headers fails at its deadline', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ stall: ['/v1/health'] })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'solo' === st.status().proxy.state, 3000)
      deepStrictEqual(warns(st), ['proxy absent (not found: timed out); running solo'])
      await until(() => fake.cut.includes('/v1/health'))
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a registration whose answer stalls detaches at its deadline', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ stall: ['/v1/register'] })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      bound(st, 'acme')
      await until(() => 'solo' === st.status().proxy.state, 7000)
      ok(warns(st).includes('proxy absent (lost: timed out); running solo'), warns(st).join(' | '))
      await until(() => fake.cut.includes('/v1/register'))
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('an IPv6 literal reaches Node without its brackets', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy()
    const real = Http.request
    const hosts: string[] = []
    ;(Http as any).request = (opts: any, cb: any) => {
      hosts.push(opts.hostname)
      return real({ ...opts, hostname: '::1' === opts.hostname ? '127.0.0.1' : opts.hostname }, cb)
    }
    try {
      const st = new Station({ config: null, proxy: 'http://[::1]:' + new URL(fake.url).port })
      await until(() => 'attached' === st.status().mode)
      ok(0 < hosts.length && hosts.every((h) => '::1' === h), hosts.join(' '))
      await st.close()
    }
    finally {
      (Http as any).request = real
      await fake.stop()
    }
  })

  test('a name\'s addresses are tried in turn until one answers', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy()
    const real = Dns.lookup
    // The fake listens on 127.0.0.1 alone, so neither address before it answers.
    const found = [{ address: '::1', family: 6 }, { address: '127.0.0.2', family: 4 },
      { address: '127.0.0.1', family: 4 }]
    ;(Dns as any).lookup = (host: string, opts: any, cb: any) => {
      if ('proxy.example' !== host) { return (real as any)(host, opts, cb) }
      process.nextTick(() => opts.all ? cb(null, found) : cb(null, found[0].address, found[0].family))
    }
    try {
      const st = new Station({ config: null, proxy: 'http://proxy.example:' + new URL(fake.url).port })
      await until(() => 'attached' === st.status().mode)
      await st.close()
    }
    finally {
      (Dns as any).lookup = real
      await fake.stop()
    }
  })

  test('a caller\'s cancellation rejects the operation and leaves the link attached', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({ hold: [1] })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send, direct } = bound(st, 'acme')
      await until(() => 0 < st.status().proxy.sessions.length)
      const ac = new AbortController()
      const reason = new Error('the caller stopped')
      const pending = send('http://api.test/x', { signal: ac.signal })
      await until(() => fake.seen.some((s) => '/v1/forward' === s.path))
      ac.abort(reason)
      await rejects(pending, (e) => e === reason)
      equal(st.status().mode, 'attached')
      equal(st.status().proxy.sessions.length, 1)
      const res = await send('http://api.test/x')
      equal(res.status, 201)
      equal(direct.length, 0, 'nothing went around the proxy')
      ok(!warns(st).some((w) => w.startsWith('proxy absent')), warns(st).join(' | '))
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a form body keeps the content type fetch would give it', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy()
    try {
      const st = new Station({ config: null, proxy: fake.url })
      await until(() => 'attached' === st.status().mode)
      const { send } = bound(st, 'acme')
      await send('http://api.test/form', { method: 'POST', body: new URLSearchParams({ a: '1' }) })
      const env = JSON.parse(fake.seen.find((s) => '/v1/forward' === s.path)!.body)
      equal(env.body, 'a=1')
      equal(env.headers['content-type'], 'application/x-www-form-urlencoded;charset=UTF-8')
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a session polls its policy from the binding\'s version, and registers again once it moves', async () => {
    withToken(TOKEN)
    const polled: [string, number][] = []
    let approve = () => {}
    const approved = new Promise<void>((r) => { approve = r })
    const fake = await fakeProxy({
      binding: (n: number) => ({ state: 1 === n ? 'pending' : 'approved', resolve: 'library', ttlSeconds: 300, version: n }),
      policy: (instance, version, n) => {
        polled.push([instance, version])
        return 1 === n ? approved.then(() => ({ version: 2 })) : undefined
      },
    })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      bound(st, 'acme')
      await until(() => 1 === polled.length)
      deepStrictEqual(st.status().proxy.sessions.map((s: any) => s.state), ['pending'])
      approve()
      await until(() => 2 === polled.length)
      deepStrictEqual(polled, [['acme', 1], ['acme', 2]])
      deepStrictEqual(st.status().proxy.sessions.map((s: any) => s.state), ['approved'])
      ok(fake.seen.some((s) => 'DELETE' === s.method && 's1' === s.headers['station-session']),
        'the session the old policy bound is ended')
      deepStrictEqual(fake.cut, [])
      const started = Date.now()
      await st.close()
      ok(Date.now() - started < 1000, 'close took ' + (Date.now() - started) + 'ms')
      await until(() => 1 === fake.cut.length, 1000)
      deepStrictEqual(fake.cut, ['/v1/policy/acme'], 'close ended the held poll')
    }
    finally { await fake.stop() }
  })

  for (const [how, failed] of [['refused', { status: 500 }], ['cut short', { cut: true }]] as const) {
    test('a poll answered at the same version is held again, and one ' + how + ' waits for the heartbeat', async () => {
      withToken(TOKEN)
      const polled: number[] = []
      const fake = await fakeProxy({
        binding: { state: 'approved', resolve: 'library', ttlSeconds: 300, version: 4 },
        policy: (_instance, version, n) => {
          polled.push(version)
          return 3 > n ? { version } : 3 === n ? failed : undefined
        },
      })
      try {
        const st = new Station({ config: null, proxy: fake.url })
        bound(st, 'acme')
        await until(() => 3 === polled.length)
        await new Promise((r) => setTimeout(r, 400))
        deepStrictEqual(polled, [4, 4, 4], 'nothing polls again before the heartbeat')
        equal(fake.seen.filter((s) => '/v1/register' === s.path).length, 1, 'an unmoved version registers nothing')
        equal(st.status().mode, 'attached', 'a failed poll is not a lost proxy')
        await st.close()
      }
      finally { await fake.stop() }
    })
  }

  // Each is JSON to some library, and to JSON.parse none.
  for (const [what, spoil] of [
    ['NaN', (text: string) => text.slice(0, -1) + ',"x":NaN}'],
    ['a comment', (text: string) => text + '/**/'],
    ['a leading zero', (text: string) => text.slice(0, -1) + ',"x":01}'],
  ] as const) {
    test('a registration with ' + what + ' in it is refused, and a poll\'s answer waits for the heartbeat', async () => {
      withToken(TOKEN)
      const spoils = (at: string) => (path: string, text: string) => path.startsWith(at) ? spoil(text) : text
      const refusing = await fakeProxy({ raw: spoils('/v1/register') })
      const moving = await fakeProxy({
        binding: { state: 'approved', resolve: 'library', ttlSeconds: 300, version: 4 },
        policy: () => ({ version: 5 }), raw: spoils('/v1/policy/'),
      })
      try {
        const st = new Station({ config: null, proxy: refusing.url })
        await until(() => 'attached' === st.status().mode)
        bound(st, 'acme')
        await until(() => 'solo' === st.status().mode)
        deepStrictEqual(warns(st), ['proxy absent (register refused: status 200); running solo'])
        await st.close()

        const polling = new Station({ config: null, proxy: moving.url })
        bound(polling, 'acme')
        await until(() => moving.seen.some((s) => '/v1/policy/acme' === s.path))
        await new Promise((r) => setTimeout(r, 300))
        deepStrictEqual(moving.seen.filter((s) => /register|policy/.test(s.path)).map((s) => s.path),
          ['/v1/register', '/v1/policy/acme'])
        equal(polling.status().mode, 'attached')
        await polling.close()
      }
      finally { await Promise.all([refusing.stop(), moving.stop()]) }
    })
  }

  test('the heartbeat starts a refused poll again', async () => {
    withToken(TOKEN)
    let polls = 0
    const fake = await fakeProxy({
      binding: { state: 'approved', resolve: 'library', ttlSeconds: 0.6, version: 1 },
      policy: () => { polls++; return { status: 500 } },
    })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      bound(st, 'acme')
      await until(() => 3 <= polls, 2000)
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('losing the proxy ends the held poll', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({
      binding: { state: 'approved', resolve: 'library', ttlSeconds: 300, version: 1 },
      policy: () => undefined,
      forward: () => ({ status: 401, body: JSON.stringify({ error: { code: 'station_token_allow', message: 'no' } }) }),
    })
    try {
      const st = new Station({ config: null, proxy: fake.url })
      const { send } = bound(st, 'acme')
      await until(() => fake.seen.some((s) => '/v1/policy/acme' === s.path))
      await send('http://api.test/x')
      equal(st.status().mode, 'solo')
      await until(() => 1 === fake.cut.length, 1000)
      deepStrictEqual(fake.cut, ['/v1/policy/acme'])
      await st.close()
    }
    finally { await fake.stop() }
  })

  test('a held poll keeps no program open', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({
      binding: { state: 'approved', resolve: 'library', ttlSeconds: 300, version: 1 },
      policy: () => undefined,
    })
    // Bound, and kept alive by its stdin alone until the test lets it go.
    const program = `
      const { Station } = require(process.argv[2] + '/Station')
      const { featureBinding } = require(process.argv[2] + '/adapter')
      const client = { _features: [{ name: 'station' }], _mode: 'live' }
      featureBinding({ client, options: { feature: {} }, utility: { fetcher: () => {} },
        config: { main: { slug: 'acme', name: 'acme', version: '1.0.0' },
          options: { auth: { prefix: 'Bearer ' }, server: {} }, entity: {} } },
        { station: new Station({ config: null, proxy: process.argv[1] }) })
      process.stdin.resume()`
    try {
      const child = ChildProcess.spawn(process.execPath, ['-e', program, fake.url, Path.join(__dirname, '..', 'src')],
        { env: { ...process.env, HOME: home }, stdio: ['pipe', 'ignore', 'inherit'] })
      const exited = new Promise<number | null>((r) => child.on('exit', (code) => r(code)))
      try {
        await until(() => fake.seen.some((s) => '/v1/policy/acme' === s.path), 5000)
        child.stdin.end()
        const code = await Promise.race([exited, new Promise((r) => setTimeout(() => r('held'), 3000))])
        equal(code, 0, 'the program ended with its poll held')
      }
      finally { child.kill() }
    }
    finally { await fake.stop() }
  })

  test('an approval given after registering takes effect at the next operation', async () => {
    withToken(TOKEN)
    const fake = await fakeProxy({
      binding: (n: number) => 1 === n
        ? { state: 'pending', resolve: 'library', ttlSeconds: 300 }
        : { state: 'approved', resolve: 'proxy', ttlSeconds: 300, grant: 'g2', grantTtlSeconds: 900 },
    })
    try {
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' } } } } },
        proxy: fake.url,
      })
      const { send } = bound(st, 'acme')
      await until(() => 0 < st.status().proxy.sessions.length)
      const res = await send('http://api.test/x')
      equal(res.status, 201)
      equal(fake.seen.find((s) => '/v1/forward' === s.path)!.headers['station-grant'], 'g2')
      await st.close()
    }
    finally { await fake.stop() }
  })
})

describe('appName', () => {
  let top = ''
  before(() => {
    top = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'station-app-'))
    const put = (rel: string, text: string) => {
      Fs.mkdirSync(Path.dirname(Path.join(top, rel)), { recursive: true })
      Fs.writeFileSync(Path.join(top, rel), text)
    }
    Fs.mkdirSync(Path.join(top, 'repo', '.git'), { recursive: true })
    put('repo/package.json', '{"name":"outer"}')
    put('repo/a/package.json', '{"private":true}')
    put('repo/a/b/package.json', 'not json{')
    Fs.mkdirSync(Path.join(top, 'repo', 'a', 'b', 'c'))
    put('repo/inner/package.json', '{"name":"inner"}')
    Fs.mkdirSync(Path.join(top, 'bare', '.git'), { recursive: true })
    Fs.mkdirSync(Path.join(top, 'bare', 'src'))
    put('package.json', '{"name":"beyond-the-repository"}')
  })
  after(() => Fs.rmSync(top, { recursive: true, force: true }))

  test('the nearest package.json that names the application', () => {
    equal(appName(Path.join(top, 'repo', 'inner'), '/srv/main.js'), 'inner')
    equal(appName(Path.join(top, 'repo', 'a', 'b', 'c'), '/srv/main.js'), 'outer',
      'one with no name, or not JSON, is passed over')
  })

  test('within the repository, else the main script', () => {
    equal(appName(Path.join(top, 'bare', 'src'), '/srv/main.js'), 'main.js')
    equal(appName(Path.join(top, 'bare', 'src'), ''), '')
  })
})
