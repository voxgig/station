// Ports of suites in typescript/test/declarative.test.ts, which is
// canonical.

const { describe, test } = require('node:test')
const { deepStrictEqual, equal, ok, throws } = require('node:assert')

const { Station } = require('../src/Station')
const { featureBinding } = require('../src/adapter')
const { provide, resetFactories } = require('../src/factory')

const NOTES = {
  base: 'http://127.0.0.1:9',
  options: { headers: { 'x-api-version': '2022-06-28' }, prefix: '/v1' },
}

function station(sdk) {
  return new Station({
    config: { station: 1, profiles: { default: { sdk } } },
    proxy: 'off', load: false,
  })
}

function recorder() {
  const seen = []
  class NotesSDK {
    constructor(o) {
      const { feature: _f, extend: _e, ...rest } = o
      seen.push(rest)
    }
  }
  return { NotesSDK, seen }
}

// What a generated SDK reads from sdkgen's list form: the entries by name.
function byname(feature) {
  return Array.isArray(feature)
    ? Object.fromEntries(feature.map(({ name, ...rest }) => [name, rest]))
    : feature || {}
}

// Binds through the adapter, the way a generated SDK does.
function bindingSDK(slug, feature) {
  const config = {
    main: { slug, name: slug, version: '1.0.0' },
    options: { auth: { prefix: 'Bearer ' }, server: {} },
    entity: {},
    ...(null == feature ? {} : { feature }),
  }
  class SDK {
    constructor(options) {
      this.options = options
      this._features = [{ name: 'station' }]
      this._mode = 'test'
      featureBinding({
        client: this,
        utility: { fetcher: async () => ({ status: 200 }) },
        options: { apikey: options.apikey, feature: {} },
        config,
      }, byname(options.feature).station)
    }
  }
  return { config, SDK }
}

