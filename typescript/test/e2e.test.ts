import ChildProcess from 'node:child_process'
import Fs from 'node:fs'
import Net from 'node:net'
import Os from 'node:os'
import Path from 'node:path'
import { after, before, describe, test } from 'node:test'
import { deepStrictEqual, equal, match, ok } from 'node:assert'

// Phase 1's exit (station.md §17): the quickstarts of §11 and the agent
// transcript of §12, run for real. Generated SDKs, test/e2e/app.js run
// from an application folder of its own, the daemon from proxy/, its
// CLI, and `voxgig-station mcp`. It skips, naming why, without the daemon
// or the SDKs; STATION_REQUIRE_E2E turns that into a failure.

const REPO = Path.resolve(__dirname, '..', '..', '..')
const BIN = process.env.STATION_PROXY_BIN || Path.join(REPO, 'proxy', 'voxgig-station')
const SDK_ROOT = process.env.STATION_TEST_SDKS || '/home/user/voxgig-sdk'
const SDKS = {
  solardemo: Path.join(SDK_ROOT, 'voxgig-solardemo-sdk', 'ts'),
  taskpad: Path.join(SDK_ROOT, 'taskpad-sdk', 'ts'),
}
const KEY = 'taskpad-key-e2e-7'
const TASKPAD = ['imperative', '@voxgig-sdk/taskpad-sdk', 'TaskpadSDK', 'Todo', 'taskpad']
const SOLARDEMO = ['declarative', 'solardemo', 'Planet']

const lacking = [
  Fs.existsSync(BIN) ? '' : 'no daemon at ' + BIN + ' (make -C proxy build)',
  Object.values(SDKS).every((p) => Fs.existsSync(Path.join(p, 'dist'))) ? ''
    : 'no generated SDKs under ' + SDK_ROOT + ' (make fixtures)',
].filter((s) => '' !== s).join('; ')

if ('' !== lacking && process.env.STATION_REQUIRE_E2E) {
  test('the end-to-end suite has its daemon and SDKs', () => {
    throw new Error('STATION_REQUIRE_E2E is set, but ' + lacking)
  })
}

const children: ChildProcess.ChildProcess[] = []

type Proc = {
  child: ChildProcess.ChildProcess
  lines: string[]
  err: () => string
  done: Promise<number>
}

function start(cmd: string, args: string[], env: NodeJS.ProcessEnv, cwd?: string): Proc {
  const child = ChildProcess.spawn(cmd, args, { cwd, env, stdio: ['pipe', 'pipe', 'pipe'] })
  children.push(child)
  const lines: string[] = []
  let buf = ''
  let err = ''
  child.stdout!.on('data', (d) => {
    buf += d
    for (let i; -1 !== (i = buf.indexOf('\n'));) {
      lines.push(buf.slice(0, i))
      buf = buf.slice(i + 1)
    }
  })
  child.stderr!.on('data', (d) => { err += d })
  const done = new Promise<number>((resolve) => child.on('close', (code) => resolve(code ?? -1)))
  return { child, lines, err: () => err, done }
}

function parse(line: string): any {
  try { return JSON.parse(line) } catch (_e) { return undefined }
}

async function until<T>(check: () => T | undefined | Promise<T | undefined>,
  ms: number, what: () => string): Promise<T> {
  const end = Date.now() + ms
  for (;;) {
    const found = await check()
    if (undefined !== found && false !== (found as any)) { return found }
    if (Date.now() > end) { throw new Error('waited ' + ms + 'ms for ' + what()) }
    await new Promise((r) => setTimeout(r, 25))
  }
}

function freePort(): Promise<number> {
  return new Promise((resolve) => {
    const s = Net.createServer()
    s.listen(0, '127.0.0.1', () => {
      const port = (s.address() as any).port
      s.close(() => resolve(port))
    })
  })
}

// An environment holding none of the variables a scenario decides.
function env(set: Record<string, string>): NodeJS.ProcessEnv {
  const out: NodeJS.ProcessEnv = { ...process.env }
  for (const name of ['VOXGIG_STATION_URL', 'VOXGIG_STATION_PROFILE', 'TASKPAD_APIKEY']) {
    delete out[name]
  }
  return { ...out, ...set }
}

