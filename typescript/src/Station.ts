
import { adapterFeature } from './adapter'
import { allowCheck, allowRefusal, opOf } from './allow'
import {
  ATTACH_WAIT, ProxyLink, Route, after, appName, aside, carried, envelopeOf, placed, route,
} from './attach'
import { StationError, StationErrorCode } from './error'
import { EventBuffer } from './events'
import { BOUND_POINT, FEATURE_POINT, makeextensions } from './extension'
import type { BoundSdk, Definition, ExtensionRow, Extensions, SdkInfo } from './extension'
import {
  classify, credentialOptions, optionValue, placeOf, rungOf, strip, switchedOff,
} from './construct'
import {
  canonicalSerialize, normalizeDescriptor, secretOption, secretnameOf,
} from './descriptor'
import {
  blockOf, configScope, instanceOptions, loadConfig, refapi, resolveProfile,
  selectProfile, ResolvedProfile,
} from './profile'
import { FactoryEntry, factoryFor, provide } from './factory'
import { loadAsync, loadSync, loaderRoot } from './loader'
import {
  checkfeatures, checkpin, composefeatures, featuremap, featuresources, mergefeatures,
  resolveorder,
} from './feature'
import { normalizeConfig, validateConfig } from './shape'
import { SecretBroker, basicComposite, fill, holds, placeholderFor, substitute } from './secrets'
import { NAME_RULE, TAG_RULE, checkInstanceName, checkInstanceTag } from './ref'
import {
  Binding, Descriptor, PluginEntry, PolicyStatus, ResolvedInstance, SdkBlock, SecretStatus,
  StationEvent, StationOptions,
} from './types'

// The station library core (design D1): fully functional in-process with
// no other component running. With a proxy (D2) attached, operations go
// through it as envelopes (attach.ts); without one, `auto` degrades to
// solo with a warning and `require` fails on the operation path (§2.1/§14).

export { checkInstanceName, checkInstanceTag }

export function instanceRef(api: string, fopts?: any): string {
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

  return checkref(-1 === as.indexOf('$') ? api + '$' + as : checkapi(api, as))
}

/** The ref a caller names before construction: an explicit instance, or
 * an `as` that is a full ref. A bare tag needs the SDK's api, so not. */
export function namedRef(fopts?: any): string | undefined {
  const explicit = firstNonEmpty(fopts?.instance)
  if (null != explicit) { return checkref(explicit) }

  const as = firstNonEmpty(fopts?.as)
  return null != as && -1 !== as.indexOf('$') ? checkref(as) : undefined
}

/** Validate a ref against the joint grammar and return its CANONICAL
 * spelling: a trailing `$` (empty tag) is never kept, so `stripe$` and
 * `stripe` are one registry key rather than two. */