describe('declared-options-and-feature-schema', () => {

  test('connect and adopt hand a named instance its declared options', () => {
    const st = station({ notes: NOTES })
    const { NotesSDK, seen } = recorder()

    st.connect(NotesSDK, { instance: 'notes' })
    st.adopt(NotesSDK, { instance: 'notes' })
    st.connect(NotesSDK, { feature: { station: { instance: 'notes' } } })

    equal(seen.length, 3)
    for (const one of seen) {
      deepStrictEqual(one, {
        base: 'http://127.0.0.1:9',
        headers: { 'x-api-version': '2022-06-28' },
        prefix: '/v1',
      })
    }
    st.close()
  })

  test('the caller wins per top-level key, as in build()', () => {
    const st = station({ notes: NOTES })
    const { NotesSDK, seen } = recorder()

    st.connect(NotesSDK, {
      as: 'notes$', headers: { 'x-caller': 'yes' }, suffix: '.json',
    })
    deepStrictEqual(seen[0], {
      base: 'http://127.0.0.1:9',
      headers: { 'x-caller': 'yes' },
      prefix: '/v1',
      suffix: '.json',
    })
    st.close()
  })

  test('options() hands a named instance its declared options too', () => {
    const st = station({ notes: NOTES })

    const { feature: _f, ...named } = st.options('notes', { suffix: '.json' })
    deepStrictEqual(named, {
      base: 'http://127.0.0.1:9',
      headers: { 'x-api-version': '2022-06-28' },
      prefix: '/v1',
      suffix: '.json',
    })

    const { feature: _g, ...unnamed } = st.options({ suffix: '.json' })
    deepStrictEqual(unnamed, { suffix: '.json' })
    st.close()
  })

  test('options() names the instance from a top-level instance or as, as connect does', () => {
    const notes = bindingSDK('notes')
    const blocks = { notes: NOTES, 'notes$eu': { options: { prefix: '/eu' } } }

    for (const named of [{ instance: 'notes$eu' }, { as: 'notes$eu' }]) {
      const st = station(blocks)
      const built = st.options({ ...named, suffix: '.json' })
      const { feature: _f, ...sdkopts } = built
      deepStrictEqual(sdkopts, { prefix: '/eu', suffix: '.json' })

      new notes.SDK(built)
      deepStrictEqual(st.plugins().map((p) => p.name), ['notes$eu'])
      st.close()
    }
  })

  test("options() keeps sdkgen's array form, with station in its pinned place", () => {
    const st = station({ notes: NOTES, 'notes$eu': { options: { prefix: '/eu' } } })

    const names = (feature) => feature.map((f) => f.name)
    const bare = st.options({ feature: [{ name: 'retry', active: true }] }).feature
    deepStrictEqual(names(bare), ['station', 'retry'])
    equal(true, bare[0].active)

    const tested = st.options({
      feature: [{ name: 'test', active: true }, { name: 'retry', active: true }],
    }).feature
    deepStrictEqual(names(tested), ['test', 'station', 'retry'])

    const moved = st.options({
      feature: [
        { name: 'retry', active: true },
        { name: 'station', instance: 'notes$eu' },
        { name: 'test', active: true },
      ],
    })
    deepStrictEqual(names(moved.feature), ['retry', 'test', 'station'])
    equal('notes$eu', moved.feature[2].instance, 'the caller\'s station entry is kept')
    equal('/eu', moved.prefix, 'the instance is read from the array')
    st.close()
  })

  test('an unnamed connect cannot apply them, and says so', () => {
    const notes = bindingSDK('notes')
    const st = station({ notes: NOTES })

    const client = st.connect(notes.SDK, { prefix: '/mine' })
    equal(client.options.headers, undefined)

    const warns = st.events()
      .filter((e) => 'notes' === e.plugin && null != e.meta?.warn)
      .map((e) => e.meta.warn)
    equal(warns.length, 1)
    ok(warns[0].includes('[base, headers]'), warns[0])
    ok(warns[0].includes('{ instance: "notes" }'), warns[0])
    st.close()
  })

  test('the declared order reaches the constructor as init order', () => {
    resetFactories()
    try {
      const pad = bindingSDK('pad', { retry: {}, cache: {}, log: {}, test: {} })
      provide('pad', { construct: (o) => new pad.SDK(o), config: pad.config })
      const names = (client) => client.options.feature.map((e) => e.name)
      const st = station({
        pad: {
          feature: {
            log: { active: true },
            retry: { active: true, retries: 2 },
            cache: { active: true, order: { before: 'retry' } },
          },
        },
      })

      // cache outside retry, log declared first and so outermost; a map
      // would have been ordered by name by the generated makeOptions.
      deepStrictEqual(names(st.sdk('pad')), ['station', 'retry', 'cache', 'log'])

      const tuned = st.create('pad', { feature: { retry: { retries: 5 }, test: {} } })
      deepStrictEqual(names(tuned), ['test', 'station', 'retry', 'cache', 'log'])
      deepStrictEqual(byname(tuned.options.feature).retry, { active: true, retries: 5 },
        'a per-call key merges over the declared entry')

      const listed = st.create('pad', { feature: [{ name: 'retry', retries: 7 }] })
      equal(7, byname(listed.options.feature).retry.retries, 'the list form is read by name')
      st.close()
    }
    finally { resetFactories() }
  })

  test('close() warns of a declared instance never built and an api block no instance uses', () => {
    resetFactories()
    const stripe = bindingSDK('stripe')
    const billing = bindingSDK('billing')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })
    const st = new Station({
      config: {
        station: 1,
        profiles: {
          default: {
            api: {
              stripe: { base: 'http://s' }, strpie: { base: 'http://t' }, pets: {}, billing: {},
            },
            sdk: {
              'stripe$eu': {}, 'stripe$us': {}, 'stripe$ca': {}, 'pets$off': { active: false },
            },
          },
        },
      },
      proxy: 'off', load: false,
    })
    st.sdk('stripe$eu')
    st.create('stripe$ca')
    st.connect(billing.SDK)
    const before = st.events().length
    st.close()
    resetFactories()
    deepStrictEqual(st.events().slice(before)
      .filter((e) => 'station' === e.kind && null != e.meta?.warn)
      .map((e) => e.meta.warn), [
      'declared instance "stripe$us" was never built',
      'api block "strpie" is referenced by no instance',
    ])
  })

  test('sdk() takes the test feature options its optspec declares', () => {
    resetFactories()
    try {
      const joplin = bindingSDK('joplin', {
        test: {
          options: { active: false },
          optspec: { entity: '`$MAP`', net: '`$MAP`' },
          strict: false,
          transport: 'base',
        },
      })
      provide('joplin', { construct: (o) => new joplin.SDK(o), config: joplin.config })

      for (const test of [
        { active: true, entity: { note: {} } },
        { active: true, net: { offline: true } },
      ]) {
        const st = station({ joplin: { feature: { test } } })
        st.sdk('joplin')
        st.close()
      }

      const st = station({ joplin: { feature: { test: { entity: 'note' } } } })
      throws(() => st.sdk('joplin'), /expects map, but found string/)
      st.close()
    }
    finally { resetFactories() }
  })
})

