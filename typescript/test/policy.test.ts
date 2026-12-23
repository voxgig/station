
import { after, beforeEach, describe, test } from 'node:test'
import { deepStrictEqual, equal, match, ok, throws } from 'node:assert'

import { Station } from '../src/Station'
import { featureBinding } from '../src/adapter'
import { provide, resetFactories } from '../src/factory'

// The instance.test.ts fake client: enough for the adapter to bind,
// with the ctx held so the wrapped fetcher and the live options map are
// both reachable.
function fakeClient(slug: string) {
  const client: any = { _features: [{ name: 'station' }], _mode: 'test' }
  const ctx: any = {
    client,
    utility: { fetcher: async () => ({ status: 200 }) },
    options: { feature: {} },
    config: {
      main: { slug, name: slug, version: '1.0.0' },
      options: { server: {} },
      entity: {},
    },
  }
  return { client, ctx }
}

function policyStation(slug: string, policy: any, feature?: any): Station {
  return new Station({
    config: {
      station: 1,
      profiles: {
        default: {
          sdk: { [slug]: { policy, ...(null == feature ? {} : { feature }) } },
        },
      },
    },
  })
}

async function liveRequest(st: Station, slug: string): Promise<any> {
  const { ctx } = fakeClient(slug)
  ctx.client._mode = 'live'
  featureBinding(ctx, { station: st })
  return ctx.utility.fetcher({ client: ctx.client }, 'https://api.x.com/v1',
    { headers: {} })
}

// What a generated SDK reads from sdkgen's list form: the entries by name.
function byname(feature: any): any {
  return Array.isArray(feature)
    ? Object.fromEntries(feature.map(({ name, ...rest }: any) => [name, rest]))
    : feature || {}
}

describe('policy-hostname', () => {

  // URL.hostname: an IPv6 host keeps its brackets, and neither a port nor
  // the userinfo, a raw `@` in its password among it, reaches the host.
  test('the hosts policy compares the hostname URL.hostname reads', async () => {
    const cases: [string, string, boolean][] = [
      ['[::1]', 'http://[::1]:8080/x', true],
      ['[::1]', 'http://[::2]:8080/x', false],
      ['api.test', 'https://api.test:443/x', true],
      ['api.test', 'https://evil.test:443/x', false],
      ['api.test', 'https://u:p@ss@api.test/x', true],
      ['api.test', 'https://api.test:x@evil.test/x', false],
      ['api.test', 'https://API.TEST/x', true],
      ['api.test', 'https://EVIL.TEST/x', false],
    ]
    for (const [host, url, allowed] of cases) {
      const st = policyStation('solar', { hosts: [host] })
      const { ctx } = fakeClient('solar')
      ctx.client._mode = 'live'
      featureBinding(ctx, { station: st })
      const out = await ctx.utility.fetcher({ client: ctx.client }, url, { headers: {} })
      equal(allowed ? 200 : 'station_host_allow', allowed ? out.status : out.code,
        host + ' against ' + url)
      st.close()
    }
  })
})

