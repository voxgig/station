// RUN: npm test
//
// The station conformance suite: the pure-contract half of the design's
// §13 corpus, from spec/station.json, through voxgig/omni - the same
// file every port runs. Sections that need live SDK machinery
// (event correlation) live in the integration suites
// against real generated SDKs; the corpus carries what a port can prove
// with no SDK present.

const Fs = require('node:fs')
const { deepStrictEqual, ok } = require('node:assert')
const { before, describe, test } = require('node:test')

const { envkey } = require('@voxgig/sekreto-js')

const {
  BACKOFF_MIN, after, answerOf, aside, envelopeOf, forwardHeaders, nextBackoff,
  opening, placed, probeRequest, reprobes, route, verdict, wireHeaders,
} = require('../src/attach')
const {
  canonicalSerialize,
  envtoken,
  normalizeDescriptor,
  secretnameOf,
} = require('../src/descriptor')
const { allowCheck } = require('../src/allow')
const { construct } = require('../src/construct')
const { isKnownCode } = require('../src/error')
const {
  checkfeatures,
  checkpin,
  featuresources,
  mergefeatures,
  resolveorder,
} = require('../src/feature')
const { fill, placeholderFor, substitute } = require('../src/secrets')
const {
  blockOf, instanceOptions, parseConfig, resolveProfile,
} = require('../src/profile')
const { normalizeConfig, validateConfig } = require('../src/shape')
const { Station, instanceRef } = require('../src/Station')
const { featureBinding } = require('../src/adapter')
const { omnihome, specfile } = require('../src/omnihome')

// omni is a sibling checkout, not a published package (yet).
const omni = require(omnihome() + '/javascript/src')

// Spec nulls arrive as omni's NULLMARK sentinel; restore them so each
// driver sees what the spec means.
const denull = (v) => {
  if (omni.NULLMARK === v) { return null }
  if (Array.isArray(v)) { return v.map(denull) }
  if (null != v && 'object' === typeof v) {
    const out = {}
    for (const k of Object.keys(v)) { out[k] = denull(v[k]) }
    return out
  }
  return v
}

