
import ChildProcess from 'node:child_process'
import Fs from 'node:fs'
import Http from 'node:http'
import Net from 'node:net'
import Os from 'node:os'
import Path from 'node:path'
import { describe, test } from 'node:test'
import { deepStrictEqual, equal, ok, rejects } from 'node:assert'

import { Station } from '../src/Station'
import { featureBinding } from '../src/adapter'
import { placeholderFor } from '../src/secrets'

// station-attach.md §8: the library against the real daemon from proxy/,
// built with `make -C proxy build`. It skips, naming why, when absent.

const BIN = process.env.STATION_PROXY_BIN ||
  Path.resolve(__dirname, '..', '..', '..', 'proxy', 'voxgig-station')
const VALUE = 'sk_live_daemon_7'
const SKIP = { skip: Fs.existsSync(BIN) ? false : 'no daemon at ' + BIN + ' (make -C proxy build)' }

function freePort(): Promise<number> {
  return new Promise((resolve) => {
    const s = Net.createServer()
    s.listen(0, '127.0.0.1', () => {
      const port = (s.address() as any).port
      s.close(() => resolve(port))
    })
  })
}

async function until(check: () => Promise<boolean> | boolean, ms: number): Promise<void> {
  const end = Date.now() + ms
  while (!(await check())) {
    if (Date.now() > end) { throw new Error('condition not met in ' + ms + 'ms') }
    await new Promise((r) => setTimeout(r, 25))
  }
}

type Daemon = { url: string, api: string, wire: (path: string) => Promise<any> }

// A daemon whose config declares `sdk`, in front of an API served by `api`.
async function withDaemon(sdk: any, api: Http.RequestListener,
  run: (d: Daemon) => Promise<void>): Promise<void> {
  const home = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'station-daemon-'))
  const config = Path.join(home, 'station.json')
  Fs.writeFileSync(config, JSON.stringify({ station: 1, profiles: { default: { sdk } } }))

  const upstream = Http.createServer(api)
  await new Promise<void>((r) => upstream.listen(0, '127.0.0.1', () => r()))

  const port = await freePort()
  const url = 'http://127.0.0.1:' + port
  const daemon = ChildProcess.spawn(BIN, ['run', '--listen', '127.0.0.1:' + port, '--config', config],
    { env: { ...process.env, HOME: home }, stdio: 'ignore' })
  const saved = { home: process.env.HOME, key: process.env.ACME_APIKEY }
  try {
    const tokenFile = Path.join(home, '.voxgig', 'station', 'token')
    await until(async () => {
      if (!Fs.existsSync(tokenFile)) { return false }
      try { return 200 === (await fetch(url + '/v1/health')).status } catch (_e) { return false }
    }, 10000)
    const token = Fs.readFileSync(tokenFile, 'utf8').trim()
    const wire = (path: string) => fetch(url + path, {
      headers: { Authorization: 'Bearer ' + token, 'Station-Protocol': '1' },
    }).then((r) => r.json() as any)

    process.env.HOME = home
    process.env.ACME_APIKEY = VALUE
    await run({ url, api: 'http://127.0.0.1:' + (upstream.address() as any).port, wire })
  }
  finally {
    process.env.HOME = saved.home
    if (null == saved.key) { delete process.env.ACME_APIKEY } else { process.env.ACME_APIKEY = saved.key }
    daemon.kill()
    await new Promise<void>((r) => upstream.close(() => r()))
    Fs.rmSync(home, { recursive: true, force: true })
  }
}

type Kit = { url: string, wire: (path: string, method?: string, body?: any) => Promise<any> }

// The daemon in testkit mode: its clock moves only when told, and the
// transcript answers for the API, so nothing here reaches a network.
async function withTestkit(config: any, transcript: any, run: (k: Kit) => Promise<void>): Promise<void> {
  const home = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'station-testkit-'))
  const configFile = Path.join(home, 'station.json')
  const transcriptFile = Path.join(home, 'transcript.json')
  Fs.writeFileSync(configFile, JSON.stringify(config))
  Fs.writeFileSync(transcriptFile, JSON.stringify(transcript))
  const daemon = ChildProcess.spawn(BIN, ['testkit', '--config', configFile,
    '--transcript', transcriptFile, '--session-ttl', '1h'],
  { env: { ...process.env, HOME: home }, stdio: ['ignore', 'pipe', 'ignore'] })
  const saved = process.env.HOME
  try {
    const line = await new Promise<string>((resolve, reject) => {
      let out = ''
      const timer = setTimeout(() => reject(new Error('testkit printed nothing in 10s')), 10000)
      daemon.stdout.on('data', (chunk) => {
        out += chunk
        if (out.includes('\n')) { clearTimeout(timer); resolve(out.slice(0, out.indexOf('\n'))) }
      })
      daemon.on('exit', (code) => { clearTimeout(timer); reject(new Error('testkit exited ' + code)) })
    })
    const { url, tokenFile } = JSON.parse(line)
    const token = Fs.readFileSync(tokenFile, 'utf8').trim()
    const wire = (path: string, method = 'GET', body?: any) => fetch(url + path, {
      method,
      headers: { Authorization: 'Bearer ' + token, 'Station-Protocol': '1' },
      body: undefined === body ? undefined : JSON.stringify(body),
    }).then((r) => r.json() as any)

    process.env.HOME = home
    await run({ url, wire })
  }
  finally {
    if (null == saved) { delete process.env.HOME } else { process.env.HOME = saved }
    daemon.kill()
    Fs.rmSync(home, { recursive: true, force: true })
  }
}

