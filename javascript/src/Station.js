// The station library core (design D1): fully functional in-process with
// no other component running. With a proxy (D2) attached, operations go
// through it as envelopes (attach.js); without one, `auto` degrades to
// solo with a warning and `require` fails on the operation path (§2.1/§14).
//
// A port of typescript/src/Station.ts, which is canonical. This port
// used to differ in one structural way: canonical had a `ConfigFileIO`
// seam for its browser entry (§2.2) and this port did not replicate it,
// reading profile.js directly. Station is server-side only, the seam is
// gone from canonical, and both now read the profile module directly -
// so the difference is closed.

const {
  ATTACH_WAIT, ProxyLink, after, appName, aside, carried, envelopeOf, placed, route,
} = require('./attach')
const { allowCheck, allowRefusal, opOf } = require('./allow')
const {
  classify, credentialOptions, optionValue, placeOf, rungOf, strip, switchedOff,
} = require('./construct')
const { StationError } = require('./error')
const { NAME_RULE, TAG_RULE, checkInstanceName, checkInstanceTag } = require('./ref')
const { EventBuffer } = require('./events')
const {
  canonicalSerialize, secretOption, secretnameOf, normalizeDescriptor,
} = require('./descriptor')
const {
  blockOf, configScope, instanceOptions, loadConfig, refapi, resolveProfile,
  selectProfile,
} = require('./profile')
const { factoryFor, provide } = require('./factory')
const { loadAsync, loadSync, loaderRoot } = require('./loader')
const {
  checkfeatures, checkpin, composefeatures, featuremap, featuresources, mergefeatures,
  resolveorder,
} = require('./feature')
const { normalizeConfig, validateConfig } = require('./shape')
const { SecretBroker, basicComposite, fill, holds, placeholderFor, substitute } = require('./secrets')

// adapter.js requires this module for Station.current(), so the carried
// adapter is required lazily - at the one point construction needs it -
// rather than at load time, which would see a half-built module.
function adapterFeature(station, calleropts) {
  return require('./adapter').adapterFeature(station, calleropts)
}

// §6.1: `as` IS A TAG, NOT A FREE NAME.
//
// The api comes from the SDK being passed, so the resulting ref is
// `<api>$<tag>` and multi-instance works imperatively too. A full ref is
// also accepted and is VALIDATED: its name must equal the SDK's api
// slug, or it is `station_instance_api`.
//
// Both forms are needed because the imperative path is where the api is
// implicit in an argument rather than written in a key. An `as` that
// took an arbitrary name would reintroduce exactly the second-identity
// problem the ref re-key removed: under the ref invariant
// `as: 'solar-eu'` would denote the untagged `solar-eu` DEFINITION, not
// an instance of the SDK just handed in, and registry grouping, api
// defaults and every ref consumer would disagree about what it is.
//
// A bare connect(SDK) with no name falls back to the descriptor slug,
// which is today's behaviour and why the single-instance case is
// unchanged to the byte.
function instanceRef(api, fopts) {
  const explicit = firstNonEmpty(fopts?.instance)
  if (null != explicit) { return checkref(checkapi(api, explicit)) }

  const as = firstNonEmpty(fopts?.as)
  // The bare fallback is the SLUG - a name, never a ref: a `$` in it is
  // an invalid name, not an implicit tag.
  if (null == as) {
    if (!checkInstanceName(api)) {
      throw new StationError('station_instance_api',
        'invalid instance name "' + api + '": ' + NAME_RULE + ' (§6.1)')
    }
    return api
  }

  // A full ref is validated against the api; a `$`-less string is a TAG
  // and is joined to it.
  //
  // §6.1 gives both branches and does not say how to disambiguate a
  // `$`-less string, which is a real ambiguity because a bare name is
  // itself a valid (untagged) ref: `as: 'stripe'` on api `stripe` could
  // read as the untagged ref `stripe` or as tag `stripe`. It is read as
  // a TAG, giving `stripe$stripe`, because §6.1 says twice and
  // emphatically that `as` is a tag rather than a free name, and a rule
  // with no exceptions is the one that ports the same way twenty times.
  // The alternative - collapsing when the tag happens to equal the api -
  // is a special case that would make `as` mean different things at
  // different values. Someone who wants the untagged instance passes no
  // `as` at all, which is the documented spelling for it.
  return checkref(-1 === as.indexOf('$') ? api + '$' + as : checkapi(api, as))
}

// The ref a caller names before construction: an explicit instance, or
// an `as` that is a full ref. A bare tag needs the SDK's api, so not.
function namedRef(fopts) {
  const explicit = firstNonEmpty(fopts?.instance)
  if (null != explicit) { return checkref(explicit) }

  const as = firstNonEmpty(fopts?.as)
  return null != as && -1 !== as.indexOf('$') ? checkref(as) : undefined
}

// Validate a ref against the joint grammar and return its CANONICAL
// spelling: a trailing `$` (empty tag) is never kept, so `stripe$` and
// `stripe` are one registry key rather than two.
function checkref(ref) {
  const cut = ref.indexOf('$')
  const name = -1 === cut ? ref : ref.substring(0, cut)
  const tag = -1 === cut ? '' : ref.substring(cut + 1)
  if (!checkInstanceName(name)) {
    throw new StationError('station_instance_api',
      'invalid instance name "' + name + '" in ref "' + ref + '": ' +
      NAME_RULE + ' (§6.1)')
  }
  if (!checkInstanceTag(tag)) {
    throw new StationError('station_instance_api',
      'invalid instance tag "' + tag + '" in ref "' + ref + '": ' +
      TAG_RULE + ' (§6.1)')
  }
  return '' === tag ? name : ref
}

function checkapi(api, ref) {
  if (refapi(ref) !== api) {
    throw new StationError('station_instance_api',
      'instance "' + ref + '" names api "' + refapi(ref) + '", but the SDK ' +
      'passed is api "' + api + '"; `as` is a tag, not a free name (§6.1)')
  }
  return ref
}

class Station {
  static ambient = null
  static ambientOpts = null

  // What each construction took out of the options it built, by the
  // closure its activation entry carries, until registration (§3.6).
  #pending = new WeakMap()

  // §6.2's second path, and the front door the docs name. Delegates to
  // the same process-global table the free function fills; there is one
  // registry, not two.
  static provide(api, factory) {
    provide(api, factory)
  }

  // Ambient instance (design §10.2): open() is the idempotent
  // process-wide singleton; a second open() with conflicting options is
  // an error; `new Station(opts)` stays isolated for tests and
  // multi-tenant hosts. open() is non-blocking - solo involves no
  // network, and the deferred proxy probe must never change that.
  static open(opts) {
    const key = JSON.stringify(opts || {})
    if (null != Station.ambient) {
      if (key !== Station.ambientOpts) {
        throw new StationError('station_open_conflict',
          'Station.open() was already called with different options')
      }
      return Station.ambient
    }
    Station.ambient = new Station(opts)
    Station.ambientOpts = key
    return Station.ambient
  }

  // The ambient instance, or null - never creates one. The generated
  // station feature binds through this when no explicit handle rides
  // its options (design §3.1: binding is never implicit; only open()
  // creates the ambient instance).
  static current() {
    return Station.ambient
  }

  // Test seam: drop the ambient instance.
  static reset() {
    Station.ambient = null
    Station.ambientOpts = null
  }

