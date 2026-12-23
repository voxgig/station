// voxgig/station - one control surface for outbound integrations.
//
// The station library core (station design D1): fully functional
// in-process with no other component running, and attached to the local
// proxy (D2) when one answers the probe. `require` fails on the operation
// path until it attaches (design 2.1/14), and `auto` runs solo with one
// warning event naming the cause.
//
// A port of typescript/src/Station.ts + adapter.ts, which are canonical.
// Swift is an inverted-binding target (design 3.1): the app constructs
// the SDK through its existing generated constructor and hands it
// station-built options. Generated Swift SDKs each vendor their own
// `Value` type and their FetcherFunc is an SDK type, so the physical
// transport wrap lives in the generated adapter and only translated data
// crosses this seam (the rust port's arrangement):
//
//   - constructPlan(...) and construction(...) before construction -
//     the adapter's stationOptions() applies the plan to its own options
//     map (design 3.6): the credential options out, the placeholder in;
//   - featureBinding(...) once at init - the adapter converts the
//     embedded config and the options to Json and hands over the
//     feature-name list for the 3.3 wrap-position guard. It writes
//     nothing into the SDK's options, which an SDK reads once;
//   - Binding.transport(...) per request - the adapter deep-clones its
//     fetchdef before applying the header set and the URLs it is handed
//     (copy-on-inject, design 5.3: the clone is the adapter's ONLY job
//     there; what is filled and substituted is decided here);
//   - Binding.opStart()/opDone() from the hook bridge, keyed by the
//     SDK's own per-op context id (design 3 item 3); opStart() returns
//     the allowlist's refusal for the adapter's PrePoint short-circuit.
//
// SECRETS. There is no Swift sekreto port, so this library is env-only
// for secrets and says so (design 2.2) - see Secrets.swift for the exact
// refusal semantics.

import Foundation
import VoxgigStationPlugin

public final class Station {

  public static let version = "0.5.0"

  // --- ambient instance (design 10.2) ---

  private static var ambient: Station? = nil
  private static var ambientOpts: String? = nil
  private static let ambientGate = NSLock()

  private static var corrSeq: Int64 = 0
  private static let corrGate = NSLock()

  /// open() is the idempotent process-wide singleton; a second open()
  /// with conflicting options is an error; `Station(opts)` stays
  /// isolated for tests and multi-tenant hosts. open() is non-blocking -
  /// solo involves no network, and the deferred proxy probe must never
  /// change that.
  @discardableResult
  public static func open(_ opts: Json? = nil) throws -> Station {
    let key = Descriptor.canonicalSerialize(opts ?? .map([:]))

    ambientGate.lock()
    defer { ambientGate.unlock() }

    if let existing = ambient {
      if key != ambientOpts {
        throw StationError(
          "station_open_conflict",
          "Station.open() was already called with different options")
      }
      return existing
    }

    let station = try Station(opts)
    ambient = station
    ambientOpts = key
    return station
  }

  /// The ambient instance, or nil - never creates one. The generated
  /// station feature binds through this when no explicit handle rides
  /// its options (design 3.1: binding is never implicit; only open()
  /// creates the ambient instance).
  public static func current() -> Station? {
    ambientGate.lock()
    defer { ambientGate.unlock() }
    return ambient
  }

  /// Test seam: drop the ambient instance.
  public static func reset() {
    ambientGate.lock()
    defer { ambientGate.unlock() }
    ambient = nil
    ambientOpts = nil
  }

  /// Resolve the station a feature activation binds to: an explicit
  /// handle (stationOptions() plants a Construction, or a Station, on the
  /// feature options as a native value the adapter reads back), else the
  /// ambient instance. No station open -> nil: an activated feature with
  /// no opened station is an inert no-op that emits nothing and fails
  /// nothing (design 3.1).
  public static func from(_ handle: Any?) -> Station? {
    if let station = handle as? Station {
      return station
    }
    if let made = handle as? Construction {
      return made.station
    }
    return current()
  }

