// The declarative front door (station design 6.4, 8.7): a client for a
// declared instance, built by station from the api's factory, and the
// fleet views over what the config declares. A port of the front door
// in typescript/src/Station.ts, which is canonical.

import Foundation

/// A filter for the fleet feature view (design 8.7).
public struct FeatureFilter {
  public var instance: String?
  public var api: String?
  public var feature: String?
  /// Match the text against EITHER the instance name or the api.
  public var loose: Bool

  public init(
    instance: String? = nil, api: String? = nil, feature: String? = nil, loose: Bool = false
  ) {
    self.instance = instance
    self.api = api
    self.feature = feature
    self.loose = loose
  }

  public static func loose(_ text: String) -> FeatureFilter {
    return FeatureFilter(instance: text, api: text, loose: true)
  }
}

extension Station {

  // --- the factory table (design 6.2) ---

  /// Register an api's factory in the one process-global table. The same
  /// Factory twice is a no-op; a different one is station_factory_conflict.
  @discardableResult
  public static func provide(_ api: String, _ factory: Factory) throws -> FactoryEntry {
    return try FactoryTable.provide(api, factory)
  }

  public static func factoryFor(_ api: String) -> FactoryEntry? {
    return FactoryTable.factoryFor(api)
  }

  /// The registered api slugs, sorted.
  public static func provided() -> [String] {
    return FactoryTable.provided()
  }

  /// Test seam: the table is process-global by design.
  public static func resetFactories() {
    FactoryTable.reset()
  }

  // --- construction (design 6.4) ---

  /// The client for a declared instance, constructed on first ask and
  /// cached by name.
  public func sdk(_ name: String) throws -> AnyObject {
    gate.lock()
    defer { gate.unlock() }
    if let cached = clients[name] {
      return cached
    }
    let client = try build(name, nil, .null)
    clients[name] = client
    return client
  }

  /// A fresh, uncached client for a declared instance, registered under
  /// the lowest free integer tag of its api. `overrides` are the per-call
  /// options, `feature` among them.
  public func create(_ name: String, _ overrides: Json = .null) throws -> AnyObject {
    gate.lock()
    defer { gate.unlock() }
    return try build(name, autotag(name), overrides)
  }

  /// A declared ref reserves its name whether or not it has been built,
  /// so a tag a profile declares is never assigned to another client.
  func autotag(_ name: String) -> String {
    let api = Profile.refapi(name)
    var at = 1
    while true {
      let ref = api + "$" + String(at)
      if nil == registry[ref] && !profile.get("sdk").has(ref) {
        return ref
      }
      at += 1
    }
  }

  private func build(_ name: String, _ tag: String?, _ overrides: Json) throws -> AnyObject {
    if closed {
      throw StationError("station_no_plugin", "station is closed")
    }

    let declared = profile.get("sdk").asMap ?? [:]
    guard let block = declared[name] else {
      throw StationError(
        "station_no_instance",
        "no declared instance \"" + name + "\"; declared: ["
          + Descriptor.sortedKeys(declared).joined(separator: ", ") + "]")
    }
    if false == block.get("active").asBool {
      throw StationError(
        "station_instance_inactive",
        "instance \"" + name + "\" is declared with `active: false`, which bars it "
          + "from running while keeping it visible in instances()")
    }

    let entry = try resolveFactory(Profile.refapi(name))
    let resolved = try resolveFeatures(name)

    // Per-call features join the merge last (design 3.3 step 9), and the
    // result reaches the constructor in sdkgen's list form, init order.
    // Station's own entry is placed by options(), so no config can
    // switch off its reader; a caller's per-call entry rides on it.
    var (extra, extraOrder) = Feature.featureMap(overrides.get("feature"))
    let own = extra.removeValue(forKey: "station")
    let merged = Feature.mergeFeatures([resolved.merged, .map(extra)])

    // Every construction passes the checker, the call's own features
    // with the rest, so an unknown option fails here rather than
    // configuring nothing.
    let faults = Feature.checkFeatures(merged, entry.descriptor)
    if !faults.isEmpty {
      throw StationError(faults[0].code, Feature.faultMessages(faults))
    }

    var order = resolved.declared
    for fname in extraOrder where "station" != fname && !order.contains(fname) {
      order.append(fname)
    }
    let kept = try Station.orderPinned(merged.asMap ?? [:], order).filter { "station" != $0.name }
    var features = Feature.composeFeatures(kept)
    if var fields = own?.asMap {
      fields["name"] = .str("station")
      features.append(.map(fields))
    }

    var options = Profile.instanceOptions(block, overrides).asMap ?? [:]
    options["feature"] = .list(features)

    var registerAs = name
    if let tag = tag, !tag.isEmpty, tag != name {
      aliasOf[tag] = name
      registerAs = tag
    }

    let plain = (Station.native(.map(options)) as? [String: Any?]) ?? [:]
    return try entry.factory.construct(self.options(registerAs, plain))
  }

