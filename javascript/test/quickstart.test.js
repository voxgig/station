// The §11 walkthroughs, run for real: the two-line quickstart against a
// live test API, injection at the transport seam, placeholder-safe
// options()/prepare(), and the event stream. The SDK is a REAL generated
// SDK (gnarly-pets, built by sdkgen from an OpenAPI spec) served by the
// gnarly-pets test server - nothing here is mocked.
//
// A port of typescript/test/quickstart.test.ts, which is canonical -
// this port runs against the js target's generated SDK, so the plugin
// is gnarly-pets (the js SDK this checkout generates) rather than
// taskpad, and the auth prefix is Bearer.

const { test, describe, before, after, beforeEach } = require('node:test')
const { equal, ok, deepEqual, match } = require('node:assert')

const { spawn, execFileSync } = require('node:child_process')
const Path = require('node:path')

const Fs = require('node:fs')
const Os = require('node:os')
const { inspect } = require('node:util')

const { Station } = require('../src/Station')
const { normalizeDescriptor } = require('../src/descriptor')

const SDK_ROOT = process.env.STATION_TEST_SDKS || '/home/user/voxgig-sdk'
const API_ROOT = Path.join(__dirname, '..', '..', 'test', 'api')

const APIKEY = 'gnarly-pet-key-3'

function loadSDK() {
  // The generated js package runs straight from src; require the entry.
  return require(Path.join(SDK_ROOT, 'gnarly-pets-sdk', 'js', 'src', 'GnarlyPetsSDK'))
    .GnarlyPetsSDK
}

// The option the SDK takes its credential in, by station's own rule:
// sdkgen 5.0.0 names a bearer credential `token`, and earlier SDKs `apikey`.
function credentialOption() {
  const { config } = require(Path.join(SDK_ROOT, 'gnarly-pets-sdk', 'js', 'src', 'Config'))
  return normalizeDescriptor(config).descriptor.auth.credential[0].option
}

// The integration suites run against REAL generated SDKs; without a
// generated checkout (STATION_TEST_SDKS) they skip rather than fail.
const HAVE_SDKS = Fs.existsSync(Path.join(SDK_ROOT, 'gnarly-pets-sdk', 'js', 'src'))

// An application that imports station and, with `import`, the SDK too.
const APP = `
const { Station, provided } = require('@voxgig/station-js')
const mode = process.argv[2]
if ('import' === mode) { require('@voxgig-sdk/gnarly-pets-sdk-js') }
const before = provided()
const block = 'key' === mode ? { package: '@voxgig-sdk/gnarly-pets-sdk-js' } : {}
const station = Station.open({
  config: { station: 1, profiles: { default: { sdk: { 'gnarly-pets': block } } } },
})
station.sdk('gnarly-pets').Pet().list().then((list) => {
  const http = station.events().filter((e) => 'http' === e.kind)
  console.log(JSON.stringify({
    before, after: provided(), count: list.length,
    status: http.map((e) => e.http.status),
  }))
  station.close()
})
`

// Each run is a fresh process, so nothing this suite loaded can stand
// in for the SDK registering itself.
function byName(mode) {
  const app = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'station-byname-'))
  try {
    const link = (pkg, to) => {
      const at = Path.join(app, 'node_modules', pkg)
      Fs.mkdirSync(Path.dirname(at), { recursive: true })
      Fs.symlinkSync(to, at, 'dir')
    }
    link('@voxgig/station-js', Path.join(__dirname, '..'))
    link('@voxgig-sdk/gnarly-pets-sdk-js', Path.join(SDK_ROOT, 'gnarly-pets-sdk', 'js'))
    Fs.writeFileSync(Path.join(app, 'app.js'), APP)
    const out = execFileSync(process.execPath, ['app.js', mode], {
      cwd: app, env: { ...process.env, GNARLY_PETS_APIKEY: APIKEY }, encoding: 'utf8',
    })
    return JSON.parse(out)
  }
  finally {
    Fs.rmSync(app, { recursive: true, force: true })
  }
}

let server

