
import { describe, test, beforeEach, afterEach } from 'node:test'
import { deepStrictEqual, equal, notEqual, ok, rejects } from 'node:assert'
import {
  chmodSync, existsSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { inspect } from 'node:util'

import { Station } from '../src/Station'
import { featureBinding } from '../src/adapter'
import { SecretBroker, placeholderFor } from '../src/secrets'

const VALUE = 'tok!en 1'
const SENT = 'tok%21en%201'

// A live client whose credential goes in the query, the way an SDK
// generated from an `in: query` security scheme places it, constructed
// with the placeholder station's construction plants.
function liveClient(slug: string, inner: any) {
  const client: any = { _features: [{ name: 'station' }], _mode: 'live' }
  const ctx: any = {
    client,
    utility: { fetcher: inner },
    options: { apikey: placeholderFor(slug), feature: {} },
    config: {
      main: { slug, name: slug, version: '1.0.0' },
      options: { auth: { prefix: '' }, server: {} },
      entity: {},
    },
  }
  return { client, ctx }
}

function placedUrl(ctx: any): string {
  return 'http://127.0.0.1:41184/notes?fields=id%2Ctitle&token=' +
    encodeURIComponent(ctx.options.apikey)
}

describe('inject', () => {
  beforeEach(() => { process.env.JOPLIN_APIKEY = VALUE })
  afterEach(() => { delete process.env.JOPLIN_APIKEY })

  test('a query-placed credential reaches the wire, and nothing else', async () => {
    const seen: any[] = []
    const { client, ctx } = liveClient('joplin',
      async (_f: any, url: string, def: any) => {
        seen.push({ url, def })
        return { status: 200, headers: { get: () => null } }
      })
    const st = new Station({ config: null })
    featureBinding(ctx, { station: st })

    const url = placedUrl(ctx)
    const fetchdef = { url, method: 'GET', headers: {} }
    await ctx.utility.fetcher({ client }, url, fetchdef)

    equal(seen.length, 1)
    equal(seen[0].url, 'http://127.0.0.1:41184/notes?fields=id%2Ctitle&token=' + SENT)
    equal(seen[0].def.url, seen[0].url)
    equal(fetchdef.url, url, 'the SDK\'s fetchdef keeps the placeholder')
    ok(!JSON.stringify(st.events()).includes(SENT))
    ok(!JSON.stringify(st.events()).includes(VALUE))
    st.close()
  })

  test('a transport error quoting the URL is scrubbed', async () => {
    const { client, ctx } = liveClient('joplin',
      async (_f: any, url: string) => { throw new Error('failed: GET ' + url) })
    const st = new Station({ config: null })
    featureBinding(ctx, { station: st })

    const url = placedUrl(ctx)
    await rejects(ctx.utility.fetcher({ client }, url, { url, method: 'GET', headers: {} }),
      (err: Error) => {
        ok(!err.message.includes(SENT), err.message)
        ok(err.message.includes('[redacted]'), err.message)
        return true
      })
    ok(!JSON.stringify(st.events()).includes(SENT))
    st.close()
  })

  // The request URL carries no placeholder; only the fetchdef's own url does.
  async function failOnDefUrl(fail: (err: Error) => any): Promise<Error> {
    const { client, ctx } = liveClient('joplin',
      async (_f: any, _url: string, def: any) => fail(new Error('failed: GET ' + def.url)))
    const st = new Station({ config: null })
    featureBinding(ctx, { station: st })
    try {
      const fetchdef = { url: placedUrl(ctx), method: 'GET', headers: {} }
      return await ctx.utility.fetcher({ client }, 'http://127.0.0.1:41184/notes', fetchdef)
        .catch((err: Error) => err)
    }
    finally { st.close() }
  }

  test('a thrown error quoting only the fetchdef url is scrubbed', async () => {
    const err = await failOnDefUrl((err) => { throw err })
    ok(err instanceof Error)
    ok(!err.message.includes(SENT), err.message)
    ok(err.message.includes('[redacted]'), err.message)
  })

  test('a returned error quoting only the fetchdef url is scrubbed', async () => {
    const err = await failOnDefUrl((err) => err)
    ok(err instanceof Error)
    ok(!err.message.includes(SENT), err.message)
    ok(err.message.includes('[redacted]'), err.message)
  })

  // fetch's own failure: the message quotes the URL, and so do the
  // cause's `input` and the head's stack.
  test('a transport error\'s cause chain is scrubbed', async () => {
    const { client, ctx } = liveClient('joplin',
      async (_f: any, url: string) => fetch(url))
    const st = new Station({ config: null })
    featureBinding(ctx, { station: st })

    const url = 'http://bad host/notes?token=' + encodeURIComponent(ctx.options.apikey)
    await rejects(ctx.utility.fetcher({ client }, url, { url, method: 'GET', headers: {} }),
      (err: any) => {
        equal(err.cause?.code, 'ERR_INVALID_URL', 'the cause is kept')
        ok(err.cause.input.includes('[redacted]'), err.cause.input)
        const shown = inspect(err, { depth: null })
        ok(!shown.includes(SENT) && !shown.includes(VALUE), shown)
        return true
      })
    ok(!JSON.stringify(st.events()).includes(SENT))
    st.close()
  })

  async function failWith(make: (url: string) => any): Promise<any> {
    const { client, ctx } = liveClient('joplin',
      async (_f: any, url: string) => { throw make(url) })
    const st = new Station({ config: null })
    featureBinding(ctx, { station: st })
    try {
      const url = placedUrl(ctx)
      return await ctx.utility.fetcher({ client }, url, { url, method: 'GET', headers: {} })
        .catch((err: any) => err)
    }
    finally { st.close() }
  }

  test('a cause that cannot be scrubbed is cut off', async () => {
    let thrown: any = null
    const err = await failWith((url) => thrown = new Error('fetch failed',
      { cause: Object.freeze(new Error('GET ' + url)) }))
    equal(err, thrown)
    equal(err.cause, undefined)
  })

  test('an error that cannot be scrubbed comes back as an equivalent', async () => {
    let thrown: any = null
    const err = await failWith((url) =>
      thrown = Object.freeze(Object.assign(new Error('GET ' + url), { code: 'E_GET' })))
    notEqual(err, thrown)
    equal(err.code, 'E_GET')
    ok(err.message.includes('[redacted]'), err.message)
    ok(!inspect(err, { depth: null }).includes(SENT))
  })

  test('a thrown string is scrubbed', async () => {
    const err = await failWith((url) => 'GET ' + url)
    ok('string' === typeof err && err.includes('[redacted]') && !err.includes(SENT), err)
  })

  // One station over `providers`, and the credential each slug's request carries.
  async function placed(providers: any[], slugs: string[], ready = () => {}) {
    const st: any = new Station({
      config: { station: 1, profiles: { default: { secrets: { providers } } } }, proxy: 'off',
    })
    ready()
    const sent: string[] = []
    for (const slug of slugs) {
      const { client, ctx } = liveClient(slug, async (_f: any, url: string) => {
        sent.push(url.split('token=')[1])
        return { status: 200, headers: { get: () => null } }
      })
      featureBinding(ctx, { station: st })
      const url = placedUrl(ctx)
      await ctx.utility.fetcher({ client }, url, { url, method: 'GET', headers: {} })
    }
    const events = st.events()
    st.close()
    return { sent, events, scrub: (text: string) => st.broker.scrub(text) }
  }

  test('a memory store\'s number is sent as its text, and a null falls through', async () => {
    const out = await placed([
      { kind: 'memory', values: { JOPLIN_APIKEY: 12345678, SPARE_APIKEY: null } },
      { kind: 'memory', values: { JOPLIN_APIKEY: 'weaker', SPARE_APIKEY: 'spare-key' } },
    ], ['joplin', 'spare'])
    deepStrictEqual(out.sent, ['12345678', 'spare-key'])
    equal(out.events.filter((ev: any) => 'http' === ev.kind).length, 2)
    ok(!JSON.stringify(out.events).includes('12345678'))
    equal(out.scrub('k=12345678'), 'k=[redacted]')
  })

  test('a memory store reads a map the application fills in after open', async () => {
    const values: any = { JOPLIN_APIKEY: null }
    const out = await placed([{ kind: 'memory', values }], ['joplin'],
      () => { values.JOPLIN_APIKEY = 'filled' })
    deepStrictEqual(out.sent, ['filled'])
  })

  test('a provider object in the chain is handed on as it is', async () => {
    class Held {
      values = { JOPLIN_APIKEY: 7 }
      describe() { return 'held' }
      lookup(name: string) { return name + this.values.JOPLIN_APIKEY }
    }
    deepStrictEqual((await placed([new Held()], ['joplin'])).sent, ['joplin.apikey7'])
  })

  test('an empty provider chain asks no store, the environment included', async () => {
    const out = await placed([], ['joplin'])
    deepStrictEqual(out.sent, [])
    deepStrictEqual(out.events.filter((ev: any) => 'error' === ev.kind).map((ev: any) => ev.err.code),
      ['station_secret_no_value'])
  })

  test('a store that cannot be read fails the lookup, and an absent one is a miss', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'station-unread-'))
    for (const at of ['folder/PAD_APIKEY', 'folder/.env', 'locked/deep']) {
      mkdirSync(join(dir, at), { recursive: true })
    }
    symlinkSync(join(dir, 'loop'), join(dir, 'loop'))
    writeFileSync(join(dir, 'plain'), '')
    chmodSync(join(dir, 'locked'), 0)
    // Root enters any folder.
    const locked = existsSync(join(dir, 'locked/deep')) ? [] : ['locked', 'locked/deep']
    const unread = ['loop', 'loop/deep', 'folder', ...locked]
    try {
      for (const at of [...unread, 'absent/deep', 'plain', 'plain/deep']) {
        for (const store of [
          { kind: 'file', dir: join(dir, at) },
          { kind: 'dotenv', file: join(dir, at, '.env') },
          { kind: 'dotenv', file: join(dir, at) },
        ]) {
          const broker = new SecretBroker([store, { kind: 'memory', values: { PAD_APIKEY: 'weaker' } }])
          const got = await broker.value('pad', 'pad.apikey').catch((err: any) => {
            ok(err.message.includes('provider cannot read'), err.message)
            return err.code
          })
          equal(got, unread.includes(at) ? 'station_secret_error' : 'weaker', JSON.stringify(store))
        }
      }
    }
    finally {
      chmodSync(join(dir, 'locked'), 0o700)
      rmSync(dir, { recursive: true })
    }
  })

  test('connect keeps as and instance out of the SDK\'s own options', () => {
    let built: any = null
    class ClosedSDK {
      constructor(options: any) { built = options }
    }
    const st = new Station({ config: null })
    st.connect(ClosedSDK, { as: 'spare', base: 'http://x' })
    deepStrictEqual(Object.keys(built).sort(), ['base', 'extend', 'feature'])
    equal(built.feature.station.as, 'spare')

    st.connect(ClosedSDK, { instance: 'joplin$spare' })
    deepStrictEqual(Object.keys(built).sort(), ['extend', 'feature'])
    equal(built.feature.station.instance, 'joplin$spare')
    st.close()
  })
})