  constructor(opts) {
    this.opts = opts || {}

    const config = undefined !== this.opts.config
      ? this.opts.config
      : loadConfig(this.opts.folder)

    // §6.3: an in-code config is repo-scoped by construction - the
    // application wrote it. A file is repo-scoped unless it came from
    // ~/.voxgig/station.json.
    // Explicit wins, then an in-code config (the application wrote it,
    // so it is repo-scoped by construction), then where the file was
    // found. Inferring BEFORE reading the explicit option was a real
    // precedence bug: it made `repoScoped: false` unsettable for any
    // caller passing a config in code, which is every test of the rule.
    this.repoScoped = this.opts.repoScoped
      ?? (undefined !== this.opts.config
        ? true
        : 'user' !== configScope(this.opts.folder))
    this.root = loaderRoot(this.opts.folder)

    // Normalize, then validate (design §4.2). A malformed station.json
    // fails open() with EVERY error at once - an eighteen-instance
    // config must not die because the eighteenth has a typo'd package
    // name.
    //
    // resolveProfile then reads the RAW config, NOT the normalized one.
    // The normalized form is an input to validation and to nothing
    // else: block defaults synthesized before the profile merge would
    // let a one-key overlay overwrite the base's `active: false` and
    // silently re-enable a barred integration (§3.3, §4.2).
    if (null != config) {
      validateConfig(normalizeConfig(config))
    }

    // The raw config, kept for §8.7's provenance: the resolved profile
    // has already collapsed the levels that provenance has to name.
    this.raw = config ?? null
    this.profile = resolveProfile(config ?? null, selectProfile(this.opts.profile))
    this.broker = new SecretBroker(this.profile.providers)
    this.buffer = new EventBuffer()
    this.registry = new Map()
    // §6.1: `sdk(name)` caches; `create()` deliberately does not.
    this.clients = new Map()
    // An auto-assigned tag to the DECLARED instance it stands for
    // (§5.3). Kept beside the registry rather than inside it because the
    // mapping exists before construction, and `blockFor` needs it during
    // registration.
    this.aliasOf = new Map()
    // §7.4: the shared per-api descriptor cache - see describe().
    this.descriptorCache = new Map()
    this.closed = false
    this.waiting = new Set()

    const proxy = this.opts.proxy ?? 'auto'
    this.requireProxy = 'require' === proxy
    this.proxyMode = 'off' === proxy || 'require' === proxy ? proxy : 'auto'
    this.link = null
    this.warned = new Set()

    // The probe runs in the background (§2.1); absence degrades to solo
    // with a warning naming the cause (§14), and `require` fails each
    // operation instead.
    if ('off' !== proxy) {
      const required = this.requireProxy
      this.link = new ProxyLink(proxy, (cause) => {
        this.emit({
          t: Date.now(), kind: 'station',
          meta: {
            warn: required
              ? 'proxy not attached (' + cause + '); every operation fails station_no_proxy until it is'
              : 'proxy absent (' + cause + '); running solo',
          },
        })
      }, appName(this.root))
      this.buffer.tap((ev) => this.link?.queueEvent(ev, ev.plugin))
    }
  }

  // --- binding forms (design §3.1) ---

  // connect(SDK, opts): station constructs the SDK itself, activating
  // the adapter with §3.3 ordering. The activation entry plus the
  // extend-supplied instance ride the tolerance added to the generated
  // constructor (sdkgen §9.3 change).
  connect(SDK, opts) {
    return this.construct(SDK, opts)
  }

  // adopt(SDK, opts): the retrofit path - construction-time sugar, not
  // post-hoc attachment (§3.1). In js it is the same construction as
  // connect, which takes a resident credential out of the options.
  adopt(SDK, opts) {
    return this.construct(SDK, opts)
  }

  construct(SDK, opts) {
    if (this.closed) {
      throw new StationError('station_no_plugin', 'station is closed')
    }
    opts = opts || {}

    const names = {
      ...(null == opts.as ? {} : { as: opts.as }),
      ...(null == opts.instance ? {} : { instance: opts.instance }),
    }
    const ref = namedRef({ ...stationOf(opts.feature), ...names })
    const client = new SDK(this.assemble(ref, names, opts, true))
    if (null == ref) { this.warnUnapplied(client, opts) }
    return client
  }

  // §3.6: what a construction path hands the SDK's constructor. The
  // values it takes out wait for the registration that names them.
  assemble(ref, names, given, carry) {
    const merged = null == ref ? given : instanceOptions(this.blockFor(ref), given)
    const { as: _as, instance: _instance, ...sdkopts } = merged
    const auth = null == ref ? undefined : factoryFor(refapi(ref))?.descriptor?.auth
    const { options, calleropts, taken } = strip(auth, null != auth, sdkopts,
      null == ref ? '' : placeholderFor(ref))

    // The handle is the activation entry's closure, so it rides options
    // an app may serialise and names this construction alone.
    const handle = () => this
    this.#pending.set(handle, { taken, named: null != ref })

    return {
      ...options,
      // §6.1: `as` is a tag, resolved against the SDK's api in _register.
      feature: withStation(options.feature, { active: true, station: handle, calleropts, ...names }),
      // The carried adapter rides extend for SDKs generated WITHOUT the
      // station feature; when the generated class exists the constructor
      // uses it and skips the extend copy by name.
      ...(carry
        ? { extend: [...(options.extend || []), adapterFeature(handle, calleropts)] }
        : {}),
    }
  }

  // An unnamed connect learns its api from the SDK's config during
  // construction: too late for the block's options or base to reach the SDK.
  warnUnapplied(client, given) {
    const entry = this._boundEntry(client)
    const block = null == entry ? undefined : this.blockFor(entry.name)
    if (null == entry || null == block) { return }
    const declared = null != block.options && 'object' === typeof block.options
      ? Object.keys(block.options) : []
    const missed = [...declared, ...(null == block.base ? [] : ['base'])]
      .filter((k) => undefined === given[k])
    if (0 === missed.length) { return }
    this.emit({
      t: Date.now(), kind: 'station', plugin: entry.name, api: entry.api,
      meta: {
        warn: 'instance "' + entry.name + '" declares options [' +
          missed.sort().join(', ') + '] that reach the SDK only when the ' +
          'instance is named before construction; pass { instance: "' +
          entry.name + '" }',
      },
    })
  }

  // Inverted binding (design §3.1): build the plain options map a
  // generated constructor already accepts - the handle, the activation
  // entry, and the profile's per-plugin base (applied here, at
  // options-build time, so caller opts passed in `extra` still win).
  // §6.1: `options(instanceName?, extra?)`. The name is optional and
  // leading, so every existing `options({...})` call is unchanged - the
  // inverted binding is the static languages' path and they need to say
  // which instance they are building without a second method.
  options(a, b) {
    const named = 'string' === typeof a
    const given = (named ? b : a) || {}
    const names = {
      ...(null == given.as ? {} : { as: given.as }),
      ...(null == given.instance ? {} : { instance: given.instance }),
      ...(named ? { instance: a } : {}),
    }
    const ref = namedRef({ ...stationOf(given.feature), ...names })
    return this.assemble(ref, names, given, false)
  }

  // --- registration (design §3 item 1, called by the adapter) ---

  // The registry entry whose client IS this object, or null. Used by
  // featureBinding for idempotency: connect/adopt activate the station
  // entry AND ride the carried adapter on extend, so on an SDK whose
  // generated config carries a real station feature class the same
  // construction reaches featureBinding twice - the second arrival
  // must no-op, while a genuinely second client of the same SDK class
  // still fails _register's slug check (§10.2).
  _boundEntry(client) {
    for (const entry of this.registry.values()) {
      if (entry.client === client) { return entry }
    }
    return null
  }

  // The profile block that governs an instance - its own if the
  // profile declares it, otherwise its API'S.
  //
  // `resolveProfile` builds `profile.sdk` from the declared refs alone
  // ("an api block declares no instance, so the ref set comes from the
  // two `sdk` maps"), shallow-merging `profile.api[a]` into each. That
  // is right for a declared instance and leaves an IMPERATIVE one -
  // `connect(SDK, { as: 'test' })`, named but never written into
  // config - with no block at all. The api-level `secret`, `base` and
  // most seriously `policy.hosts` then did not reach it, so a profile
  // that denies egress everywhere denied nothing for a tagged client.
  //
  // ONE RULE, ONE PLACE: registration and the transport seam both ask
  // here, because they disagreeing is how the credential and the
  // allowlist came apart in the first place.
  blockFor(name) {
    return blockOf(this.profile, this.declaredRef(name))
  }

  // The DECLARED instance an assigned tag stands for, or the name
  // itself. `create('stripe$prod')` registers under `stripe$1`, and
  // every question about that client's configuration - its secret, its
  // base, its egress policy - is a question about `stripe$prod`.
  declaredRef(name) {
    return this.aliasOf.get(name) ?? name
  }

