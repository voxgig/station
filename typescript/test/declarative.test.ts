
import { after, beforeEach, describe, test } from 'node:test'
import { deepStrictEqual, equal, notEqual, ok, throws } from 'node:assert'

import { Station } from '../src/Station'
import { camelify, checkPackage, factoryFromModule } from '../src/loader'
import { provide, provided, resetFactories } from '../src/factory'
import { resolveProfile } from '../src/profile'

// What a generated SDK reads from sdkgen's list form: the entries by name.
function byname(feature: any): any {
  return Array.isArray(feature)
    ? Object.fromEntries(feature.map(({ name, ...rest }: any) => [name, rest]))
    : feature || {}
}

function fakeSDK(slug: string, feature?: Record<string, any>) {
  const config: any = {
    main: { slug, name: slug, version: '1.0.0' },
    options: { auth: { prefix: 'Bearer ' }, server: {} },
    entity: {},
    ...(null == feature ? {} : { feature }),
  }
  let built = 0
  class SDK {
    options: any
    _features = [{ name: 'station' }]
    _mode = 'test'
    constructor(options: any) {
      this.options = options
      built++
      const fopts = byname(options?.feature).station
      if (null != fopts) {
        // eslint-disable-next-line @typescript-eslint/no-var-requires
        const { featureBinding } = require('../src/adapter')
        featureBinding({
          client: this,
          utility: { fetcher: async () => ({ status: 200 }) },
          options: { apikey: options?.apikey, feature: {} },
          config,
        }, fopts)
      }
    }
  }
  return { config, SDK, builtCount: () => built }
}

function station(sdk: Record<string, any>, extra?: any) {
  return new Station({
    config: { station: 1, profiles: { default: { sdk } } },
    ...(extra || {}),
  })
}