  // --- state ---

  final class PluginEntry {
    let slug: String
    let descriptor: Json
    let rung: String
    let client: AnyObject
    let warnings: [String]
    // By credential position; none at the rung none.
    let secretnames: [String]
    let place: Place?

    init(
      slug: String, descriptor: Json, rung: String, client: AnyObject, warnings: [String],
      secretnames: [String], place: Place?
    ) {
      self.slug = slug
      self.descriptor = descriptor
      self.rung = rung
      self.client = client
      self.warnings = warnings
      self.secretnames = secretnames
      self.place = place
    }
  }

  let profile: Json
  let raw: Json
  let broker: SecretBroker
  private let buffer: EventBuffer
  var registry: [String: PluginEntry] = [:]
  private var order: [String] = []
  var clients: [String: AnyObject] = [:]
  var aliasOf: [String: String] = [:]
  let requireProxy: Bool
  let proxyMode: String
  private(set) var link: ProxyLink? = nil
  private var warned = Set<String>()
  var closed = false
  let gate = NSRecursiveLock()

  // --- construction ---

  /// Options (a Json map): `config` (an in-memory station.json - an
  /// explicit null means "no config file"), `folder` (where the
  /// station.json walk starts), `profile`, `proxy` ('auto' | 'off' |
  /// 'require' | url: where the link to the local proxy looks, and
  /// whether an operation may run without it).
  public init(_ opts: Json? = nil) throws {
    let o = opts ?? .map([:])

    let config: Json
    if o.has("config") {
      config = o.get("config")
    } else {
      config = (try Profile.loadConfig(o.text("folder"))) ?? .null
    }

    if !config.isNull {
      try Shape.validateConfig(Shape.normalizeConfig(config))
    }
    raw = config
    profile = try Profile.resolveProfile(
      config, Profile.selectProfile(o.text("profile")))
    broker = SecretBroker(profile.get("providers"))
    buffer = EventBuffer()

    let proxy = o.text("proxy") ?? "auto"
    requireProxy = "require" == proxy
    proxyMode = "off" == proxy || "require" == proxy ? proxy : "auto"

    // The probe runs in the background (design 2.1); absence degrades to
    // solo with a warning naming the cause (design 14), and `require`
    // fails each operation instead.
    if "off" != proxy {
      let require = requireProxy
      link = ProxyLink(proxy, Attach.appName(o.text("folder"))) { [weak self] cause in
        self?.warn(
          nil,
          require
            ? "proxy not attached (" + cause + "); every operation fails station_no_proxy until it is"
            : "proxy absent (" + cause + "); running solo")
      }
      _ = buffer.tap { [weak self] ev in
        self?.link?.queueEvent(ev, ev.get("plugin").asStr)
      }
    }

    // Env-only honesty (design 2.2): a chain naming stores this port has
    // no sekreto for is SAID, at construction, not discovered at first
    // request.
    let kinds = broker.unsupportedKinds()
    if !kinds.isEmpty {
      warn(
        nil,
        "no swift sekreto port: provider kind(s) "
          + kinds.map { "\"" + $0 + "\"" }.joined(separator: ", ")
          + " are unavailable in solo mode - secrets are env-only (§2.2), "
          + "and resolution reaching such a provider fails "
          + "rather than falling through")
    }

    warnPackages()
  }

  // --- instance refs (design 6.1) ---

  static let nameRule =
    "a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024"

  static let tagRule = "a tag uses `[a-zA-Z0-9.~_-]`, max 1024"

  public static func checkInstanceName(_ name: String?) -> Bool {
    guard let name = name else {
      return false
    }
    return VoxgigStationPlugin.Refs.checkName(.str(name))
  }

  public static func checkInstanceTag(_ tag: String?) -> Bool {
    guard let tag = tag else {
      return false
    }
    return VoxgigStationPlugin.Refs.checkTag(.str(tag))
  }

