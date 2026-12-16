
import { deepStrictEqual, ok } from 'node:assert'
import { readFileSync } from 'node:fs'
import { before, describe, test } from 'node:test'

import { envkey } from '@voxgig/sekreto'

import {
  BACKOFF_MIN, after, answerOf, aside, envelopeOf, forwardHeaders, nextBackoff,
  opening, placed, probeRequest, reprobes, route, verdict, wireHeaders,
} from '../src/attach'
import {
  canonicalSerialize,
  envtoken,
  normalizeDescriptor,
  secretnameDefault,
} from '../src/descriptor'
import { isKnownCode } from '../src/error'
import {
  checkfeatures,
  checkpin,
  featuresources,
  mergefeatures,
  resolveorder,
} from '../src/feature'
import { placeholderFor, substitute } from '../src/secrets'
import {
  blockOf, instanceOptions, parseConfig, resolveProfile,
} from '../src/profile'
import { normalizeConfig, validateConfig } from '../src/shape'
import { Station, instanceRef } from '../src/Station'
import { featureBinding } from '../src/adapter'
import { omnihome, specfile } from '../src/omnihome'

// omni is a sibling checkout, not a published package (yet).
// eslint-disable-next-line @typescript-eslint/no-var-requires
const omni = require(omnihome() + '/typescript/dist/src')

// Spec nulls arrive as omni's NULLMARK sentinel; restore them so each
// driver sees what the spec means.
const denull = (v: any): any => {
  if (omni.NULLMARK === v) { return null }
  if (Array.isArray(v)) { return v.map(denull) }
  if (null != v && 'object' === typeof v) {
    const out: any = {}
    for (const k of Object.keys(v)) { out[k] = denull(v[k]) }
    return out
  }
  return v
}

// The tests are registered from this table, so a section named here
// cannot go unrun; `sections-covered` closes the other direction.
const DRIVERS: Record<string, (vin: any) => any> = {
  secretname: (vin) => {
    const secretname = secretnameDefault(vin.slug)
    return {
      envtoken: envtoken(vin.slug),
      secretname,
      envkey: envkey(secretname),
    }
  },

  placeholder: (slug) => placeholderFor(slug),

  substitute: (vin) =>
    substitute(vin.url, vin.headers, vin.placeholder, vin.value),

  descriptor: (vin) =>
    normalizeDescriptor(vin.config, vin.feature).descriptor,

  descriptorwarnings: (vin) =>
    normalizeDescriptor(vin.config, vin.feature).warnings.length,

  canonical: (vin) => canonicalSerialize(denull(vin)),

  config: (vin) => validateConfig(normalizeConfig(
    'string' === typeof vin ? parseConfig(vin) : denull(vin))),

  // The §3.3 merge, and the whole of this port's profile contract. A
  // `ref` asks for the options that named instance is constructed with.
  instance: (vin) => {
    const profile = resolveProfile(denull(vin.config), vin.profile)
    if (null == vin.ref) { return profile }
    return instanceOptions(blockOf(profile, vin.ref), denull(vin.opts))
  },

  feature: (vin) => {
    if (null != vin.check) {
      return checkfeatures(denull(vin.check), { features: denull(vin.features) })
        .map((f) => null == f.key
          ? { code: f.code, feature: f.feature }
          : { code: f.code, feature: f.feature, key: f.key })
    }
    if (null != vin.merged) {
      const ordered = resolveorder(denull(vin.merged))
      checkpin(ordered)
      return ordered.map((o) => o.name)
    }
    return mergefeatures(featuresources(
      denull(vin.base), denull(vin.overlay), vin.api, vin.ref))
  },

  // §6.1's `as` rule: pure over (api, opts), so it is corpus-shaped
  // rather than driver-shaped even though it decides a registry key.
  instanceref: (vin) => instanceRef(vin.api, vin.opts),

  errors: (code) => isKnownCode(code),

  event: (vin) => eventsOf(denull(vin)),

  inject: (vin) => injectOf(denull(vin)),

  order: (vin) => orderOf(denull(vin)),

  scrub: (vin) => scrubOf(denull(vin)),

  solo: (vin) => soloOf(denull(vin)),

  // The wire's decisions (station-attach.md). One driver, one entry shape per
  // decision, each named by its key.
  degrade: (vin) => {
    const d = denull(vin)
    if (undefined !== d.open) { return opening(d.open.proxy, d.open.env, d.open.token) }
    if (undefined !== d.probe) { return probeRequest(d.probe.token, d.probe.nonce) }
    if (undefined !== d.handshake) {
      return verdict(d.handshake.token, d.handshake.nonce, d.handshake.health)
    }
    if (undefined !== d.route) {
      return route(d.route.proxy, d.route.link, d.route.rung, d.route.live)
    }
    if (undefined !== d.aside) { return aside(d.aside.proxy, d.aside.rung) }
    if (undefined !== d.after) { return after(d.after.proxy, d.after.rung, d.after.attempt, d.after) }
    if (undefined !== d.reprobe) { return reprobes(d.reprobe.proxy, d.reprobe.ever) }
    const waits: number[] = []
    for (let wait = BACKOFF_MIN; waits.length < d.backoff; wait = nextBackoff(wait)) {
      waits.push(wait)
    }
    return waits
  },

  // A request as the SDK hands it over, or the proxy's answer as raw header
  // pairs. A body of bytes is spelled in hex.
  envelope: (vin) => {
    const d = denull(vin)
    if (undefined !== d.answer) {
      return answerOf(d.answer.headers.flat(), d.answer.body)
    }
    const r = d.request
    const body = null != r.body && 'object' === typeof r.body ? Buffer.from(r.body.hex, 'hex') : r.body
    const envelope = envelopeOf(r.url, r.method, r.headers, body, r.carries)
    if (null == envelope) { return { gap: 'body' } }
    return {
      headers: wireHeaders(r.token, '/v1/forward',
        forwardHeaders(r.session, r.instance, r.corr, r.grant, r.redact, r.credential)),
      envelope,
    }
  },

  redact: (vin) => placed(vin.rung, vin.url, vin.headers, vin.placeholder, vin.value ?? '', vin.carries),
}

