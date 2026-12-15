const { describe, test } = require('node:test')
const { deepStrictEqual, equal, ok } = require('node:assert')

const { Station } = require('../src/Station')
const { featureBinding } = require('../src/adapter')

function fakeClient(slug) {
  const client = { _features: [{ name: 'station' }], _mode: 'test' }
  const ctx = {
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

function streamOf(chunks) {
  const enc = new TextEncoder()
  return new ReadableStream({
    start(ctl) {
      for (const c of chunks) { ctl.enqueue(enc.encode(c)) }
      ctl.close()
    },
  })
}

function sizes(st) {
  return st.events().filter((e) => 'http' === e.kind).map((e) => [e.http.status, e.http.bytes])
}

describe('http-event', () => {

  test('a URL that does not parse is reported whole, less its userinfo', async () => {
    const cases = [
      ['https://u:s3cret@h x/y', '', 'https://h x/y'],
      ['https://u:p@h:99999/x', '', 'https://h:99999/x'],
      ['https://h x/y@z', '', 'https://h x/y@z'],
    ]

    const st = new Station({ config: null })
    const { ctx } = fakeClient('vault')
    featureBinding(ctx, { station: st })

    for (const [url] of cases) {
      await ctx.utility.fetcher({ client: ctx.client }, url, { method: 'GET' })
    }

    const http = st.events().filter((e) => 'http' === e.kind)
    deepStrictEqual(http.map((e) => [e.http.host, e.http.path]),
      cases.map(([, host, path]) => [host, path]))

    st.close()
  })

  test('userinfo runs to the last @, as URL.host reads it', async () => {
    const cases = [
      ['https://u:p@ss@h/x', 'h', '/x'],
    ]

    const st = new Station({ config: null })
    const { ctx } = fakeClient('vault')
    featureBinding(ctx, { station: st })

    for (const [url] of cases) {
      await ctx.utility.fetcher({ client: ctx.client }, url, { method: 'GET' })
    }

    const http = st.events().filter((e) => 'http' === e.kind)
    deepStrictEqual(http.map((e) => [e.http.host, e.http.path]),
      cases.map(([, host, path]) => [host, path]))

    st.close()
  })
})

describe('http-event bytes', () => {

  test('a body with no Content-Length is counted in bytes as the SDK reads it', async () => {
    const st = new Station({ config: null })
    const { ctx, client } = fakeClient('vault')
    ctx.utility.fetcher = async () => new Response(streamOf(['{"a":', '"caf\u00e9"', '}']))
    featureBinding(ctx, { station: st })

    const res = await ctx.utility.fetcher({ client }, 'https://h/x', { method: 'GET' })
    deepStrictEqual(sizes(st), [], 'not before the body ends')
    await new Promise((r) => setTimeout(r, 200))
    deepStrictEqual(await res.json(), { a: 'caf\u00e9' })
    deepStrictEqual(sizes(st), [[200, 13]], 'twelve characters, one of them two bytes')
    const http = st.events().find((e) => 'http' === e.kind)
    ok(http.http.durationMs < 150, 'timed to the headers, not the body: ' + http.http.durationMs)
    st.close()
  })

  test('a declared Content-Length is reported at once, body unread', async () => {
    const st = new Station({ config: null })
    const { ctx, client } = fakeClient('vault')
    ctx.utility.fetcher = async () =>
      new Response('{"a":1}', { status: 201, headers: { 'content-length': '7' } })
    featureBinding(ctx, { station: st })

    await ctx.utility.fetcher({ client }, 'https://h/x', { method: 'GET' })
    deepStrictEqual(sizes(st), [[201, 7]])
    st.close()
  })

  test('a body left unread is reported at the operation\'s next request, or its end', async () => {
    const st = new Station({ config: null })
    const { ctx, client } = fakeClient('vault')
    let n = 0
    ctx.utility.fetcher = async () => {
      n++
      return new Response(streamOf(['x'.repeat(n), 'y'.repeat(10 * n)]), { status: 500 + n })
    }
    const binding = featureBinding(ctx, { station: st })
    const opctx = { client, op: { entity: 'note', name: 'load' }, result: { ok: true } }
    binding.PrePoint(opctx)

    await ctx.utility.fetcher(opctx, 'https://h/x', { method: 'GET' })
    deepStrictEqual(sizes(st), [])
    const second = await ctx.utility.fetcher(opctx, 'https://h/x', { method: 'GET' })
    deepStrictEqual(sizes(st), [[501, 0]], 'the next request ends the first')
    await second.text()
    const third = await ctx.utility.fetcher(opctx, 'https://h/x', { method: 'GET' })
    await third.body.getReader().read()
    deepStrictEqual(sizes(st), [[501, 0], [502, 22]])

    binding.PreDone(opctx)
    deepStrictEqual(sizes(st), [[501, 0], [502, 22], [503, 3]], 'what was read, nothing ahead of it')
    deepStrictEqual(st.events().map((e) => e.kind).slice(-2), ['http', 'op'])
    st.close()
  })

  test('close() reports every body still unread, inside an operation or outside one', async () => {
    const st = new Station({ config: null })
    const { ctx, client } = fakeClient('vault')
    let n = 0
    ctx.utility.fetcher = async () => {
      n++
      return new Response(streamOf(['x'.repeat(n), 'y'.repeat(10 * n)]), { status: 500 + n })
    }
    const binding = featureBinding(ctx, { station: st })
    const opctx = { client, op: { entity: 'note', name: 'load' }, result: { ok: true } }
    binding.PrePoint(opctx)

    const first = await ctx.utility.fetcher({ client }, 'https://h/x', { method: 'GET' })
    const second = await ctx.utility.fetcher({ client }, 'https://h/x', { method: 'GET' })
    await first.body.getReader().read()
    deepStrictEqual(sizes(st), [], 'outside an operation, the next request ends nothing')
    await second.text()
    await ctx.utility.fetcher(opctx, 'https://h/x', { method: 'GET' })
    deepStrictEqual(sizes(st), [[502, 22]])

    await st.close()
    deepStrictEqual(sizes(st), [[502, 22], [501, 1], [503, 0]], 'what was read by then, each once')
  })
})

describe('op-event', () => {

  test('an op event carries the corr PrePoint opened', () => {
    const st = new Station({ config: null })
    const { ctx } = fakeClient('vault')
    const binding = featureBinding(ctx, { station: st })

    const opctx = { op: { entity: 'note', name: 'load' }, result: { ok: true } }
    binding.PrePoint(opctx)
    binding.PreDone(opctx)

    const op = st.events().filter((e) => 'op' === e.kind)
    equal(op[0].corr, opctx.station$.corr)
    st.close()
  })
})