  func resolveFactory(_ api: String) throws -> FactoryEntry {
    if let entry = FactoryTable.factoryFor(api) {
      return entry
    }
    throw StationError(
      "station_no_factory",
      "no factory for api \"" + api + "\"; call Station.provide(\"" + api
        + "\", Factory(config, construct)) with the generated package's embedded "
        + "config and constructor. `package` is not honoured in the Swift port: "
        + "SwiftPM links a dependency, so there is no import-by-name at run time, "
        + "and Swift has no module-init hook for a package to self-register from (§6.3)")
  }

  /// `package` stays in the grammar, so one config serves a polyglot
  /// fleet, and this port says once per api at open that it ignores it.
  func warnPackages() {
    var blocks = profile.get("api").asMap ?? [:]
    for (ref, block) in profile.get("sdk").asMap ?? [:] {
      blocks[ref] = block
    }
    var seen = Set<String>()
    for ref in Descriptor.sortedKeys(blocks) {
      guard nil != blocks[ref]?.text("package") else { continue }
      let api = Profile.refapi(ref)
      if seen.contains(api) { continue }
      seen.insert(api)
      emit(
        event(
          "station", api, nil,
          [
            "api": .str(api),
            "meta": .map([
              "warn": .str(
                "`package` is not honoured in the Swift port: SwiftPM links a "
                  + "dependency, so there is no import-by-name at run time. api \""
                  + api + "\" must arrive by Station.provide (§6.3); everything "
                  + "else in this config still applies")
            ]),
          ]))
    }
  }

  // --- features (design 8.7) ---

  struct Resolved {
    let ordered: [String]
    let merged: Json
    let from: [String: [String: String]]
    let declared: [String]
  }

  /// The merged, ordered feature set of one instance, with the config
  /// level that set each option.
  public func featuresOf(_ name: String) throws -> Json {
    let resolved = try resolveFeatures(name)
    return .map([
      "ordered": .list(resolved.ordered.map { .str($0) }),
      "merged": resolved.merged,
      "from": Station.fromJson(resolved.from),
    ])
  }

  func resolveFeatures(_ name: String) throws -> Resolved {
    let ref = declaredRef(name)
    let api = Profile.refapi(ref)
    let pname = profile.get("name").asStr ?? "default"
    let profiles = raw.get("profiles")
    let base = profiles.get("default")
    let overlay: Json = "default" == pname ? .null : profiles.get(pname)

    let levels = [
      "default.feature", "default.api", "default.sdk",
      pname + ".feature", pname + ".api", pname + ".sdk",
    ]
    let sources = Feature.featureSources(base, overlay, api, ref)

    var from: [String: [String: String]] = [:]
    for (at, src) in sources.enumerated() {
      for (fname, entry) in src.asMap ?? [:] {
        for key in (entry.asMap ?? [:]).keys {
          from[fname, default: [:]][key] = levels[at]
        }
      }
    }

    var merged = Feature.mergeFeatures(sources).asMap ?? [:]
    var declared = Descriptor.sortedKeys(merged)

    // A policy budget is the SDK's ratelimit feature, configured by
    // station: an SDK without one fails as an unknown feature.
    if let budget = blockFor(name).get("policy").get("budget").asMap {
      var entry = merged["ratelimit"]?.asMap ?? [:]
      entry["active"] = .bool(true)
      from["ratelimit", default: [:]]["active"] = "policy.budget"
      if let rps = budget["rps"], !rps.isNull {
        entry["rate"] = rps
        from["ratelimit", default: [:]]["rate"] = "policy.budget"
      }
      if let concurrency = budget["concurrency"], !concurrency.isNull {
        entry["burst"] = concurrency
        from["ratelimit", default: [:]]["burst"] = "policy.budget"
      }
      if nil == merged["ratelimit"] {
        declared.append("ratelimit")
      }
      merged["ratelimit"] = .map(entry)
    }

    let ordered = try Station.orderPinned(merged, declared)

    return Resolved(
      ordered: Feature.featureNames(ordered), merged: .map(merged), from: from,
      declared: declared)
  }

  // station is never in the merge, as feature.station is reserved, but
  // it joins the order so a constraint against it meets its pin.
  static func orderPinned(_ merged: [String: Json], _ declared: [String]) throws
    -> [Feature.Ordered]
  {
    var withStation = merged
    withStation["station"] = .map(["active": .bool(true)])
    let ordered = try Feature.resolveOrder(.map(withStation), declared + ["station"])
    try Feature.checkPin(ordered)
    return ordered
  }

  static func fromJson(_ from: [String: [String: String]]) -> Json {
    return .map(from.mapValues { .map($0.mapValues { .str($0) }) })
  }

  /// The fleet feature view (design 8.7): one row per declared instance,
  /// its order, its effective options, and the level that set each.
  public func features(_ text: String) throws -> [Json] {
    return try features(FeatureFilter.loose(text))
  }

