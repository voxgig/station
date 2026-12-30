// Features (station design 8.3, 8.4, 8.5): the merge of a profile's
// feature maps, activation and order, and the checker derived from the
// SDK's descriptor. A port of typescript/src/feature.ts, which is
// canonical.

import Foundation
import VoxgigStationPlugin

public enum Feature {

  // ---- 8.3, the merge ----

  /// Reserved on a feature entry: not options, and never passed through
  /// to the SDK's own option map.
  public static let RESERVED_KEYS: [String] = ["active", "order"]

  public static let BAND_DEFAULT: Double = 0
  public static let BAND_STATION: Double = 100
  public static let BAND_TEST: Double = 200

  public static func defaultBand(_ name: String) -> Double {
    switch name {
    case "test": return BAND_TEST
    case "station": return BAND_STATION
    default: return BAND_DEFAULT
    }
  }

  /// Later sources win per feature; a map entry merges shallowly over the
  /// one before it, and anything else replaces it.
  public static func mergeFeatures(_ sources: [Json]) -> Json {
    var out: [String: Json] = [:]
    for src in sources {
      guard let entries = src.asMap else { continue }
      for name in Descriptor.sortedKeys(entries) {
        let entry = entries[name] ?? .null
        guard let fields = entry.asMap else {
          out[name] = entry
          continue
        }
        var acc = out[name]?.asMap ?? [:]
        for (key, val) in fields {
          acc[key] = val
        }
        out[name] = .map(acc)
      }
    }
    return .map(out)
  }

  public static func featureSources(
    _ base: Json, _ overlay: Json, _ api: String, _ ref: String
  ) -> [Json] {
    return [
      base.get("feature"),
      base.get("api").get(api).get("feature"),
      base.get("sdk").get(ref).get("feature"),
      overlay.get("feature"),
      overlay.get("api").get(api).get("feature"),
      overlay.get("sdk").get(ref).get("feature"),
    ]
  }

  // ---- 8.4, activation and order ----

  public struct Ordered {
    public let name: String
    public let band: Double
    public let entry: Json
  }

  /// A feature named in the config is one being asked for, so an entry
  /// with no `active` is active.
  public static func active(_ entry: Json) -> Bool {
    if let fields = entry.asMap {
      return false != fields["active"]?.asBool
    }
    return false != entry.asBool
  }

  /// Declared names first, then every other key, sorted. An order naming
  /// an absent key contributes nothing, and no key is ever dropped.
  static func namesInOrder(_ merged: [String: Json], _ declared: [String]) -> [String] {
    var out: [String] = []
    var seen = Set<String>()
    for name in declared where nil != merged[name] && !seen.contains(name) {
      seen.insert(name)
      out.append(name)
    }
    for name in Descriptor.sortedKeys(merged) where !seen.contains(name) {
      seen.insert(name)
      out.append(name)
    }
    return out
  }

  /// Outermost first: constraints, then bands, then position, as
  /// plugin orders them (design 8.4).
  public static func resolveOrder(_ merged: Json, _ declared: [String] = []) throws -> [Ordered] {
    let entries = merged.asMap ?? [:]
    let names = namesInOrder(entries, declared).filter { active(entries[$0] ?? .null) }

    var pos: [String: Int] = [:]
    var bands: [Double] = []
    for (at, name) in names.enumerated() {
      pos[name] = at
      bands.append(
        (entries[name] ?? .null).get("order").get("band").asNum ?? defaultBand(name))
    }

    // plugin orders refs, and a feature's name need not be one, so each
    // goes as its position. An older plugin reads a band as a whole
    // number, so each goes as its rank.
    var nodes: [OrderNode] = []
    for (at, name) in names.enumerated() {
      let order = (entries[name] ?? .null).get("order")
      nodes.append(
        OrderNode(
          orderRef(at), at,
          .map([
            "band": .num(rankOf(bands, bands[at])),
            "after": places(order.get("after"), pos),
            "before": places(order.get("before"), pos),
          ])))
    }

    let placed: [String]
    do {
      placed = try VoxgigStationPlugin.Order.resolveOrder(nodes)
    } catch let err as PluginError where "plugin_order_cycle" == err.code {
      let stuck = (err.details["cycle"]?.items ?? [])
        .compactMap { orderAt($0.asString ?? "", names.count) }
        .map { names[$0] }.sorted(by: Descriptor.utf8Less)
      throw StationError(
        "station_feature_order",
        "feature ordering constraints form a cycle among [\(stuck.joined(separator: ", "))]")
    }

    return placed.compactMap { orderAt($0, names.count) }.map { at in
      Ordered(name: names[at], band: bands[at], entry: entries[names[at]] ?? .null)
    }
  }