  _register(client, config, options, _calleropts, fopts) {
    const { descriptor, warnings } = this.describe(config, options.feature)
    const api = descriptor.slug

    // §7.5: station knows the instance name before construction begins
    // and passes it through the feature options. A bare connect(SDK)
    // with no name falls back to the descriptor slug, which is today's
    // behaviour and why the single-instance case is unchanged.
    const name = instanceRef(api, fopts)

    // §7.1: the check moves to the instance key. Two clients of one api
    // is the NORMAL case now; two bindings of one instance is still the
    // error it was.
    if (this.registry.has(name)) {
      throw new StationError('station_bound_twice',
        'instance "' + name + '" is already registered; binding one client ' +
        'twice is an error (§10.2)')
    }

    const profilePlugin = this.blockFor(name)
    // Secret name precedence: the feature option (in-code, design §9
    // config.options.secret) replaces the profile's names whole, and a
    // position neither names takes the INSTANCE-derived default.
    //
    // §5.1: `secretnameDefault` takes the instance name, not the slug.
    // For an untagged instance the two are the same string, so the
    // single-instance case is unchanged to the byte - `voxgig-solardemo`
    // still derives `voxgig_solardemo.apikey` and still reads
    // VOXGIG_SOLARDEMO_APIKEY. `stripe$test` derives
    // `stripe_test.apikey`, because each instance IS a separate
    // credentialed use of the API.
    //
    // The descriptor's own `auth.secretname` stays the API-level
    // default and is NOT used here (§7.4): one descriptor is shared by
    // every instance of an api and cannot hold two instance-derived
    // names, so whichever instance built the cached copy would report
    // the other's secret metadata wrongly. This is the authority; that
    // field is documentation.
    // ...and the DEFAULT takes the declared name too, not the assigned
    // tag: `stripe$1` created from `stripe$test` derives
    // `stripe_test.apikey`, so every per-request client of one instance
    // shares one broker cache entry (§5.3).
    const auth = descriptor.auth
    const rung = rungOf(auth, switchedOff(options), profilePlugin?.resolve)
    const declared = this.declaredRef(name)
    const option = secretOption(declared, fopts?.secret)
    const secretnames = 'none' === rung ? [] : auth.credential.map((_c, i) =>
      secretnameOf(declared, i, profilePlugin?.secret, option))

    const binding = {
      plugin: name,
      instance: api,
      // §7.2: two live instances of one api MUST have distinct
      // placeholders or the injection seam cannot tell which credential
      // a header wants.
      placeholder: 'none' === rung ? undefined : placeholderFor(name),
      secretname: secretnames[0],
      rung,
    }

    this.registry.set(name, {
      name, api, descriptor, rung, client, warnings,
      secretname: secretnames[0], secretnames,
      place: placeOf(auth, options, rung),
    })
    this.link?.bind(name, descriptor, declared)

    for (const w of warnings) {
      this.emit({
        t: Date.now(), kind: 'station', plugin: name, api,
        meta: { warn: w },
      })
    }
    this.settleCredentials(name, api, auth, options, rung, fopts)
    this.emit({
      t: Date.now(), kind: 'construct', plugin: name, api,
      meta: { name: descriptor.name, version: descriptor.version, rung },
    })

    return { binding, profilePlugin }
  }

  // §7.4: THE DESCRIPTOR IS SHARED, because it describes the api rather
  // than any use of it. `normalizeDescriptor` runs once per api and
  // every instance of that api holds a reference to the same object -
  // at 26 instances over 20 apis that is 20 normalizations, not 26, and
  // the canonical serialization the proxy dedupes registrations by is
  // computed once per api too.
  //
  // Normalized with NO per-instance features, so the shared value holds
  // only API-stable metadata - which is what factory.js already does at
  // provide time. Per-instance activation is `featuresOf(name)`'s
  // answer, and always was; a cache keyed by slug but built from the
  // first instance's feature map would make descriptorOf()
  // construction-order-dependent.
  describe(config, _feature) {
    const slug = String(config?.main?.slug ?? '')
    if ('' !== slug) {
      const hit = this.descriptorCache.get(slug)
      if (null != hit) { return hit }
    }
    const out = normalizeDescriptor(config, undefined)
    this.descriptorCache.set(out.descriptor.slug, out)
    return out
  }

  _hoist(name, value, index = 0) {
    this.broker.hoist(name, value, index)
  }

  // What construction took out, now that the instance is known, and what
  // the SDK's options still hold: one warning for each (§3.6).
  settleCredentials(name, api, auth, options, rung, fopts) {
    const pending = 'function' === typeof fopts?.station ? this.#pending.get(fopts.station) : undefined
    const placeholder = placeholderFor(name)
    const { hoisted, dropped, kept } = classify(auth, pending?.taken ?? {}, options, placeholder, rung)
    const ids = credentialOptions(auth)
    const warn = (text) =>
      this.emit({ t: Date.now(), kind: 'station', plugin: name, api, meta: { warn: text } })

    const took = Object.keys(hoisted)
    for (const option of took) { this.broker.hoist(name, hoisted[option], ids.indexOf(option)) }
    if (0 < took.length) {
      warn('a resident credential [' + took.join(', ') + '] was hoisted out of the SDK\'s ' +
        'options into the broker, for instance "' + name + '", which places it on each ' +
        'request; prefer configuring the secret name and letting sekreto resolve it')
    }

    for (const option of kept) { this.broker.hold(String(optionValue(options, option))) }
    // The SDK sends a Basic pair it keeps as one value, which neither half matches.
    if ('basic' === auth.kind && kept.includes(ids[0])) {
      this.broker.hold(basicComposite(String(optionValue(options, ids[0])),
        kept.includes(ids[1]) ? String(optionValue(options, ids[1])) : ''))
    }
    const found = []
    if (0 < kept.length) {
      found.push('the SDK\'s options [' + kept.join(', ') + '] hold a credential station did not ' +
        'put there, which the SDK places itself and station holds only to scrub' +
        ('hmac' === auth.kind ? ', since station does not hold an hmac key' : ''))
    }
    if (0 < dropped.length) {
      found.push('construction took [' + dropped.join(', ') + '] out of the SDK\'s options, ' +
        'and instance "' + name + '" does not use them')
    }
    if (0 === found.length) { return }
    const fix = null == pending
      ? '; construct the SDK through station to have it hold the credential'
      : pending.named ? '' : '; pass { instance: "' + name + '" } to name the instance before construction'
    warn(found.join('; ') + fix)
  }

  // §16: an entity operation the allowlist does not admit, refused before its request.
  _refused(name, opctx) {
    const policy = this.blockFor(name)?.policy?.allow
    const op = opOf(opctx)
    if (null == policy || null == op?.entity) { return null }
    const code = allowCheck(policy, op, null)
    if ('ok' === code) { return null }
    const err = allowRefusal(code, name, op, null)
    this.emitErr(name, opctx, err)
    return err
  }

  // A Basic credential is placed as one value, its second empty where no
  // store has it (§5.3).
  async credentialOf(name, entry) {
    const first = await this.broker.value(name, entry.secretnames[0], 0)
    if ('basic' !== entry.descriptor.auth.kind) { return first }
    let second = ''
    if (null != entry.secretnames[1]) {
      try {
        second = await this.broker.value(name, entry.secretnames[1], 1)
      }
      catch (e) {
        if ('station_secret_no_value' !== e?.code) { throw e }
      }
    }
    const composite = basicComposite(first, second)
    this.broker.hold(composite)
    return composite
  }

  // A request whose SDK placed its own credential needs no value (§3.6).
  carries(placeholder, url, def) {
    return holds(url, def?.headers, placeholder) ||
      ('string' === typeof def?.url && holds(def.url, null, placeholder))
  }

  // §5.3: the placeholder where the SDK placed no credential, in the copy.
  filled(name, entry, url, def) {
    if (null == entry || 'none' === entry.rung || false === entry.place) { return { url, def } }
    const defurl = 'string' === typeof def?.url ? def.url : undefined
    const out = fill(entry.place, placeholderFor(name), url, defurl, def?.headers)
    return {
      url: out.url,
      def: { ...def, headers: out.headers, ...(undefined === defurl ? {} : { url: out.defurl }) },
    }
  }

  // --- the transport middleware (design §3.3, §5.3) ---