  public func features(_ filter: FeatureFilter = FeatureFilter()) throws -> [Json] {
    var rows: [(instance: String, api: String, resolved: Resolved)] = []
    for row in instanceRows() {
      if let text = filter.instance, row.name != text && row.api != text {
        continue
      }
      if !filter.loose, let text = filter.api, row.api != text {
        continue
      }
      rows.append((row.name, row.api, try resolveFeatures(row.name)))
    }

    // A `feature` filter narrows the ROWS and their contents, so the view
    // answers where a feature is on, and with what.
    guard let want = filter.feature else {
      return rows.map {
        .map([
          "instance": .str($0.instance),
          "api": .str($0.api),
          "ordered": .list($0.resolved.ordered.map { .str($0) }),
          "merged": $0.resolved.merged,
          "from": Station.fromJson($0.resolved.from),
        ])
      }
    }
    return rows.compactMap { row in
      let entry = row.resolved.merged.get(want)
      if entry.isNull { return nil }
      return .map([
        "instance": .str(row.instance),
        "api": .str(row.api),
        "ordered": .list(row.resolved.ordered.filter { want == $0 }.map { .str($0) }),
        "merged": .map([want: entry]),
        "from": .map([want: .map((row.resolved.from[want] ?? [:]).mapValues { .str($0) })]),
      ])
    }
  }

  // --- the fleet (design 6.6) ---

  struct InstanceRow {
    let name: String
    let api: String
    let active: Bool
    let live: Bool
    let rung: String
    let block: Json
  }

  func instanceRows() -> [InstanceRow] {
    gate.lock()
    defer { gate.unlock() }
    let declared = profile.get("sdk").asMap ?? [:]
    return Descriptor.sortedKeys(declared).map { name in
      let block = declared[name] ?? .null
      let entry = registry[name]
      return InstanceRow(
        name: name, api: Profile.refapi(name),
        active: false != block.get("active").asBool,
        live: nil != entry, rung: entry?.rung ?? "none", block: block)
    }
  }

  /// Every DECLARED instance, sorted by name. `active: false` bars an
  /// instance from running and keeps it visible here.
  public func instances() -> [Json] {
    return instanceRows().map { row in
      .map([
        "name": .str(row.name),
        "api": .str(row.api),
        "active": .bool(row.active),
        "live": .bool(row.live),
        "rung": .str(row.rung),
        "block": row.block,
      ])
    }
  }

  /// Resolve and construct every active declared instance, turning the
  /// availability errors first use would raise into one report.
  public func check() -> Json {
    var ok: [Json] = []
    var failed: [Json] = []
    for row in instanceRows() where row.active {
      do {
        if let entry = FactoryTable.factoryFor(row.api) {
          let faults = Feature.checkFeatures(try resolveFeatures(row.name).merged, entry.descriptor)
          if !faults.isEmpty {
            failed.append(
              Station.failure(row.name, faults[0].code, Feature.faultMessages(faults)))
            continue
          }
        }
        _ = try sdk(row.name)
        ok.append(.str(row.name))
      } catch {
        failed.append(
          Station.failure(row.name, (error as? StationError)?.code, errMessage(error)))
      }
    }
    return .map(["ok": .list(ok), "failed": .list(failed)])
  }

  static func failure(_ name: String, _ code: String?, _ message: String) -> Json {
    var out: [String: Json] = ["name": .str(name), "message": .str(message)]
    if let code = code {
      out["code"] = .str(code)
    }
    return .map(out)
  }

  /// Resolve the secrets of the named instances, or of every active
  /// declared one, once per distinct secret name. A name nobody declared
  /// or registered is a miss, never a lookup.
  public func warm(_ names: [String]? = nil) -> Json {
    let wanted = names ?? instanceRows().filter { $0.active }.map { $0.name }

    var warmed: [String] = []
    var missed: [String] = []
    var bysecret: [(secretname: String, names: [String])] = []
    for name in wanted {
      gate.lock()
      let entry = registry[name]
      let known = nil != entry || profile.get("sdk").has(name)
      gate.unlock()
      if !known {
        missed.append(name)
        continue
      }

      // R2 runs no chain here: warm means the proxy holds a grant for it.
      if "R2" == entry?.rung || "proxy" == blockFor(name).get("resolve").asStr {
        let attached = nil != entry && (link?.attached(Attach.attachWait) ?? false)
        let session = attached ? link?.session(name, Attach.attachWait) : nil
        if nil != session?.binding.grant {
          warmed.append(name)
        } else {
          missed.append(name)
        }
        continue
      }

      // A hoisted credential answers for its own instance alone, so it
      // stays out of the lookup a secret name shares.
      if broker.hoisted(name) {
        warmed.append(name)
        continue
      }

      let secretname = secretnameOf(name)
      if let at = bysecret.firstIndex(where: { secretname == $0.secretname }) {
        bysecret[at].names.append(name)
      } else {
        bysecret.append((secretname, [name]))
      }
    }

    for group in bysecret {
      let resolved = nil != (try? broker.value(group.names[0], group.secretname))
      for name in group.names {
        if resolved {
          warmed.append(name)
        } else {
          missed.append(name)
        }
      }
    }

    return .map([
      "warmed": .list(warmed.sorted(by: Descriptor.utf8Less).map { .str($0) }),
      "missed": .list(missed.sorted(by: Descriptor.utf8Less).map { .str($0) }),
    ])
  }
}
