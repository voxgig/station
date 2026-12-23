
import { test, describe, before, after, beforeEach } from 'node:test'
import { deepStrictEqual, equal, ok, throws } from 'node:assert'

import { spawn, ChildProcess } from 'node:child_process'
import * as Path from 'node:path'

import * as Fs from 'node:fs'

import { Station } from '../src/Station'

const SDK_ROOT = process.env.STATION_TEST_SDKS || '/home/user/voxgig-sdk'
const API_ROOT = Path.join(__dirname, '..', '..', '..', 'test', 'api')

const APIKEY = 'taskpad-key-101'

const PORT = 8912
const BASE = 'http://localhost:' + PORT

function loadSDK(): any {
  return require(Path.join(SDK_ROOT, 'taskpad-sdk', 'ts', 'dist', 'TaskpadSDK'))
    .TaskpadSDK
}

// The integration suites run against REAL generated SDKs; without a
// generated checkout (STATION_TEST_SDKS) they skip rather than fail.
// This suite additionally needs the regenerated station feature.
const HAVE_SDKS = Fs.existsSync(Path.join(SDK_ROOT, 'taskpad-sdk', 'ts', 'dist',
  'feature', 'station', 'StationFeature.js'))

let server: ChildProcess

before(async function (this: any) {
  if (!HAVE_SDKS) { return }
  server = spawn('node', [Path.join(API_ROOT, 'taskpad', 'server.js')], {
    env: { ...process.env, TASKPAD_APIKEY: APIKEY, TASKPAD_PORT: String(PORT) },
    stdio: ['ignore', 'pipe', 'inherit'],
  })
  await new Promise<void>((resolve, reject) => {
    server.stdout!.on('data', () => resolve())
    server.on('error', reject)
    setTimeout(() => reject(new Error('taskpad server did not start')), 5000)
  })
})

after(() => { server?.kill() })

beforeEach(() => { Station.reset() })

if (!HAVE_SDKS && process.env.STATION_REQUIRE_SDKS) {
  test('generated SDKs required', () => {
    throw new Error('STATION_REQUIRE_SDKS is set but the generated SDKs are ' +
      'not under ' + SDK_ROOT + ' - run `make fixtures`')
  })
}

describe('generated-feature', { skip: !HAVE_SDKS }, () => {

  test('inverted binding: new SDK(st.options()) binds and injects', async () => {
    process.env.TASKPAD_APIKEY = APIKEY
    try {
      const st = Station.open({ config: null })
      const TaskpadSDK = loadSDK()

      // The generated constructor, station-built options - the primary
      // binding form for static languages (§3.1), exercised in ts so the
      // generated feature (not the carried adapter) makes the binding.
      const pad = new TaskpadSDK(st.options('taskpad', { base: BASE }))

      equal('[station:taskpad]', pad.options().apikey)

      const result = await pad.Todo().list()
      ok(Array.isArray(result), 'list() returns entities')
      ok(0 < result.length)

      const events = st.events()
      const http = events.filter((e) => 'http' === e.kind)
      const op = events.filter((e) => 'op' === e.kind)
      equal(1, http.length)
      equal(1, op.length)
      equal(http[0].corr, op[0].corr)
      equal(200, http[0].http!.status)
      equal('ok', op[0].op!.outcome)

      st.close()
    }
    finally {
      delete process.env.TASKPAD_APIKEY
    }
  })

  test('the array form of options.feature binds through the generated feature', async () => {
    process.env.TASKPAD_APIKEY = APIKEY
    try {
      const st = Station.open({ config: null })
      const TaskpadSDK = loadSDK()
      const names = (pad: any) => pad._features.map((f: any) => f.name).join(',')

      const live = new TaskpadSDK(st.options({ base: BASE, feature: [] }))
      equal('station', names(live))
      ok(0 < (await live.Todo().list()).length)

      const mocked = st.connect(TaskpadSDK, {
        base: BASE,
        as: 'mock',
        feature: [{ name: 'test', active: true, entity: { todo: { t9: { id: 't9', title: 'mock' } } } }],
      })
      // The generated feature, then the carried adapter, inert (above).
      equal('test,station,station', names(mocked))
      equal('mock', (await mocked.Todo().list())[0].data().title)
      st.close()
    }
    finally {
      delete process.env.TASKPAD_APIKEY
    }
  })

  test('connect() on the regenerated SDK does not double-bind', async () => {
    process.env.TASKPAD_APIKEY = APIKEY
    try {
      const st = Station.open({ config: null })

      // connect() activates the station entry AND rides the carried
      // adapter on extend, so this construction reaches featureBinding
      // twice - generated feature first, carried adapter second. The
      // second arrival must be inert (_boundEntry), not an error.
      const pad = st.connect(loadSDK(), { base: BASE })

      ok(2 === pad._features.filter((f: any) => 'station' === f.name).length,
        'both the generated feature and the carried adapter are present')

      const construct = st.events().filter((e) => 'construct' === e.kind)
      equal(1, construct.length)
      equal(1, st.plugins().length)

      const result = await pad.Todo().list()
      ok(Array.isArray(result))

      equal(1, st.events().filter((e) => 'http' === e.kind).length)
      equal(1, st.events().filter((e) => 'op' === e.kind).length)

      st.close()
    }
    finally {
      delete process.env.TASKPAD_APIKEY
    }
  })

  test('the generated feature passes a list of secret names through to station', async () => {
    const open = () => Station.open({
      config: {
        station: 1,
        profiles: { default: { secrets: { providers: [{ kind: 'memory', values: { A_B: APIKEY } }] } } },
      },
    })
    const secret = ['a.b', 'c.d']

    const st = open()
    const pad = st.connect(loadSDK(), { base: BASE, feature: { station: { secret } } })
    deepStrictEqual(secret, pad.options().feature.station.secret)
    equal('a.b', st.plugins()[0].secretname)
    ok(0 < (await pad.Todo().list()).length)
    st.close()

    Station.reset()
    const refused = open()
    throws(() => refused.connect(loadSDK(), { base: BASE, feature: { station: { secret: 3 } } }),
      (err: any) => err.message.startsWith(
        'station_secret_name: instance "taskpad" feature "station" option "secret": '))
    refused.close()
  })

  test('active feature with no open station is an inert no-op', async () => {
    const TaskpadSDK = loadSDK()
    const pad = new TaskpadSDK({
      feature: {
        station: { active: true },
        test: { active: true, entity: { todo: { t1: { id: 't1', title: 'inert' } } } },
      },
    })

    const got = (await pad.Todo().load({ id: 't1' })).data()
    equal('inert', got.title)
  })
})