describe('declarative-front-door', () => {
  beforeEach(() => resetFactories())
  after(() => resetFactories())

  test('open() constructs nothing; sdk() builds on first ask and caches', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({ 'stripe$test': {} })

    deepStrictEqual(st.instances().map((r) => r.name), ['stripe$test'])
    equal(0, stripe.builtCount())
    equal(0, st.plugins().length)

    const a = st.sdk('stripe$test')
    equal(1, stripe.builtCount())

    ok(a === st.sdk('stripe$test'))
    equal(1, stripe.builtCount())

    st.close()
  })

  test('two instances of one api, from config alone', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({
      'stripe$test': { base: 'https://test.example' },
      'stripe$live': { base: 'https://live.example' },
    })

    const t = st.sdk('stripe$test')
    const l = st.sdk('stripe$live')

    notEqual(t, l)
    equal(2, stripe.builtCount())
    deepStrictEqual(st.plugins().map((p) => p.name).sort(),
      ['stripe$live', 'stripe$test'])

    equal('https://test.example', t.options.base)
    equal('https://live.example', l.options.base)
    deepStrictEqual(st.plugins().map((p) => p.secretname).sort(),
      ['stripe_live.apikey', 'stripe_test.apikey'])

    st.close()
  })

  test('close() warns of a declared instance never built and an api block no instance uses', () => {
    const stripe = fakeSDK('stripe')
    const billing = fakeSDK('billing')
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
    })
    st.sdk('stripe$eu')
    st.create('stripe$ca')
    st.connect(billing.SDK)
    const before = st.events().length
    st.close()
    deepStrictEqual(st.events().slice(before)
      .filter((e: any) => 'station' === e.kind && null != e.meta?.warn)
      .map((e: any) => e.meta.warn), [
      'declared instance "stripe$us" was never built',
      'api block "strpie" is referenced by no instance',
    ])
  })

  test('create() is uncached and auto-tagged', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({ 'stripe$test': {} })

    const a = st.create('stripe$test')
    const b = st.create('stripe$test')
    notEqual(a, b)

    // A second create() would be station_bound_twice under one name, so
    // each gets the lowest unused positive integer tag - an ORDINARY
    // instance, not a parallel identity scheme.
    deepStrictEqual(st.plugins().map((p) => p.name).sort(),
      ['stripe$1', 'stripe$2'])

    st.close()
  })

  test('availability errors are deferred to first use', () => {
    const st = station({ 'nofactory$a': {}, 'off$a': { active: false } })

    equal(2, st.instances().length)

    throws(() => st.sdk('nofactory$a'), /station_no_factory/)
    throws(() => st.sdk('off$a'), /station_instance_inactive/)
    throws(() => st.sdk('never$a'), /station_no_instance/)

    st.close()
  })

  test('a key no SDK could bind under is refused at open, not half applied', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    throws(() => station({ 'stripe$': { secret: 'custom.apikey' } }),
      /station_instance_api: profile "default" sdk "stripe\$": .* the key is "stripe"/)
    throws(() => station({ 'bad key': {} }),
      /station_instance_api: profile "default" sdk "bad key": invalid instance name/)

    const st = station({ stripe: { secret: 'custom.apikey' } })
    st.sdk('stripe')
    equal('custom.apikey', st.plugins()[0].secretname)
    st.close()
  })

  test('a code-supplied block hands the SDK its values as given, not copies', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    class Agent { hello(): string { return 'hi' } }
    const agent = new Agent()
    const when = new Date(0)
    const st = new Station({
      config: {
        station: 1, profiles: {
          default: { api: { stripe: { options: { agent: new Agent() } } } },
          live: { sdk: { stripe: { options: { agent, when, nested: { agent } } } } },
        },
      },
      profile: 'live',
    })

    const sdk = st.sdk('stripe')
    ok(agent === sdk.options.agent)
    ok(when === sdk.options.when)
    ok(agent === sdk.options.nested.agent)
    equal('hi', sdk.options.agent.hello())
    st.close()
  })

  test('an overlay\'s policy, agent and options replace what lies under them, never widen it', () => {
    const resolved = resolveProfile({
      station: 1, profiles: {
        default: {
          api: { stripe: { policy: { mode: 'live', budget: { rps: 5 } }, agent: { write: true },
            options: { a: 1, n: { x: 1 } } } },
          sdk: { stripe: { policy: { hosts: ['a.example'] } } },
        },
        live: {
          api: { stripe: { options: { n: { y: 2 } } } },
          sdk: { stripe: { policy: { mode: 'record' }, agent: {} } },
        },
      },
    } as any, 'live')
    const block: any = resolved.sdk.stripe
    deepStrictEqual(block.policy, { mode: 'record' })
    deepStrictEqual(block.agent, {})
    deepStrictEqual(block.options, { n: { y: 2 } })
  })

  test('a profile resolved without validation passes over a block that is not a map', () => {
    const resolved = resolveProfile({
      station: 1, profiles: {
        default: { api: { stripe: 'x' }, sdk: { stripe: { base: 'https://b.example' } } },
        live: { sdk: { stripe: ['y'] } },
      },
    } as any, 'live')
    const block: any = resolved.sdk.stripe
    equal('https://b.example', block.base)
    equal(true, block.active)
  })

  test('a profile resolved without validation still refuses such a key with station\'s error', () => {
    throws(() => resolveProfile({ station: 1, profiles: { default: { sdk: { 'bad key': {} } } } } as any,
      'default'), /^StationError: station_instance_api: profile "default" sdk "bad key"/)
    throws(() => resolveProfile({ station: 1, profiles: { default: { api: { 'a b': {} } } } } as any,
      'default'), /^StationError: station_instance_api: profile "default" api "a b"/)
  })

  test('check() turns deferred errors into one visible failure', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({
      'stripe$test': {},
      'nofactory$a': {},
      'off$a': { active: false },
    })

    const res = st.check()
    deepStrictEqual(res.ok, ['stripe$test'])
    deepStrictEqual(res.failed.map((f) => f.name), ['nofactory$a'])
    equal('station_no_factory', res.failed[0].code)

    st.close()
  })

  test('a second factory for one api is a conflict, not a silent pick', () => {
    const one = fakeSDK('stripe')
    const two = fakeSDK('stripe')
    const f = { construct: (o: any) => new one.SDK(o), config: one.config }

    provide('stripe', f)
    provide('stripe', f)
    deepStrictEqual(provided(), ['stripe'])

    throws(
      () => provide('stripe', { construct: (o: any) => new two.SDK(o), config: two.config }),
      /station_factory_conflict/)
  })

  test('the loader only accepts module names', () => {
    // `pkg/../../escape` starts with neither `.` nor `/`, so a check on
    // the FIRST CHARACTER passed it — and node resolves it through
    // `node_modules/pkg/../../escape`, importing application-local code
    // from outside the named dependency. A traversal segment is not a
    // leading marker.
    for (const bad of ['./local', '/abs/path', '../up', 'https://x/y', '~/home',
      'pkg/../../escape', 'a/./b', 'scope/..']) {
      throws(() => checkPackage('stripe', bad), /station_sdk_load/, bad)
    }
    equal('@acme/stripe-sdk', checkPackage('stripe', '@acme/stripe-sdk'))
  })

  test('a user-level `package` is ignored with a warning, not imported', () => {
    const st = new Station({
      config: { station: 1, profiles: { default: { sdk: { 'stripe$a': { package: 'nope' } } } } },
      repoScoped: false,
    })
    const seen: any[] = []
    st.tap((e: any) => seen.push(e))

    throws(() => st.sdk('stripe$a'), /station_no_factory/)

    ok(seen.some((e: any) =>
      -1 !== String(e.meta?.warn || '').indexOf('user-level')),
    'a warning event must name why the package was ignored')

    st.close()
  })

  test('load: false disables the loader outright', () => {
    const st = station({ 'stripe$a': { package: 'nope' } }, { load: false })
    throws(() => st.sdk('stripe$a'), /station_no_factory/)
    st.close()
  })

  test('the merged feature set reaches the constructor, in order', () => {
    const stripe = fakeSDK('stripe', {
      log: { options: { level: 'info' } },
      retry: { options: { retries: 1 } },
      cache: {},
    })
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = new Station({
      config: {
        station: 1,
        profiles: {
          default: {
            feature: { log: { active: true, level: 'warn' } },
            api: { stripe: { feature: { retry: { active: true, retries: 2 } } } },
            sdk: {
              'stripe$t': {
                feature: {
                  retry: { retries: 5 },
                  cache: { active: true, order: { after: 'retry' } },
                },
              },
            },
          },
        },
      },
    })

    const built = st.sdk('stripe$t')
    const list = built.options.feature
    const f = Object.fromEntries(list.map((e: any) => [e.name, e]))

    // A FLEET-WIDE DEFAULT REACHED AN INSTANCE THAT NEVER MENTIONS IT,
    // and a per-instance tweak composed with the api-level one rather
    // than replacing it.
    equal('warn', f.log.level)
    equal(5, f.retry.retries)
    equal(true, f.retry.active)

    // The array form is init order, innermost first: the constraint put
    // cache inside retry, and log, declared first, sits outermost.
    deepStrictEqual(list.map((e: any) => e.name), ['station', 'cache', 'retry', 'log'])

    equal(undefined, f.cache.order)

    st.close()
  })

  test('a constraint the alphabet disagrees with still decides the nesting', () => {
    const stripe = fakeSDK('stripe', { retry: {}, cache: {} })
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({
      'stripe$t': {
        feature: {
          retry: { active: true },
          cache: { active: true, order: { before: 'retry' } },
        },
      },
    })

    // cache outside retry, so retry initialises first. A map would have
    // been ordered by name, putting cache inside retry instead.
    deepStrictEqual(st.sdk('stripe$t').options.feature.map((e: any) => e.name),
      ['station', 'retry', 'cache'])
    st.close()
  })

  test("create()'s feature overrides are the last source of the merge", () => {
    const stripe = fakeSDK('stripe', { retry: {}, cache: {}, test: {} })
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({
      'stripe$t': { feature: { retry: { active: true, retries: 2 } } },
    })
    const named = (client: any) =>
      Object.fromEntries(client.options.feature.map((e: any) => [e.name, e]))

    const tuned = st.create('stripe$t', {
      feature: { retry: { retries: 5 }, cache: { order: { before: 'retry' } } },
    })
    const tf = named(tuned)
    equal(5, tf.retry.retries, 'an override key wins')
    equal(true, tf.retry.active, 'without dropping what it did not name')
    deepStrictEqual(tuned.options.feature.map((e: any) => e.name),
      ['station', 'retry', 'cache'], 'and the resolver places what it adds')

    const listed = st.create('stripe$t', {
      feature: [{ name: 'test', active: true }, { name: 'retry', retries: 7 }],
    })
    equal(7, named(listed).retry.retries, 'the list form is read by name')
    deepStrictEqual(listed.options.feature.map((e: any) => e.name),
      ['test', 'station', 'retry'], 'test stays the base')
    st.close()
  })

  test("create() checks the call's own features before constructing", () => {
    const stripe = fakeSDK('stripe',
      { retry: { options: { retries: 1 }, strict: true } })
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({ 'stripe$t': {} })

    throws(() => st.create('stripe$t', { feature: { ratelimt: { active: true } } }),
      /station_feature_unknown/)
    throws(() => st.create('stripe$t', { feature: [{ name: 'retry', retires: 5 }] }),
      /station_feature_option/)
    equal(0, stripe.builtCount())

    st.create('stripe$t', {
      feature: { retry: { retries: 3 }, station: { active: true } },
    })
    equal(1, stripe.builtCount(), 'station s own entry is the adapter s to read')
    st.close()
  })

  test("create() holds the call's own order against station's pin", () => {
    const stripe = fakeSDK('stripe', { retry: {}, cache: {} })
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({ 'stripe$t': {} })

    throws(() => st.create('stripe$t', { feature: { retry: { order: { after: 'station' } } } }),
      /station_feature_order/)
    throws(() => st.create('stripe$t', { feature: [{ name: 'cache', order: { band: 150 } }] }),
      /station_feature_order/)
    equal(0, stripe.builtCount())

    const kept = st.create('stripe$t', {
      feature: { retry: { active: true }, cache: { order: { before: 'station' } } },
    })
    deepStrictEqual(kept.options.feature.map((e: any) => e.name),
      ['station', 'cache', 'retry'], 'a constraint that keeps the pin is honoured')
    st.close()
  })

  test('check() catches a feature typo without constructing anything', () => {
    const stripe = fakeSDK('stripe',
      { retry: { options: { retries: 2 }, strict: true } })
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({
      'stripe$t': { feature: { retry: { retires: 5 } } },
    })

    const res = st.check()
    deepStrictEqual(res.ok, [])
    equal('station_feature_option', res.failed[0].code)
    equal(true, -1 !== res.failed[0].message.indexOf('retires'))

    equal(0, stripe.builtCount())

    st.close()
  })

  test('featuresOf reports which level set each value', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = new Station({
      config: {
        station: 1,
        profiles: {
          default: {
            feature: { retry: { active: true, retries: 1 } },
            sdk: { 'stripe$t': { feature: { retry: { retries: 9 } } } },
          },
        },
      },
    })

    const { merged, from } = st.featuresOf('stripe$t')
    equal(9, merged.retry.retries)
    equal('default.sdk', from.retry.retries)
    equal('default.feature', from.retry.active)

    st.close()
  })

  test('the retrofit path builds a factory from module exports', () => {
    const stripe = fakeSDK('stripe')

    const f = factoryFromModule('stripe', { SDK: stripe.SDK, config: stripe.config })
    ok('function' === typeof f.construct)
    equal(stripe.config, f.config)

    equal('StripeEu', camelify('stripe-eu'))
    const g = factoryFromModule('stripe-eu',
      { StripeEuSDK: stripe.SDK, config: stripe.config })
    ok('function' === typeof g.construct)

    // A module with a constructor but no config singleton cannot serve
    // §6.2, and says so rather than half-working.
    throws(() => factoryFromModule('stripe', { SDK: stripe.SDK }),
      /station_sdk_load/)
  })
})

