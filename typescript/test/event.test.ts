import { describe, test } from 'node:test'
import { deepStrictEqual, equal, ok } from 'node:assert'

import { Station } from '../src/Station'
import { featureBinding } from '../src/adapter'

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

function streamOf(chunks: string[]): ReadableStream<Uint8Array> {
  const enc = new TextEncoder()
  return new ReadableStream({
    start(ctl) {
      for (const c of chunks) { ctl.enqueue(enc.encode(c)) }
      ctl.close()
    },
  })
}

function sizes(st: Station): [number, number][] {
  return st.events().filter((e) => 'http' === e.kind).map((e) => [e.http!.status, e.http!.bytes])
}

describe('http-event', () => {

  test('the path is the request s own, escapes kept', async () => {
    const cases: [string, string, string][] = [
      ['https://h/vault/projects%2Flaunch%20plan.md', 'h',
        '/vault/projects%2Flaunch%20plan.md'],
      ['https://h', 'h', '/'],
      ['/vault/projects%2Flaunch%20plan.md?x=1', '',
        '/vault/projects%2Flaunch%20plan.md?x=1'],
    ]

    const st = new Station({ config: null })
    const { ctx } = fakeClient('vault')
    featureBinding(ctx, { station: st })

    for (const [url] of cases) {
      await ctx.utility.fetcher({ client: ctx.client }, url, { method: 'GET' })
    }

    const http = st.events().filter((e) => 'http' === e.kind)
    deepStrictEqual(http.map((e) => [e.http!.host, e.http!.path]),
      cases.map(([, host, path]) => [host, path]))

    st.close()
  })

  test('a URL that does not parse is reported whole, less its userinfo', async () => {
    const cases: [string, string, string][] = [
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
    deepStrictEqual(http.map((e) => [e.http!.host, e.http!.path]),
      cases.map(([, host, path]) => [host, path]))

    st.close()
  })

  test('the host reads as URL.host does', async () => {
    const cases: [string, string, string][] = [
      ['https://h:443/x', 'h', '/x'],
      ['http://h:80/x', 'h', '/x'],
      ['https://h:8443/x', 'h:8443', '/x'],
      ['https://u:p@h/x', 'h', '/x'],
      ['https://u:p@ss@h/x', 'h', '/x'],
      ['http://[::1]:8080/x', '[::1]:8080', '/x'],
      ['http://[::1]/x', '[::1]', '/x'],
      ['https://H/x', 'h', '/x'],
      ['https://h:/x', 'h', '/x'],
      ['https://h:0443/x', 'h', '/x'],
      ['https://h:08443/x', 'h:8443', '/x'],
    ]

    const st = new Station({ config: null })
    const { ctx } = fakeClient('vault')
    featureBinding(ctx, { station: st })

    for (const [url] of cases) {
      await ctx.utility.fetcher({ client: ctx.client }, url, { method: 'GET' })
    }

    const http = st.events().filter((e) => 'http' === e.kind)
    deepStrictEqual(http.map((e) => [e.http!.host, e.http!.path]),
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
    const http = st.events().find((e) => 'http' === e.kind)!
    ok(http.http!.durationMs < 150, 'timed to the headers, not the body: ' + http.http!.durationMs)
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
    const binding = featureBinding(ctx, { station: st })!
    const opctx: any = { client, op: { entity: 'note', name: 'load' }, result: { ok: true } }
    binding.PrePoint(opctx)

    await ctx.utility.fetcher(opctx, 'https://h/x', { method: 'GET' })
    deepStrictEqual(sizes(st), [])
    const second = await ctx.utility.fetcher(opctx, 'https://h/x', { method: 'GET' })
    deepStrictEqual(sizes(st), [[501, 0]], 'the next request ends the first')
    await second.text()
    const third = await ctx.utility.fetcher(opctx, 'https://h/x', { method: 'GET' })
    await third.body!.getReader().read()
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
    const binding = featureBinding(ctx, { station: st })!
    const opctx: any = { client, op: { entity: 'note', name: 'load' }, result: { ok: true } }
    binding.PrePoint(opctx)

    const first = await ctx.utility.fetcher({ client }, 'https://h/x', { method: 'GET' })
    const second = await ctx.utility.fetcher({ client }, 'https://h/x', { method: 'GET' })
    await first.body!.getReader().read()
    deepStrictEqual(sizes(st), [], 'outside an operation, the next request ends nothing')
    await second.text()
    await ctx.utility.fetcher(opctx, 'https://h/x', { method: 'GET' })
    deepStrictEqual(sizes(st), [[502, 22]])

    await st.close()
    deepStrictEqual(sizes(st), [[502, 22], [501, 1], [503, 0]], 'what was read by then, each once')
  })

  test('an extension hears what close() reports, before it is taken down', async () => {
    const st = new Station({ config: null })
    const heard: number[] = []
    st.use({
      name: 'listener',
      activate(inst: any) {
        inst.release(st.tap((ev) => { if ('http' === ev.kind) { heard.push(ev.http!.status) } }))
      },
    })
    const { ctx, client } = fakeClient('vault')
    ctx.utility.fetcher = async () => new Response(streamOf(['x']), { status: 207 })
    featureBinding(ctx, { station: st })

    await ctx.utility.fetcher({ client }, 'https://h/x', { method: 'GET' })
    await st.close()
    deepStrictEqual(heard, [207])
  })
})

describe('op-event', () => {

  // A failed operation reaches PreDone with its error result, and then
  // PreUnexpected as the pipeline throws it.
  test('one failed operation emits one op event', () => {
    const st = new Station({ config: null })
    const { ctx } = fakeClient('vault')
    const binding = featureBinding(ctx, { station: st })!

    const opctx: any = { op: { entity: 'note', name: 'load' }, result: { ok: false } }
    binding.PrePoint(opctx)
    binding.PreDone(opctx)
    binding.PreUnexpected(opctx)
    binding.PreUnexpected(opctx)

    const op = st.events().filter((e) => 'op' === e.kind)
    deepStrictEqual(op.map((e) => e.op!.outcome), ['err'])
    equal(op[0].corr, opctx.station$.corr)

    binding.PreUnexpected({ op: { entity: 'note', name: 'load' } })
    equal(1, st.events().filter((e) => 'op' === e.kind).length,
      'an operation station never opened emits nothing')

    st.close()
  })

  test('an op event takes the SDK\'s id for the operation as its corr, where it has one', () => {
    const st = new Station({ config: null })
    const { ctx } = fakeClient('vault')
    const binding = featureBinding(ctx, { station: st })!

    const own: any = { id: 'C12345678', op: { entity: 'note', name: 'load' }, result: { ok: true } }
    binding.PrePoint(own)
    binding.PreDone(own)
    const bare: any = { op: { entity: 'note', name: 'list' }, result: { ok: true } }
    binding.PrePoint(bare)
    binding.PreDone(bare)

    const op = st.events().filter((e) => 'op' === e.kind)
    deepStrictEqual(op.map((e) => e.corr), ['C12345678', bare.station$.corr])
    ok(/^c\d+$/.test(bare.station$.corr), bare.station$.corr)
    st.close()
  })
})