describe('scrub', () => {
  test('a held value inside another held value\'s encoded form', () => {
    for (const held of [['%', 'secret!'], ['secret!', '%']]) {
      const broker = new SecretBroker([])
      held.forEach((value, i) => broker.hoist('k' + i, value))
      equal(broker.scrub('token=secret%21'), 'token=[redacted]', held.join(' '))
    }
  })

  test('forms that overlap in the text are redacted as one span', () => {
    const broker = new SecretBroker([])
    broker.hoist('a', 'ab!')
    broker.hoist('b', '!c')
    equal(broker.scrub('x=ab%21c&y=!c'), 'x=[redacted]&y=[redacted]')
  })

  test('sekreto\'s own redact cannot hide an encoded form', async () => {
    process.env.SCRUB_APIKEY = 'abcd'
    try {
      const broker = new SecretBroker([{ kind: 'env' }])
      equal(await broker.value('scrub', 'scrub.apikey'), 'abcd')
      broker.hoist('other', 'abcd!x')
      equal(broker.scrub('k=abcd%21x'), 'k=[redacted]')
    }
    finally { delete process.env.SCRUB_APIKEY }
  })
})

describe('refresh', () => {
  // A store whose first answer waits for release(); later ones come at once.
  function heldstore(answers: string[]) {
    let calls = 0
    let release = () => {}
    const provider = {
      describe: () => 'held',
      lookup: (_name: string) => {
        const answer = answers[Math.min(calls++, answers.length - 1)]
        if (1 < calls) { return answer }
        return new Promise<string>((resolve) => { release = () => resolve(answer) })
      },
    }
    return { provider, release: () => release(), calls: () => calls }
  }

  test('a refresh drops what the broker cached', async () => {
    const store = heldstore(['one', 'two'])
    const broker = new SecretBroker([store.provider])
    const first = broker.value('p', 'held.apikey')
    store.release()
    equal(await first, 'one')
    equal(await broker.value('p', 'held.apikey'), 'one')
    equal(store.calls(), 1)
    broker.refresh()
    equal(await broker.value('p', 'held.apikey'), 'two')
    equal(store.calls(), 2)
  })

  test('a lookup a refresh overtook answers, and caches nothing', async () => {
    const store = heldstore(['old', 'new'])
    const broker = new SecretBroker([store.provider])
    const pending = broker.value('p', 'held.apikey')
    equal(store.calls(), 1)
    broker.refresh()
    store.release()
    equal(await pending, 'old')
    equal(await broker.value('p', 'held.apikey'), 'new')
    equal(await broker.value('p', 'held.apikey'), 'new')
    equal(store.calls(), 2, 'the broker caches what it read after the refresh')
    equal(broker.scrub('old new'), '[redacted] [redacted]')
  })
})