// One instance of a fake SDK, solo: one request through its transport, or one
// operation through its hooks. The events of that kind, less clock and corr.
async function eventsOf(vin: any): Promise<any[]> {
  const st = new Station({ config: null })
  const client: any = { _features: [{ name: 'station' }], _mode: 'test' }
  const ctx: any = {
    client,
    utility: { fetcher: async () => ({ status: 200 }) },
    options: { feature: {} },
    config: {
      main: { slug: vin.plugin, name: vin.plugin, version: '1.0.0' },
      options: { server: {} },
      entity: {},
    },
  }
  const binding: any = featureBinding(ctx, { station: st })
  const kind = null != vin.http ? 'http' : 'op'
  if (null != vin.http) {
    await ctx.utility.fetcher({ client }, vin.http.url, { method: vin.http.method })
  } else {
    const opctx: any = { op: { entity: vin.op.entity, name: vin.op.name } }
    for (const stage of vin.op.stages) {
      const [hook, outcome] = stage.split(':')
      if (null != outcome) { opctx.result = { ok: 'ok' === outcome } }
      binding[hook](opctx)
    }
  }
  const events = st.events().filter((e: any) => kind === e.kind).map((e: any) => 'http' === kind
    ? {
      kind: e.kind, plugin: e.plugin, api: e.api,
      http: { method: e.http.method, host: e.http.host, path: e.http.path, status: e.http.status },
    }
    : {
      kind: e.kind, plugin: e.plugin, api: e.api,
      op: { entity: e.op.entity, op: e.op.op, outcome: e.op.outcome },
    })
  st.close()
  return events
}

// One request through a fake SDK's transport, its credential resident in
// options.apikey: what the inner transport is handed, and what the SDK's own
// fetchdef and options hold after the request.
async function injectOf(vin: any): Promise<any> {
  const st = new Station({ config: null })
  const client: any = { _features: [{ name: 'station' }], _mode: vin.mode }
  let sent: any = null
  const ctx: any = {
    client,
    utility: {
      fetcher: async (_fctx: any, url: string, def: any) => {
        sent = JSON.parse(JSON.stringify({ url, defurl: def.url, headers: def.headers }))
        return { status: 200 }
      },
    },
    options: { apikey: vin.apikey, feature: {} },
    config: {
      main: { slug: vin.plugin, name: vin.plugin, version: '1.0.0' },
      options: vin.auth ? { server: {}, auth: { prefix: 'Bearer' } } : { server: {} },
      entity: {},
    },
  }
  featureBinding(ctx, { station: st })
  const fetchdef = vin.fetchdef
  await ctx.utility.fetcher({ client }, vin.url, fetchdef)
  st.close()
  return { sent, kept: { apikey: ctx.options.apikey, url: fetchdef.url, headers: fetchdef.headers } }
}

// A fake SDK whose features init in the order given, each wrapping the
// transport the one before it left, then each request as one operation: what
// reached the wire, and the http and op events station saw.
async function orderOf(vin: any): Promise<any> {
  const st = new Station({ config: null })
  const features: string[] = vin.features
  const client: any = {
    _features: features.map((name) => ({ name })),
    _mode: features.includes('test') ? 'test' : 'live',
  }
  let sent = 0
  const ctx: any = {
    client,
    utility: { fetcher: async () => ({ status: vin.statuses[sent++] ?? 200 }) },
    options: { feature: {} },
    config: {
      main: { slug: vin.plugin, name: vin.plugin, version: '1.0.0' },
      options: { server: {} },
      entity: {},
    },
  }
  let binding: any = null
  for (const name of features) {
    const inner = ctx.utility.fetcher
    if ('station' === name) {
      try {
        binding = featureBinding(ctx, { station: st })
      } catch (err) {
        st.close()
        throw err
      }
    } else if ('test' === name) {
      ctx.utility.fetcher = async () => ({ status: 200 })
    } else if ('retry' === name) {
      ctx.utility.fetcher = async (fctx: any, url: string, def: any) => {
        let res = await inner(fctx, url, def)
        for (let i = 0; i < 2 && 503 === res.status; i++) { res = await inner(fctx, url, def) }
        return res
      }
    } else if ('cache' === name) {
      const memo = new Map<string, any>()
      ctx.utility.fetcher = async (fctx: any, url: string, def: any) => {
        if (!memo.has(url)) { memo.set(url, await inner(fctx, url, def)) }
        return memo.get(url)
      }
    }
  }
  for (let i = 0; i < vin.requests; i++) {
    const opctx: any = { client, op: { entity: 'note', name: 'list' } }
    binding.PrePoint(opctx)
    const res = await ctx.utility.fetcher(opctx, 'https://api.example.com/v1/notes', { method: 'GET' })
    opctx.result = { ok: res.status < 400 }
    binding.PreDone(opctx)
  }
  const events = st.events().filter((e: any) => 'http' === e.kind || 'op' === e.kind)
    .map((e: any) => 'http' === e.kind
      ? { kind: e.kind, status: e.http.status }
      : { kind: e.kind, outcome: e.op.outcome })
  st.close()
  return { sent, events }
}