  async _transport(name, inner, fctx, fullurl, fetchdef) {
    settle(fctx.station$)
    const link = this.link
    const entry = this.registry.get(name)
    const rung = entry?.rung ?? 'none'
    const live = 'live' === fctx.client._mode
    const profilePlugin = this.blockFor(name)

    // §16: the allowlist, in every mode, before every other check.
    const policy = profilePlugin?.policy?.allow
    if (null != policy) {
      const op = opOf(fctx)
      const method = String(fetchdef?.method || 'GET')
      const code = allowCheck(policy, op, method)
      if ('ok' !== code) {
        const err = allowRefusal(code, name, op, method)
        this.emitErr(name, fctx, err)
        return err
      }
    }

    // Fail-closed means traffic (§2.1): under `require` every operation
    // waits, bounded, for attachment - the operation path, never the
    // constructor.
    if (this.requireProxy && 'raise' in await this.routed(rung, live)) {
      return this.noProxyRequire(name, fctx)
    }

    // Policy mode (design §16): `block` is the kill switch and refuses
    // live egress with its own code. `record`/`replay`/`mock` need a
    // proxy that serves them, so each fails `station_no_proxy` here.
    // Only LIVE traffic is gated, like the hosts policy.
    const mode = profilePlugin?.policy?.mode ?? 'live'
    if ('live' !== mode && live) {
      const err = 'block' === mode
        ? new StationError('station_blocked',
          'egress denied: plugin "' + name + '" is policy mode "block", ' +
          'the kill switch (§16)')
        : new StationError('station_no_proxy',
          'policy mode "' + mode + '" for plugin "' + name + '" needs ' +
          (null != link && link.isAttached()
            ? 'a proxy that serves it, and the attached one does not'
            : 'an attached proxy, and none is attached'))
      this.emitErr(name, fctx, err)
      return err
    }

    // Egress policy (design §16), solo half: the hosts allowlist is
    // enforced at the seam every request crosses. When a policy is
    // present, redirects come back manual - a 3xx is a response like
    // any other, so a Location off the allowlist cannot pull an
    // automatic credentialed follow-up to an unapproved host (§8.2's
    // rule, applied at the library seam).
    const hosts = profilePlugin?.policy?.hosts
    if (null != hosts && live) {
      let hostname = ''
      try { hostname = new URL(fullurl).hostname } catch (_e) { }
      if (!hosts.includes(hostname)) {
        const err = new StationError('station_host_allow',
          'egress to "' + hostname + '" denied by the hosts policy of ' +
          'plugin "' + name + '"')
        this.emitErr(name, fctx, err)
        return err
      }
    }

    let senddef = fetchdef
    if (null != hosts && live) {
      senddef = { ...senddef, redirect: 'manual' }
    }

    const next = await this.routed(rung, live)
    if ('raise' in next) {
      return this.requireProxy ? this.noProxyRequire(name, fctx) : this.noProxyR2(name, fctx)
    }
    if ('forward' === next.then && null != link) {
      return this.viaProxy(link, name, entry, inner, fctx, fullurl, senddef)
    }
    return this.direct(name, entry, inner, fctx, fullurl, senddef)
  }

  // A lost proxy is probed again first (station-attach.md §6), and an
  // operation that must wait for the probe waits once.
  async routed(rung, live) {
    const link = this.link
    link?.poke()
    const first = route(this.proxyMode, null == link ? 'off' : link.linkState(), rung, live)
    if (null == link || !('then' in first) || 'wait' !== first.then) { return first }
    await link.attached(ATTACH_WAIT)
    return route(this.proxyMode, link.linkState(true), rung, live)
  }

  noProxyRequire(name, fctx) {
    const err = new StationError('station_no_proxy',
      'proxy: "require" is set and no proxy is attached' + this.causeOf())
    this.emitErr(name, fctx, err)
    return err
  }

  // §14: an R2 instance never falls back to the library's own chain.
  noProxyR2(name, fctx) {
    const err = new StationError('station_no_proxy',
      'instance "' + name + '" resolves its secret through the proxy ' +
      '(resolve: proxy), and no proxy is attached' + this.causeOf())
    this.emitErr(name, fctx, err)
    return err
  }

  causeOf() {
    return null == this.link || '' === this.link.cause ? '' : ' (' + this.link.cause + ')'
  }

  async direct(name, entry, inner, fctx, fullurl, senddef) {
    const live = 'live' === fctx.client._mode
    if (live && 'R2' === entry?.rung) { return this.noProxyR2(name, fctx) }
    const placeholder = placeholderFor(name)
    const filled = this.filled(name, entry, fullurl, senddef)
    let sendurl = filled.url
    senddef = filled.def
    let placed = false

    // Injection: at the last boundary, below every recording feature,
    // and never into mock transports (§3.3) - in test/mock modes the
    // placeholder rides through untouched, so real credentials never
    // enter in-memory mock stores. Copy-on-inject: the object graph
    // reachable from ctx/spec/ctrl keeps what the SDK put there (§5.3).
    if (live && null != entry && 'R1' === entry.rung &&
      this.carries(placeholder, sendurl, senddef)) {
      // §7.4: the effective names, resolved once at registration and
      // stored on the entry. `descriptor.auth.secretname` is the
      // API-level default, shared by every instance of an api, so it
      // cannot stand in for a tagged instance's own name.
      let value
      try {
        value = await this.credentialOf(name, entry)
      }
      catch (e) {
        this.emitErr(name, fctx, e)
        return e instanceof Error ? e : new Error(String(e))
      }

      const sent = substitute(sendurl, senddef.headers, placeholder, value)
      const defurl = senddef.url
      senddef = { ...senddef, headers: sent.headers }
      if ('string' === typeof defurl) {
        senddef.url = substitute(defurl, null, placeholder, value).url
      }
      placed = sent.url !== sendurl || senddef.url !== defurl
      sendurl = sent.url
    }

    const corr = fctx.station$?.corr
    const started = Date.now()

    let res
    try {
      res = await inner(fctx, sendurl, senddef)
    }
    catch (e) {
      this.emitHttp(name, corr, fullurl, senddef, 0, started, 0)
      this.emitErr(name, fctx, e)
      throw this.scrubbed(e, placed)
    }

    if (res instanceof Error) {
      this.emitHttp(name, corr, fullurl, senddef, 0, started, 0)
      this.emitErr(name, fctx, res)
      return this.scrubbed(res, placed)
    }

    return this.responded(name, fctx, fullurl, senddef, res, res?.status || 0, started)
  }

  // Without a Content-Length the body is counted as the SDK reads it, and
  // the event waits for its end, the operation's next request or end, or close().
  responded(name, fctx, fullurl, senddef, res, status, started) {
    const corr = fctx?.station$?.corr
    const at = Date.now()
    const declared = res?.headers?.get?.('content-length')
    const body = null == declared && res instanceof Response ? res.body : null
    if (null == body) {
      this.emitHttp(name, corr, fullurl, senddef, status, started, parseInt(declared, 10) || 0, at)
      return res
    }
    let open = true
    const send = (bytes) => {
      if (open) {
        open = false
        this.waiting.delete(flush)
        this.emitHttp(name, corr, fullurl, senddef, status, started, bytes, at)
      }
    }
    const counted = countedBody(body, send)
    const flush = () => send(counted.read())
    this.waiting.add(flush)
    const st = fctx?.station$
    if (null != st) { (st.pending = st.pending || []).push(flush) }
    return new Response(counted.stream, { status: res.status, statusText: res.statusText, headers: res.headers })
  }