  /// Validate a ref against the joint grammar and return its canonical
  /// spelling: a trailing `$` (empty tag) is never kept, so `stripe$` and
  /// `stripe` are one registry key rather than two.
  public static func checkref(_ ref: String) throws -> String {
    var name = ref
    var tag = ""
    if let cut = ref.firstIndex(of: "$") {
      name = String(ref[..<cut])
      tag = String(ref[ref.index(after: cut)...])
    }
    if !checkInstanceName(name) {
      throw StationError(
        "station_instance_api",
        "invalid instance name \"\(name)\" in ref \"\(ref)\": \(nameRule) (§6.1)")
    }
    if !checkInstanceTag(tag) {
      throw StationError(
        "station_instance_api",
        "invalid instance tag \"\(tag)\" in ref \"\(ref)\": \(tagRule) (§6.1)")
    }
    return tag.isEmpty ? name : ref
  }

  private static func checkapi(_ api: String, _ ref: String) throws -> String {
    if Profile.refapi(ref) != api {
      throw StationError(
        "station_instance_api",
        "instance \"" + ref + "\" names api \"" + Profile.refapi(ref)
          + "\", but the SDK passed is api \"" + api
          + "\"; `as` is a tag, not a free name (§6.1)")
    }
    return ref
  }

  /// The instance a binding registers as. `as` is a tag, not a free
  /// name: the api comes from the SDK being built, so the ref is
  /// `api$tag`, and a full ref must name that api. A `$`-less `as` is
  /// always a tag. With no name at all the instance is the SLUG, a name
  /// and never a ref.
  public static func instanceRef(_ api: String, _ fopts: Json) throws -> String {
    if let explicit = fopts.text("instance") {
      return try checkref(checkapi(api, explicit))
    }
    guard let tag = fopts.text("as") else {
      if !checkInstanceName(api) {
        throw StationError(
          "station_instance_api",
          "invalid instance name \"\(api)\": \(nameRule) (§6.1)")
      }
      return api
    }
    if tag.contains("$") {
      return try checkref(checkapi(api, tag))
    }
    return try checkref(api + "$" + tag)
  }

  /// The ref a caller names before construction: an explicit instance,
  /// or an `as` that is a full ref. A bare tag needs the SDK's api, and
  /// an invalid name is left for registration to refuse.
  public static func namedRef(_ fopts: Json) -> String? {
    var name = fopts.text("instance")
    if nil == name, let tag = fopts.text("as"), tag.contains("$") {
      name = tag
    }
    guard let ref = name else {
      return nil
    }
    return try? checkref(ref)
  }

  // --- inverted binding (design 3.1) ---

  /// Build the plain options entries a generated constructor's options
  /// map carries: the caller's options, the credential options taken out
  /// (design 3.6), plus the station activation entry carrying the
  /// construction. The generated station feature performs registration
  /// during construction and writes nothing into the options. The
  /// generated adapter ships a `stationOptions()` sugar that builds the
  /// SDK's own Value-map form of exactly this shape (the library cannot
  /// construct a generated SDK's value types).
  ///
  /// The instance name is optional and leading (6.1): the named instance
  /// - the leading name, else a top-level `instance` or full-ref `as`,
  /// else the station entry's own - is constructed with its block's
  /// `options` and `base` under the caller's options, one top-level key
  /// at a time (3.5), and, where a factory gives its api's descriptor,
  /// with the placeholder at its credential options. An unnamed instance
  /// gets neither, as its api is known only once the SDK registers.
  public func options(_ extra: [String: Any?]? = nil) -> [String: Any?] {
    return built(nil, extra ?? [:])
  }

  public func options(_ instance: String, _ extra: [String: Any?]? = nil) -> [String: Any?] {
    return built(instance, extra ?? [:])
  }

