// The station.json grammar (station design 4.3, 9): normalize a config,
// validate it against spec/config-shape.json with voxgig/struct, and scan
// it for what a shape cannot express. Ports typescript/src/shape.ts.

import Foundation
import VoxgigStruct

public enum Shape {

  /// Profile-level containers. Safe to materialize early either way:
  /// they are containers, and a missing one merges as empty regardless.
  static func profileDefaults() -> [String: Json] {
    return [
      "secrets": .map(["providers": envChain()]),
      "api": .map([:]),
      "sdk": .map([:]),
      "feature": .map([:]),
    ]
  }

  static func envChain() -> Json {
    return .list([.map(["kind": .str("env")])])
  }

  // ---- normalizeConfig ----

  public static func normalizeConfig(_ raw: Json) -> Json {
    guard var out = raw.asMap else { return raw }

    if nil == out["station"] { out["station"] = .num(1) }
    if nil == out["profiles"] { out["profiles"] = .map([:]) }
    guard let rawProfiles = out["profiles"]?.asMap else { return .map(out) }

    var profiles: [String: Json] = [:]
    for (pname, praw) in rawProfiles {
      guard var prof = praw.asMap else {
        profiles[pname] = praw
        continue
      }

      for (key, val) in profileDefaults() where nil == prof[key] {
        prof[key] = val
      }
      if var secrets = prof["secrets"]?.asMap, nil == secrets["providers"] {
        secrets["providers"] = envChain()
        prof["secrets"] = .map(secrets)
      }
      prof["feature"] = normFeatures(prof["feature"] ?? .null)

      for bkey in ["api", "sdk"] {
        guard let rawBlocks = prof[bkey]?.asMap else { continue }
        var blocks: [String: Json] = [:]
        for (ref, braw) in rawBlocks {
          guard var block = braw.asMap else {
            blocks[ref] = braw
            continue
          }
          for (key, val) in Profile.blockDefaults() where nil == block[key] {
            block[key] = val
          }
          block["feature"] = normFeatures(block["feature"] ?? .null)
          blocks[ref] = .map(block)
        }
        prof[bkey] = .map(blocks)
      }

      profiles[pname] = .map(prof)
    }

    out["profiles"] = .map(profiles)
    return .map(out)
  }

  static func normFeatures(_ feature: Json) -> Json {
    guard let entries = feature.asMap else { return feature }
    var out: [String: Json] = [:]
    for (name, entry) in entries {
      if var fields = entry.asMap, nil == fields["active"] {
        fields["active"] = .bool(true)
        out[name] = .map(fields)
      } else {
        out[name] = entry
      }
    }
    return .map(out)
  }

  // ---- validateConfig ----

  /// spec/config-shape.json, compiled in by `make sync-shape`.
  public static var shapeText: String { return configShapeText }

  /// Credential-shaped keys (design 5.2). `secret` is here AND is the one
  /// exempt key - see secretValue; a blanket deny would reject the very
  /// mechanism that keeps values out of the file.
  static let credentialKeys: Set<String> = [
    "apikey", "auth", "authorization", "token",
    "secret", "password", "credential", "bearer",
  ]

  static let credentialSuffix = ["_KEY", "_TOKEN", "_SECRET", "_PASSWORD"]

  static let runBound = 24

  static let budgetKeys: Set<String> = ["concurrency", "rps"]

  /// Throws station_config_invalid (struct's faults and the budget's
  /// together), then station_instance_api, station_feature_reserved and
  /// station_config_secret, in that order. Returns its input.
  @discardableResult
  public static func validateConfig(_ normalized: Json) throws -> Json {
    var errs = structFaults(normalized)
    let scanned = scanConfig(normalized)

    if !errs.isEmpty || !scanned.invalid.isEmpty {
      errs.append(contentsOf: scanned.invalid)
      throw StationError(
        "station_config_invalid", errs.joined(separator: "; ") + renameHint(normalized))
    }
    try Profile.checkKeys(normalized)
    if !scanned.reserved.isEmpty {
      throw StationError("station_feature_reserved", scanned.reserved.joined(separator: "; "))
    }
    if !scanned.secrets.isEmpty {
      throw StationError("station_config_secret", scanned.secrets.joined(separator: "; "))
    }
    return normalized
  }

  // The shape is parsed per call: struct's maps are reference types, and
  // a validate that rewrote a shared shape would reach the next one.
  static func structFaults(_ normalized: Json) -> [String] {
    let shape: Value
    do {
      shape = try JSON.parse(configShapeText)
    } catch {
      return ["the compiled config shape is not valid JSON: \(error)"]
    }
    let inj = Injection(val: .noval, parent: .noval)
    inj.errs = VList()
    do {
      _ = try VoxgigStruct.validate(toValue(normalized), shape, inj)
    } catch {
      inj.errs.items.append(.string("\(error)"))
    }
    return inj.errs.items.map { fault in
      if case .string(let text) = fault { return text }
      return JSON.stringify(fault)
    }
  }