describe('policy-mode', () => {

  test('mode "block" refuses a live operation with its own code', async () => {
    const st = policyStation('solar', { mode: 'block' })
    const out = await liveRequest(st, 'solar')

    ok(out instanceof Error)
    equal('station_blocked', (out as any).code)
    match(String((out as any).message), /mode "block"/)

    const errs = st.events().filter((e) => 'error' === e.kind)
    equal(1, errs.length)
    equal('station_blocked', errs[0].err!.code)
    st.close()
  })

  test('mode "block" wins over a hosts policy that admits the host', async () => {
    const st = policyStation('solar', { mode: 'block', hosts: ['api.x.com'] })
    const out = await liveRequest(st, 'solar')
    equal('station_blocked', (out as any).code)
    st.close()
  })

  test("an api block's policy reaches an instance with no sdk block", async () => {
    const st = new Station({
      config: {
        station: 1,
        profiles: { default: { api: { solar: { policy: { mode: 'block' } } } } },
      },
    })
    const out = await liveRequest(st, 'solar')
    equal('station_blocked', (out as any).code)
    st.close()
  })

  test('proxy-era modes are accepted grammar that fails station_no_proxy', async () => {
    // record|replay|mock are §16 vocabulary a proxy-era config already
    // writes. Solo accepts the config (not a validation error) and the
    // operation path fails closed exactly as `require` does - the
    // proxy-shaped behavior cannot be delivered, and pretending
    // otherwise would be worse.
    for (const mode of ['record', 'replay', 'mock']) {
      const st = policyStation('solar', { mode })
      const out = await liveRequest(st, 'solar')
      ok(out instanceof Error, mode + ' must refuse')
      equal('station_no_proxy', (out as any).code)
      st.close()
    }
  })

  test('mode "live" and an absent mode both pass traffic', async () => {
    for (const policy of [{ mode: 'live' }, {}]) {
      const st = policyStation('solar', policy)
      const out = await liveRequest(st, 'solar')
      equal(200, out.status)
      st.close()
    }
  })

  test('mode gates LIVE traffic only, like hosts', async () => {
    const st = policyStation('solar', { mode: 'block' })
    const { ctx } = fakeClient('solar')
    featureBinding(ctx, { station: st })
    const out = await ctx.utility.fetcher({ client: ctx.client },
      'https://api.x.com/v1', { headers: {} })
    equal(200, out.status)
    st.close()
  })
})

describe('policy-allow', () => {

  // An operation's context, as a generated SDK makes one for an entity op.
  function opctx(entity: string, name: string, extra?: any): any {
    return { op: { entity, name, input: 'match' }, reqmatch: {}, out: {}, ...extra }
  }

  test('the SDK\'s own options.allow are left as they were', () => {
    const st = policyStation('solar',
      { allow: { op: ['load', 'list'], method: ['GET'] } })

    const { ctx } = fakeClient('solar')
    ctx.options.allow = { op: 'create,load,list', method: 'GET,POST' }
    featureBinding(ctx, { station: st })

    deepStrictEqual(ctx.options.allow, { op: 'create,load,list', method: 'GET,POST' })
    st.close()
  })

  test('an entity op the policy does not admit is refused at PrePoint', () => {
    const st = policyStation('solar', { allow: { op: ['load', 'planet.list'] } })
    const { ctx } = fakeClient('solar')
    const binding: any = featureBinding(ctx, { station: st })

    const refused = opctx('planet', 'create')
    binding.PrePoint(refused)
    equal(refused.out.point?.code, 'station_op_allow')
    equal(refused.out.point.message, 'station_op_allow: operation "planet.create" denied by ' +
      'the allow.op policy of plugin "solar"')

    for (const [entity, name] of [['planet', 'load'], ['planet', 'list']]) {
      const admitted = opctx(entity, name)
      binding.PrePoint(admitted)
      equal(admitted.out.point, undefined, entity + '.' + name)
    }

    const acted = opctx('planet', 'create', { reqmatch: { $action: 'launch' } })
    binding.PrePoint(acted)
    equal(acted.out.point.message, 'station_op_allow: operation "planet.create:launch" denied ' +
      'by the allow.op policy of plugin "solar"')

    deepStrictEqual(st.events().filter((e: any) => 'error' === e.kind).map((e: any) => e.err.code),
      ['station_op_allow', 'station_op_allow'])
    st.close()
  })

  test('each request meets the policy in the transport, in test mode too', async () => {
    const st = policyStation('solar', { allow: { op: ['planet.load', 'direct'], method: ['get'] } })
    const { ctx } = fakeClient('solar')
    let sent = 0
    ctx.utility.fetcher = async () => { sent++; return { status: 200 } }
    featureBinding(ctx, { station: st })

    const send = (op: any, method: string) => ctx.utility.fetcher(
      { client: ctx.client, ...(null == op ? {} : { op }) }, 'https://api.x.com/v1', { method })

    equal((await send({ entity: 'planet', name: 'load' }, 'GET')).status, 200)
    equal((await send({ entity: '', name: 'direct' }, 'GET')).status, 200)
    equal((await send({ entity: 'planet', name: 'remove' }, 'GET')).code, 'station_op_allow')
    equal((await send({ entity: '', name: 'direct' }, 'POST')).code, 'station_method_allow')
    equal((await send(null, 'DELETE')).code, 'station_method_allow')
    equal(sent, 2)
    st.close()
  })

  test('an api-level allow reaches a tagged instance', async () => {
    const st = new Station({
      config: {
        station: 1,
        profiles: {
          default: { api: { solar: { policy: { allow: { method: ['GET'] } } } } },
        },
      },
    })
    const { ctx } = fakeClient('solar')
    featureBinding(ctx, { station: st, as: 'eu' })
    const err = await ctx.utility.fetcher({ client: ctx.client }, 'https://api.x.com/v1',
      { method: 'POST' })
    equal(err.message, 'station_method_allow: method "POST" denied by the allow.method ' +
      'policy of plugin "solar$eu"')
    st.close()
  })
})