function checkref(ref: string): string {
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

function checkapi(api: string, ref: string): string {
  if (refapi(ref) !== api) {
    throw new StationError('station_instance_api',
      'instance "' + ref + '" names api "' + refapi(ref) + '", but the SDK ' +
      'passed is api "' + api + '"; `as` is a tag, not a free name (§6.1)')
  }
  return ref
}

export class Station {
  private static ambient: Station | null = null
  private static ambientOpts: string | null = null

  static provide(api: string, factory: any): void {
    provide(api, factory)
  }

  private opts: StationOptions
  private profile: ResolvedProfile
  private broker: SecretBroker
  private buffer: EventBuffer
  private registry = new Map<string, PluginEntry>()
  private clients = new Map<string, any>()
  // The raw config, kept for §8.7's provenance: the resolved profile
  // has already collapsed the levels that provenance has to name.
  private raw: any = null
  private repoScoped = true
  private root: string
  private requireProxy: boolean
  private proxyMode: 'off' | 'auto' | 'require'
  private link: ProxyLink | null = null
  /** An auto-assigned tag to the DECLARED instance it stands for
   * (§5.3). Kept beside the registry rather than inside it because the
   * mapping exists before construction, and `blockFor` needs it during
   * registration. */
  private aliasOf = new Map<string, string>()

  private closed = false
  private waiting = new Set<() => void>()
  private ext: Extensions | null = null
  // What each construction took out of the options it built, by the
  // closure its activation entry carries, until registration (§3.6).
  #pending = new WeakMap<object, { taken: Record<string, unknown>, named: boolean }>()

  // Ambient instance (design §10.2): open() is the idempotent
  // process-wide singleton; a second open() with conflicting options is
  // an error; `new Station(opts)` stays isolated for tests and
  // multi-tenant hosts. open() is non-blocking - solo involves no
  // network, and the deferred proxy probe must never change that.
  static open(opts?: StationOptions): Station {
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
  static current(): Station | null {
    return Station.ambient
  }

  static reset(): void {
    Station.ambient = null
    Station.ambientOpts = null
  }

  constructor(opts?: StationOptions) {
    this.opts = opts || {}

    const config = undefined !== this.opts.config
      ? this.opts.config
      : loadConfig(this.opts.folder)

    this.repoScoped = this.opts.repoScoped
      ?? (undefined !== this.opts.config
        ? true
        : 'user' !== configScope(this.opts.folder))
    this.root = loaderRoot(this.opts.folder)

    if (null != config) {
      validateConfig(normalizeConfig(config))
    }

    this.raw = config ?? null
    this.profile = resolveProfile(config ?? null, selectProfile(this.opts.profile))
    this.broker = new SecretBroker(this.profile.providers)
    this.buffer = new EventBuffer()

    const proxy = this.opts.proxy ?? 'auto'
    this.requireProxy = 'require' === proxy
    this.proxyMode = 'off' === proxy || 'require' === proxy ? proxy : 'auto'

    // The probe runs in the background (§2.1); absence degrades to solo
    // with a warning naming the cause (§14), and `require` fails each
    // operation instead.
    if ('off' !== proxy) {
      const require = this.requireProxy
      this.link = new ProxyLink(proxy, (cause) => {
        this.emit({
          t: Date.now(), kind: 'station',
          meta: {
            warn: require
              ? 'proxy not attached (' + cause + '); every operation fails station_no_proxy until it is'
              : 'proxy absent (' + cause + '); running solo',
          },
        })
      }, appName(this.root))
      this.buffer.tap((ev) => this.link?.queueEvent(ev, ev.plugin))
    }
  }


  // connect(SDK, opts): station constructs the SDK itself, activating
  // the adapter with §3.3 ordering. The activation entry plus the
  // extend-supplied instance ride the tolerance added to the generated
  // constructor (sdkgen §9.3 change).
  connect(SDK: any, opts?: any): any {
    return this.construct(SDK, opts)
  }

  // adopt(SDK, opts): the retrofit path - construction-time sugar, not
  // post-hoc attachment (§3.1). In ts it is the same construction as
  // connect, which takes a resident credential out of the options.
  adopt(SDK: any, opts?: any): any {
    return this.construct(SDK, opts)
  }

  private construct(SDK: any, opts?: any): any {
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
  private assemble(ref: string | undefined, names: any, given: any, carry: boolean): any {
    const merged = null == ref ? given : instanceOptions(this.blockFor(ref), given)
    const { as: _as, instance: _instance, ...sdkopts } = merged
    const info = this.sdkinfo(ref)
    const auth = info.descriptor?.auth
    const { options, calleropts, taken } = strip(auth, null != auth, sdkopts,
      null == ref ? '' : placeholderFor(ref))

    // The handle is the activation entry's closure, so it rides options
    // an app may serialise and names this construction alone.
    const handle = () => this
    this.#pending.set(handle, { taken, named: null != ref })

    return {
      ...options,
      // §6.1: `as` is a tag, resolved against the SDK's api in _register.
      feature: withStation(this.extended(options.feature, info),
        { active: true, station: handle, calleropts, ...names }),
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
  private warnUnapplied(client: any, given: any): void {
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

  options(a?: any, b?: any): any {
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

  // The caller's features, as the extensions amend them. They never see
  // the rest of the options, which can hold a key, nor station's entry.
  private extended(feature: any, info: SdkInfo): any {
    if (null === this.ext) { return feature }
    try {
      return this.ext.feature(feature, info)
    }
    catch (err: any) {
      this.extensionfailed(FEATURE_POINT, info, err)
      return feature
    }
  }

  private sdkinfo(ref?: string): SdkInfo {
    if (null == ref) { return {} }
    const api = refapi(ref)
    return { name: ref, api, descriptor: factoryFor(api)?.descriptor }
  }

  private tellbound(sdk: BoundSdk): void {
    if (null === this.ext) { return }
    let errs: unknown[]
    try { errs = this.ext.bound(sdk) }
    catch (err) { errs = [err] }
    for (const err of errs) { this.extensionfailed(BOUND_POINT, sdk, err) }
  }

  private extensionfailed(point: string, info: SdkInfo, err: any): void {
    this.emit({
      t: Date.now(), kind: 'station', plugin: info.name, api: info.api,
      meta: { warn: 'an extension failed at ' + point + ': ' + String(err?.message ?? err) },
    })
  }


  _boundEntry(client: any): PluginEntry | null {
    for (const entry of this.registry.values()) {
      if (entry.client === client) { return entry }
    }
    return null
  }

  private blockFor(name: string): SdkBlock | undefined {
    return blockOf(this.profile, this.declaredRef(name))
  }

  private declaredRef(name: string): string {
    return this.aliasOf.get(name) ?? name
  }

  _register(client: any, config: any, options: any, _calleropts: any,
    fopts?: any):
    { binding: Binding, profilePlugin?: SdkBlock } {

    const { descriptor, warnings } = this.describe(config, options.feature)
    const api = descriptor.slug

    // §7.5: station knows the instance name before construction begins
    // and passes it through the feature options. A bare connect(SDK)
    // with no name falls back to the descriptor slug, which is today's
    // behaviour and why the single-instance case is unchanged.
    const name = instanceRef(api, fopts)

    if (this.registry.has(name)) {
      throw new StationError('station_bound_twice',
        'instance "' + name + '" is already registered; binding one client ' +
        'twice is an error (§10.2)')
    }

    const profilePlugin = this.blockFor(name)
    const auth = descriptor.auth
    const rung = rungOf(auth, switchedOff(options), profilePlugin?.resolve)
    const declared = this.declaredRef(name)
    const option = secretOption(declared, fopts?.secret)
    const secretnames = 'none' === rung ? [] : auth.credential.map((_c: unknown, i: number) =>
      secretnameOf(declared, i, profilePlugin?.secret, option))
    const placeholder = placeholderFor(name)

    const binding: Binding = {
      plugin: name,
      instance: api,
      placeholder: 'none' === rung ? undefined : placeholder,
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
    this.tellbound({ name, api, descriptor, client })

    return { binding, profilePlugin }
  }

  private descriptorCache = new Map<string, { descriptor: any, warnings: string[] }>()

  private describe(config: any, _feature: any):
    { descriptor: any, warnings: string[] } {
    const slug = String(config?.main?.slug ?? '')
    if ('' !== slug) {
      const hit = this.descriptorCache.get(slug)
      if (null != hit) { return hit }
    }
    const out = normalizeDescriptor(config, undefined)
    this.descriptorCache.set(out.descriptor.slug, out)
    return out
  }

  _hoist(name: string, value: string, index = 0): void {
    this.broker.hoist(name, value, index)
  }

  // What construction took out, now that the instance is known, and what
  // the SDK's options still hold: one warning for each (§3.6).
  private settleCredentials(name: string, api: string, auth: Descriptor['auth'], options: any,
    rung: 'none' | 'R1' | 'R2', fopts: any): void {
    const pending = 'function' === typeof fopts?.station ? this.#pending.get(fopts.station) : undefined
    const placeholder = placeholderFor(name)
    const { hoisted, dropped, kept } = classify(auth, pending?.taken ?? {}, options, placeholder, rung)
    const ids = credentialOptions(auth)
    const warn = (text: string) =>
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
    const found: string[] = []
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
  _refused(name: string, opctx: any): StationError | null {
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
  private async credentialOf(name: string, entry: PluginEntry): Promise<string> {
    const first = await this.broker.value(name, entry.secretnames[0], 0)
    if ('basic' !== entry.descriptor.auth.kind) { return first }
    let second = ''
    if (null != entry.secretnames[1]) {
      try {
        second = await this.broker.value(name, entry.secretnames[1], 1)
      }
      catch (e: any) {
        if ('station_secret_no_value' !== e?.code) { throw e }
      }
    }
    const composite = basicComposite(first, second)
    this.broker.hold(composite)
    return composite
  }

  // A request whose SDK placed its own credential needs no value (§3.6).
  private carries(placeholder: string, url: string, def: any): boolean {
    return holds(url, def?.headers, placeholder) ||
      ('string' === typeof def?.url && holds(def.url, null, placeholder))
  }

  // §5.3: the placeholder where the SDK placed no credential, in the copy.
  private filled(name: string, entry: PluginEntry | undefined, url: string, def: any):
    { url: string, def: any } {
    if (null == entry || 'none' === entry.rung || false === entry.place) { return { url, def } }
    const defurl = 'string' === typeof def?.url ? def.url : undefined
    const out = fill(entry.place, placeholderFor(name), url, defurl, def?.headers)
    return {
      url: out.url,
      def: { ...def, headers: out.headers, ...(undefined === defurl ? {} : { url: out.defurl }) },
    }
  }


  async _transport(name: string, inner: any, fctx: any, fullurl: string,
    fetchdef: any): Promise<any> {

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
  private async routed(rung: string, live: boolean): Promise<Route> {
    const link = this.link
    link?.poke()
    const first = route(this.proxyMode, null == link ? 'off' : link.linkState(), rung, live)
    if (null == link || !('then' in first) || 'wait' !== first.then) { return first }
    await link.attached(ATTACH_WAIT)
    return route(this.proxyMode, link.linkState(true), rung, live)
  }

  private noProxyRequire(name: string, fctx: any): any {
    const err = new StationError('station_no_proxy',
      'proxy: "require" is set and no proxy is attached' + this.causeOf())
    this.emitErr(name, fctx, err)
    return err
  }

  // §14: an R2 instance never falls back to the library's own chain.
  private noProxyR2(name: string, fctx: any): any {
    const err = new StationError('station_no_proxy',
      'instance "' + name + '" resolves its secret through the proxy ' +
      '(resolve: proxy), and no proxy is attached' + this.causeOf())
    this.emitErr(name, fctx, err)
    return err
  }

  private causeOf(): string {
    return null == this.link || '' === this.link.cause ? '' : ' (' + this.link.cause + ')'
  }

  private async direct(name: string, entry: PluginEntry | undefined, inner: any,
    fctx: any, fullurl: string, senddef: any): Promise<any> {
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
      let value: string
      try {
        value = await this.credentialOf(name, entry)
      }
      catch (e: any) {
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

    let res: any
    try {
      res = await inner(fctx, sendurl, senddef)
    }
    catch (e: any) {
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
  private responded(name: string, fctx: any, fullurl: string, senddef: any,
    res: any, status: number, started: number): any {
    const corr = fctx?.station$?.corr
    const at = Date.now()
    const declared = res?.headers?.get?.('content-length')
    const body = null == declared && res instanceof Response ? res.body : null
    if (null == body) {
      this.emitHttp(name, corr, fullurl, senddef, status, started, parseInt(declared, 10) || 0, at)
      return res
    }
    let open = true
    const send = (bytes: number) => {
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
  private async viaProxy(link: ProxyLink, name: string, entry: PluginEntry | undefined,
    inner: any, fctx: any, fullurl: string, senddef: any): Promise<any> {
    const rung = entry?.rung ?? 'none'
    const r2 = 'R2' === rung
    const filled = this.filled(name, entry, fullurl, senddef)
    fullurl = filled.url
    senddef = filled.def

    const sideways = (why: string): any => {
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
        value = await this.credentialOf(name, entry!)
      }
      catch (e: any) {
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
      const err = new StationError(next.raise as StationErrorCode,
        'detach' in next
          ? 'the proxy refused the operation (' + out.refused + ': ' + message + ')'
          : next.raise === out.refused
            ? message
            : 'the proxy refused a request this library built: ' + message)
      this.emitErr(name, fctx, err)
      return err
    }
  }

  private warned = new Set<string>()

  private warnOnce(name: string, warn: string): void {
    if (this.warned.has(name + '\u0000' + warn)) { return }
    this.warned.add(name + '\u0000' + warn)
    this.emit({ t: Date.now(), kind: 'station', plugin: name, api: refapi(name), meta: { warn } })
  }

  // A transport error, or any cause behind it, may quote the placed URL.
  private scrubbed(err: any, placed: boolean): any {
    if (!placed) { return err }
    if ('string' === typeof err) { return this.redact(err) }
    if (null == err || 'object' !== typeof err || this.scrubChain(err)) { return err }
    const copy: any = new Error(this.redact(String(readField(err, 'message') ?? err)))
    const code = readField(err, 'code')
    if (null != code) { copy.code = 'string' === typeof code ? this.redact(code) : code }
    return copy
  }

  // A link that cannot be scrubbed is cut off; false when the head cannot be.
  private scrubChain(err: any): boolean {
    const seen = new Set<any>()
    let parent: any = null
    let link: any = err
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
  private scrubLink(link: any): boolean {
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

  private emitHttp(slug: string, corr: string | undefined, fullurl: string,
    fetchdef: any, status: number, started: number, bytes: number, at = Date.now()): void {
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

  private emitErr(name: string, fctx: any, err: any): void {
    this.emit({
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

  // PrePoint opens the operation; its first terminal stage alone emits (§6).
  _opEvent(name: string, ctx: any, outcome: string): void {
    const st = ctx.station$
    if (null == st || st.closed) { return }
    st.closed = true
    settle(st)
    this.emit({
      t: Date.now(), kind: 'op', plugin: name, api: refapi(name), corr: st.corr,
      op: {
        entity: String(ctx.op?.entity ?? ctx.entity?.name ?? ''),
        op: String(ctx.op?.name ?? ''),
        outcome,
        durationMs: null != st.start ? Date.now() - st.start : 0,
      },
    })
  }


  // One entry per LIVE INSTANCE (§6.1), and exhaustive: auto-tagged
  // entries are not collapsed here, because inspection, health
  // reporting and cleanup all need to enumerate the clients `create()`
  // produced, which is exactly when you most want them. Truncation is a
  // presentation decision and belongs to `status()`.
  plugins(): {
    name: string, api: string, slug: string, descriptor: any,
    rung: string, secretname?: string, warnings: string[]
  }[] {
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


  sdk(name: string): any {
    const cached = this.clients.get(name)
    if (null != cached) { return cached }
    const client = this.build(name, undefined)
    this.clients.set(name, client)
    return client
  }

  create(name: string, overrides?: any): any {
    return this.build(name, this.autotag(name), overrides)
  }

  private autotag(name: string): string {
    const api = refapi(name)
    for (let n = 1; ; n++) {
      const ref = api + '$' + n
      if (!this.registry.has(ref) && null == this.profile.sdk[ref]) {
        return ref
      }
    }
  }

  private build(name: string, as?: string, overrides?: any): any {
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

    // §3.3 step 9: per-call features are the last source of the §8.3 merge.
    const { station: own, ...extra } = featuremap((overrides || {}).feature)
    const merged = mergefeatures([this.featuresOf(name).merged, extra])
    const faults = checkfeatures(merged, entry.descriptor)
    if (0 < faults.length) {
      throw new StationError(faults[0].code as any,
        faults.map((f) => f.message).join('; '))
    }

    const ordered = resolveorder({ ...merged, station: { active: true } })
    checkpin(ordered)
    const feature = composefeatures(ordered.filter((o) => 'station' !== o.name))
    if (null != own && 'object' === typeof own) { feature.push({ ...own, name: 'station' }) }

    const opts = { ...instanceOptions(block, overrides), feature }

    if (null != as && as !== name) { this.aliasOf.set(as, name) }

    // The instance name reaches the adapter as on the imperative path (§7.5).
    const names = { instance: as ?? name }
    const ref = namedRef({ ...stationOf(feature), ...names })
    return entry.construct(this.assemble(ref, names, opts, true))
  }

  private resolveFactory(api: string, block: SdkBlock): FactoryEntry {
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

  private loaderPackage(api: string, block: SdkBlock): string | undefined {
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

  /** ts/js only: preload ESM packages into the factory table, after
   * which `sdk()` is synchronous again for everything (§6.3). One
   * `await` at startup rather than one per call site. */
  async load(): Promise<void> {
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

  featuresOf(name: string): {
    ordered: string[]
    merged: { [k: string]: any }
    from: { [k: string]: { [k: string]: string } }
  } {
    const ref = this.declaredRef(name)
    const api = refapi(ref)
    const profiles = (this.raw?.profiles || {}) as any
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

    const from: { [k: string]: { [k: string]: string } } = {}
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

    const budget = this.blockFor(name)?.policy?.budget
    if (null != budget && 'object' === typeof budget && !Array.isArray(budget)) {
      const prior = merged.ratelimit
      const entry: any = {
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

    const ordered = resolveorder({ ...merged, station: { active: true } })
    checkpin(ordered)
    return { ordered: ordered.map((o) => o.name), merged, from }
  }

  /** The fleet feature view: instance x feature, effective options, and
   * which config level set each (§8.7). */
  features(filter?: string | { instance?: string, api?: string, feature?: string }): any[] {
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
    const want = (filter as any)?.feature
    if (null == want) { return rows }
    return rows
      .filter((row: any) => null != row.merged[want])
      .map((row: any) => ({
        instance: row.instance,
        api: row.api,
        ordered: row.ordered.filter((n: string) => n === want),
        merged: { [want]: row.merged[want] },
        from: { [want]: row.from[want] || {} },
      }))
  }

  check(): { ok: string[], failed: { name: string, code?: string, message: string }[] } {
    const ok: string[] = []
    const failed: { name: string, code?: string, message: string }[] = []
    for (const row of this.instances()) {
      if (!row.active) { continue }
      try {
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
      catch (e: any) {
        failed.push({
          name: row.name, code: e?.code, message: String(e?.message || e),
        })
      }
    }
    return { ok, failed }
  }

  async warm(names?: string[]): Promise<{ warmed: string[], missed: string[] }> {
    const wanted = null != names
      ? names
      : this.instances().filter((r) => r.active).map((r) => r.name)

    const plan: { name: string, secretname: string }[] = []
    const warmed: string[] = []
    const missed: string[] = []
    for (const name of wanted) {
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
    const bysecret = new Map<string, string[]>()
    for (const p of plan) {
      const at = bysecret.get(p.secretname)
      if (null == at) { bysecret.set(p.secretname, [p.name]) }
      else { at.push(p.name) }
    }

    const results = await Promise.all(
      Array.from(bysecret.entries()).map(async ([secretname, names]) => {
        try {
          await this.broker.value(names[0], secretname)
          return { names, ok: true }
        }
        catch (_e) { return { names, ok: false } }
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
  instances(): ResolvedInstance[] {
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
  descriptorOf(slug: string): any {
    const entry = this.registry.get(slug)
    if (null == entry) {
      throw new StationError('station_no_plugin', 'unknown plugin "' + slug +
        '"; known: [' + Array.from(this.registry.keys()).join(', ') + ']')
    }
    return entry.descriptor
  }

  canonicalDescriptor(slug: string): string {
    return canonicalSerialize(this.descriptorOf(slug))
  }

  events(): StationEvent[] {
    return this.buffer.events()
  }

  tap(fn: (ev: StationEvent) => void): () => void {
    return this.buffer.tap(fn)
  }

  /** Load an extension, a voxgig/plugin definition, and take it live. It
   * reads this Station as `inst.host().exports('station/station')`. */
  use(definition: Definition, options?: { [key: string]: any }): this {
    if (this.closed) {
      throw new StationError('station_no_plugin', 'station is closed')
    }
    if (null === this.ext) { this.ext = makeextensions(this) }
    this.ext.use(definition, options)
    return this
  }

  extensions(): ExtensionRow[] {
    return null === this.ext ? [] : this.ext.list()
  }

  /** An extension's export, as `<name>/<key>`. */
  extension(spec: string): any {
    return null === this.ext ? undefined : this.ext.exports(spec)
  }

  status(): any {
    return {
      mode: null != this.link && this.link.isAttached() ? 'attached' : 'solo',
      profile: this.profile.name,
      plugins: this.plugins().map((p) => ({
        name: p.name, api: p.api, slug: p.slug, rung: p.rung,
      })),
      events: this.buffer.status(),
      ...(null == this.link ? {} : { proxy: this.link.status() }),
    }
  }

  redact(text: string): string {
    return this.broker.scrub(text)
  }

  /** Each bound plugin's gates as solo mode applies them (design §7,
   * `station_policy`): an unset mode is `live`, and unset hosts allow any. */
  policies(): PolicyStatus[] {
    return this.plugins().map((p) => {
      const block: SdkBlock = this.blockFor(p.name) || {}
      const policy = block.policy || {}
      return {
        plugin: p.name,
        api: p.api,
        mode: policy.mode ?? 'live',
        hosts: null == policy.hosts ? null : policy.hosts.slice(),
        ...(null == policy.allow ? {} : { allow: { ...policy.allow } }),
        ...(null == policy.budget ? {} : { budget: { ...policy.budget } }),
        resolve: block.resolve ?? 'library',
        ...(null == block.capture ? {} : { capture: block.capture }),
        agentWrite: true === block.agent?.write,
      }
    })
  }

  /** Which store answers each bound plugin's secret (design §7,
   * `station_secrets`). It asks the stores whether they have the name, and
   * never reads a value. */
  async secrets(): Promise<SecretStatus[]> {
    const chain = this.broker.sources()
    const out: SecretStatus[] = []
    for (const p of this.plugins()) {
      const row: SecretStatus = {
        plugin: p.name, placement: 'library (R1): this process resolves the secret',
        chain, resolution: '',
      }
      out.push(row)
      if (null == p.secretname) {
        const auth = p.descriptor?.auth
        row.resolution = !auth?.active ? 'none: the API takes no credential'
          : 'hmac' === auth.kind ? 'none: the SDK signs with its own key, which station does not hold'
            : 'none: auth is switched off for this client'
        continue
      }
      const names = this.registry.get(p.name)?.secretnames ?? []
      if (1 < names.length) { row.secrets = names.slice() }
      if ('R2' === p.rung) {
        row.placement = 'proxy (R2): the proxy resolves the secret, and this process never holds it'
        row.chain = []
        row.secret = p.secretname
        row.resolution = null != this.link && this.link.isAttached()
          ? 'resolved by the proxy'
          : 'unresolved: no proxy is attached' + this.causeOf()
        continue
      }
      row.secret = p.secretname
      const at = await this.broker.answering(p.name, p.secretname)
      if (at.hoisted) {
        row.resolution = 'hoisted: adopt() took the credential from the SDK\'s own options'
      }
      else if (null != at.error) {
        row.resolution = 'error: ' + at.error
      }
      else if (null != at.store) {
        row.store = at.store
        row.resolution = 'resolved by ' + at.store
      }
      else {
        row.resolution = 'unresolved: no store in the chain has "' + p.secretname + '"'
        const keys = this.broker.envkeys(p.secretname)
        row.remediation = (0 < keys.length ? 'set env var ' + keys.join(' or ') + ', or add "' : 'add "') +
          p.secretname + '" to a configured store'
      }
    }
    return out
  }

  refreshSecrets(): void {
    this.broker.refresh()
  }

  /** Solo work happens at once; the promise covers ending the proxy sessions. */
  close(): Promise<void> {
    if (this.closed) { return Promise.resolve() }
    for (const flush of Array.from(this.waiting)) { flush() }
    if (null !== this.ext) {
      this.ext.close()
      this.ext = null
    }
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
  private unused(): string[] {
    const out: string[] = []
    const built = new Set<string>()
    const apis = new Set<string>()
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

  private emit(ev: StationEvent): void {
    this.buffer.emit(ev)
  }
}

// The events of responses an operation has not read to the end.
function settle(st: any): void {
  for (const flush of st?.pending?.splice(0) ?? []) { flush() }
}

// The body as the SDK reads it, counted; `end` hears the count at its end,
// error or cancellation. Nothing is read ahead of the reader.
function countedBody(body: ReadableStream<Uint8Array>, end: (bytes: number) => void):
  { stream: ReadableStream<Uint8Array>, read: () => number } {
  const reader = body.getReader()
  let bytes = 0
  const stream = new ReadableStream<Uint8Array>({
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
function implicitType(body: any): string | null {
  if ('string' === typeof body) { return 'text/plain;charset=UTF-8' }
  if (body instanceof URLSearchParams) { return 'application/x-www-form-urlencoded;charset=UTF-8' }
  return null
}


// A getter may throw, and a field that cannot be read is not printed either.
function readField(obj: any, key: string | symbol): any {
  try { return obj[key] } catch (_e) { return undefined }
}

// A URL that does not parse is reported whole, and its userinfo is a value
// the broker never held, so no scrub can find it there.
function withoutUserinfo(text: string): string {
  const head = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^/?#]*/.exec(text)
  const at = null == head ? -1 : head[0].lastIndexOf('@')
  if (-1 === at) { return text }
  return text.slice(0, text.indexOf('://') + 3) + text.slice(at + 1)
}

function stationOf(feature: any): any {
  if (!Array.isArray(feature)) { return feature?.station || {} }
  const { name: _name, ...own } = feature.find((f: any) => 'station' === f?.name) || {}
  return own
}

// An array is init order as given, so station takes its pinned place itself.
function withStation(feature: any, own: any): any {
  if (!Array.isArray(feature)) {
    return { ...(feature || {}), station: { ...stationOf(feature), ...own } }
  }
  const rest = feature.filter((f: any) => 'station' !== f?.name)
  const at = rest.findIndex((f: any) => 'test' === f?.name) + 1
  rest.splice(at, 0, { name: 'station', ...stationOf(feature), ...own })
  return rest
}

function firstNonEmpty(...vals: (string | undefined)[]): string | undefined {
  for (const v of vals) {
    if (null != v && '' !== v) { return v }
  }
  return undefined
}