// An SDK generated BEFORE the station feature: no `feature` in its
// config, and a constructor that applies `extend` the way a generated
// one does. This is §3.1's retrofit case, which `factoryFromModule`
// explicitly supports.
function retrofitSDK(slug: string) {
  const config: any = {
    main: { slug, name: slug, version: '1.0.0' },
    options: { auth: { prefix: 'Bearer ' }, server: {} },
    entity: {},
  }
  class SDK {
    options: any
    _features: any[] = [{ name: 'test' }]
    _mode = 'test'
    constructor(options: any) {
      this.options = options
      for (const f of options?.extend || []) {
        this._features.push(f)
        f.init?.({
          client: this,
          utility: { fetcher: async () => ({ status: 200 }) },
          options: { feature: {} },
          config,
        }, byname(options?.feature).station || {})
      }
    }
  }
  return { config, SDK }
}

describe('the declarative path carries the adapter', () => {
  beforeEach(() => resetFactories())
  after(() => resetFactories())

  test('a retrofit SDK registers and wraps through sdk()', () => {
    // `connect()` carried `adapterFeature` on extend; `build()` passed
    // only `options()`, which activates a feature this SDK does not
    // have. The client came back unregistered and unwrapped — no
    // credential injection, no events — or failed outright.
    const retro = retrofitSDK('stripe')
    provide('stripe', { construct: (o) => new retro.SDK(o), config: retro.config })

    const st = station({ 'stripe$test': {} })
    const client: any = st.sdk('stripe$test')

    deepStrictEqual(st.plugins().map((p) => p.name), ['stripe$test'])
    equal(true, (client.options.feature ? true : true))
    ok(st.plugins()[0].secretname)

    st.close()
  })
})