  /// The block defaults a named instance is constructed with - its
  /// `options`, then its `base` (3.5) - for the caller's own options to
  /// go over, key by key; nil when `named` names no instance before
  /// construction. The generated adapter's stationOptions() reads it.
  public func instanceDefaults(_ named: Json) -> Json? {
    guard let ref = Station.namedRef(named) else {
      return nil
    }
    return Profile.instanceOptions(blockFor(ref), .map([:]))
  }

  /// The construction step for options the SDK is about to be built with
  /// (design 3.6), for the generated adapter to apply to its own map:
  /// `named` holds the `as` and `instance` the caller gave.
  public func constructPlan(_ named: Json, _ options: Json) -> ConstructPlan {
    let switched = Construct.switchedOff(options)
    guard let ref = Station.namedRef(named) else {
      return Construct.plan(.null, false, switched, "")
    }
    let auth = FactoryTable.factoryFor(Profile.refapi(ref))?.descriptor.get("auth")
    return Construct.plan(
      auth ?? .null, nil != auth, switched, SecretBroker.placeholderFor(ref), named: true)
  }

  /// The handle the station entry carries: what the plan took out, which
  /// the registration that names the instance hoists or drops.
  public func construction(_ plan: ConstructPlan, _ taken: [String: Json]) -> Construction {
    return Construction(station: self, taken: taken, named: plan.named)
  }

  private func built(_ instance: String?, _ given: [String: Any?]) -> [String: Any?] {
    var names: [String: String] = [:]
    for key in ["as", "instance"] {
      if let text = given[key] as? String {
        names[key] = text
      }
    }
    if let instance = instance, !instance.isEmpty {
      names["instance"] = instance
    }

    let fentry = Station.stationEntry(given["feature"] ?? nil)
    var named: [String: Json] = [:]
    for key in ["as", "instance"] {
      if let text = fentry[key] as? String {
        named[key] = .str(text)
      }
    }
    for (key, text) in names {
      named[key] = .str(text)
    }

    var merged = given
    if let defaults = instanceDefaults(.map(named))?.asMap {
      merged = [:]
      for (key, val) in defaults {
        merged.updateValue(Station.native(val), forKey: key)
      }
      for (key, val) in given {
        merged.updateValue(val, forKey: key)
      }
    }
    merged.removeValue(forKey: "as")
    merged.removeValue(forKey: "instance")

    let plan = constructPlan(.map(named), Station.jsonOf(merged))
    let applied = Construct.apply(plan, merged)
    var out = applied.options

    var entry = Station.stationEntry(out["feature"] ?? nil)
    entry["active"] = true
    entry["station"] = construction(plan, applied.taken)
    entry["calleropts"] = applied.calleropts
    for (key, text) in names {
      entry[key] = text
    }
    out["feature"] = Station.withStation(out["feature"] ?? nil, entry)

    return out
  }

  // sdkgen's ordered form of options.feature is a list of named entries.
  static func stationEntry(_ feature: Any?) -> [String: Any?] {
    guard let flist = feature as? [Any?] else {
      return ((feature as? [String: Any?])?["station"] as? [String: Any?]) ?? [:]
    }
    for item in flist {
      if let entry = item as? [String: Any?], "station" == entry["name"] as? String {
        return entry.filter { "name" != $0.key }
      }
    }
    return [:]
  }

  // A list is init order as given, so station takes its pinned place itself.
  static func withStation(_ feature: Any?, _ entry: [String: Any?]) -> Any {
    guard let flist = feature as? [Any?] else {
      var fmap = (feature as? [String: Any?]) ?? [:]
      fmap["station"] = entry
      return fmap
    }
    var rest = flist.filter { "station" != ($0 as? [String: Any?])?["name"] as? String }
    let at = (rest.firstIndex(where: { "test" == ($0 as? [String: Any?])?["name"] as? String }) ?? -1) + 1
    var named: [String: Any?] = ["name": "station"]
    for (key, val) in entry {
      named.updateValue(val, forKey: key)
    }
    rest.insert(named, at: at)
    return rest
  }