before(async () => {
  if (!HAVE_SDKS) { return }
  server = spawn('node', [Path.join(API_ROOT, 'gnarly-pets', 'server.js')], {
    env: { ...process.env, GNARLY_PETS_APIKEY: APIKEY },
    stdio: ['ignore', 'pipe', 'inherit'],
  })
  await new Promise((resolve, reject) => {
    server.stdout.on('data', () => resolve())
    server.on('error', reject)
    setTimeout(() => reject(new Error('gnarly-pets server did not start')), 5000)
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

describe('quickstart', { skip: !HAVE_SDKS }, () => {

  test('two lines, secret from the documented env var', async () => {
    process.env.GNARLY_PETS_APIKEY = APIKEY
    try {
      const station = Station.open({ config: null })
      const pets = station.connect(loadSDK())

      const result = await pets.Pet().list()
      ok(Array.isArray(result), 'list() returns entities')
      ok(0 < result.length)

      // The op and http events correlate via corr (§3, §6).
      const events = station.events()
      const http = events.filter((e) => 'http' === e.kind)
      const op = events.filter((e) => 'op' === e.kind)
      equal(1, http.length)
      equal(1, op.length)
      equal(http[0].corr, op[0].corr)
      equal(200, http[0].http.status)
      equal('pet', op[0].op.entity)
      equal('list', op[0].op.op)
      equal('ok', op[0].op.outcome)

      station.close()
    }
    finally {
      delete process.env.GNARLY_PETS_APIKEY
    }
  })

  test('options() and prepare() never hold the key (R1)', async () => {
    process.env.GNARLY_PETS_APIKEY = APIKEY
    try {
      const station = Station.open({ config: null })
      const pets = station.connect(loadSDK())

      // The key is out of app code's way: options() never exposes the
      // value, prepare() output is safe to hand to an agent (§5.3, §11).
      ok(!JSON.stringify(pets.options()).includes(APIKEY))
      const fetchdef = await pets.prepare({ path: '/api/pet', method: 'GET' })
      ok(!JSON.stringify(fetchdef).includes(APIKEY))

      // And the wire still gets the real value, which the transport places.
      const result = await pets.Pet().list()
      ok(Array.isArray(result))

      station.close()
    }
    finally {
      delete process.env.GNARLY_PETS_APIKEY
    }
  })

  test('a named instance is constructed with the placeholder (R1)', async () => {
    process.env.GNARLY_PETS_APIKEY = APIKEY
    try {
      const station = Station.open({ config: null })
      const pets = station.connect(loadSDK(), { instance: 'gnarly-pets' })

      equal(pets.options()[credentialOption()], '[station:gnarly-pets]')
      const fetchdef = await pets.prepare({ path: '/api/pet', method: 'GET' })
      match(JSON.stringify(fetchdef.headers), /\[station:gnarly-pets\]/)
      ok(!JSON.stringify(fetchdef).includes(APIKEY))

      const result = await pets.Pet().list()
      ok(Array.isArray(result))

      station.close()
    }
    finally {
      delete process.env.GNARLY_PETS_APIKEY
    }
  })

  test('an operation the allowlist does not admit is refused before its request', async () => {
    const station = Station.open({
      config: {
        station: 1,
        profiles: { default: { sdk: { 'gnarly-pets': { policy: { allow: { op: ['load'] } } } } } },
      },
    })
    const pets = station.connect(loadSDK(), { instance: 'gnarly-pets' })

    let thrown = null
    try { await pets.Pet().list() }
    catch (e) { thrown = e }
    match(String(thrown?.message), /station_op_allow: operation "pet.list" denied/)
    equal(0, station.events().filter((e) => 'http' === e.kind).length)

    // One refusal: the operation ends at PrePoint, so the transport, which
    // would refuse it again, never sees it.
    deepEqual(station.events().filter((e) => 'error' === e.kind).map((e) => e.err.code),
      ['station_op_allow'])

    station.close()
  })

  // The generated pipeline reaches PreDone with the 404, then PreUnexpected.
  test('a failed operation emits one op event', async () => {
    const station = Station.open({ config: null })
    const pets = station.connect(loadSDK(),
      { feature: { test: { active: true, entity: { pet: {} } } } })

    let thrown = null
    try { await pets.Pet().load({ id: 'nope' }) }
    catch (e) { thrown = e }
    ok(null != thrown, 'load failed')

    const op = station.events().filter((e) => 'op' === e.kind)
    deepEqual(op.map((e) => [e.op.op, e.op.outcome]), [['load', 'err']])

    station.close()
  })

  test('adopt hoists a resident credential', async () => {
    const station = Station.open({ config: null })
    const pets = station.adopt(loadSDK(), { [credentialOption()]: APIKEY })

    ok(!JSON.stringify(pets.options()).includes(APIKEY), 'the SDK never holds the key')

    const result = await pets.Pet().list()
    ok(Array.isArray(result))

    const warns = station.events().filter((e) =>
      'station' === e.kind && /hoisted/.test(String(e.meta?.warn || '')))
    equal(1, warns.length)

    station.close()
  })

  test('a missing secret is station_secret_no_value on the op path', async () => {
    delete process.env.GNARLY_PETS_APIKEY
    const station = Station.open({ config: null })
    const pets = station.connect(loadSDK())

    let thrown = null
    try { await pets.Pet().list() }
    catch (e) { thrown = e }
    ok(null != thrown, 'op failed')
    match(String(thrown.message), /station_secret_no_value/)

    const errs = station.events().filter((e) => 'error' === e.kind)
    equal(1, errs.length)
    equal('station_secret_no_value', errs[0].err.code)

    station.close()
  })

  test('descriptor carries slug/version/target from the embedded config', async () => {
    process.env.GNARLY_PETS_APIKEY = APIKEY
    try {
      const station = Station.open({ config: null })
      station.connect(loadSDK())

      const d = station.descriptorOf('gnarly-pets')
      equal('gnarly-pets', d.slug)
      equal('GNARLY_PETS', d.envtoken)
      equal('js', d.target)
      equal('0.0.1', d.version)
      equal('gnarly_pets.apikey', d.auth.secretname)
      deepEqual(Object.keys(d.entities), ['pet', 'visit'])
      ok(d.entities.pet.ops.list)

      station.close()
    }
    finally {
      delete process.env.GNARLY_PETS_APIKEY
    }
  })

  test('test feature stays mocked: no injection into mock transports', async () => {
    process.env.GNARLY_PETS_APIKEY = APIKEY
    try {
      const station = Station.open({ config: null })
      const SDK = loadSDK()
      const pets = station.connect(SDK, {
        feature: { test: { active: true, entity: { pet: { p9: { id: 'p9', name: 'mock' } } } } },
      })

      const got = (await pets.Pet().load({ id: 'p9' })).data()
      equal('mock', got.name)

      // The http event saw the mock attempt; the placeholder was never
      // swapped (mode !== live), so no real value entered the mock store.
      const http = station.events().filter((e) => 'http' === e.kind)
      equal(1, http.length)

      station.close()
    }
    finally {
      delete process.env.GNARLY_PETS_APIKEY
    }
  })

  test('the options hold no secret after a live request', async () => {
    process.env.GNARLY_PETS_APIKEY = APIKEY
    try {
      const station = Station.open({ config: null })
      const pets = station.connect(loadSDK())
      await pets.Pet().list()

      const options = pets.options()
      ok(!JSON.stringify(options).includes(APIKEY))
      ok(!inspect(options, { depth: Infinity, showHidden: true }).includes(APIKEY))
      ok(!inspect(pets, { depth: Infinity, showHidden: true }).includes(APIKEY))

      station.close()
    }
    finally {
      delete process.env.GNARLY_PETS_APIKEY
    }
  })

  test('sdk() builds the SDK the package key names, with no import of it', () => {
    const got = byName('key')
    deepEqual(got.before, [])
    deepEqual(got.after, ['gnarly-pets'])
    ok(0 < got.count)
    deepEqual(got.status, [200])
  })

  test('an import of the SDK registers it, so sdk() needs no package key', () => {
    const got = byName('import')
    deepEqual(got.before, ['gnarly-pets'])
    ok(0 < got.count)
    deepEqual(got.status, [200])
  })
})