  static func renameHint(_ cfg: Json) -> String {
    let profiles = cfg.get("profiles").asMap ?? [:]
    let hit = Descriptor.sortedKeys(profiles).filter { profiles[$0]?.has("plugin") ?? false }
    if hit.isEmpty { return "" }
    return "; rename `plugin` to `sdk` in "
      + hit.map { "profiles." + $0 }.joined(separator: ", ")
      + " - the keys are unchanged, an untagged ref IS an api slug (§3.4)"
  }

  struct Scanned {
    var secrets: [String] = []
    var reserved: [String] = []
    var invalid: [String] = []
  }

  // Keys are walked sorted: the map has no other order to offer, and a
  // corpus entry with several faults lists them in that order.
  static func scanConfig(_ cfg: Json) -> Scanned {
    var out = Scanned()
    let profiles = cfg.get("profiles").asMap ?? [:]
    for pname in Descriptor.sortedKeys(profiles) {
      guard let prof = profiles[pname], prof.isMap else { continue }
      let ppath = "profiles." + pname

      checkFeatures(prof.get("feature"), ppath + ".feature", &out)

      for bkey in ["api", "sdk"] {
        guard let blocks = prof.get(bkey).asMap else { continue }
        for ref in Descriptor.sortedKeys(blocks) {
          guard let block = blocks[ref], block.isMap else { continue }
          let bpath = ppath + "." + bkey + "." + ref

          if block.has("secret") {
            secretNames(block.get("secret"), bpath + ".secret", &out)
          }
          if let base = block.get("base").asStr {
            userinfo(base, bpath + ".base", &out.secrets)
          }
          scan(block.get("options"), bpath + ".options", &out)
          checkFeatures(block.get("feature"), bpath + ".feature", &out)
          checkPolicy(block.get("policy"), bpath + ".policy", &out.invalid)
        }
      }
    }
    return out
  }

  /// A feature map at any level. `station` is reserved: station composes
  /// its own wrap, and a config that reconfigures it asks for a state the
  /// ordering rules cannot express (design 8.4).
  static func checkFeatures(_ feature: Json, _ path: String, _ out: inout Scanned) {
    guard let entries = feature.asMap else { return }
    for name in Descriptor.sortedKeys(entries) {
      if "station" == name {
        out.reserved.append(
          path + ".station is reserved: station composes its own wrap and it "
            + "cannot be configured from station.json")
      }
      scan(entries[name] ?? .null, path + "." + name, &out)
    }
  }

  static func checkPolicy(_ policy: Json, _ path: String, _ invalid: inout [String]) {
    guard let budget = policy.get("budget").asMap else { return }
    let unknown = Descriptor.sortedKeys(budget).filter { !budgetKeys.contains($0) }
    if !unknown.isEmpty {
      invalid.append(
        "Unexpected keys at field " + path + ".budget: " + unknown.joined(separator: ", "))
    }
  }

  /// Recursive over every nested map and list: a credential one level
  /// down is the case a top-level scan misses.
  static func scan(_ node: Json, _ path: String, _ out: inout Scanned) {
    switch node {
    case .list(let items):
      for (index, item) in items.enumerated() {
        scan(item, path + "." + String(index), &out)
      }
    case .str(let text):
      userinfo(text, path, &out.secrets)
    case .map(let entries):
      for key in Descriptor.sortedKeys(entries) {
        let kpath = path + "." + key
        let val = entries[key] ?? .null

        if "feature" == key {
          out.reserved.append(
            kpath + " is reserved: configure features under the block's own "
              + "`feature` key, not through `options`")
          continue
        }
        if "secret" == key.lowercased() {
          secretValue(val, kpath, &out.secrets)
          continue
        }
        if credentialKey(key) {
          out.secrets.append(
            kpath + " is a credential-shaped key: station.json holds secret "
              + "NAMES, never values (§5.2)")
          continue
        }
        scan(val, kpath, &out)
      }
    default:
      return
    }
  }

  static func credentialKey(_ key: String) -> Bool {
    let low = String(key.lowercased().unicodeScalars.filter { isAsciiAlnum($0) })
    if credentialKeys.contains(low) { return true }
    let token = Descriptor.envToken(key)
    return credentialSuffix.contains { token.hasSuffix($0) }
  }