describe('declarative-front-door', () => {

  test('warm() answers a hoisted credential for its own instance alone', async () => {
    const stripe = bindingSDK('stripe')
    const warm = async (values, names) => {
      const st = new Station({
        config: {
          station: 1,
          profiles: {
            default: {
              secrets: { providers: [{ kind: 'memory', values }] },
              api: { stripe: { secret: 'shared.key' } },
              sdk: { 'stripe$a': {}, 'stripe$b': {} },
            },
          },
        },
        proxy: 'off', load: false,
      })
      st.adopt(stripe.SDK, { as: 'a', apikey: 'sk-resident-a' })
      const out = await st.warm(names)
      st.close()
      return out
    }

    deepStrictEqual(await warm({}, ['stripe$a', 'stripe$b']),
      { warmed: ['stripe$a'], missed: ['stripe$b'] })
    deepStrictEqual(await warm({}, ['stripe$b', 'stripe$a']),
      { warmed: ['stripe$a'], missed: ['stripe$b'] })
    deepStrictEqual(await warm({ SHARED_KEY: 'sk-shared' }, ['stripe$a', 'stripe$b']),
      { warmed: ['stripe$a', 'stripe$b'], missed: [] })
  })

  test('warm() asks for the first name a list of secret names writes', async () => {
    const st = new Station({
      config: {
        station: 1,
        profiles: {
          default: {
            secrets: { providers: [{ kind: 'memory', values: { SHARED_KEY: 'sk-shared' } }] },
            api: { stripe: { secret: ['shared.key', 'shared.pass'] } },
            sdk: { 'stripe$a': {}, 'stripe$b': { secret: [] } },
          },
        },
      },
      proxy: 'off', load: false,
    })
    deepStrictEqual(await st.warm(), { warmed: ['stripe$a'], missed: ['stripe$b'] })
    st.close()
  })

  test("create() holds the call's own order against station's pin", () => {
    resetFactories()
    try {
      const stripe = bindingSDK('stripe', { retry: {}, cache: {} })
      let built = 0
      provide('stripe', {
        construct: (o) => { built++; return new stripe.SDK(o) },
        config: stripe.config,
      })
      const st = station({ 'stripe$t': {} })

      throws(() => st.create('stripe$t', { feature: { retry: { order: { after: 'station' } } } }),
        /station_feature_order/)
      throws(() => st.create('stripe$t', { feature: [{ name: 'cache', order: { band: 150 } }] }),
        /station_feature_order/)
      equal(0, built)

      const kept = st.create('stripe$t', {
        feature: { retry: { active: true }, cache: { order: { before: 'station' } } },
      })
      deepStrictEqual(kept.options.feature.map((e) => e.name),
        ['station', 'cache', 'retry'], 'a constraint that keeps the pin is honoured')
      st.close()
    }
    finally { resetFactories() }
  })

  test("create() checks the call's own features before constructing", () => {
    resetFactories()
    try {
      const stripe = bindingSDK('stripe',
        { retry: { options: { retries: 1 }, strict: true } })
      let built = 0
      provide('stripe', {
        construct: (o) => { built++; return new stripe.SDK(o) },
        config: stripe.config,
      })
      const st = station({ 'stripe$t': {} })

      throws(() => st.create('stripe$t', { feature: { ratelimt: { active: true } } }),
        /station_feature_unknown/)
      throws(() => st.create('stripe$t', { feature: [{ name: 'retry', retires: 5 }] }),
        /station_feature_option/)
      equal(0, built)

      st.create('stripe$t', {
        feature: { retry: { retries: 3 }, station: { active: true } },
      })
      equal(1, built, 'station s own entry is the adapter s to read')
      st.close()
    }
    finally { resetFactories() }
  })

  test('featuresOf answers an auto-tagged client with its declared instance s features', () => {
    resetFactories()
    try {
      const stripe = bindingSDK('stripe', { retry: {} })
      provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })
      const st = new Station({
        config: {
          station: 1,
          profiles: {
            default: {
              api: { stripe: { feature: { retry: { active: true, retries: 1 } } } },
              sdk: { 'stripe$eu': { feature: { retry: { retries: 4 } } } },
            },
          },
        },
        proxy: 'off', load: false,
      })
      const client = st.create('stripe$eu')
      equal(4, byname(client.options.feature).retry.retries)

      const { merged, from } = st.featuresOf('stripe$1')
      equal(4, merged.retry.retries, 'what the client was built with')
      equal('default.sdk', from.retry.retries)
      equal('default.api', from.retry.active)
      st.close()
    }
    finally { resetFactories() }
  })
})