  /// Native options as Json: a value that is not JSON reads as null.
  static func jsonOf(_ val: Any?) -> Json {
    guard let val = val else {
      return .null
    }
    switch val {
    case let text as String:
      return .str(text)
    case let flag as Bool:
      return .bool(flag)
    case let num as Double:
      return .num(num)
    case let num as Int:
      return .num(Double(num))
    case let items as [Any?]:
      return .list(items.map { jsonOf($0) })
    case let entries as [String: Any?]:
      var out: [String: Json] = [:]
      for (key, entry) in entries {
        out[key] = jsonOf(entry)
      }
      return .map(out)
    default:
      return .null
    }
  }

  /// A Json value in the native form options() hands back.
  static func native(_ json: Json) -> Any? {
    switch json {
    case .null:
      return nil
    case .bool(let flag):
      return flag
    case .num(let num):
      return num
    case .str(let text):
      return text
    case .list(let items):
      return items.map { native($0) }
    case .map(let entries):
      var out: [String: Any?] = [:]
      for (key, entry) in entries {
        out.updateValue(native(entry), forKey: key)
      }
      return out
    }
  }

  // --- the binding seam (design 3, called by the generated adapter) ---

  /// The station side of the plugin contract (design 3), in ONE place -
  /// the Swift spelling of the ts library's featureBinding(). The
  /// generated StationFeature calls it from initFeature() with the
  /// pieces the library cannot reach through generated types: the client
  /// handle, the feature names in add order, the embedded config and the
  /// SDK's options (as Json), its own feature options (as Json -
  /// `calleropts` included when stationOptions() built them), and the
  /// native handle those options carry, whose Construction holds what
  /// construction took out.
  ///
  /// Registration at init, wrap position verified, a taken credential
  /// hoisted or dropped (design 3.6). It writes nothing into the SDK's
  /// options, and returns nil when this client is already bound (same
  /// construction, second arrival must no-op; a genuinely second client
  /// of the same SDK class still fails the slug check, design 10.2).
  public func featureBinding(
    _ client: AnyObject,
    _ featureNames: [String],
    _ config: Json,
    _ options: Json,
    _ featureOpts: Json,
    _ handle: Any? = nil
  ) throws -> Binding? {
    gate.lock()
    defer { gate.unlock() }

    if nil != boundEntry(client) {
      return nil
    }

    // Position guard (design 3.3): the wrap must sit immediately outside
    // the base transport - inside retry/cache/ratelimit - or its http
    // events stop being wire truth. Position in client.features IS init
    // order, so verify it and fail loudly. One generated-SDK adjustment:
    // makeFeature's default case absorbs an unknown activation name as
    // an inert BaseFeature (name "base") instead of throwing, so a stray
    // "base" entry can sit anywhere in the list without wrapping
    // anything - expected position is computed with those inert slots
    // skipped, not from raw adjacency.
    let names = featureNames.filter { "base" != $0 }
    let selfAt = names.firstIndex(of: "station")
    let testAt = names.firstIndex(of: "test")
    let expected = nil == testAt ? 0 : testAt! + 1
    if selfAt != expected {
      throw StationError(
        "station_wrap_order",
        "station must init immediately after the base transport; feature "
          + "order is [" + featureNames.joined(separator: ", ") + "]")
    }

    let (descriptor, warnings) = Descriptor.normalizeDescriptor(config, options.get("feature"))

    // Design 7.5: the instance named before construction rides the
    // feature options; a bare binding is the descriptor slug.
    let slug = try Station.instanceRef(descriptor.get("slug").asStr ?? "", featureOpts)

    if nil != registry[slug] {
      throw StationError(
        "station_bound_twice",
        "instance \"" + slug + "\" is already registered; binding one client "
          + "twice is an error (§10.2)")
    }

    let block = blockFor(slug)
    let auth = descriptor.get("auth")
    let rung = Construct.rungOf(auth, Construct.switchedOff(options), block.get("resolve").asStr)

    // Secret name precedence: the feature option (in-code, design 9
    // config.options.secret) beats the profile, which beats the
    // instance-derived default (an untagged instance's is the
    // descriptor's own). A second credential's name is derived alone.
    let declared = declaredRef(slug)
    var secretnames: [String] = []
    if "none" != rung {
      for at in Construct.ids(auth).indices {
        secretnames.append(
          0 == at
            ? featureOpts.text("secret") ?? block.text("secret")
              ?? Descriptor.secretnameDefault(declared)
            : Descriptor.secretnameDefault(declared, at))
      }
    }

    registry[slug] = PluginEntry(
      slug: slug, descriptor: descriptor, rung: rung, client: client,
      warnings: warnings, secretnames: secretnames,
      place: Construct.placeOf(auth, options, rung))
    order.append(slug)
    link?.bind(slug, descriptor, declared)

    for warning in warnings {
      warn(slug, warning)
    }
    settleCredentials(slug, auth, options, rung, handle as? Construction)
    emit(event("construct", slug, nil, [
      "meta": .map([
        "name": descriptor.get("name"),
        "version": descriptor.get("version"),
        "rung": .str(rung),
      ])
    ]))

    return Binding(station: self, entry: registry[slug]!)
  }