  /// One name, or one per credential position.
  static func secretNames(_ val: Json, _ path: String, _ out: inout Scanned) {
    guard let items = val.asList else {
      secretValue(val, path, &out.secrets)
      return
    }
    if 2 < items.count {
      out.invalid.append(
        path + " lists " + String(items.count) + " secret names, but an instance has "
          + "at most two credentials (§5.1)")
    }
    for (index, item) in items.enumerated() {
      secretValue(item, path + "." + String(index), &out.secrets)
    }
  }

  static func secretValue(_ val: Json, _ path: String, _ secrets: inout [String]) {
    guard let text = val.asStr else {
      secrets.append(path + " must be a secret name (a string), but found " + kindOf(val))
      return
    }
    if !SecretBroker.validname(text) {
      secrets.append(
        path + " is not a valid sekreto name, so it cannot be a name and must "
          + "not be a value: " + Descriptor.canonicalSerialize(val))
      return
    }
    if unbrokenRun(text) {
      secrets.append(
        path + " contains an unbroken alphanumeric run of " + String(runBound)
          + " or more characters, which is not a name anybody writes")
    }
  }

  static func unbrokenRun(_ text: String) -> Bool {
    var run = 0
    for scalar in text.unicodeScalars {
      run = isAsciiAlnum(scalar) ? run + 1 : 0
      if runBound <= run { return true }
    }
    return false
  }

  /// One rule about values rather than keys, because the proxy feature
  /// makes it concrete: `http://user:pass@proxy.internal:8080`. The
  /// userinfo is what precedes the authority's last `@`, and it carries a
  /// credential when its user or its password is not empty.
  static func userinfo(_ val: String, _ path: String, _ secrets: inout [String]) {
    guard let authority = authorityOf(val), let at = authority.lastIndex(of: "@") else {
      return
    }
    let info = authority[..<at]
    let colon = info.firstIndex(of: ":")
    let user = colon.map { info[..<$0] } ?? info
    let pass = colon.map { info[info.index(after: $0)...] } ?? ""
    if !user.isEmpty || !pass.isEmpty {
      secrets.append(
        path + " is a URL carrying userinfo, which puts a credential in the "
          + "config file; use the proxy feature's `fromEnv` option instead (§8.6)")
    }
  }

  // The authority of `scheme://authority...`, the scheme being a letter
  // then letters, digits, `+`, `.` or `-`; nil for any other string.
  static func authorityOf(_ val: String) -> Substring? {
    guard let sep = val.range(of: "://") else { return nil }
    let scheme = val[..<sep.lowerBound].unicodeScalars
    guard let head = scheme.first, isAsciiAlpha(head),
      scheme.allSatisfy({ isAsciiAlnum($0) || "+" == $0 || "." == $0 || "-" == $0 })
    else {
      return nil
    }
    let rest = val[sep.upperBound...]
    let end = rest.firstIndex { "/" == $0 || "?" == $0 || "#" == $0 } ?? rest.endIndex
    return rest[..<end]
  }

  static func isAsciiAlpha(_ scalar: Unicode.Scalar) -> Bool {
    return ("a" <= scalar && scalar <= "z") || ("A" <= scalar && scalar <= "Z")
  }

  static func isAsciiAlnum(_ scalar: Unicode.Scalar) -> Bool {
    return isAsciiAlpha(scalar) || ("0" <= scalar && scalar <= "9")
  }

  /// The shape kind struct itself would name.
  static func kindOf(_ val: Json) -> String {
    switch val {
    case .null: return "null"
    case .list: return "list"
    case .map: return "object"
    case .bool: return "boolean"
    case .str: return "string"
    case .num(let num): return whole(num) ? "integer" : "decimal"
    }
  }

  static func whole(_ num: Double) -> Bool {
    return num.isFinite && num == num.rounded(.towardZero)
  }

  // ---- the value seam: station's Json to struct's Value ----

  // A map's keys cross sorted, the only order an unordered map can give.
  // An integral number crosses as an integer, as `$INTEGER` and `$EXACT`
  // read it in every port where JSON has one number type.
  static func toValue(_ val: Json) -> Value {
    switch val {
    case .null: return .null
    case .bool(let flag): return .bool(flag)
    case .num(let num):
      return whole(num) && -9.2e18 < num && num < 9.2e18 ? .int(Int64(num)) : .double(num)
    case .str(let text): return .string(text)
    case .list(let items): return .list(VList(items.map { toValue($0) }))
    case .map(let entries):
      return .map(VMap(Descriptor.sortedKeys(entries).map { ($0, toValue(entries[$0] ?? .null)) }))
    }
  }
}
