// A port of typescript/test/retrofit.test.ts, which is canonical.

const { test, describe, before, after } = require('node:test')
const { equal, deepEqual, ok } = require('node:assert')

const { spawn, execFileSync } = require('node:child_process')
const Path = require('node:path')
const Fs = require('node:fs')
const Os = require('node:os')

const { Station } = require('../src/Station')

// An SDK generated without the station feature, as connect() and adopt()
// retrofit it, against a server whose first answer is a 503.
const SDK_ROOT = process.env.STATION_TEST_SDKS || '/home/user/voxgig-sdk'
const SDK_DIR = Path.join(SDK_ROOT, 'taskpad-plain-sdk', 'js', 'src')
const SERVER_JS = Path.join(__dirname, '..', '..', 'test', 'api', 'taskpad', 'server.js')

const APIKEY = 'taskpad-key-101'
const PORT = 8942

const HAVE_SDK = Fs.existsSync(SDK_DIR)

// An application that names the SDK by its `package` key alone: station
// requires it, and builds it from its exports since it registers nothing.
const APP = `
const { Station, provided, factoryFor } = require('@voxgig/station-js')
const station = Station.open({ config: { station: 1, profiles: { default: { sdk: {
  taskpad: { package: '@voxgig-sdk/taskpad-sdk-js', base: process.argv[2] },
} } } } })
station.sdk('taskpad').Todo().list().then((list) => {
  const http = station.events().filter((e) => 'http' === e.kind)
  console.log(JSON.stringify({
    provided: provided(), slug: factoryFor('taskpad').descriptor.slug,
    count: list.length, status: http.map((e) => e.http.status),
  }))
  station.close()
})
`

let server

before(async () => {
  if (!HAVE_SDK) { return }
  server = spawn('node', [SERVER_JS], {
    env: { ...process.env, TASKPAD_APIKEY: APIKEY, TASKPAD_PORT: String(PORT), TASKPAD_FAIL: '1' },
    stdio: ['ignore', 'pipe', 'inherit'],
  })
  await new Promise((resolve, reject) => {
    server.stdout.on('data', () => resolve())
    server.on('error', reject)
    setTimeout(() => reject(new Error('taskpad server did not start')), 5000)
  })
})

after(() => { server?.kill() })

if (!HAVE_SDK && process.env.STATION_REQUIRE_SDKS) {
  test('generated SDKs required', () => {
    throw new Error('STATION_REQUIRE_SDKS is set but the generated SDKs are ' +
      'not under ' + SDK_ROOT + ' - run `make fixtures`')
  })
}

describe('retrofit', { skip: !HAVE_SDK }, () => {

  test('live, with retry: station wraps the wire and sees each attempt', async () => {
    process.env.TASKPAD_APIKEY = APIKEY
    try {
      Station.reset()
      const { TaskpadSDK } = require(Path.join(SDK_DIR, 'TaskpadSDK'))
      const station = Station.open({ config: null })
      const pad = station.connect(TaskpadSDK, {
        base: 'http://127.0.0.1:' + PORT,
        feature: { retry: { active: true } },
      })

      deepEqual(pad._features.map((f) => f.name), ['station', 'retry'])

      const todos = await pad.Todo().list()
      ok(0 < todos.length)

      const events = station.events().filter((e) => 'http' === e.kind || 'op' === e.kind)
      deepEqual(events.map((e) => [e.kind, e.http?.status ?? e.op?.outcome]),
        [['http', 503], ['http', 200], ['op', 'ok']])
      equal(1, new Set(events.map((e) => e.corr)).size)

      station.close()
    }
    finally {
      delete process.env.TASKPAD_APIKEY
    }
  })

  // sdkgen's ordered array form: position is init order, so station takes
  // its pinned place first rather than the caller's map spread.
  test('the array form of options.feature binds, with retry outside station', async () => {
    process.env.TASKPAD_APIKEY = APIKEY
    try {
      Station.reset()
      const { TaskpadSDK } = require(Path.join(SDK_DIR, 'TaskpadSDK'))
      const station = Station.open({ config: null })
      const pad = station.connect(TaskpadSDK, {
        base: 'http://127.0.0.1:' + PORT,
        feature: [{ name: 'retry', active: true }],
      })

      deepEqual(pad._features.map((f) => f.name), ['station', 'retry'])

      const todos = await pad.Todo().list()
      ok(0 < todos.length)

      const events = station.events().filter((e) => 'http' === e.kind || 'op' === e.kind)
      deepEqual(events.map((e) => [e.kind, e.http?.status ?? e.op?.outcome]).slice(-2),
        [['http', 200], ['op', 'ok']])

      station.close()
    }
    finally {
      delete process.env.TASKPAD_APIKEY
    }
  })

  // A fresh process, so nothing this suite loaded can stand in for the SDK.
  test('sdk() builds an SDK that registers nothing from its package key', () => {
    const app = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'station-byname-'))
    try {
      const link = (pkg, to) => {
        const at = Path.join(app, 'node_modules', pkg)
        Fs.mkdirSync(Path.dirname(at), { recursive: true })
        Fs.symlinkSync(to, at, 'dir')
      }
      link('@voxgig/station-js', Path.join(__dirname, '..'))
      link('@voxgig-sdk/taskpad-sdk-js', Path.join(SDK_ROOT, 'taskpad-plain-sdk', 'js'))
      Fs.writeFileSync(Path.join(app, 'app.js'), APP)
      const got = JSON.parse(execFileSync(process.execPath,
        ['app.js', 'http://127.0.0.1:' + PORT], {
          cwd: app, env: { ...process.env, TASKPAD_APIKEY: APIKEY }, encoding: 'utf8',
        }))
      deepEqual(got.provided, ['taskpad'])
      equal(got.slug, 'taskpad')
      ok(0 < got.count)
      equal(got.status[got.status.length - 1], 200)
    }
    finally {
      Fs.rmSync(app, { recursive: true, force: true })
    }
  })
})