  // What construction took out, now that the instance is known, and what
  // the SDK's options still hold: one warning for each (design 3.6).
  private func settleCredentials(
    _ name: String, _ auth: Json, _ options: Json, _ rung: String, _ pending: Construction?
  ) {
    let (hoisted, dropped, kept) = Construct.classify(
      auth, pending?.taken ?? [:], options, SecretBroker.placeholderFor(name), rung)
    let ids = Construct.ids(auth)

    let took = hoisted.keys.sorted(by: Descriptor.utf8Less)
    for option in took {
      broker.hoist(name, hoisted[option]!, ids.firstIndex(of: option) ?? 0)
    }
    if !took.isEmpty {
      warn(
        name,
        "a resident credential [" + took.joined(separator: ", ") + "] was hoisted out of "
          + "the SDK's options into the broker, for instance \"" + name + "\", which places "
          + "it on each request; prefer configuring the secret name and letting sekreto "
          + "resolve it")
    }

    for option in kept {
      broker.hold(Construct.optionValue(options, option).asStr ?? "")
    }
    var found: [String] = []
    if !kept.isEmpty {
      found.append(
        "the SDK's options [" + kept.joined(separator: ", ") + "] hold a credential station "
          + "did not put there, which the SDK places itself and station holds only to scrub"
          + ("hmac" == auth.get("kind").asStr ? ", since station does not hold an hmac key" : ""))
    }
    if !dropped.isEmpty {
      found.append(
        "construction took [" + dropped.joined(separator: ", ") + "] out of the SDK's "
          + "options, and instance \"" + name + "\" does not use them")
    }
    if found.isEmpty {
      return
    }
    var fix = "; construct the SDK through station to have it hold the credential"
    if let pending = pending {
      fix =
        pending.named
        ? "" : "; pass { instance: \"" + name + "\" } to name the instance before construction"
    }
    warn(name, found.joined(separator: "; ") + fix)
  }

  /// A fresh per-operation correlation id (design 3 item 3).
  public func nextCorr() -> String {
    Station.corrGate.lock()
    defer { Station.corrGate.unlock() }
    Station.corrSeq += 1
    return "c\(Station.corrSeq)"
  }

  private func boundEntry(_ client: AnyObject) -> PluginEntry? {
    for slug in order {
      if let entry = registry[slug], entry.client === client {
        return entry
      }
    }
    return nil
  }