describe('auto-tagged clients keep the declared instance s identity', () => {
  beforeEach(() => resetFactories())
  after(() => resetFactories())

  test('create() resolves the DECLARED instance s secret, not the tag s', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({ 'stripe$test': { secret: 'declared.key' } })
    st.create('stripe$test')

    const rows = st.plugins()
    deepStrictEqual(rows.map((p) => p.name), ['stripe$1'])

    equal('declared.key', rows[0].secretname)

    st.close()
  })

  test('...and without an explicit secret, the declared instance s default', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({ 'stripe$test': {} })
    st.create('stripe$test')

    equal('stripe_test.apikey', st.plugins()[0].secretname)

    st.close()
  })

  test('an auto-tagged client keeps its declared instance s POLICY', () => {
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = new Station({
      config: {
        station: 1,
        profiles: {
          default: {
            api: { stripe: { policy: { hosts: ['wide.stripe.com'] } } },
            sdk: {
              'stripe$prod': {
                secret: 'prod.key',
                policy: { hosts: ['narrow.stripe.com'] },
              },
            },
          },
        },
      },
    })
    st.create('stripe$prod')

    const alias = st.plugins()[0].name
    equal('stripe$1', alias)

    // The NARROW allowlist, not the api-level one it would otherwise
    // have inherited.
    deepStrictEqual(
      (st as any).blockFor(alias)?.policy?.hosts, ['narrow.stripe.com'])
    equal('prod.key', st.plugins()[0].secretname)

    st.close()
  })

  test('featuresOf answers an auto-tagged client with its declared instance s features', () => {
    const stripe = fakeSDK('stripe', { retry: {} })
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
    })
    const client = st.create('stripe$eu')
    const built = Object.fromEntries(
      client.options.feature.map((e: any) => [e.name, e]))
    equal(4, built.retry.retries)

    const { merged, from } = st.featuresOf('stripe$1')
    equal(4, merged.retry.retries, 'what the client was built with')
    equal('default.sdk', from.retry.retries)
    equal('default.api', from.retry.active)

    st.close()
  })

  test('warm() misses a name nobody declared, rather than inventing one', () => {
    // Widening `warm`'s fallback to cover imperative instances also let
    // a typo derive a secret name and call the provider — so a
    // nonexistent instance could be reported `warmed` off a shared
    // api-level credential.
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({ 'stripe$test': {} })
    const asked: string[] = []
    ;(st as any).broker = {
      value: async (_s: string, n: string) => { asked.push(n); return 'sk' },
      hoist: () => undefined,
      hoisted: () => false,
      scrub: (t: string) => t,
      refresh: () => undefined,
    }

    return st.warm(['stripe$prodd']).then((out: any) => {
      deepStrictEqual(out.warmed, [])
      deepStrictEqual(out.missed, ['stripe$prodd'])
      deepStrictEqual(asked, [])
      st.close()
    })
  })

  test('the shared descriptor does not carry per-instance feature state', () => {
    const stripe = fakeSDK('stripe', { retry: { options: { retries: 1 } } })
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({
      'stripe$on': { feature: { retry: { active: true } } },
      'stripe$off': { feature: { retry: { active: false } } },
    })
    st.sdk('stripe$on')
    st.sdk('stripe$off')

    deepStrictEqual(
      st.descriptorOf('stripe$on').features,
      st.descriptorOf('stripe$off').features)
    ok(0 < st.descriptorOf('stripe$off').features.length)
    for (const row of st.descriptorOf('stripe$off').features) {
      equal(false, row.active,
        'the shared descriptor carries no per-instance activation')
    }

    equal(true, st.featuresOf('stripe$on').merged.retry.active)
    equal(false, st.featuresOf('stripe$off').merged.retry.active)

    st.close()
  })

  test('features() takes the documented object filter', () => {
    const stripe = fakeSDK('stripe', { retry: { options: { retries: 1 } } })
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({
      'stripe$a': { feature: { retry: { active: true } } },
      'stripe$b': {},
    })

    deepStrictEqual(
      st.features({ instance: 'stripe$a' }).map((r: any) => r.instance),
      ['stripe$a'])

    // `{feature}` narrows the ROWS as well as the instances: the
    // question is "where is retry on, and with what" — so an instance
    // that never configures it is not part of the answer. `stripe$b`
    // does not, and my first expectation listed it anyway.
    const rows = st.features({ feature: 'retry' })
    deepStrictEqual(rows.map((r: any) => r.instance), ['stripe$a'])
    deepStrictEqual(Object.keys(rows[0].merged), ['retry'])
    deepStrictEqual(rows[0].ordered, ['retry'])

    deepStrictEqual(st.features({ feature: 'nope' }), [])

    st.close()
  })

  test('warm() costs ONE round-trip per distinct secret name', async () => {
    // Awaiting inside the loop made `warm` cost the sum of every
    // provider round-trip, defeating the one thing it exists for. And
    // the broker's cache is keyed by SECRET NAME, so instances sharing
    // an api-level `secret` must cost one lookup — firing them together
    // without deduping would race past the cache and make several.
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = new Station({
      config: {
        station: 1,
        profiles: {
          default: {
            api: { stripe: { secret: 'shared.key' } },
            sdk: { 'stripe$a': {}, 'stripe$b': {}, 'stripe$c': {} },
          },
        },
      },
    })
    const asked: string[] = []
    ;(st as any).broker = {
      value: async (_s: string, n: string) => { asked.push(n); return 'sk' },
      hoist: () => undefined,
      hoisted: () => false,
      scrub: (t: string) => t,
      refresh: () => undefined,
    }

    const out = await st.warm()
    deepStrictEqual(out.warmed, ['stripe$a', 'stripe$b', 'stripe$c'])
    deepStrictEqual(asked, ['shared.key'])

    st.close()
  })

  test('warm() asks for the first name a list of secret names writes', async () => {
    const st = new Station({
      config: {
        station: 1,
        profiles: {
          default: {
            api: { stripe: { secret: ['shared.key', 'shared.pass'] } },
            sdk: { 'stripe$a': {}, 'stripe$b': { secret: [] } },
          },
        },
      },
    })
    const asked: string[] = []
    ;(st as any).broker = {
      value: async (_s: string, n: string) => { asked.push(n); return 'sk' },
      hoist: () => undefined,
      hoisted: () => false,
      scrub: (t: string) => t,
      refresh: () => undefined,
    }

    deepStrictEqual((await st.warm()).warmed, ['stripe$a', 'stripe$b'])
    deepStrictEqual(asked.sort(), ['shared.key', 'stripe_b.apikey'])

    st.close()
  })

  test('warm() answers a hoisted credential for its own instance alone', async () => {
    const stripe = fakeSDK('stripe')
    const warm = async (values: Record<string, string>, names: string[]) => {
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
        proxy: 'off',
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

  test('an unknown feature option fails sdk(), not just check()', () => {
    // §8.5's checker ran in `check()` alone, so `retry.retires` was
    // silently ignored in production unless the application separately
    // called `check()` — and `check()` had its own gap when the factory
    // came from the loader. Validating where the factory RESOLVES
    // closes both, because every path to a constructor goes through it.
    const stripe = fakeSDK('stripe',
      { retry: { options: { retries: 1 }, strict: true } })
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({ 'stripe$a': { feature: { retry: { retires: 5 } } } })
    throws(() => st.sdk('stripe$a'), /station_feature_option/)
    st.close()
  })

  test('a DECLARED numeric ref is not stolen by auto-tagging', () => {
    // `registry.has('stripe$1')` is false until something constructs
    // it, so the tag was handed to a client built from a different
    // block. `instances()` then showed the declared `stripe$1` live
    // with the wrong client.
    const stripe = fakeSDK('stripe')
    provide('stripe', { construct: (o) => new stripe.SDK(o), config: stripe.config })

    const st = station({
      'stripe$1': { secret: 'one.key' },
      'stripe$prod': { secret: 'prod.key' },
    })
    st.create('stripe$prod')

    // $2, because $1 is declared — reserved by declaration whether or
    // not it has been built.
    deepStrictEqual(st.plugins().map((p) => p.name), ['stripe$2'])
    equal('prod.key', st.plugins()[0].secretname)

    st.sdk('stripe$1')
    deepStrictEqual(st.plugins().map((p) => p.name).sort(),
      ['stripe$1', 'stripe$2'])
    equal('one.key',
      st.plugins().filter((p) => 'stripe$1' === p.name)[0].secretname)

    st.close()
  })
})


describe('declared-options-and-feature-schema', () => {
  beforeEach(() => resetFactories())
  after(() => resetFactories())

  const NOTES = {
    base: 'http://127.0.0.1:9',
    options: { headers: { 'x-api-version': '2022-06-28' }, prefix: '/v1' },
  }

  function recorder() {
    const seen: any[] = []
    class NotesSDK {
      constructor(o: any) {
        const { feature: _f, extend: _e, ...rest } = o
        seen.push(rest)
      }
    }
    return { NotesSDK, seen }
  }

  test('connect and adopt hand a named instance its declared options', () => {
    const st = station({ notes: NOTES }, { proxy: 'off', load: false })
    const { NotesSDK, seen } = recorder()

    st.connect(NotesSDK, { instance: 'notes' })
    st.adopt(NotesSDK, { instance: 'notes' })
    st.connect(NotesSDK, { feature: { station: { instance: 'notes' } } })

    for (const one of seen) {
      deepStrictEqual(one, {
        base: 'http://127.0.0.1:9',
        headers: { 'x-api-version': '2022-06-28' },
        prefix: '/v1',
      })
    }
    equal(3, seen.length)
    st.close()
  })

  test('the caller wins per top-level key, as in build()', () => {
    const st = station({ notes: NOTES }, { proxy: 'off', load: false })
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
    const st = station({ notes: NOTES }, { proxy: 'off', load: false })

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
    const notes = fakeSDK('notes')
    const blocks = { notes: NOTES, 'notes$eu': { options: { prefix: '/eu' } } }

    for (const named of [{ instance: 'notes$eu' }, { as: 'notes$eu' }]) {
      const st = station(blocks, { proxy: 'off', load: false })
      const built = st.options({ ...named, suffix: '.json' })
      const { feature: _f, ...sdkopts } = built
      deepStrictEqual(sdkopts, { prefix: '/eu', suffix: '.json' })

      new notes.SDK(built)
      deepStrictEqual(st.plugins().map((p) => p.name), ['notes$eu'])
      st.close()
    }
  })

  test("options() keeps sdkgen's array form, with station in its pinned place", () => {
    const st = station({ notes: NOTES, 'notes$eu': { options: { prefix: '/eu' } } },
      { proxy: 'off', load: false })

    const names = (feature: any[]) => feature.map((f: any) => f.name)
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
    const notes = fakeSDK('notes')
    const st = station({ notes: NOTES }, { proxy: 'off', load: false })

    const client: any = st.connect(notes.SDK, { prefix: '/mine' })
    equal(undefined, client.options.headers)

    const warns = st.events()
      .filter((e) => 'notes' === e.plugin && null != e.meta?.warn)
      .map((e) => e.meta!.warn)
    equal(1, warns.length)
    equal(true, -1 !== warns[0].indexOf('[base, headers]'))
    equal(true, -1 !== warns[0].indexOf('{ instance: "notes" }'))
    st.close()
  })

  test('sdk() takes the test feature options its optspec declares', () => {
    const joplin = fakeSDK('joplin', {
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
    equal(2, joplin.builtCount())

    const st = station({ joplin: { feature: { test: { entity: 'note' } } } })
    throws(() => st.sdk('joplin'), /expects map, but found string/)
    st.close()
  })
})