describe('e2e', { skip: '' === lacking ? false : lacking, timeout: 120000 }, () => {
  let tmp = ''
  let appDir = ''
  const base: Record<string, string> = {}

  async function api(name: string, extra: Record<string, string>): Promise<string> {
    const p = start(process.execPath, [Path.join(REPO, 'test', 'api', name, 'server.js')],
      env({ [name.toUpperCase() + '_PORT']: '0', ...extra }))
    const line = await until(() => p.lines.find((l) => l.includes('listening on')), 10000,
      () => 'the ' + name + ' API: ' + p.err())
    return 'http://' + line.split('listening on ')[1].trim()
  }

  before(async () => {
    tmp = Fs.realpathSync(Fs.mkdtempSync(Path.join(Os.tmpdir(), 'station-e2e-')))
    base.solardemo = await api('solardemo', {})
    base.taskpad = await api('taskpad', { TASKPAD_APIKEY: KEY })

    appDir = Path.join(tmp, 'app')
    const link = (pkg: string, to: string) => {
      const at = Path.join(appDir, 'node_modules', pkg)
      Fs.mkdirSync(Path.dirname(at), { recursive: true })
      Fs.symlinkSync(to, at, 'dir')
    }
    link('@voxgig/station', Path.join(REPO, 'typescript'))
    link('@voxgig-sdk/solardemo-sdk', SDKS.solardemo)
    link('@voxgig-sdk/taskpad-sdk', SDKS.taskpad)
    Fs.copyFileSync(Path.join(REPO, 'test', 'e2e', 'app.js'), Path.join(appDir, 'app.js'))
    Fs.writeFileSync(Path.join(appDir, 'package.json'), '{"name":"e2e-app","private":true}\n')
    Fs.writeFileSync(Path.join(appDir, 'station.json'), JSON.stringify({
      station: 1,
      profiles: {
        default: {
          api: {
            solardemo: { package: '@voxgig-sdk/solardemo-sdk', base: base.solardemo },
            taskpad: { package: '@voxgig-sdk/taskpad-sdk', base: base.taskpad },
          },
          sdk: {
            solardemo: { capture: 'full', agent: { write: true } },
            taskpad: { capture: 'full' },
          },
        },
        prod: {
          sdk: { taskpad: { resolve: 'proxy', policy: { hosts: ['127.0.0.1'] } } },
        },
      },
    }, null, 2))
  })

  after(() => {
    for (const child of children) { child.kill() }
    if ('' !== tmp) { Fs.rmSync(tmp, { recursive: true, force: true }) }
  })

  type App = Proc & { step: (name: string) => Promise<any>, text: () => string }

  function app(args: string[], set: Record<string, string>): App {
    const p = start(process.execPath, ['app.js', ...args], env(set), appDir)
    const step = (name: string) => until(() => {
      const lines = p.lines.map(parse)
      const failed = lines.find((o) => 'error' === o?.step)
      if (failed) { throw new Error('app ' + args.join(' ') + ': ' + JSON.stringify(failed)) }
      return lines.find((o) => name === o?.step)
    }, 20000, () => 'step ' + name + ' of app ' + args.join(' ') + ': ' + p.err())
    return { ...p, step, text: () => p.lines.join('\n') + p.err() }
  }

  function home(name: string): string {
    const dir = Path.join(tmp, name)
    Fs.mkdirSync(dir, { recursive: true })
    return dir
  }

  type Daemon = { url: string, home: string, wire: (path: string) => Promise<any>, stop: () => Promise<void> }

  async function daemon(dir: string, set: Record<string, string>, args: string[] = []): Promise<Daemon> {
    const port = await freePort()
    const url = 'http://127.0.0.1:' + port
    const p = start(BIN, ['run', '--listen', '127.0.0.1:' + port,
      '--config', Path.join(appDir, 'station.json'), ...args], env({ HOME: dir, ...set }))
    const tokenFile = Path.join(dir, '.voxgig', 'station', 'token')
    await until(async () => {
      if (!Fs.existsSync(tokenFile)) { return undefined }
      try { return 200 === (await fetch(url + '/v1/health')).status || undefined }
      catch (_e) { return undefined }
    }, 10000, () => 'the daemon at ' + url + ': ' + p.err())
    const token = Fs.readFileSync(tokenFile, 'utf8').trim()
    const wire = (path: string) => fetch(url + path, {
      headers: { Authorization: 'Bearer ' + token, 'Station-Protocol': '1' },
    }).then((r) => r.json() as any)
    const stop = async () => { p.child.kill(); await p.done }
    return { url, home: dir, wire, stop }
  }

  type Run = { code: number, out: string, err: string }

  // Every flag after the positionals, as an operator types them.
  function cli(d: Daemon, args: string[]): Promise<Run> {
    return new Promise((resolve) => {
      ChildProcess.execFile(BIN, [...args, '--url', d.url], { env: env({ HOME: d.home }) },
        (error: any, out, err) => resolve({ code: null == error ? 0 : error.code ?? 1, out, err }))
    })
  }

  function agent(d: Daemon) {
    const p = start(BIN, ['mcp', '--url', d.url], env({ HOME: d.home }))
    let id = 0
    const rpc = async (method: string, params: any): Promise<any> => {
      const n = ++id
      p.child.stdin!.write(JSON.stringify({ jsonrpc: '2.0', id: n, method, params }) + '\n')
      return until(() => p.lines.map(parse).find((o) => n === o?.id), 10000,
        () => 'MCP reply to ' + method + ': ' + p.err())
    }
    const tool = async (name: string, args: any): Promise<{ isError: boolean, data: any }> => {
      const reply = await rpc('tools/call', { name, arguments: args })
      return { isError: reply.result.isError, data: JSON.parse(reply.result.content[0].text) }
    }
    const notify = (method: string) =>
      p.child.stdin!.write(JSON.stringify({ jsonrpc: '2.0', method }) + '\n')
    return { rpc, tool, notify, text: () => p.lines.join('\n'), close: () => p.child.stdin!.end() }
  }

  test('§11 zero to station, declaratively then imperatively, with no proxy', async () => {
    const solo = home('solo')

    const solar = app(SOLARDEMO, { HOME: solo })
    solar.child.stdin!.end()
    const first = await solar.step('first')
    equal(first.ok, true, JSON.stringify(first))
    equal(first.n, 3)
    equal(first.mode, 'solo')
    const state = await solar.step('state')
    deepStrictEqual(state.status.plugins.map((p: any) => [p.name, p.rung]), [['solardemo', 'none']])
    equal(await solar.done, 0, solar.text())

    const pad = app(TASKPAD, { HOME: solo, TASKPAD_APIKEY: KEY })
    pad.child.stdin!.end()
    const listed = await pad.step('first')
    equal(listed.ok, true, JSON.stringify(listed))
    ok(0 < listed.n)
    const padState = await pad.step('state')
    ok(!JSON.stringify(padState.options).includes(KEY), 'options() holds no key')
    deepStrictEqual(padState.status.plugins.map((p: any) => [p.name, p.rung]), [['taskpad', 'R1']])
    equal(await pad.done, 0, pad.text())
    ok(!pad.text().includes(KEY), 'nothing the app printed holds the key')
  })

  let dev: Daemon
  let solar: App
  let pad: App
  let tap: Proc

  test('§11 add the proxy: run, tap, restart the app, status', async () => {
    dev = await daemon(home('dev'), {}, ['--agent-write'])
    tap = start(BIN, ['tap', '--url', dev.url], env({ HOME: dev.home }))
    await until(() => tap.err().includes('tapping') || undefined, 5000, () => 'tap: ' + tap.err())

    const attach = { HOME: dev.home, VOXGIG_STATION_URL: dev.url }
    solar = app(SOLARDEMO, attach)
    pad = app(TASKPAD, { ...attach, TASKPAD_APIKEY: KEY })
    for (const a of [solar, pad]) {
      const first = await a.step('first')
      equal(first.ok, true, JSON.stringify(first))
      const second = await a.step('second')
      equal(second.ok, true, JSON.stringify(second))
      equal(second.mode, 'attached')
      await a.step('ready')
    }

    const traffic = await dev.wire('/v1/traffic')
    for (const [plugin, path] of [['solardemo', '/api/planet'], ['taskpad', '/api/todo']]) {
      const caps = traffic.captures.filter((c: any) => plugin === c.plugin)
      ok(0 < caps.length, 'the proxy captured ' + plugin + ': ' + JSON.stringify(traffic))
      for (const c of caps) {
        equal(c.status, 200)
        equal(c.depth, 'full', 'the credential was redacted, so the capture kept the bodies')
        equal(new URL(c.reqUrl).pathname, path)
      }
    }
    ok(!JSON.stringify(traffic).includes(KEY), 'no capture holds the key')

    // Both calls of each app reach the tap, the first queued until attach.
    await until(() => ['solardemo', 'taskpad'].every((plugin) => 2 <= tap.lines.map(parse)
      .filter((e) => 'http' === e?.kind && plugin === e.plugin && 200 === e.http?.status).length) || undefined,
    10000, () => 'two http events per app on the tap: ' + tap.lines.join('\n'))
    ok(!tap.lines.join('\n').includes(KEY), 'no event holds the key')

    const live = await dev.wire('/v1/status')
    deepStrictEqual(live.sessions.map((s: any) => s.plugin).sort(), ['solardemo', 'taskpad'])

    const status = await cli(dev, ['status'])
    equal(status.code, 0, status.err)
    equal(status.out.match(/ lang:typescript app:e2e-app events:/g)?.length, 2, status.out)
    // Each instance's mode and rung, as the library derives the rung.
    match(status.out, /\n {2}solardemo +pending +live +none +sessions:1\n/)
    match(status.out, /\n {2}taskpad +pending +live +R1 +sessions:1\n/)
    match(status.out, /\n {2}solardemo +none: the SDK sends no credential/)
    match(status.out, /\n {2}taskpad +library-resolved \(R1\)/)
  })

  test('§12 the agent transcript, each tool against a live registration', async () => {
    const m = agent(dev)
    const init = await m.rpc('initialize', {
      protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'e2e', version: '0' },
    })
    equal(init.result.serverInfo.name, 'voxgig-station')
    match(init.result.instructions, /external data/)
    m.notify('notifications/initialized')

    const tools = await m.rpc('tools/list', {})
    deepStrictEqual(tools.result.tools.map((t: any) => t.name).sort(), [
      'station_call', 'station_describe', 'station_integrations', 'station_policy',
      'station_replay', 'station_secrets', 'station_status', 'station_traffic',
    ])

    const status = await m.tool('station_status', {})
    equal(status.isError, false)
    deepStrictEqual(Object.fromEntries(status.data.plugins.map((p: any) => [p.plugin, [p.mode, p.rung]])),
      { solardemo: ['live', 'none'], taskpad: ['live', 'R1'] }, JSON.stringify(status.data.plugins))
    match(status.data.secretResolution.taskpad, /^library-resolved \(R1\)/)

    const integrations = await m.tool('station_integrations', {})
    const text = JSON.stringify(integrations.data)
    for (const name of ['solardemo', 'planet', 'moon', 'taskpad', 'todo']) {
      ok(text.includes(name), name + ' in ' + text)
    }

    const described = await m.tool('station_describe', { plugin: 'solardemo', entity: 'planet' })
    equal(described.isError, false, JSON.stringify(described.data))
    ok(JSON.stringify(described.data).includes('/api/planet/{planet_id}'))

    const listed = await m.tool('station_call', { plugin: 'solardemo', entity: 'Planet', op: 'list' })
    equal(listed.data.status, 200, JSON.stringify(listed.data))
    equal(listed.data.canonical.entity, 'planet', 'the canonical name is echoed back')
    equal(JSON.parse(listed.data.body).length, 3)

    const wrong = await m.tool('station_call', { plugin: 'solardemo', entity: 'planets', op: 'list' })
    equal(wrong.isError, true)
    equal(wrong.data.error.code, 'station_no_entity')
    deepStrictEqual(wrong.data.error.candidates, ['moon', 'planet'])

    const refused = await m.tool('station_call',
      { plugin: 'taskpad', entity: 'todo', op: 'create', data: { title: 'no' } })
    equal(refused.data.error.code, 'station_agent_allow', 'taskpad has no agent.write policy')

    const created = await m.tool('station_call',
      { plugin: 'solardemo', entity: 'planet', op: 'create', data: { name: 'Mars', kind: 'rocky' } })
    equal(created.data.status, 201, JSON.stringify(created.data))
    deepStrictEqual([created.data.canonical.method, created.data.canonical.path], ['POST', '/api/planet'])

    const loaded = await m.tool('station_call',
      { plugin: 'solardemo', entity: 'planet', op: 'load', query: { planet_id: 'p1' } })
    equal(loaded.data.status, 200, JSON.stringify(loaded.data))
    equal(JSON.parse(loaded.data.body).name, 'Mercury')

    const traffic = await m.tool('station_traffic', { plugin: 'solardemo', limit: 100 })
    const caps = traffic.data.captures
    ok(caps.some((c: any) => 'agent' === c.session && 'POST' === c.reqMethod && 201 === c.status),
      'the agent\'s create is captured')
    ok(caps.some((c: any) => 'agent' !== c.session), 'beside the application\'s own calls')

    const secrets = await m.tool('station_secrets', { plugin: 'taskpad' })
    const row = secrets.data.secrets[0]
    deepStrictEqual([row.plugin, row.secret, row.resolve], ['taskpad', 'taskpad.apikey', 'library'])
    match(row.placement, /library \(R1\)/)

    const policy = await m.tool('station_policy', { plugin: 'solardemo' })
    equal(policy.data.agentWrite, true)
    equal(policy.data.capture, 'full')

    const read = caps.find((c: any) => 'GET' === c.reqMethod)
    const replay = await m.tool('station_replay', { id: read.id })
    equal(replay.data.status, 200, JSON.stringify(replay.data))
    equal(replay.data.replayOf, read.id)
    ok(read.id < replay.data.capture, 'the replay is a new capture')
    const write = caps.find((c: any) => 'POST' === c.reqMethod)
    const replayWrite = await m.tool('station_replay', { id: write.id })
    equal(replayWrite.data.error.code, 'station_agent_allow', 'a mutating replay needs mutate:true')

    ok(!m.text().includes(KEY), 'no tool result holds the key')
    m.close()
  })

  test('the CLI carries each tool (§6, §11)', async () => {
    const described = await cli(dev, ['describe', 'solardemo', 'planet'])
    equal(described.code, 0, described.err)
    ok(described.out.includes('/api/planet/{planet_id}'))

    const called = await cli(dev, ['call', 'solardemo', 'planet', 'load', '--query', 'planet_id=p2'])
    equal(called.code, 0, called.err)
    const answer = JSON.parse(called.out)
    equal(answer.status, 200)
    equal(JSON.parse(answer.body).name, 'Venus')

    const wrong = await cli(dev, ['call', 'solardemo', 'planets', 'list'])
    equal(wrong.code, 1)
    match(wrong.err, /station_no_entity: .*\(candidates: moon, planet\)/)

    const traffic = await cli(dev, ['traffic', 'solardemo', '--grep', 'Venus'])
    equal(traffic.code, 0, traffic.err)
    match(traffic.out, /solardemo {2}GET http:\/\/127\.0\.0\.1:\d+\/api\/planet\/p2 {2}200 /)

    const integrations = await cli(dev, ['integrations'])
    equal(integrations.code, 0, integrations.err)
    ok(integrations.out.includes('taskpad'))

    const secrets = await cli(dev, ['secrets', 'taskpad'])
    equal(secrets.code, 0, secrets.err)
    ok(secrets.out.includes('taskpad.apikey'))

    const policy = await cli(dev, ['policy', 'solardemo'])
    equal(policy.code, 0, policy.err)
    equal(JSON.parse(policy.out).agentWrite, true)

    const loads = (await dev.wire('/v1/traffic?plugin=solardemo&limit=500')).captures
      .filter((c: any) => 'GET' === c.reqMethod && c.reqUrl.endsWith('/api/planet/p2'))
    const replayed = await cli(dev,
      ['replay', String(loads[loads.length - 1].id), '--set', 'params.planet_id=p3'])
    equal(replayed.code, 0, replayed.err)
    const again = JSON.parse(replayed.out)
    equal(again.status, 200)
    equal(JSON.parse(again.body).name, 'Earth', 'set moved the path parameter')

    for (const run of [described, called, traffic, integrations, secrets, policy, replayed]) {
      ok(!run.out.includes(KEY))
    }
  })

  test('§11 debug a failing integration, as far as replay', async () => {
    const bad = app(TASKPAD, { HOME: dev.home, VOXGIG_STATION_URL: dev.url, TASKPAD_APIKEY: 'wrong-key-e2e' })
    bad.child.stdin!.end()
    const second = await bad.step('second')
    equal(second.ok, false)
    equal(second.status, 401, JSON.stringify(second))
    await bad.step('closed')

    const traffic = await cli(dev, ['traffic', 'taskpad', '--grep', '401'])
    equal(traffic.code, 0, traffic.err)
    match(traffic.out, /taskpad {2}GET http:\/\/127\.0\.0\.1:\d+\/api\/todo {2}401 /)

    const secrets = await cli(dev, ['secrets', 'taskpad'])
    ok(secrets.out.includes('taskpad.apikey'), 'the name the app resolved')

    const stored = await dev.wire('/v1/traffic?plugin=taskpad&limit=500')
    ok(!JSON.stringify(stored).includes('wrong-key-e2e'), 'the wrong key is a resolved value, and redacted too')
    ok(!traffic.out.includes('wrong-key-e2e'))

    const failed = stored.captures.find((c: any) => 401 === c.status)
    const replayed = await cli(dev, ['replay', String(failed.id)])
    equal(replayed.code, 1)
    match(replayed.err, /station_replay_lossy: .*the application resolves it \(R1\)/,
      'an R1 key is the application\'s, so the proxy has none to replay with')
  })

  test('closing an application ends its session', async () => {
    for (const a of [solar, pad]) {
      a.child.stdin!.end()
      await a.step('closed')
      equal(await a.done, 0, a.text())
    }
    const status = await dev.wire('/v1/status')
    deepStrictEqual(status.sessions, [], JSON.stringify(status.sessions))
    tap.child.kill()
    await dev.stop()
  })

  test('§11 profiles: a secret that resolves nowhere, then the proxy holds it and the app never does (R2)', async () => {
    const dir = home('prod')
    const prodApp = { HOME: dir, VOXGIG_STATION_PROFILE: 'prod' }
    const broken = await daemon(dir, { VOXGIG_STATION_PROFILE: 'prod' })

    const approved = await cli(broken, ['approve', 'taskpad'])
    equal(approved.code, 0, approved.err)
    match(approved.out, /approved taskpad/)
    match(approved.out, /taskpad\.apikey/)

    const failing = app(TASKPAD, { ...prodApp, VOXGIG_STATION_URL: broken.url })
    failing.child.stdin!.end()
    const refused = await failing.step('first')
    equal(refused.ok, false, JSON.stringify(refused))
    equal(refused.code, 'station_secret_no_value')
    equal(refused.mode, 'attached', 'R2 waits for the proxy, which cannot resolve the name')
    await failing.step('closed')

    const missing = await cli(broken, ['secrets', 'taskpad'])
    equal(missing.code, 0, missing.err)
    const row = JSON.parse(missing.out).secrets[0]
    match(row.placement, /proxy \(R2\)/)
    equal(row.resolution, 'unresolved: no store in the chain has "taskpad.apikey"')
    match(row.remediation, /^set env var TASKPAD_APIKEY/)
    match((await cli(broken, ['status'])).out,
      /\n {2}taskpad +unresolved: no store in the chain has "taskpad\.apikey"\n/)
    await broken.stop()

    // The fix is in the proxy's environment, and the approval outlives the restart.
    const prod = await daemon(dir, { VOXGIG_STATION_PROFILE: 'prod', TASKPAD_APIKEY: KEY })
    const fixed = await cli(prod, ['secrets', 'taskpad'])
    match(JSON.parse(fixed.out).secrets[0].resolution, /^resolved by env/)

    const a = app(TASKPAD, { ...prodApp, VOXGIG_STATION_URL: prod.url })
    const first = await a.step('first')
    equal(first.ok, true, JSON.stringify(first))
    equal(first.mode, 'attached')
    const state = await a.step('state')
    ok(!JSON.stringify(state.options).includes(KEY), 'options() holds no key')
    deepStrictEqual(state.status.plugins.map((p: any) => [p.name, p.rung]), [['taskpad', 'R2']])
    await a.step('ready')

    const prodStatus = await cli(prod, ['status'])
    match(prodStatus.out, /\n {2}taskpad +approved +live +R2 +sessions:1\n/)
    match(prodStatus.out, /\n {2}taskpad +resolved by env\n/)

    const traffic = await prod.wire('/v1/traffic?plugin=taskpad')
    ok(0 < traffic.captures.length, JSON.stringify(traffic))
    for (const c of traffic.captures) { equal(c.status, 200) }
    ok(!JSON.stringify(traffic).includes(KEY), 'no capture holds the key')

    const called = await cli(prod, ['call', 'taskpad', 'todo', 'list'])
    equal(called.code, 0, called.err)
    equal(JSON.parse(called.out).status, 200, 'the proxy injected the key as the SDK writes it')
    ok(!called.out.includes(KEY))

    const replayed = await cli(prod, ['replay', String(traffic.captures[0].id)])
    equal(replayed.code, 0, replayed.err)
    const green = JSON.parse(replayed.out)
    equal(green.status, 200, 'the proxy places the key again, so the replay goes green')
    match(green.credential, /^sent/)
    ok(!replayed.out.includes(KEY))

    a.child.stdin!.end()
    await a.step('closed')
    ok(!a.text().includes(KEY), 'nothing the app printed holds the key')
    await prod.stop()
  })
})