// One driver per section this port RUNS, keyed by the corpus section
// name - the tests below are REGISTERED from this table, so a section
// listed here cannot silently not run, and the completeness guard
// closes the other direction.
const DRIVERS = {
  secretname: (vin) => {
    const secretname = secretnameOf(
      vin.slug, vin.index ?? 0, denull(vin.secret), denull(vin.option))
    return {
      envtoken: envtoken(vin.slug),
      secretname,
      envkey: envkey(secretname),
    }
  },

  placeholder: (slug) => placeholderFor(slug),

  substitute: (vin) =>
    substitute(vin.url, vin.headers, vin.placeholder, vin.value),

  construct: (vin) => {
    const spec = denull(vin)
    return construct(spec, placeholderFor(spec.plugin))
  },

  fill: (vin) => fill(vin.place, vin.placeholder, vin.url, vin.defurl, vin.headers),

  allow: (vin) => allowCheck(denull(vin.allow), vin.op, vin.method),

  descriptor: (vin) =>
    normalizeDescriptor(denull(vin.config), vin.feature).descriptor,

  descriptorwarnings: (vin) =>
    normalizeDescriptor(denull(vin.config), vin.feature).warnings.length,

  canonical: (vin) => canonicalSerialize(denull(vin)),

  // Normalize, then validate (design §4.2). The entry is a RAW config
  // in, and either the normalized output or the expected error out -
  // the two steps are one pipeline and a port that splits them is free
  // to validate the wrong form.
  config: (vin) => validateConfig(normalizeConfig(
    'string' === typeof vin ? parseConfig(vin) : denull(vin))),

  // The §3.3 merge, and the whole of this port's profile contract. A
  // `ref` asks for the options that named instance is constructed with.
  instance: (vin) => {
    const profile = resolveProfile(denull(vin.config), vin.profile)
    if (null == vin.ref) { return profile }
    return instanceOptions(blockOf(profile, vin.ref), denull(vin.opts))
  },

  // §8's pure half (design §10.1): the three-level merge with its depth
  // boundary, the §8.4 order resolution, and the §8.5 option checker.
  // One driver, three entry shapes - `check` selects the checker,
  // `merged` the resolver, anything else the merge - because a port
  // that guessed from looser cues would run the wrong subject on a
  // mistyped entry.
  feature: (vin) => {
    if (null != vin.check) {
      return checkfeatures(denull(vin.check), { features: denull(vin.features) })
        .map((f) => ({
          code: f.code, feature: f.feature,
          ...(null == f.key ? {} : { key: f.key }),
          ...(vin.message ? { message: f.message } : {}),
        }))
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
    const waits = []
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
async function eventsOf(vin) {
  const st = new Station({ config: null })
  const client = { _features: [{ name: 'station' }], _mode: 'test' }
  const ctx = {
    client,
    utility: { fetcher: async () => ({ status: 200 }) },
    options: { feature: {} },
    config: {
      main: { slug: vin.plugin, name: vin.plugin, version: '1.0.0' },
      options: { server: {} },
      entity: {},
    },
  }
  const binding = featureBinding(ctx, { station: st })
  const kind = null != vin.http ? 'http' : 'op'
  if (null != vin.http) {
    await ctx.utility.fetcher({ client }, vin.http.url, { method: vin.http.method })
  } else {
    const opctx = { op: { entity: vin.op.entity, name: vin.op.name } }
    for (const stage of vin.op.stages) {
      const [hook, outcome] = stage.split(':')
      if (null != outcome) { opctx.result = { ok: 'ok' === outcome } }
      binding[hook](opctx)
    }
  }
  const events = st.events().filter((e) => kind === e.kind).map((e) => 'http' === kind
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

// One request through a fake SDK's transport, its credentials hoisted by
// position: what the inner transport is handed, and what the SDK's own
// fetchdef and options hold after the request.
async function injectOf(vin) {
  const st = new Station({ config: null })
  const client = { _features: [{ name: 'station' }], _mode: vin.mode }
  let sent = null
  const ctx = {
    client,
    utility: {
      fetcher: async (_fctx, url, def) => {
        sent = JSON.parse(JSON.stringify({ url, defurl: def.url, headers: def.headers }))
        return { status: 200 }
      },
    },
    options: JSON.parse(JSON.stringify(vin.options)),
    config: {
      ...vin.config,
      main: { slug: vin.plugin, name: vin.plugin, version: '1.0.0' },
      entity: {},
    },
  }
  vin.held.forEach((value, i) => st._hoist(vin.plugin, value, i))
  featureBinding(ctx, { station: st })
  const fetchdef = { ...vin.fetchdef, headers: { ...vin.fetchdef.headers } }
  await ctx.utility.fetcher({ client }, vin.url, fetchdef)
  st.close()
  return { sent, kept: { headers: fetchdef.headers, options: ctx.options, url: fetchdef.url } }
}

// A fake SDK whose features init in the order given, each wrapping the
// transport the one before it left, then each request as one operation: what
// reached the wire, and the http and op events station saw.
async function orderOf(vin) {
  const st = new Station({ config: null })
  const features = vin.features
  const client = {
    _features: features.map((name) => ({ name })),
    _mode: features.includes('test') ? 'test' : 'live',
  }
  let sent = 0
  const ctx = {
    client,
    utility: { fetcher: async () => ({ status: vin.statuses[sent++] ?? 200 }) },
    options: { feature: {} },
    config: {
      main: { slug: vin.plugin, name: vin.plugin, version: '1.0.0' },
      options: { server: {} },
      entity: {},
    },
  }
  let binding = null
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
      ctx.utility.fetcher = async (fctx, url, def) => {
        let res = await inner(fctx, url, def)
        for (let i = 0; i < 2 && 503 === res.status; i++) { res = await inner(fctx, url, def) }
        return res
      }
    } else if ('cache' === name) {
      const memo = new Map()
      ctx.utility.fetcher = async (fctx, url, def) => {
        if (!memo.has(url)) { memo.set(url, await inner(fctx, url, def)) }
        return memo.get(url)
      }
    }
  }
  for (let i = 0; i < vin.requests; i++) {
    const opctx = { client, op: { entity: 'note', name: 'list' } }
    binding.PrePoint(opctx)
    const res = await ctx.utility.fetcher(opctx, 'https://api.example.com/v1/notes', { method: 'GET' })
    opctx.result = { ok: res.status < 400 }
    binding.PreDone(opctx)
  }
  const events = st.events().filter((e) => 'http' === e.kind || 'op' === e.kind)
    .map((e) => 'http' === e.kind
      ? { kind: e.kind, status: e.http.status }
      : { kind: e.kind, outcome: e.op.outcome })
  st.close()
  return { sent, events }
}

// A text through the scrub, the held values hoisted; or one request through a
// fake SDK's transport, its credential hoisted before it binds, that fails
// quoting the URLs it was handed, and a header where one is named, or answers:
// the error the SDK sees, the http and error events, and whether every event
// reads clean.
async function scrubOf(vin) {
  const st = new Station({ config: null })
  if (null != vin.text) {
    vin.held.forEach((value, i) => st._hoist('held' + i, value))
    const out = st.redact(vin.text)
    st.close()
    return out
  }
  const client = { _features: [{ name: 'station' }], _mode: 'live' }
  const ctx = {
    client,
    utility: {
      fetcher: async (_fctx, url, def) => {
        if (vin.answer.fail) {
          const quote = vin.answer.quote
          throw new Error('failed: GET ' + url + ' (' + def.url + ')' +
            (null == quote ? '' : ' ' + quote + ': ' + def.headers[quote]))
        }
        return { status: vin.answer.status, body: vin.answer.body }
      },
    },
    options: vin.options ?? { feature: {} },
    config: {
      options: { server: {}, auth: { prefix: 'Bearer' } },
      ...vin.config,
      main: { slug: vin.plugin, name: vin.plugin, version: '1.0.0' },
      entity: {},
    },
  }
  if (null != vin.apikey) { st._hoist(vin.plugin, vin.apikey) }
  featureBinding(ctx, { station: st })
  let err = null
  try {
    const res = await ctx.utility.fetcher({ client }, vin.url, vin.fetchdef)
    if (res instanceof Error) { err = res.message }
  } catch (e) {
    err = e.message
  }
  const all = JSON.stringify(st.events())
  const events = st.events().filter((e) => 'http' === e.kind || 'error' === e.kind)
    .map((e) => 'http' === e.kind
      ? { kind: e.kind, status: e.http.status }
      : { kind: e.kind, message: e.err.message })
  const clean = all === st.redact(all)
  st.close()
  return null == err ? { events, clean } : { err, events, clean }
}

// One request through a fake SDK's transport with no proxy anywhere, the
// instance's block in the station's profile, as the operation `op` where it
// is given: how many requests reached the wire, the error the SDK gets back,
// and the http and error events.
async function soloOf(vin) {
  const st = new Station({
    proxy: vin.proxy,
    config: { station: 1, profiles: { default: { sdk: { [vin.plugin]: vin.block ?? {} } } } },
  })
  const client = { _features: [{ name: 'station' }], _mode: vin.mode }
  let sent = 0
  const ctx = {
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
  const fctx = null == vin.op ? { client } : { client, op: { ...vin.op } }
  let err = null
  try {
    const res = await ctx.utility.fetcher(fctx, vin.url, { method: 'GET', headers: {} })
    if (res instanceof Error) { err = res.message }
  } catch (e) {
    err = e.message
  }
  const events = st.events().filter((e) => 'http' === e.kind || 'error' === e.kind)
    .map((e) => 'http' === e.kind
      ? { kind: e.kind, status: e.http.status }
      : { kind: e.kind, code: e.err.code, message: e.err.message })
  await st.close()
  return null == err ? { sent, events } : { err, sent, events }
}

// The sections this port deliberately does NOT run, with the reason -
// an entry here is a decision, not an omission.
const PENDING = {}

describe('station-conform', () => {
  let R

  before(async () => {
    const runner = await omni.makeRunner(specfile())
    R = await runner('station')
  })

  // Section completeness: the sections run plus the explicit PENDING
  // list must exactly cover what spec/station.json carries. A section
  // added to the corpus and not picked up here fails loudly instead of
  // silently not running.
  test('sections-covered', () => {
    const spec = JSON.parse(Fs.readFileSync(specfile(), 'utf8'))
    const present = Object.keys(spec.primary.station).sort()
    const covered = Object.keys(DRIVERS).concat(Object.keys(PENDING)).sort()
    deepStrictEqual(covered, present)
  })

  for (const section of Object.keys(DRIVERS)) {
    test(section, async () => {
      ok(null != R.spec[section], 'corpus section missing: ' + section)
      await R.runset(R.spec[section], DRIVERS[section])
    })
  }
})

test('canonical: a number is written as the canonical writes it', () => {
  const cases = [
    [2 ** 63, '9223372036854776000'],
    [Number(2n ** 63n - 1n), '9223372036854776000'],
    [Number(2n ** 64n - 1n), '18446744073709552000'],
    [2 ** 62, '4611686018427388000'],
    [1e21, '1e+21'],
    [1e20, '100000000000000000000'],
    [1e-7, '1e-7'],
    [0.000001, '0.000001'],
    [-0, '0'],
    [5e-324, '5e-324'],
    [Number.MAX_VALUE, '1.7976931348623157e+308'],
    [0.1 + 0.2, '0.30000000000000004'],
    [100, '100'],
    [-1234567.5, '-1234567.5'],
    [2 ** -25, '2.9802322387695312e-8'],
    [82575135323620.125, '82575135323620.12'],
    [2 ** -44, '5.684341886080802e-14'],
    [NaN, 'null'],
    [Infinity, 'null'],
    [-Infinity, 'null'],
  ]
  for (const [n, text] of cases) {
    deepStrictEqual(canonicalSerialize(n), text, String(n))
  }

  deepStrictEqual(canonicalSerialize(parseConfig(
    '{"tiny":5e-324,"limit":9223372036854775807,"over":1e400,"under":-1E+400,' +
    '"u64":18446744073709551615,"big":99999999999999999999999,"negzero":-0}')),
  '{"big":1e+23,"limit":9223372036854776000,"negzero":0,"over":null,' +
    '"tiny":5e-324,"u64":18446744073709552000,"under":null}')

  deepStrictEqual(envelopeOf('http://api.test/', 'GET', {
    'x-big': 2 ** 63, 'x-small': 1e-7, 'x-zero': -0, 'x-nan': NaN,
    'x-inf': Infinity, 'x-over': -Infinity, 'x-list': [1e21, 0.1 + 0.2],
  }, null).headers, {
    'x-big': '9223372036854776000', 'x-small': '1e-7', 'x-zero': '0', 'x-nan': 'NaN',
    'x-inf': 'Infinity', 'x-over': '-Infinity', 'x-list': ['1e+21', '0.30000000000000004'],
  })

  const { descriptor } = normalizeDescriptor({
    main: { name: 'acme', slug: 'acme', version: 100, target: 1e21 },
    options: { server: { port: Number(2n ** 63n - 1n), scale: 2 ** 62, zero: -0, none: NaN } },
    feature: { test: { transport: 1e-7 } },
  })
  deepStrictEqual([descriptor.version, descriptor.target], ['100', '1e+21'])
  deepStrictEqual(descriptor.server, [
    { name: 'none', value: 'NaN' },
    { name: 'port', value: '9223372036854776000' },
    { name: 'scale', value: '4611686018427388000' },
    { name: 'zero', value: '0' },
  ])
  deepStrictEqual(descriptor.features.find((f) => 'test' === f.name).transport, '1e-7')
})