// A text through the scrub, the held values hoisted; or one request through a
// fake SDK's transport, its credential resident in options.apikey, that fails
// quoting the URLs it was handed or answers: the error the SDK sees, the http
// and error events, and whether every event reads clean.
async function scrubOf(vin: any): Promise<any> {
  const st = new Station({ config: null })
  if (null != vin.text) {
    vin.held.forEach((value: string, i: number) => st._hoist('held' + i, value))
    const out = st.redact(vin.text)
    st.close()
    return out
  }
  const client: any = { _features: [{ name: 'station' }], _mode: 'live' }
  const ctx: any = {
    client,
    utility: {
      fetcher: async (_fctx: any, url: string, def: any) => {
        if (vin.answer.fail) { throw new Error('failed: GET ' + url + ' (' + def.url + ')') }
        return { status: vin.answer.status, body: vin.answer.body }
      },
    },
    options: { apikey: vin.apikey, feature: {} },
    config: {
      main: { slug: vin.plugin, name: vin.plugin, version: '1.0.0' },
      options: { server: {}, auth: { prefix: 'Bearer' } },
      entity: {},
    },
  }
  featureBinding(ctx, { station: st })
  let err: any = null
  try {
    const res = await ctx.utility.fetcher({ client }, vin.url, vin.fetchdef)
    if (res instanceof Error) { err = res.message }
  } catch (e: any) {
    err = e.message
  }
  const all = JSON.stringify(st.events())
  const events = st.events().filter((e: any) => 'http' === e.kind || 'error' === e.kind)
    .map((e: any) => 'http' === e.kind
      ? { kind: e.kind, status: e.http.status }
      : { kind: e.kind, message: e.err.message })
  const clean = all === st.redact(all)
  st.close()
  return null == err ? { events, clean } : { err, events, clean }
}

// One request through a fake SDK's transport with no proxy anywhere, the
// instance's block in the station's profile: how many requests reached the
// wire, the error the SDK gets back, and the http and error events.
async function soloOf(vin: any): Promise<any> {
  const st = new Station({
    proxy: vin.proxy,
    config: { station: 1, profiles: { default: { sdk: { [vin.plugin]: vin.block ?? {} } } } },
  })
  const client: any = { _features: [{ name: 'station' }], _mode: vin.mode }
  let sent = 0
  const ctx: any = {
    client,
    utility: { fetcher: async () => { sent++; return { status: 200 } } },
    options: { feature: {} },
    config: {
      main: { slug: vin.plugin, name: vin.plugin, version: '1.0.0' },
      options: vin.auth ? { server: {}, auth: { prefix: 'Bearer' } } : { server: {} },
      entity: {},
    },
  }
  featureBinding(ctx, { station: st })
  let err: any = null
  try {
    const res = await ctx.utility.fetcher({ client }, vin.url, { method: 'GET', headers: {} })
    if (res instanceof Error) { err = res.message }
  } catch (e: any) {
    err = e.message
  }
  const events = st.events().filter((e: any) => 'http' === e.kind || 'error' === e.kind)
    .map((e: any) => 'http' === e.kind
      ? { kind: e.kind, status: e.http.status }
      : { kind: e.kind, code: e.err.code, message: e.err.message })
  await st.close()
  return null == err ? { sent, events } : { err, sent, events }
}

// A section this port does not run, named with the reason.
const PENDING: Record<string, string> = {}

describe('station-conform', () => {
  let R: any

  before(async () => {
    const runner = await omni.makeRunner(specfile())
    R = await runner('station')
  })

  test('sections-covered', () => {
    const spec = JSON.parse(readFileSync(specfile(), 'utf8'))
    const present = Object.keys(spec.primary.station).sort()
    const covered = [...Object.keys(DRIVERS), ...Object.keys(PENDING)].sort()
    deepStrictEqual(covered, present)
  })

  for (const section of Object.keys(DRIVERS)) {
    test(section, async () => {
      ok(null != R.spec[section], 'corpus section missing: ' + section)
      await R.runset(R.spec[section], DRIVERS[section])
    })
  }
})