describe('policy-budget', () => {
  beforeEach(() => resetFactories())
  after(() => resetFactories())

  // A fake generated SDK whose config DECLARES the ratelimit feature
  // with its option schema, the way a generated one does - §8.5's
  // checker validates the budget-composed entry against exactly this.
  function fakeSDK(slug: string) {
    const config: any = {
      main: { slug, name: slug, version: '1.0.0' },
      options: { auth: { prefix: 'Bearer ' }, server: {} },
      entity: {},
      feature: { ratelimit: { options: { rate: 5, burst: 5 } } },
    }
    class SDK {
      options: any
      _features = [{ name: 'station' }]
      _mode = 'test'
      constructor(options: any) {
        this.options = options
        const fopts = byname(options?.feature).station
        if (null != fopts) {
          featureBinding({
            client: this,
            utility: { fetcher: async () => ({ status: 200 }) },
            options: { feature: {} },
            config,
          }, fopts)
        }
      }
    }
    return { config, SDK }
  }

  test('budget reaches the ratelimit feature map at construction', () => {
    // §16: "`budget:` rps/concurrency ceilings (the SDK `ratelimit`
    // feature, configured by station ...)". rps is the token bucket's
    // refill rate (same unit, per second); concurrency its capacity
    // (`burst`) - how many requests can be in flight from a full
    // bucket.
    const solar = fakeSDK('solar')
    provide('solar', { construct: (o: any) => new solar.SDK(o), config: solar.config })

    const st = policyStation('solar', { budget: { rps: 3, concurrency: 2 } })
    const client: any = st.sdk('solar')

    deepStrictEqual(byname(client.options.feature).ratelimit,
      { active: true, rate: 3, burst: 2 })
    st.close()
  })

  test('budget composes OVER a config feature entry; other keys survive', () => {
    const solar = fakeSDK('solar')
    provide('solar', { construct: (o: any) => new solar.SDK(o), config: solar.config })

    const st = policyStation('solar', { budget: { rps: 3 } },
      { ratelimit: { rate: 10, burst: 7 } })
    const client: any = st.sdk('solar')

    deepStrictEqual(byname(client.options.feature).ratelimit,
      { active: true, rate: 3, burst: 7 })
    st.close()
  })

  test('the fleet view reports the budget, with policy.budget provenance', () => {
    // §8.7: a merged map alone cannot answer "why is ratelimit on
    // here". The budget rides featuresOf, so features({feature:
    // 'ratelimit'}) answers truthfully and names the level that set it.
    const solar = fakeSDK('solar')
    provide('solar', { construct: (o: any) => new solar.SDK(o), config: solar.config })

    const st = policyStation('solar', { budget: { rps: 3, concurrency: 2 } })
    const { merged, from } = st.featuresOf('solar')

    deepStrictEqual(merged.ratelimit, { active: true, rate: 3, burst: 2 })
    deepStrictEqual(from.ratelimit,
      { active: 'policy.budget', rate: 'policy.budget', burst: 'policy.budget' })
    st.close()
  })

  test('a budget on an SDK with no ratelimit feature is an error, not a no-op', () => {
    const config: any = {
      main: { slug: 'bare', name: 'bare', version: '1.0.0' },
      options: { auth: { prefix: 'Bearer ' }, server: {} },
      entity: {},
    }
    class SDK { constructor(public options: any) { } }
    provide('bare', { construct: (o: any) => new SDK(o), config })

    const st = policyStation('bare', { budget: { rps: 3 } })
    throws(() => st.sdk('bare'), /station_feature_unknown/)
    st.close()
  })
})