  /// The ref whose block configures an instance: the declared instance
  /// a create() was built from, else the instance itself.
  public func declaredRef(_ name: String) -> String {
    gate.lock()
    defer { gate.unlock() }
    return aliasOf[name] ?? name
  }

  /// The block that governs an instance, read by registration and the
  /// transport alike, so the two cannot disagree. An auto-tagged
  /// instance keeps its declared instance's base, policy and secret.
  public func blockFor(_ name: String) -> Json {
    return Profile.blockOf(profile, declaredRef(name))
  }

  /// The secret name of an instance's first credential: the one its
  /// registration chose, else its block's, else the default derived from
  /// its declared ref.
  func secretnameOf(_ name: String) -> String {
    gate.lock()
    defer { gate.unlock() }
    if let named = registry[name]?.secretnames.first {
      return named
    }
    if let named = blockFor(name).text("secret") {
      return named
    }
    return Descriptor.secretnameDefault(declaredRef(name))
  }

  // --- the query/observe surface (design 3.2, 6) ---

  public func plugins() -> [Json] {
    gate.lock()
    defer { gate.unlock() }
    return order.compactMap { slug in
      guard let entry = registry[slug] else { return nil }
      var row: [String: Json] = [
        "name": .str(entry.slug),
        "api": .str(Profile.refapi(entry.slug)),
        "slug": .str(entry.slug),
        "descriptor": entry.descriptor,
        "rung": .str(entry.rung),
        "warnings": .list(entry.warnings.map { .str($0) }),
      ]
      if let secretname = entry.secretnames.first {
        row["secretname"] = .str(secretname)
      }
      return .map(row)
    }
  }

  public func descriptorOf(_ slug: String) throws -> Json {
    gate.lock()
    defer { gate.unlock() }
    guard let entry = registry[slug] else {
      throw StationError(
        "station_no_plugin",
        "unknown plugin \"" + slug + "\"; known: ["
          + order.joined(separator: ", ") + "]")
    }
    return entry.descriptor
  }

  public func canonicalDescriptor(_ slug: String) throws -> String {
    return Descriptor.canonicalSerialize(try descriptorOf(slug))
  }

  public func events() -> [Json] {
    return buffer.events()
  }

  public func tap(_ tap: @escaping (Json) -> Void) -> () -> Void {
    return buffer.tap(tap)
  }

  public func status() -> Json {
    gate.lock()
    defer { gate.unlock() }
    let plugins: [Json] = order.compactMap { slug in
      guard let entry = registry[slug] else { return nil }
      return .map(["slug": .str(entry.slug), "rung": .str(entry.rung)])
    }
    var out: [String: Json] = [
      "mode": .str(link?.isAttached() ?? false ? "attached" : "solo"),
      "profile": profile.get("name"),
      "plugins": .list(plugins),
      "events": buffer.status(),
    ]
    if let link = link {
      out["proxy"] = link.status()
    }
    return .map(out)
  }

  public func redact(_ text: String) -> String {
    return broker.scrub(text)
  }

  public func refreshSecrets() {
    broker.refresh()
  }

  /// close(): warn of what validation cannot see, then flush the proxy's
  /// queue and end its sessions. A typo'd key silently configuring
  /// nothing is the worst outcome for a secrets-and-policy file. The link
  /// is closed outside the gate, since its last flush waits on calls
  /// that emit through it.
  public func close() {
    gate.lock()
    if !closed {
      for message in unused() {
        warn(nil, message)
      }
      closed = true
    }
    gate.unlock()

    Station.ambientGate.lock()
    if Station.ambient === self {
      Station.ambient = nil
      Station.ambientOpts = nil
    }
    Station.ambientGate.unlock()

    link?.close()
  }

  // --- internals (shared with Binding) ---