  // The envelope (design §8.2, station-attach.md §4). A gap the wire cannot
  // carry goes direct with a warning, or refuses where that would leak.
  async viaProxy(link, name, entry, inner, fctx, fullurl, senddef) {
    const rung = entry?.rung ?? 'none'
    const r2 = 'R2' === rung
    const filled = this.filled(name, entry, fullurl, senddef)
    fullurl = filled.url
    senddef = filled.def

    const sideways = (why) => {
      if ('raise' in aside(this.proxyMode, rung)) {
        const err = new StationError('station_no_proxy', why)
        this.emitErr(name, fctx, err)
        return err
      }
      this.warnOnce(name, why + '; it goes directly instead')
      return this.direct(name, entry, inner, fctx, fullurl, senddef)
    }

    let session = await link.session(name)
    if (null == session) {
      return sideways('instance "' + name + '" is not registered with the proxy' + this.causeOf())
    }

    let value = ''
    if ('R1' === rung && this.carries(placeholderFor(name), fullurl, senddef)) {
      try {
        value = await this.credentialOf(name, entry)
      }
      catch (e) {
        this.emitErr(name, fctx, e)
        return e instanceof Error ? e : new Error(String(e))
      }
    }
    // Fetch reads a Blob when it sends, taking its type; the envelope needs the bytes now.
    let body = senddef.body
    let implicit = implicitType(body)
    if (body instanceof Blob) {
      implicit = '' === body.type ? null : body.type
      body = new Uint8Array(await body.arrayBuffer())
    }

    const corr = fctx.station$?.corr
    const started = Date.now()

    // A grant comes only with a registration, so an approval given since
    // the last one shows up only on the next.
    if (r2 && null == session.binding.grant) {
      session = await link.renew(name) ?? session
    }

    for (let attempt = 0; ; attempt++) {
      if (r2 && link.ageing(session)) { session = await link.renew(name) ?? session }

      // What a forward can carry is the binding's to say, and a renewal may change it.
      const carries = session.binding.carries
      const put = placed(rung, fullurl, { ...(senddef.headers || {}) }, placeholderFor(name), value, carries)
      if ('gap' in put) {
        return sideways('the credential of "' + name + '" goes in the URL, where the proxy ' +
          (r2 ? 'cannot place it' : 'would capture it') + ' (station-attach.md §7)')
      }
      let headers = put.headers
      if (null != implicit && !Object.keys(headers).some((h) => 'content-type' === h.toLowerCase())) {
        headers = { ...headers, 'content-type': implicit }
      }
      const env = envelopeOf(fullurl, senddef.method, headers, body, carries)
      if (null == env) {
        return sideways('the request body of "' + name + '" is ' +
          (carried(carries, 'body') ? 'neither text nor bytes' : 'not text') +
          ', which the proxy cannot carry (station-attach.md §7)')
      }
      const secret = 0 < put.redact.length || null != put.credential

      if (r2 && null == session.binding.grant) {
        const err = new StationError('station_no_proxy',
          'the proxy holds no grant for "' + name + '": it reports state "' +
          session.binding.state + '" and resolve "' + (session.binding.resolve ?? 'library') +
          '"' + ('pending' === session.binding.state
            ? '; approve it with `voxgig-station approve ' + name + '`'
            : ''))
        this.emitErr(name, fctx, err)
        return err
      }

      const out = await link.forward(session, corr, env, {
        grant: r2 ? session.binding.grant : undefined,
        redact: put.redact, credential: put.credential, signal: senddef.signal,
      })

      if ('response' in out) {
        return this.responded(name, fctx, fullurl, senddef, out.response, out.status, started)
      }
      // Cancelled as a direct send would be, and the link stays as it is.
      if ('aborted' in out) {
        this.emitHttp(name, corr, fullurl, senddef, 0, started, 0)
        this.emitErr(name, fctx, out.aborted)
        throw out.aborted
      }

      let next = after(this.proxyMode, rung, attempt, out)
      if ('then' in next && 'renew' === next.then) {
        const fresh = await link.renew(name)
        if (null != fresh) {
          session = fresh
          continue
        }
        next = after(this.proxyMode, rung, attempt + 1, out)
      }
      if ('detach' in next) {
        link.lose('lost' in out ? 'lost: ' + out.message : 'refused: ' + out.refused)
      }
      if ('then' in next && 'direct' === next.then) {
        return this.direct(name, entry, inner, fctx, fullurl, senddef)
      }

      if ('lost' in out) {
        this.emitHttp(name, corr, fullurl, senddef, 0, started, 0)
        if ('raise' in next) {
          const err = new StationError('station_no_proxy',
            'the proxy was lost during the operation (' + out.message + ')')
          this.emitErr(name, fctx, err)
          return err
        }
        const err = new Error('proxy lost during the operation: ' + out.message)
        this.emitErr(name, fctx, err)
        throw this.scrubbed(err, secret)
      }

      const message = this.redact(out.message)
      if (!('raise' in next)) {
        this.emitHttp(name, corr, fullurl, senddef, 0, started, 0)
        const err = new Error(message)
        this.emitErr(name, fctx, err)
        throw err
      }
      const err = new StationError(next.raise,
        'detach' in next
          ? 'the proxy refused the operation (' + out.refused + ': ' + message + ')'
          : next.raise === out.refused
            ? message
            : 'the proxy refused a request this library built: ' + message)
      this.emitErr(name, fctx, err)
      return err
    }
  }

  warnOnce(name, warn) {
    if (this.warned.has(name + '\u0000' + warn)) { return }
    this.warned.add(name + '\u0000' + warn)
    this.emit({ t: Date.now(), kind: 'station', plugin: name, api: refapi(name), meta: { warn } })
  }

  // A transport error, or any cause behind it, may quote the placed URL.
  scrubbed(err, placed) {
    if (!placed) { return err }
    if ('string' === typeof err) { return this.redact(err) }
    if (null == err || 'object' !== typeof err || this.scrubChain(err)) { return err }
    const copy = new Error(this.redact(String(readField(err, 'message') ?? err)))
    const code = readField(err, 'code')
    if (null != code) { copy.code = 'string' === typeof code ? this.redact(code) : code }
    return copy
  }

  // A link that cannot be scrubbed is cut off; false when the head cannot be.
  scrubChain(err) {
    const seen = new Set()
    let parent = null
    let link = err
    while (null != link && 'object' === typeof link && !seen.has(link)) {
      seen.add(link)
      if (!this.scrubLink(link)) {
        return null != parent && Reflect.deleteProperty(parent, 'cause') &&
          undefined === readField(parent, 'cause')
      }
      parent = link
      link = readField(link, 'cause')
    }
    return true
  }

  // Own string fields first; a getter may build the message from others.
  scrubLink(link) {
    for (const key of Reflect.ownKeys(link)) {
      const text = readField(link, key)
      if ('string' !== typeof text) { continue }
      const clean = this.redact(text)
      if (clean !== text && !(Reflect.set(link, key, clean) && clean === readField(link, key))) {
        return false
      }
    }
    const message = readField(link, 'message')
    return 'string' !== typeof message || message === this.redact(message)
  }

  emitHttp(slug, corr, fullurl, fetchdef, status, started, bytes, at = Date.now()) {
    let host = '', path = ''
    try {
      const u = new URL(fullurl)
      host = u.host
      path = u.pathname
    } catch (_e) { path = withoutUserinfo(fullurl) }
    this.emit({
      t: started, kind: 'http', plugin: slug, api: refapi(slug), corr,
      http: {
        method: fetchdef?.method || 'GET', host, path, status,
        durationMs: at - started, bytes,
      },
    })
  }

  emitErr(name, fctx, err) {
    this.emit({
      // §7.3's grouping contract: `plugin` is the INSTANCE and `api` is
      // what groups its siblings. Construction events carried both and
      // the runtime ones did not, so a consumer could group `construct`
      // by api and then get no api for every request, error and hoist
      // from the same client - the grouping working exactly until it
      // was used.
      t: Date.now(), kind: 'error', plugin: name, api: refapi(name),
      corr: fctx?.station$?.corr,
      err: {
        code: err?.code,
        // The scrub keeps an upstream echo of a credential out of the
        // event stream (§7 as revised: exact-value, no length floor).
        message: this.redact(String(err?.message || err)),
      },
    })
  }

  // Op events from the hook bridge (design §3 item 3).
  // PrePoint opens the operation; its first terminal stage alone emits (§6).
  _opEvent(name, ctx, outcome) {
    const st = ctx.station$
    if (null == st || st.closed) { return }
    st.closed = true
    settle(st)
    this.emit({
      t: Date.now(), kind: 'op', plugin: name, api: refapi(name), corr: st.corr,
      // ctx.op is the SDK's resolved Operation: name + entity, in the
      // descriptor's lowercase spelling.
      op: {
        entity: String(ctx.op?.entity ?? ctx.entity?.name ?? ''),
        op: String(ctx.op?.name ?? ''),
        outcome,
        durationMs: null != st.start ? Date.now() - st.start : 0,
      },
    })
  }