  static func orderRef(_ at: Int) -> String {
    return "f\(at)"
  }

  static func orderAt(_ ref: String, _ count: Int) -> Int? {
    guard let at = Int(ref.dropFirst()), 0 <= at, at < count else {
      return nil
    }
    return at
  }

  /// The features a constraint names, as plugin's refs. A name no active
  /// feature has names no place.
  static func places(_ named: Json, _ pos: [String: Int]) -> VoxgigStationPlugin.Value {
    return .list(listOf(named).compactMap { pos[$0] }.map { .str(orderRef($0)) })
  }

  /// How many distinct bands lie below this one.
  static func rankOf(_ bands: [Double], _ band: Double) -> Double {
    return Double(Set(bands.filter { $0 < band }).count)
  }

  /// A `before` or `after` value: one name or a list of them.
  static func listOf(_ val: Json) -> [String] {
    switch val {
    case .null: return []
    case .list(let items): return items.map(textOf)
    default: return [textOf(val)]
    }
  }

  static func textOf(_ val: Json) -> String {
    return val.asStr ?? Descriptor.canonicalSerialize(val)
  }

  /// station is the innermost wrapper: last, or immediately outside the
  /// base-transport feature when one is active.
  public static func checkPin(_ ordered: [Ordered]) throws {
    guard let at = ordered.firstIndex(where: { "station" == $0.name }) else {
      return
    }
    let base = ordered.firstIndex(where: { "test" == $0.name })
    let want = nil == base ? ordered.count - 1 : base! - 1
    if at != want {
      throw StationError(
        "station_feature_order",
        "an ordering would move `station` away from immediately outside the base"
          + " transport; its position is pinned innermost and is not orderable (§8.4)")
    }
  }

  public static func featureNames(_ ordered: [Ordered]) -> [String] {
    return ordered.map { $0.name }
  }

  /// The resolved order in the ARRAY FORM a generated constructor takes,
  /// reserved keys dropped. The resolver runs outermost first; the array
  /// is init order, innermost first, as each wrapper wraps what the
  /// earlier ones left.
  public static func composeFeatures(_ ordered: [Ordered]) -> [Json] {
    return ordered.reversed().map { row in
      var out: [String: Json] = ["name": .str(row.name), "active": .bool(true)]
      for (key, val) in row.entry.asMap ?? [:] where !RESERVED_KEYS.contains(key) {
        out[key] = val
      }
      return .map(out)
    }
  }

  /// sdkgen's list form of options.feature, or a map, as a map and its
  /// declaration order: the list's, or the map's keys.
  public static func featureMap(_ feature: Json) -> ([String: Json], [String]) {
    switch feature {
    case .map(let entries):
      return (entries, Descriptor.sortedKeys(entries))
    case .list(let items):
      var out: [String: Json] = [:]
      var order: [String] = []
      for item in items {
        guard var entry = item.asMap, let name = entry["name"]?.asStr else { continue }
        entry.removeValue(forKey: "name")
        out[name] = .map(entry)
        order.append(name)
      }
      return (out, order)
    default:
      return ([:], [])
    }
  }

  // ---- 8.5, the checker, derived from the descriptor ----

  /// One finding. COLLECTED, never raised: the callers own the throw.
  public struct Fault {
    public let code: String
    public let feature: String
    public let key: String?
    public let message: String
  }