  func event(
    _ kind: String, _ plugin: String?, _ corr: String?,
    _ extra: [String: Json] = [:]
  ) -> Json {
    var out: [String: Json] = [
      "t": .num(Double(Station.now())),
      "kind": .str(kind),
    ]
    if let plugin = plugin {
      out["plugin"] = .str(plugin)
      out["api"] = .str(Profile.refapi(plugin))
    }
    if let corr = corr {
      out["corr"] = .str(corr)
    }
    for (key, val) in extra {
      out[key] = val
    }
    return .map(out)
  }

  /// A declared instance nothing built, and an api block whose free-form
  /// key no instance shares.
  private func unused() -> [String] {
    var out: [String] = []
    let built = Set(registry.keys.map { declaredRef($0) })
    var apis = Set(registry.keys.map { Profile.refapi($0) })
    if let entries = profile.get("sdk").asMap {
      for ref in Descriptor.sortedKeys(entries) {
        apis.insert(Profile.refapi(ref))
        if !built.contains(ref) && false != entries[ref]?.get("active").asBool {
          out.append("declared instance \"" + ref + "\" was never built")
        }
      }
    }
    if let blocks = profile.get("api").asMap {
      for slug in Descriptor.sortedKeys(blocks) where !apis.contains(slug) {
        out.append("api block \"" + slug + "\" is referenced by no instance")
      }
    }
    return out
  }

  func warn(_ plugin: String?, _ message: String) {
    emit(event("station", plugin, nil, ["meta": .map(["warn": .str(message)])]))
  }

  func warnOnce(_ name: String, _ message: String) {
    gate.lock()
    let first = warned.insert(name + "\u{0}" + message).inserted
    gate.unlock()
    if first {
      emit(event("station", name, nil, [
        "api": .str(Profile.refapi(name)), "meta": .map(["warn": .str(message)]),
      ]))
    }
  }

  // --- routing (docs/design/station-attach.md §6) ---

  // A lost proxy is probed again first, and an operation that must wait
  // for the probe waits once.
  func routed(_ rung: String, _ live: Bool) -> Attach.Decision {
    guard let link = link else {
      return Attach.route(proxyMode, "off", rung, live)
    }
    link.poke()
    let first = Attach.route(proxyMode, link.linkState(false), rung, live)
    if "wait" != first.then {
      return first
    }
    _ = link.attached(Attach.attachWait)
    return Attach.route(proxyMode, link.linkState(true), rung, live)
  }

  func noProxyRequire(_ name: String, _ corr: String?) -> StationError {
    let err = StationError(
      "station_no_proxy", "proxy: \"require\" is set and no proxy is attached" + causeOf())
    emitErr(name, corr, err)
    return err
  }

  // Design 14: an R2 instance never falls back to the library's own chain.
  func noProxyR2(_ name: String, _ corr: String?) -> StationError {
    let err = StationError(
      "station_no_proxy",
      "instance \"" + name + "\" resolves its secret through the proxy "
        + "(resolve: proxy), and no proxy is attached" + causeOf())
    emitErr(name, corr, err)
    return err
  }

  func causeOf() -> String {
    let cause = link?.currentCause() ?? ""
    return cause.isEmpty ? "" : " (" + cause + ")"
  }

  func emit(_ ev: Json) {
    buffer.emit(ev)
  }

  func emitErr(_ slug: String?, _ corr: String?, _ err: Error) {
    var errmap: [String: Json] = [:]
    if let serr = err as? StationError {
      errmap["code"] = .str(serr.code)
    }
    // The scrub keeps an upstream echo of a credential out of the event
    // stream (design 7 as revised: exact-value, no length floor).
    errmap["message"] = .str(broker.scrub(errMessage(err)))
    emit(event("error", slug, corr, ["err": .map(errmap)]))
  }

  static func now() -> Int64 {
    return Int64(Date().timeIntervalSince1970 * 1000)
  }
}

func errMessage(_ err: Error) -> String {
  if let serr = err as? StationError {
    return serr.message
  }
  return "\(err)"
}