  // --- the query/observe surface (design §3.2, §6) ---

  // One entry per LIVE INSTANCE (§6.1), and exhaustive: auto-tagged
  // entries are not collapsed here, because inspection, health
  // reporting and cleanup all need to enumerate the clients `create()`
  // produced, which is exactly when you most want them. Truncation is a
  // presentation decision and belongs to `status()`.
  plugins() {
    return Array.from(this.registry.values()).map((e) => ({
      name: e.name,
      api: e.api,
      // Retained: it is the api, which is what `slug` always meant here,
      // and dropping it would break every consumer for no gain while
      // the two are equal for untagged instances.
      slug: e.api,
      descriptor: e.descriptor,
      rung: e.rung,
      secretname: e.secretname,
      warnings: e.warnings.slice(),
    }))
  }

  // --- the declarative front door (design §6) ---

  // The instance, constructed on first call and CACHED: same name ->
  // same object. That caching is what makes "get it where you need it"
  // a real instruction - call it in a request handler, in a worker, in
  // a test, and the first call pays construction while the rest are a
  // map lookup.
  //
  // SYNCHRONOUS (§6.3), which is what bounds the loader to CommonJS.
  sdk(name) {
    const cached = this.clients.get(name)
    if (null != cached) { return cached }
    const client = this.build(name, undefined)
    this.clients.set(name, client)
    return client
  }

  // An UNCACHED client from the same resolved config plus overrides,
  // for the case that genuinely wants a distinct one - a per-request
  // credential scope, a test double. Deliberately the longer name.
  //
  // It registers under an AUTO-ASSIGNED TAG, because §7.5 registers
  // every constructed adapter under its instance name and
  // `station_bound_twice` fires on a second binding of one name: a
  // second `create('stripe')` would otherwise throw, which is exactly
  // the per-request case this exists for. The tag is the lowest unused
  // positive integer, so an auto-tagged instance is an ORDINARY
  // instance rather than a parallel identity scheme - `plugins()`, the
  // placeholder, the event stream and `station_bound_twice` all keep
  // working on one identity model.
  //
  // The SECRET NAME does not follow the assigned tag: it resolves from
  // the DECLARED instance the tag was assigned under, so every client
  // of one instance shares one broker cache entry rather than
  // re-resolving per request (§5.3).
  create(name, overrides) {
    return this.build(name, this.autotag(name), overrides)
  }

  // The lowest positive integer tag not already taken, by a LIVE
  // instance or a DECLARED one.
  //
  // The registry alone was not enough: a profile may declare
  // `stripe$1`, and until something constructs it `registry.has` says
  // false - so `create('stripe$prod')` took that identity for a client
  // built from the `stripe$prod` block. `instances()` then reported the
  // declared `stripe$1` as live with the wrong client, and a later
  // `sdk('stripe$1')` failed `station_bound_twice` against a binding
  // that was never its own. Declaration reserves the name whether or
  // not it has been built.
  autotag(name) {
    const api = refapi(name)
    for (let n = 1; ; n++) {
      const ref = api + '$' + n
      if (!this.registry.has(ref) && null == this.profile.sdk[ref]) {
        return ref
      }
    }
  }

  build(name, as, overrides) {
    if (this.closed) {
      throw new StationError('station_no_plugin', 'station is closed')
    }

    const block = this.profile.sdk[name]
    if (null == block) {
      throw new StationError('station_no_instance',
        'no declared instance "' + name + '"; declared: [' +
        Object.keys(this.profile.sdk).sort().join(', ') + ']')
    }
    if (false === block.active) {
      throw new StationError('station_instance_inactive',
        'instance "' + name + '" is declared with `active: false`, which ' +
        'bars it from running while keeping it visible in instances()')
    }

    const api = refapi(name)
    const entry = this.resolveFactory(api, block)

    // §8.5 VALIDATES HERE, not only in `check()`. The schema arrives
    // with the factory, so the moment a factory is resolved is the
    // first moment validation is possible - and running it in `check()`
    // alone left two gaps: production `sdk()` silently ignored an
    // unknown option like `retry.retires`, and `check()` itself missed
    // the case where the factory is discovered by the LOADER (its
    // pre-check sees no registered factory, then `sdk()` loads and
    // constructs unvalidated). One call here closes both, because every
    // path to a constructor comes through this line. It checks the call's
    // own features too, as they reach the constructor beside the rest.
    const { station: own, ...extra } = featuremap((overrides || {}).feature)
    const merged = mergefeatures([this.featuresOf(name).merged, extra])
    const faults = checkfeatures(merged, entry.descriptor)
    if (0 < faults.length) {
      throw new StationError(faults[0].code,
        faults.map((f) => f.message).join('; '))
    }

    // §8.4: compose the merged features into the ORDERED ARRAY FORM and
    // hand it to the constructor. A map would not carry the order: the
    // generated makeOptions sorts one by name. Per-call features are the
    // last source of the §8.3 merge (§3.3 step 9), so the resolver orders
    // them with the rest.
    //
    // Station's own entry is composed AFTER the user merge and always
    // wins (§8.4), which is why `station` is dropped here and added by
    // `options()`: a config file that can switch off the component
    // reading it is not a surface, it is a trap. `feature.station` is
    // already `station_feature_reserved` at validation, so this is the
    // second half of one rule rather than a second rule. A caller's own
    // per-call entry rides through to `options()`, as on `connect()`.
    const ordered = resolveorder({ ...merged, station: { active: true } })
    checkpin(ordered)
    const feature = composefeatures(ordered.filter((o) => 'station' !== o.name))
    if (null != own && 'object' === typeof own) { feature.push({ ...own, name: 'station' }) }

    const opts = { ...instanceOptions(block, overrides), feature }

    // §5.3, and `create`'s own doc comment: "the SECRET NAME does not
    // follow the assigned tag: it resolves from the DECLARED instance
    // the tag was assigned under."
    //
    // THE ALIAS IS RECORDED, NOT THE FIELDS. Carrying the declared
    // `secret` through the feature options and stopping there left
    // `policy`, `base` and everything else behind, so an auto-tagged
    // client silently lost its declared instance's HOSTS ALLOWLIST and
    // fell back to the wider api-level one. Carrying configuration a
    // field at a time is how that happens; recording what the tag
    // STANDS FOR is one rule that every lookup already goes through.
    //
    // Only when the tag was ASSIGNED - a caller naming its own is
    // naming an instance, not aliasing one.
    if (null != as && as !== name) { this.aliasOf.set(as, name) }

    // The carried adapter rides extend, as on `connect`, for an SDK
    // generated before the station feature (§3.1), and the instance name
    // reaches the adapter as on the imperative path (§7.5).
    const names = { instance: as ?? name }
    const ref = namedRef({ ...stationOf(feature), ...names })
    return entry.construct(this.assemble(ref, names, opts, true))
  }

  // §6.2's three paths, in order of preference: self-registration,
  // `Station.provide`, then the loader.
  resolveFactory(api, block) {
    const direct = factoryFor(api)
    if (null != direct) { return direct }

    const pkg = this.loaderPackage(api, block)
    if (null != pkg) {
      loadSync(api, pkg, block.export, this.root)
      const loaded = factoryFor(api)
      if (null != loaded) { return loaded }
    }

    throw new StationError('station_no_factory',
      'no factory for api "' + api + '"; either link a generated package ' +
      'that self-registers, call Station.provide("' + api + '", ...), or ' +
      'set `api.' + api + '.package` so the loader can import it')
  }

  // `package` is honoured only from repo-scoped config (§6.3), and a
  // user-level one is IGNORED WITH A WARNING rather than imported - it
  // names code to load and sits outside the repo's review boundary.
  loaderPackage(api, block) {
    const pkg = block.package
    if (null == pkg || '' === pkg) { return undefined }
    if (false === this.opts.load) { return undefined }

    if (!this.repoScoped) {
      this.emit({
        t: Date.now(), kind: 'station', plugin: api, api,
        meta: {
          warn: 'ignoring `package` for api "' + api + '": it came from a ' +
            'user-level station.json, which is outside the repo\'s review ' +
            'boundary; everything else in that config still applies',
        },
      })
      return undefined
    }
    return pkg
  }

