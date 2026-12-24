import { afterEach, beforeEach, describe, test } from 'node:test'
import { deepStrictEqual, equal, ok, throws } from 'node:assert'

import { Station } from '../src/Station'
import { featureBinding } from '../src/adapter'
import { provide, resetFactories } from '../src/factory'

const VALUE = 'sk-live 1'
const ENCODED = 'sk-live%201'

// An SDK that reads its options once, when it is constructed (design §3.6),
// so a feature that writes them later reaches nothing. Its auth step
// places what it read, as `auth` says.
function tableSDK(slug: string, extra: any, auth: (table: any) => { headers?: any, query?: string }) {
  const config = {
    main: { slug, name: slug, version: '1.0.0' },
    options: { auth: { prefix: 'Bearer' }, server: {} },
    entity: {},
    ...extra,
  }
  const wire: { url: string, headers: any }[] = []
  class SDK {
    _features = [{ name: 'station' }]
    _mode = 'live'
    _ctx: any
    #table: any

    constructor(options: any) {
      const { feature, extend, ...rest } = options || {}
      this.#table = JSON.parse(JSON.stringify(rest))
      this._ctx = {
        client: this, config, options: { ...rest, feature },
        utility: {
          fetcher: async (_f: any, url: string, def: any) => {
            wire.push({ url, headers: def.headers })
            return { status: 200 }
          },
        },
      }
      const own = (extend || []).find((f: any) => 'station' === f.name)
      own?.init(this._ctx, feature?.station || {})
    }

    table(): any { return this.#table }

    async call(op?: any): Promise<any> {
      const placed = auth(this.#table)
      const url = 'https://api.example.com/v1/notes' + (null == placed.query ? '' : '?' + placed.query)
      return this._ctx.utility.fetcher({ client: this, op }, url,
        { method: 'GET', url, headers: { accept: 'application/json', ...(placed.headers || {}) } })
    }
  }
  return { SDK, config, wire }
}

const bearer = (table: any) => null == table.apikey ? {} : { headers: { authorization: 'Bearer ' + table.apikey } }

function warns(st: Station, plugin: string): string[] {
  return st.events().filter((e) => 'station' === e.kind && plugin === e.plugin)
    .map((e: any) => e.meta.warn)
}

describe('construct', () => {
  beforeEach(() => resetFactories())
  afterEach(() => resetFactories())

  test('a known instance gets the placeholder at construction, and its resident key is hoisted', async () => {
    const notes = tableSDK('notes', {}, bearer)
    provide('notes', { construct: (o: any) => new notes.SDK(o), config: notes.config })
    const st = new Station({ config: null })

    const client = st.connect(notes.SDK, { instance: 'notes', apikey: VALUE })
    equal(client.table().apikey, '[station:notes]')
    const before = JSON.stringify(client._ctx.options)
    await client.call()
    equal(JSON.stringify(client._ctx.options), before, 'nothing is written into the options')

    deepStrictEqual(notes.wire.map((w) => w.headers.authorization), ['Bearer ' + VALUE])
    ok(warns(st, 'notes').some((w) => w.includes('[apikey]') && w.includes('hoisted')))
    ok(!JSON.stringify(st.events()).includes(VALUE))
    st.close()
  })

  test('an unnamed connect takes the key out, and the transport places it', async () => {
    const notes = tableSDK('notes', {}, bearer)
    const st = new Station({ config: null })

    const client = st.connect(notes.SDK, { apikey: VALUE })
    equal(client.table().apikey, undefined, 'the SDK never holds the key')
    await client.call()
    deepStrictEqual(notes.wire.map((w) => w.headers.authorization), ['Bearer ' + VALUE])
    st.close()
  })

  test('sdk() and options() hand the constructor no credential of the caller\'s', async () => {
    process.env.NOTES_APIKEY = VALUE
    try {
      const notes = tableSDK('notes', {}, bearer)
      provide('notes', { construct: (o: any) => new notes.SDK(o), config: notes.config })
      const st = new Station({
        config: { station: 1, profiles: { default: { sdk: { notes: { base: 'https://eu.example.com' } } } } },
      })

      const built = st.sdk('notes')
      equal(built.table().apikey, '[station:notes]')
      equal(built.table().base, 'https://eu.example.com', 'the profile base reaches the constructor')
      await built.call()

      const options = st.options('notes$spare', { token: 'stray', apikey: 'resident' })
      equal(options.apikey, '[station:notes$spare]')
      equal(options.token, undefined)
      equal(options.feature.station.calleropts.apikey, undefined)

      deepStrictEqual(notes.wire.map((w) => w.headers.authorization), ['Bearer ' + VALUE])
      st.close()
    }
    finally { delete process.env.NOTES_APIKEY }
  })

  test('sdkgen 5.0.0: a query scheme is filled where the SDK placed nothing', async () => {
    const orbit = tableSDK('orbit', {
      needs: ['apikey'],
      options: { auth: { name: 'key', prefix: '' }, server: {} },
      schemes: [{ kind: 'apikey', name: 'KeyQuery', needs: ['apikey'], auth: { in: 'query', name: 'key', prefix: '' } }],
    }, () => ({}))
    const st = new Station({ config: null })

    const client = st.connect(orbit.SDK, { apikey: VALUE })
    await client.call()
    equal(orbit.wire[0].url, 'https://api.example.com/v1/notes?key=' + ENCODED)
    equal(orbit.wire[0].headers.authorization, undefined)
    st.close()
  })

  test('sdkgen 5.0.0 Basic: both values hoisted, placed as one composite', async () => {
    const lob = tableSDK('lob', {
      needs: ['username', 'password'],
      options: { auth: { prefix: 'Basic' }, server: {} },
      schemes: [{ kind: 'basic', name: 'BasicAuth', needs: ['username', 'password'], auth: { prefix: 'Basic' } }],
    }, (table) => null == table.username ? {} : {
      headers: { authorization: 'Basic ' + Buffer.from(table.username + ':' + table.password).toString('base64') },
    })
    provide('lob', { construct: (o: any) => new lob.SDK(o), config: lob.config })
    const st = new Station({ config: null })

    const client = st.connect(lob.SDK, { instance: 'lob', username: 'alice', password: 'open sesame' })
    deepStrictEqual([client.table().username, client.table().password], [undefined, undefined])
    await client.call()
    equal(lob.wire[0].headers.authorization, 'Basic ' + Buffer.from('alice:open sesame').toString('base64'))
    deepStrictEqual(st.plugins()[0].secretname, 'lob.apikey')
    st.close()
  })

  test('Basic: the profile names both credentials by position, and the feature option replaces them whole', async () => {
    const sent = async (secret: any, opts?: any) => {
      resetFactories()
      const lob = tableSDK('lob', {
        needs: ['username', 'password'],
        options: { auth: { prefix: 'Basic' }, server: {} },
        schemes: [{ kind: 'basic', name: 'BasicAuth', needs: ['username', 'password'], auth: { prefix: 'Basic' } }],
      }, () => ({}))
      provide('lob', { construct: (o: any) => new lob.SDK(o), config: lob.config })
      const st = new Station({
        config: {
          station: 1, profiles: {
            default: {
              secrets: {
                providers: [{
                  kind: 'memory',
                  values: { LOB_USER: 'alice', LOB_PASS: 'open sesame', LOB_ADMIN: 'root', LOB_SECRET: 'derived' },
                }],
              },
              sdk: { lob: { secret } },
            },
          },
        },
      })
      const client = null == opts ? st.sdk('lob') : st.connect(lob.SDK, opts)
      await client.call()
      const first = st.plugins()[0].secretname
      st.close()
      return [first, Buffer.from(lob.wire[0].headers.authorization.slice(6), 'base64').toString()]
    }
    deepStrictEqual(await sent(['lob.user', 'lob.pass']), ['lob.user', 'alice:open sesame'])
    deepStrictEqual(await sent(['lob.user']), ['lob.user', 'alice:derived'])
    deepStrictEqual(await sent('lob.user'), ['lob.user', 'alice:derived'])
    deepStrictEqual(await sent(['lob.user', 'lob.pass'],
      { instance: 'lob', feature: { station: { secret: 'lob.admin' } } }), ['lob.admin', 'root:derived'])
    deepStrictEqual(await sent(['lob.user', 'lob.pass'],
      { instance: 'lob', feature: { station: { secret: '' } } }), ['lob.user', 'alice:open sesame'])
    deepStrictEqual(await sent('lob.user',
      { instance: 'lob', feature: { station: { secret: ['lob.admin', 'lob.pass'] } } }), ['lob.admin', 'root:open sesame'])
  })

  test('a station secret option that is not a name or a list of names fails construction', () => {
    const lob = tableSDK('lob', {
      needs: ['username', 'password'],
      options: { auth: { prefix: 'Basic' }, server: {} },
      schemes: [{ kind: 'basic', name: 'BasicAuth', needs: ['username', 'password'], auth: { prefix: 'Basic' } }],
    }, () => ({}))
    provide('lob', { construct: (o: any) => new lob.SDK(o), config: lob.config })
    const st = new Station({ config: null })
    const where = 'instance "lob" feature "station" option "secret": '
    for (const [secret, message] of [
      [3, 'station_secret_name: ' + where + 'secret name rejected by sekreto: 3'],
      [['lob.user', 7], 'station_secret_name: ' + where + 'second secret name rejected by sekreto: 7'],
      [['a.b', 'c.d', 'e.f'], 'station_config_invalid: ' + where + 'secret lists 3 secret names'],
    ] as [unknown, string][]) {
      throws(() => st.connect(lob.SDK, { instance: 'lob', feature: { station: { secret } } }),
        (err: any) => err.message.startsWith(message))
    }
    st.close()
  })

  test('hmac is the SDK\'s: its key stays, and station places nothing', async () => {
    const vault = tableSDK('vault', {
      needs: ['key.id', 'key.secret'],
      options: { auth: { prefix: '' }, server: {} },
      schemes: [{ kind: 'hmac', name: 'Signed', needs: ['key.id', 'key.secret'] }],
    }, (table) => ({ headers: { 'x-signature': 'signed:' + table.key?.id } }))
    provide('vault', { construct: (o: any) => new vault.SDK(o), config: vault.config })
    const st = new Station({ config: null })

    const client = st.connect(vault.SDK, { instance: 'vault', key: { id: 'kid', secret: 'ks' } })
    deepStrictEqual(client.table().key, { id: 'kid', secret: 'ks' })
    await client.call()
    deepStrictEqual(vault.wire[0].headers, { accept: 'application/json', 'x-signature': 'signed:kid' })
    equal(st.plugins()[0].rung, 'none')
    ok(warns(st, 'vault').some((w) => w.includes('[key.id, key.secret]') && w.includes('hmac')))
    equal(st.redact('kid:ks'), '[redacted]:[redacted]', 'the scrub holds a kept key')
    st.close()
  })

  test('an unnamed connect keeps a name sdkgen derives, and says how to fix it', async () => {
    const partner = tableSDK('partner', {
      needs: ['partnerkey'],
      options: { auth: { name: 'X-Partner-Key', prefix: '' }, server: {} },
      schemes: [{ kind: 'apikey', name: 'Partner', needs: ['partnerkey'], auth: { name: 'X-Partner-Key', prefix: '' } }],
    }, (table) => ({ headers: { 'x-partner-key': table.partnerkey } }))
    const st = new Station({ config: null })

    const client = st.connect(partner.SDK, { partnerkey: VALUE, username: 'u' })
    equal(client.table().partnerkey, VALUE)
    await client.call()
    equal(partner.wire[0].headers['x-partner-key'], VALUE, 'the SDK places what it holds')
    const said = warns(st, 'partner').join(' | ')
    ok(said.includes('[partnerkey]') && said.includes('[username]') &&
      said.includes('pass { instance: "partner" }'), said)
    st.close()
  })

  test('auth switched off places nothing', async () => {
    const notes = tableSDK('notes', {}, bearer)
    const st = new Station({ config: null })

    const client = st.connect(notes.SDK, { auth: { active: false } })
    await client.call()
    deepStrictEqual(notes.wire[0].headers, { accept: 'application/json' })
    equal(st.plugins()[0].rung, 'none')
    st.close()
  })

  test('a frozen options map binds: registration writes nothing', () => {
    const notes = tableSDK('notes', {}, bearer)
    const st = new Station({ config: null })
    featureBinding({
      client: { _features: [{ name: 'station' }], _mode: 'live' },
      utility: { fetcher: async () => ({ status: 200 }) },
      options: Object.freeze({ apikey: 'resident', feature: Object.freeze({}) }),
      config: notes.config,
    }, { station: st })
    equal(st.plugins()[0].name, 'notes')
    ok(warns(st, 'notes').some((w) => w.includes('[apikey]') && w.includes('through station')))
    st.close()
  })
})