  public static func checkFeatures(_ merged: Json, _ descriptor: Json) -> [Fault] {
    var faults: [Fault] = []

    var byname: [String: Json] = [:]
    for row in descriptor.get("features").asList ?? [] {
      byname[row.get("name").asStr ?? ""] = row
    }
    let declarednames = byname.keys.sorted(by: Descriptor.utf8Less)

    let entries = merged.asMap ?? [:]
    for name in Descriptor.sortedKeys(entries) {
      guard let spec = byname[name] else {
        faults.append(
          Fault(
            code: "station_feature_unknown", feature: name, key: nil,
            message: "the SDK has no feature \"\(name)\"; it declares ["
              + declarednames.joined(separator: ", ") + "]"))
        continue
      }

      guard let fields = entries[name]?.asMap else { continue }
      let defaults = spec.get("options").asMap ?? [:]
      let typed = spec.get("optspec").asMap ?? [:]
      let strict = true == spec.get("strict").asBool
      let declaredkeys = Set(defaults.keys).union(typed.keys).sorted(by: Descriptor.utf8Less)

      for key in Descriptor.sortedKeys(fields) where !RESERVED_KEYS.contains(key) {
        let val = fields[key] ?? .null

        // The type outranks the default, as in sdkgen's option spec, and
        // a null default constrains nothing.
        let want: [String]?
        if let spectype = typed[key] {
          want = specKinds(spectype)
        } else if let found = defaults[key] {
          want = found.isNull ? nil : [featureKind(found)]
        } else {
          // A feature the SDK does not close is $OPEN in its own option
          // spec, so refusing the key would be stricter than the SDK.
          if !strict { continue }
          faults.append(
            Fault(
              code: "station_feature_option", feature: name, key: key,
              message: "feature \"\(name)\" declares no option \"\(key)\"; it declares ["
                + declaredkeys.joined(separator: ", ") + "]"))
          continue
        }

        // sdkgen widens every declared option to admit null.
        if val.isNull { continue }

        let gotkind = featureKind(val)
        if let want = want, !want.contains(gotkind) {
          faults.append(
            Fault(
              code: "station_feature_option", feature: name, key: key,
              message: "feature \"\(name)\" option \"\(key)\" expects "
                + want.joined(separator: " or ") + ", but found \(gotkind): "
                + Descriptor.canonicalSerialize(val)))
        }
      }
    }

    return faults
  }

  /// The fewest alternatives a `$NOF` count requires to admit a value.
  static func leastOf(_ count: Json) -> Double {
    return count.asNum ?? count.get("min").asNum ?? 0
  }

  /// The kinds an `optspec` type admits, or nil when it admits any.
  static func specKinds(_ spec: Json) -> [String]? {
    let head = spec.asList?.first?.asStr ?? ""
    switch spec {
    case .str(let text):
      guard let name = tokenName(text) else { return [featureKind(spec)] }
      return tokenKind(name).map { [$0] }

    // A value has one kind, so the alternatives bound it only when at
    // least one of them has to admit it.
    case .list(let items) where "`$NOF`" == head:
      if 1 > leastOf(1 < items.count ? items[1] : .null) { return nil }
      var kinds: [String] = []
      for alt in items.dropFirst(2) {
        guard let altkinds = specKinds(alt) else { return nil }
        for kind in altkinds where !kinds.contains(kind) {
          kinds.append(kind)
        }
      }
      return kinds

    case .list(let items) where "`$EXACT`" == head:
      var kinds: [String] = []
      for one in items.dropFirst() where !kinds.contains(featureKind(one)) {
        kinds.append(featureKind(one))
      }
      return kinds

    default:
      return [featureKind(spec)]
    }
  }

  static func tokenName(_ text: String) -> String? {
    let bytes = Array(text.utf8)
    guard 4 <= bytes.count, UInt8(ascii: "`") == bytes[0], UInt8(ascii: "$") == bytes[1],
      UInt8(ascii: "`") == bytes[bytes.count - 1]
    else { return nil }
    let inner = bytes[2..<(bytes.count - 1)]
    guard inner.allSatisfy({ UInt8(ascii: "A") <= $0 && $0 <= UInt8(ascii: "Z") }) else {
      return nil
    }
    return String(decoding: inner, as: UTF8.self)
  }

  static func tokenKind(_ name: String) -> String? {
    switch name {
    case "MAP": return "map"
    case "LIST", "ARRAY": return "list"
    case "STRING": return "string"
    case "NUMBER", "INTEGER", "DECIMAL": return "number"
    case "BOOLEAN": return "boolean"
    case "FUNCTION": return "function"
    case "NULL", "NIL": return "null"
    default: return nil
    }
  }

  public static func faultMessages(_ faults: [Fault]) -> String {
    return faults.map { $0.message }.joined(separator: "; ")
  }

  static func featureKind(_ val: Json) -> String {
    switch val {
    case .null: return "null"
    case .list: return "list"
    case .num: return "number"
    case .map: return "map"
    case .bool: return "boolean"
    case .str: return "string"
    }
  }
}