  // ts/js only: preload ESM packages into the factory table, after
  // which `sdk()` is synchronous again for everything (§6.3). One
  // `await` at startup rather than one per call site.
  async load() {
    if (false === this.opts.load) { return }
    for (const name of Object.keys(this.profile.sdk).sort()) {
      const block = this.profile.sdk[name]
      if (false === block.active) { continue }
      const api = refapi(name)
      if (null != factoryFor(api)) { continue }
      const pkg = this.loaderPackage(api, block)
      if (null == pkg) { continue }
      await loadAsync(api, pkg, block.export, this.root)
    }
  }

  // The merged, ordered feature set for one instance, WITH
  // PROVENANCE (§8.7): which config level set each value.
  //
  // Provenance is the half that makes a fleet view usable rather than
  // merely correct - at 26 instances "why is retry off here" is the
  // question, and a merged map alone cannot answer it.
  featuresOf(name) {
    const ref = this.declaredRef(name)
    const api = refapi(ref)
    const profiles = this.raw?.profiles || {}
    const base = profiles['default'] || {}
    const overlay = 'default' === this.profile.name
      ? {} : (profiles[this.profile.name] || {})

    const LEVELS = [
      'default.feature', 'default.api', 'default.sdk',
      this.profile.name + '.feature',
      this.profile.name + '.api',
      this.profile.name + '.sdk',
    ]
    const sources = featuresources(base, overlay, api, ref)

    // Last writer per (feature, key) wins, and the level that wrote it
    // is what `from` records.
    const from = {}
    sources.forEach((src, i) => {
      if (null == src || 'object' !== typeof src) { return }
      for (const fname of Object.keys(src)) {
        const entry = src[fname]
        if (null == entry || 'object' !== typeof entry) { continue }
        from[fname] = from[fname] || {}
        for (const k of Object.keys(entry)) { from[fname][k] = LEVELS[i] }
      }
    })

    let merged = mergefeatures(sources)

    // Policy budget (design §16): rps/concurrency ceilings ride "the
    // SDK `ratelimit` feature, configured by station". Composed HERE,
    // into the merged map every consumer reads, rather than patched in
    // at construction alone - so `build()` orders it with the ordinary
    // constraint-and-band rules (ordering and the station pin hold),
    // `check()`'s §8.5 pass validates it against the SDK's own
    // declaration (a budget on an SDK with no ratelimit feature is
    // `station_feature_unknown`, not a setting that quietly did
    // nothing), and the §8.7 fleet view answers "is ratelimit on?"
    // truthfully, with `policy.budget` as the provenance level.
    //
    // `rps` maps to the token bucket's refill `rate` (per second -
    // the same unit); `concurrency` to its capacity `burst`, the
    // number of requests that can be in flight from a full bucket.
    // POLICY WINS over a `feature.ratelimit` config entry on the keys
    // it sets - it is enforcement, not a default - and other tuning
    // keys survive beside it.
    const budget = this.blockFor(name)?.policy?.budget
    if (null != budget && 'object' === typeof budget && !Array.isArray(budget)) {
      const prior = merged.ratelimit
      const entry = {
        ...(null != prior && 'object' === typeof prior ? prior : {}),
        active: true,
      }
      from.ratelimit = from.ratelimit || {}
      from.ratelimit.active = 'policy.budget'
      if (null != budget.rps) {
        entry.rate = budget.rps
        from.ratelimit.rate = 'policy.budget'
      }
      if (null != budget.concurrency) {
        entry.burst = budget.concurrency
        from.ratelimit.burst = 'policy.budget'
      }
      merged = { ...merged, ratelimit: entry }
    }

    // THE IMPLICIT STATION ENTRY, added for ORDERING ONLY. `station` is
    // never in `merged` - `feature.station` is reserved and rejected at
    // validation (§8.4) - so without it `checkpin` finds no station row
    // and is a permanent no-op: a constraint like
    // `retry.order.after: 'station'` would be treated as vacuous rather
    // than rejected, and the reported order would omit the one feature
    // whose position is supposedly pinned.
    //
    // Added here rather than into `merged`, which stays the user's own
    // merge result. `build` already filters `station` out of the map it
    // hands the constructor, because §8.4 composes station's entry
    // after the user merge and always wins.
    const ordered = resolveorder({ ...merged, station: { active: true } })
    checkpin(ordered)
    return { ordered: ordered.map((o) => o.name), merged, from }
  }

  // The fleet feature view: instance x feature, effective options, and
  // which config level set each (§8.7).
  features(filter) {
    // §8.7's documented shape is an OBJECT, and only the object form
    // can express the question the view exists for: `{feature: 'debug'}`
    // - "is debug on anywhere?", the one that is twenty greps today.
    // The string form is kept as shorthand for "this instance or this
    // api", because it is what the tests and the imperative path
    // already use and it costs one line.
    const f = 'string' === typeof filter
      ? { instance: filter, api: filter, loose: true }
      : { ...(filter || {}), loose: false }

    const rows = this.instances()
      .filter((r) => {
        if (f.loose) {
          return null == f.instance || r.name === f.instance || r.api === f.api
        }
        if (null != f.instance && r.name !== f.instance && r.api !== f.instance) {
          return false
        }
        return null == f.api || r.api === f.api
      })
      .map((r) => ({ instance: r.name, api: r.api, ...this.featuresOf(r.name) }))

    // `feature` filters the ROWS, not the instances: an instance that
    // does not carry the named feature is not part of the answer, and
    // the rows that remain are narrowed to it so the view answers
    // "where is debug on, and with what" rather than "here is
    // everything, go and look".
    const want = filter?.feature
    if (null == want) { return rows }
    return rows
      .filter((row) => null != row.merged[want])
      .map((row) => ({
        instance: row.instance,
        api: row.api,
        ordered: row.ordered.filter((n) => n === want),
        merged: { [want]: row.merged[want] },
        from: { [want]: row.from[want] || {} },
      }))
  }

  // Eagerly resolve and construct every ACTIVE instance - for CI
  // (§6.6). The point is to turn availability errors, which are
  // deliberately deferred to first use, into one failure at a moment
  // somebody is watching.
  check() {
    const ok = []
    const failed = []
    for (const row of this.instances()) {
      if (!row.active) { continue }
      try {
        // §8.5 runs FIRST and needs no construction: the schema arrives
        // with the factory, not with a live client, so a feature typo
        // is a CI failure rather than a setting that quietly did
        // nothing in production.
        const entry = factoryFor(row.api)
        if (null != entry) {
          const faults = checkfeatures(
            this.featuresOf(row.name).merged, entry.descriptor)
          if (0 < faults.length) {
            failed.push({
              name: row.name, code: faults[0].code,
              message: faults.map((f) => f.message).join('; '),
            })
            continue
          }
        }
        this.sdk(row.name); ok.push(row.name)
      }
      catch (e) {
        failed.push({
          name: row.name, code: e?.code, message: String(e?.message || e),
        })
      }
    }
    return { ok, failed }
  }