// Constructed with the placeholder station's construction plants.
function boundTo(st: Station) {
  const client: any = { _features: [{ name: 'station' }], _mode: 'live' }
  const ctx: any = {
    client, options: { apikey: placeholderFor('acme'), feature: {} },
    utility: { fetcher: () => { throw new Error('nothing may go direct') } },
    config: {
      main: { slug: 'acme', name: 'acme', version: '1.0.0' },
      options: { auth: { prefix: 'Bearer ' }, server: {} }, entity: {},
    },
  }
  featureBinding(ctx, { station: st })
  const send = (url: string, def: any = {}) => ctx.utility.fetcher({ client, station$: { corr: 'k9' } }, url,
    { method: 'GET', ...def, headers: { authorization: 'Bearer ' + ctx.options.apikey, ...(def.headers || {}) } })
  return { ctx, send }
}

describe('attach-daemon', () => {
  test('the real daemon forwards, captures without the credential, and ends the session', SKIP,
    // The API echoes the credential back: design §15's capture case.
    () => withDaemon({ acme: { capture: 'full' } }, (req, res) => {
      res.writeHead(200, { 'Content-Type': 'text/plain', 'X-Rep': ['a', 'b'] })
      res.end('you sent ' + req.headers.authorization)
    }, async ({ url, api, wire }) => {
      const st = new Station({ config: null, proxy: url })
      await until(() => 'attached' === st.status().mode, 5000)
      const { send } = boundTo(st)
      const res = await send(api + '/echo')

      equal(res.status, 200)
      equal(res.headers.get('x-rep'), 'a, b')
      equal(await res.text(), 'you sent Bearer ' + VALUE, 'the API got the real value')

      const traffic = await wire('/v1/traffic?plugin=acme')
      equal(traffic.captures.length, 1)
      const cap = traffic.captures[0]
      equal(cap.corr, 'k9')
      equal(cap.status, 200)
      equal(cap.depth, 'full', 'Station-Redact let the daemon keep the bodies')
      ok(!JSON.stringify(cap).includes(VALUE), 'the capture never holds the value: ' + JSON.stringify(cap))

      const status = await wire('/v1/status')
      ok(JSON.stringify(status).includes('acme'), 'the session is live in the daemon\'s status')

      await st.close()
      const after = await wire('/v1/status')
      ok(!JSON.stringify(after.sessions ?? []).includes('acme'), 'close() ended the session')
    }))

  test('the real daemon places a credential in the query and carries bytes, capturing neither', SKIP,
    async () => {
      const got: Buffer[] = []
      await withDaemon({ acme: { capture: 'full' } }, (req, res) => {
        const parts: Buffer[] = []
        req.on('data', (c) => parts.push(c))
        req.on('end', () => {
          got.push(Buffer.concat(parts))
          res.writeHead(200, { 'Content-Type': 'text/plain' })
          res.end('you sent ' + req.url)
        })
      }, async ({ url, api, wire }) => {
        const st = new Station({ config: null, proxy: url })
        await until(() => 'attached' === st.status().mode, 5000)
        const { ctx, send } = boundTo(st)
        const target = api + '/up?key=' + encodeURIComponent(ctx.options.apikey)
        const bytes = new Uint8Array([0, 0xff, 0xfe, 1])
        const res = await send(target, {
          method: 'PUT', body: bytes, headers: { 'content-type': 'application/octet-stream' },
        })

        equal(res.status, 200)
        equal(await res.text(), 'you sent /up?key=' + VALUE, 'the API got the value in its query')
        deepStrictEqual([...got[0]], [...bytes], 'and the bytes as the SDK sent them')

        const cap = (await wire('/v1/traffic?plugin=acme')).captures[0]
        equal(cap.reqUrl, target, 'the capture keeps the placeholder')
        equal(cap.reqBinary, true)
        equal(cap.reqBodyBytes, bytes.length)
        equal(cap.reqBody, undefined, 'bytes are recorded by their size alone')
        equal(cap.replayable, false)
        equal(cap.resBody, 'you sent /up?key=[redacted]')
        ok(!JSON.stringify(cap).includes(VALUE), 'the capture never holds the value: ' + JSON.stringify(cap))
        await st.close()
      })
    })

  test('a grant the testkit clock expires renews by re-registering, and the operation goes once more', SKIP,
    () => withTestkit({
      station: 1,
      profiles: {
        default: {
          secrets: { providers: [{ kind: 'memory', values: { ACME_APIKEY: VALUE } }] },
          sdk: { acme: { resolve: 'proxy', capture: 'full', policy: { hosts: ['api.acme.test'] } } },
        },
      },
    }, {
      transcript: 1,
      exchanges: ['first', 'second'].map((name) => ({
        name,
        request: {
          method: 'GET', url: 'https://api.acme.test/item',
          headers: { authorization: 'Bearer ' + VALUE },
        },
        response: { headers: { 'content-type': 'text/plain' }, body: name },
      })),
    }, async ({ url, wire }) => {
      await wire('/v1/approve/acme', 'POST')
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' } } } } },
        proxy: url,
      })
      await until(() => 'attached' === st.status().mode, 5000)
      const { ctx, send } = boundTo(st)
      ok(!String(ctx.options.apikey).includes(VALUE), 'the application never holds the value')

      equal(await (await send('https://api.acme.test/item')).text(), 'first')
      const before = (await wire('/v1/status')).sessions.map((s: any) => s.session)

      equal((await wire('/v1/testkit/clock', 'POST', { advance: '16m' })).clock, '2026-01-01T00:16:00Z')
      equal(await (await send('https://api.acme.test/item')).text(), 'second',
        'the daemon refused the expired grant, and the library renewed it and sent once more')

      const after = (await wire('/v1/status')).sessions.map((s: any) => s.session)
      ok(after.some((s: string) => !before.includes(s)), 'renewal registered a new session')
      const kit = await wire('/v1/testkit')
      deepStrictEqual(kit.exchanges.map((x: any) => x.used), [true, true])
      equal(kit.unmatched, 0, 'every request the daemon sent was one the transcript expected')
      const traffic = await wire('/v1/traffic?plugin=acme')
      equal(traffic.captures.length, 2)
      ok(!JSON.stringify(traffic).includes(VALUE), 'no capture holds the value: ' + JSON.stringify(traffic))
      await st.close()
    }))
  test('an approval and a revocation reach a running station through its policy poll', SKIP,
    () => withTestkit({
      station: 1,
      profiles: {
        default: {
          secrets: { providers: [{ kind: 'memory', values: { ACME_APIKEY: VALUE } }] },
          sdk: { acme: { resolve: 'proxy', capture: 'full', policy: { hosts: ['api.acme.test'] } } },
        },
      },
    }, {
      transcript: 1,
      exchanges: [{
        name: 'item',
        request: {
          method: 'GET', url: 'https://api.acme.test/item',
          headers: { authorization: 'Bearer ' + VALUE },
        },
        response: { headers: { 'content-type': 'text/plain' }, body: 'item' },
      }],
    }, async ({ url, wire }) => {
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { acme: { resolve: 'proxy' } } } } },
        proxy: url,
      })
      await until(() => 'attached' === st.status().mode, 5000)
      const { send } = boundTo(st)
      const state = () => st.status().proxy.sessions.map((s: any) => s.state).join()
      const live = async () => (await wire('/v1/status')).sessions.map((s: any) => s.session)
      await until(() => 'pending' === state(), 5000)
      const pending = await live()

      await wire('/v1/approve/acme', 'POST')
      await until(() => 'approved' === state(), 5000)
      await until(async () => 1 === (await live()).length, 5000)
      const approved = await live()
      ok(!pending.includes(approved[0]), 'the approval registered the instance again, before any call')

      equal(await (await send('https://api.acme.test/item')).text(), 'item')
      deepStrictEqual(await live(), approved, 'the call went with the grant that registration brought')

      await wire('/v1/grants/acme', 'DELETE')
      await until(async () => {
        const now = await live()
        return 1 === now.length && !approved.includes(now[0])
      }, 5000)
      equal(state(), 'approved', 'a revocation ends the grant, and the instance registers again under its approval')
      await st.close()
    }))

  test('a body the API cuts short fails its read, as it fails directly, and the station stays attached', SKIP,
    () => withDaemon({ acme: {} }, (req, res) => {
      if ('/gzip' === req.url) {
        res.writeHead(200, { 'Content-Encoding': 'gzip' })
        res.end('this is not gzip')
      }
      else if ('/short' === req.url) {
        res.writeHead(200, { 'Content-Type': 'application/json', 'Content-Length': '100' })
        res.write('{"partial":"seven', () => res.socket?.destroy())
      }
      else {
        res.end('whole')
      }
    }, async ({ url, api, wire }) => {
      for (const path of ['/short', '/gzip']) {
        await rejects((await fetch(api + path)).text(), 'a direct read of ' + path + ' fails')
      }

      const st = new Station({ config: null, proxy: url })
      await until(() => 'attached' === st.status().mode, 5000)
      const { send } = boundTo(st)
      for (const path of ['/short', '/gzip']) {
        const res = await send(api + path)
        equal(res.status, 200, 'the status came before the body failed')
        await rejects(res.text(), 'the read of ' + path + ' through the proxy fails too')
      }

      equal(st.status().mode, 'attached', 'a body that failed is not a lost proxy')
      equal(await (await send(api + '/whole')).text(), 'whole')
      const caps = (await wire('/v1/traffic?plugin=acme')).captures
      equal(caps.filter((c: any) => /upstream body failed/.test(c.reason ?? '')).length, 2,
        'the daemon recorded both failures: ' + JSON.stringify(caps))
      await st.close()
    }))
})