  // Batch-resolve secrets for ACTIVE instances (§5.5).
  //
  // With no argument it warms the active ones only, because reaching
  // for a credential belonging to a disabled integration is the wrong
  // default. `warm(names)` warms exactly what it is given, inactive
  // included, because an explicit name is an explicit request.
  async warm(names) {
    const wanted = null != names
      ? names
      : this.instances().filter((r) => r.active).map((r) => r.name)

    // CONCURRENT, not serial. Awaiting inside the loop makes `warm`
    // cost the SUM of every provider round-trip, which defeats the one
    // thing the method exists for: resolving the fleet in a batch at
    // startup rather than paying per first-request. sekreto exposes no
    // batch `get`, so concurrency is the available shape.
    //
    // Names are deduped first: the broker's resolution cache is keyed
    // by SECRET NAME (§5.3), so several instances sharing one api-level
    // `secret` should cost one round-trip - and firing them together
    // would race past the cache and make several.
    const plan = []
    const warmed = []
    const missed = []
    for (const name of wanted) {
      // THE REGISTRY IS THE AUTHORITY: a registered instance already
      // carries the resolved name, in-code `secret` feature option
      // included (§9). A NAME NOBODY DECLARED OR REGISTERED IS A MISS,
      // not a lookup - a wider fallback would let a typo like
      // `stripe$prodd` derive a secret name and call the provider, so a
      // nonexistent instance could be reported `warmed` off a shared
      // api-level credential. Registered OR declared, and nothing else.
      const entry = this.registry.get(name)
      if (null == entry && null == this.profile.sdk[name]) {
        missed.push(name)
        continue
      }
      // R2 runs no chain here: warm means the proxy holds a grant for it.
      if ('R2' === entry?.rung || 'proxy' === this.blockFor(name)?.resolve) {
        const link = this.link
        const s = null != link && null != entry && await link.attached(ATTACH_WAIT)
          ? await link.session(name)
          : null
        ;(null != s?.binding.grant ? warmed : missed).push(name)
        continue
      }
      // A hoisted credential answers for its own instance alone, so it
      // stays out of the lookup a secret name shares.
      if (this.broker.hoisted(name)) {
        warmed.push(name)
        continue
      }
      const secretname = entry?.secretname ??
        secretnameOf(this.declaredRef(name), 0, this.blockFor(name)?.secret)
      plan.push({ name, secretname })
    }

    // One resolution per distinct secret name, awaited together; the
    // per-instance results are mapped back afterwards so the reported
    // shape is unchanged.
    const bysecret = new Map()
    for (const p of plan) {
      const at = bysecret.get(p.secretname)
      if (null == at) { bysecret.set(p.secretname, [p.name]) }
      else { at.push(p.name) }
    }

    const results = await Promise.all(
      Array.from(bysecret.entries()).map(async ([secretname, snames]) => {
        try {
          await this.broker.value(snames[0], secretname)
          return { names: snames, ok: true }
        }
        catch (_e) { return { names: snames, ok: false } }
      }))

    for (const r of results) {
      for (const n of r.names) { (r.ok ? warmed : missed).push(n) }
    }
    warmed.sort()
    missed.sort()
    return { warmed, missed }
  }

  // Every DECLARED instance (§6.1) - a different question from
  // `plugins()`, and the answers differ routinely: a lazily-started
  // instance is `active: true` and not yet live.
  instances() {
    const sdk = this.profile.sdk
    return Object.keys(sdk).sort().map((name) => {
      const entry = this.registry.get(name)
      return {
        name,
        api: refapi(name),
        // `active: false` means BARRED FROM RUNNING - a declaration that
        // stays in the file and here while being refused a client.
        active: false !== sdk[name].active,
        live: null != entry,
        rung: entry?.rung ?? 'none',
        block: sdk[name],
      }
    })
  }

  // §7.4: accepts an INSTANCE name and returns its api's descriptor -
  // one object shared by every instance of that api.
  descriptorOf(slug) {
    const entry = this.registry.get(slug)
    if (null == entry) {
      throw new StationError('station_no_plugin', 'unknown plugin "' + slug +
        '"; known: [' + Array.from(this.registry.keys()).join(', ') + ']')
    }
    return entry.descriptor
  }

  canonicalDescriptor(slug) {
    return canonicalSerialize(this.descriptorOf(slug))
  }

  events() {
    return this.buffer.events()
  }

  tap(fn) {
    return this.buffer.tap(fn)
  }

  status() {
    return {
      mode: null != this.link && this.link.isAttached() ? 'attached' : 'solo',
      profile: this.profile.name,
      // §7.1: the registry is keyed by INSTANCE, so a status page that
      // projects only `slug` shows two indistinguishable rows for
      // `stripe$test` and `stripe$live` and omits the names it is keyed
      // by - an operator cannot tell which one is unhealthy. `slug`
      // stays for compatibility; `name` and `api` are what answer the
      // question.
      plugins: this.plugins().map((p) => ({
        name: p.name, api: p.api, slug: p.slug, rung: p.rung,
      })),
      events: this.buffer.status(),
      ...(null == this.link ? {} : { proxy: this.link.status() }),
    }
  }

  redact(text) {
    return this.broker.scrub(text)
  }

  refreshSecrets() {
    this.broker.refresh()
  }

  // Solo work happens at once; the promise covers ending the proxy sessions.
  close() {
    if (this.closed) { return Promise.resolve() }
    for (const flush of Array.from(this.waiting)) { flush() }
    for (const warn of this.unused()) {
      this.emit({ t: Date.now(), kind: 'station', meta: { warn } })
    }
    this.closed = true
    if (Station.ambient === this) {
      Station.reset()
    }
    return null == this.link ? Promise.resolve() : this.link.close()
  }

  // Validation cannot see these: a declared instance nothing built, and an
  // api block whose free-form key no instance shares.
  unused() {
    const out = []
    const built = new Set()
    const apis = new Set()
    for (const name of this.registry.keys()) {
      built.add(this.declaredRef(name))
      apis.add(refapi(name))
    }
    for (const ref of Object.keys(this.profile.sdk).sort()) {
      apis.add(refapi(ref))
      if (!built.has(ref) && false !== this.profile.sdk[ref].active) {
        out.push('declared instance "' + ref + '" was never built')
      }
    }
    for (const slug of Object.keys(this.profile.api).sort()) {
      if (!apis.has(slug)) {
        out.push('api block "' + slug + '" is referenced by no instance')
      }
    }
    return out
  }

  emit(ev) {
    this.buffer.emit(ev)
  }
}

// The events of responses an operation has not read to the end.
function settle(st) {
  for (const flush of st?.pending?.splice(0) ?? []) { flush() }
}

// The body as the SDK reads it, counted; `end` hears the count at its end,
// error or cancellation. Nothing is read ahead of the reader.
function countedBody(body, end) {
  const reader = body.getReader()
  let bytes = 0
  const stream = new ReadableStream({
    async pull(ctl) {
      try {
        const next = await reader.read()
        if (next.done) {
          end(bytes)
          ctl.close()
          return
        }
        bytes += next.value.byteLength
        ctl.enqueue(next.value)
      }
      catch (e) {
        end(bytes)
        ctl.error(e)
      }
    },
    cancel(reason) {
      end(bytes)
      return reader.cancel(reason)
    },
  }, { highWaterMark: 0 })
  return { stream, read: () => bytes }
}

// Fetch infers these from the body; an envelope carries headers only.
function implicitType(body) {
  if ('string' === typeof body) { return 'text/plain;charset=UTF-8' }
  if (body instanceof URLSearchParams) { return 'application/x-www-form-urlencoded;charset=UTF-8' }
  return null
}

// A getter may throw, and a field that cannot be read is not printed either.
function readField(obj, key) {
  try { return obj[key] } catch (_e) { return undefined }
}

// A URL that does not parse is reported whole, and its userinfo is a value
// the broker never held, so no scrub can find it there.
function withoutUserinfo(text) {
  const head = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^/?#]*/.exec(text)
  const at = null == head ? -1 : head[0].lastIndexOf('@')
  if (-1 === at) { return text }
  return text.slice(0, text.indexOf('://') + 3) + text.slice(at + 1)
}

function stationOf(feature) {
  if (!Array.isArray(feature)) { return feature?.station || {} }
  const { name: _name, ...own } = feature.find((f) => 'station' === f?.name) || {}
  return own
}

// An array is init order as given, so station takes its pinned place itself.
function withStation(feature, own) {
  if (!Array.isArray(feature)) {
    return { ...(feature || {}), station: { ...stationOf(feature), ...own } }
  }
  const rest = feature.filter((f) => 'station' !== f?.name)
  const at = rest.findIndex((f) => 'test' === f?.name) + 1
  rest.splice(at, 0, { name: 'station', ...stationOf(feature), ...own })
  return rest
}

function firstNonEmpty(...vals) {
  for (const v of vals) {
    if (null != v && '' !== v) { return v }
  }
  return undefined
}

module.exports = {
  Station,
  checkInstanceName,
  checkInstanceTag,
  instanceRef,
  namedRef,
}
