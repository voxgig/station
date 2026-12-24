// station.json loading and profile resolution (station design 3.5): one
// total order, identical in every library, pinned by the `instance`
// corpus section. Design 3.3's merge is ONE FLAT LEFT-TO-RIGHT
// interleave over the api and sdk block levels, run on voxgig/plugin's
// option ladder, EXCEPT secrets.providers, which replaces wholesale -
// chain order decides which store wins, so a positional merge would be
// actively dangerous (design 5.2, 11).
//
// A port of typescript/src/profile.ts, which is canonical.

import Foundation
import VoxgigStationPlugin

public enum Profile {

  /// station.json lookup: cwd upward to the repo root, then
  /// ~/.voxgig/station.json (design 3.5). A repo root is where .git
  /// lives; with no repo the walk stops at the filesystem root.
  public static func findConfigFile(_ from: String?) -> String? {
    let fm = FileManager.default
    var dir = URL(fileURLWithPath: (from?.isEmpty ?? true)
      ? fm.currentDirectoryPath : from!).standardizedFileURL.path

    while true {
      let candidate = dir + "/station.json"
      if fm.fileExists(atPath: candidate) {
        return candidate
      }
      let atRepoRoot = fm.fileExists(atPath: dir + "/.git")
      let parent = (dir as NSString).deletingLastPathComponent
      if atRepoRoot || parent == dir || parent.isEmpty {
        break
      }
      dir = parent
    }

    let home = NSHomeDirectory() + "/.voxgig/station.json"
    return fm.fileExists(atPath: home) ? home : nil
  }

  /// The parsed station.json, or nil when none is found.
  public static func loadConfig(_ from: String?) throws -> Json? {
    guard let file = findConfigFile(from) else {
      return nil
    }
    guard let data = FileManager.default.contents(atPath: file) else {
      return nil
    }
    // RFC 8259 8.1: the text is UTF-8. Foundation can drop a byte order
    // mark while decoding, so it is refused before the decode.
    if data.starts(with: [0xEF, 0xBB, 0xBF]) {
      throw StationError(
        "station_config_invalid",
        "station.json at " + file + " is not valid JSON: it begins with a byte order mark")
    }
    guard let text = String(data: data, encoding: .utf8) else {
      throw StationError("station_config_invalid", "station.json at " + file + " is not UTF-8")
    }
    return try parseConfig(text, file)
  }

  /// Decodes station.json text; a non-nil file names it in a refusal. A
  /// file that is not JSON is a config error, not a raw JsonError escaping
  /// open(). Decoders disagree about an unpaired surrogate escape, which
  /// I-JSON forbids, so the text is scanned before it is decoded.
  public static func parseConfig(_ text: String, _ file: String? = nil) throws -> Json {
    let place = "station.json" + (file.map { " at " + $0 } ?? "")
    if let literal = unpairedSurrogate(text) {
      throw StationError(
        "station_config_invalid", place + " has an unpaired surrogate escape in " + literal)
    }
    do {
      return try Json.parse(text)
    } catch {
      throw StationError(
        "station_config_invalid",
        place + " is not valid JSON: " + ((error as? JsonError)?.message ?? "\(error)"))
    }
  }

  // The first closed string literal, quotes included, holding a \u escape
  // for a surrogate that is not half of an escaped pair. Read by byte: no
  // byte of a multibyte character is a quote or a backslash.
  static func unpairedSurrogate(_ text: String) -> String? {
    let bytes = Array(text.utf8)
    var start = -1
    var unpaired = false
    var i = 0
    while i < bytes.count {
      let byte = bytes[i]
      if -1 == start {
        if 0x22 == byte {
          start = i
          unpaired = false
        }
      } else if 0x22 == byte {
        if unpaired {
          return String(decoding: bytes[start...i], as: UTF8.self)
        }
        start = -1
      } else if 0x5C == byte {
        let unit = escapedUnit(bytes, i)
        if isHighSurrogate(unit) && isLowSurrogate(escapedUnit(bytes, i + 6)) {
          i += 11
        } else if isHighSurrogate(unit) || isLowSurrogate(unit) {
          unpaired = true
          i += 5
        } else {
          i += 1
        }
      }
      i += 1
    }
    return nil
  }

  static func escapedUnit(_ bytes: [UInt8], _ at: Int) -> Int {
    guard at + 6 <= bytes.count, 0x5C == bytes[at], 0x75 == bytes[at + 1] else {
      return -1
    }
    var unit = 0
    for byte in bytes[(at + 2)..<(at + 6)] {
      switch byte {
      case 0x30...0x39: unit = unit * 16 + Int(byte - 0x30)
      case 0x41...0x46: unit = unit * 16 + Int(byte - 0x37)
      case 0x61...0x66: unit = unit * 16 + Int(byte - 0x57)
      default: return -1
      }
    }
    return unit
  }

  static func isHighSurrogate(_ unit: Int) -> Bool {
    return 0xD800 <= unit && unit <= 0xDBFF
  }

  static func isLowSurrogate(_ unit: Int) -> Bool {
    return 0xDC00 <= unit && unit <= 0xDFFF
  }

  /// Profile selection: the open() option, else VOXGIG_STATION_PROFILE,
  /// else 'default' (design 3.5 - open() opts win over env vars, which
  /// win over station.json).
  public static func selectProfile(_ optProfile: String?) -> String {
    if let opt = optProfile, !opt.isEmpty {
      return opt
    }
    if let env = SecretBroker.envValue("VOXGIG_STATION_PROFILE"), !env.isEmpty {
      return env
    }
    return "default"
  }

  /// The one block key carrying the timing rule: its default is applied
  /// AFTER the merge, never before (design 3.3, 4.2).
  public static let MERGE_SENSITIVE: [String] = ["active"]

  /// The block defaults, allocated FRESH per application so no two
  /// instances ever share one `feature` map. `active` is a real JSON
  /// boolean - the corpus compares the serialized value.
  static func blockDefaults() -> [String: Json] {
    return [
      "active": .bool(true),
      "feature": .map([:]),
    ]
  }

  /// The api half of a ref: the substring before the first `$`; an
  /// untagged ref IS an api slug (design 3.4). LEXICAL, and that is the
  /// point: under the old free-form identity which api an instance used
  /// was itself a merged value, so a port that got the phasing wrong
  /// silently picked another api's defaults.
  public static func refapi(_ ref: String) -> String {
    if let at = ref.firstIndex(of: "$") {
      return String(ref[..<at])
    }
    return ref
  }

  /// The block that governs an instance: its own, else its api's.
  public static func blockOf(_ profile: Json, _ ref: String) -> Json {
    let own = profile.get("sdk").get(ref)
    return own.isNull ? profile.get("api").get(refapi(ref)) : own
  }

  /// Design 3.5 for a named instance: the block's `options`, then its
  /// `base` (steps 3-6), under the caller's options (step 9), per
  /// top-level key.
  public static func instanceOptions(_ block: Json, _ opts: Json) -> Json {
    var out = block.get("options").asMap ?? [:]
    let base = block.get("base")
    if !base.isNull {
      out["base"] = base
    }
    for (key, entry) in opts.asMap ?? [:] {
      out[key] = entry
    }
    return .map(out)
  }

  /// A block merges one key at a time: an overlay's `policy` REPLACES
  /// the base's rather than merging `hosts` into it, as an allowlist
  /// that widens because two precedence levels merged is the failure
  /// this rule prevents (design 3.3). plugin merges maps deeply unless
  /// the shape says otherwise, so every map-valued block key replaces,
  /// and a test holds this list to the grammar.
  public static let BLOCK_REPLACES: [String] = ["options", "policy", "agent", "feature"]

  static func blockShape() -> VoxgigStationPlugin.Value {
    var out: [String: VoxgigStationPlugin.Value] = [:]
    for key in BLOCK_REPLACES {
      out[key] = .map(["$MERGE": .str("replace")])
    }
    return .map(out)
  }

  static func toPlugin(_ val: Json) -> VoxgigStationPlugin.Value {
    switch val {
    case .null: return .null
    case .bool(let flag): return .bool(flag)
    case .num(let num): return .num(num)
    case .str(let text): return .str(text)
    case .list(let items): return .list(items.map(toPlugin))
    case .map(let entries): return .map(entries.mapValues(toPlugin))
    }
  }

  static func fromPlugin(_ val: VoxgigStationPlugin.Value) -> Json {
    switch val {
    case .null, .opaque: return .null
    case .bool(let flag): return .bool(flag)
    case .num(let num): return .num(num)
    case .str(let text): return .str(text)
    case .list(let items): return .list(items.map(fromPlugin))
    case .map(let entries): return .map(entries.mapValues(fromPlugin))
    }
  }

  /// A level's blocks as plugin reads them, each as its options. A
  /// value that is no map is no block, and contributes nothing.
  static func blocks(_ level: Json) -> VoxgigStationPlugin.Value {
    var out: [String: VoxgigStationPlugin.Value] = [:]
    for (key, block) in level.asMap ?? [:] where block.isMap {
      out[key] = .map(["options": toPlugin(block)])
    }
    return .map(out)
  }

  /// The ladder's document: api blocks are definition defaults, sdk
  /// blocks instances, and the selected profile the overlay.
  static func ladderDoc(
    _ pname: String, _ baseApi: Json, _ baseSdk: Json, _ overApi: Json, _ overSdk: Json
  ) -> VoxgigStationPlugin.Value {
    return .map([
      "default": blocks(baseApi),
      "instance": blocks(baseSdk),
      "profile": .map([
        pname: .map(["default": blocks(overApi), "instance": blocks(overSdk)])
      ]),
    ])
  }

  static func ladder(
    _ ref: String, _ pname: String, _ doc: VoxgigStationPlugin.Value
  ) throws -> [String: Json] {
    do {
      let block = try VoxgigStationPlugin.Config.resolveOptions(
        .map([
          "ref": .str(ref), "shape": blockShape(), "profile": .str(pname), "doc": doc,
        ]))
      return fromPlugin(block).asMap ?? [:]
    } catch let err as PluginError {
      throw StationError("station_instance_api", err.message)
    }
  }

  /// Sorted union of the keys of every map argument (non-maps skipped).
  /// Named apart from Descriptor.sortedKeys, the single-map sort.
  static func mergedKeys(_ maps: Json...) -> [String] {
    var keys = Set<String>()
    for m in maps {
      if let entries = m.asMap {
        keys.formUnion(entries.keys)
      }
    }
    return keys.sorted(by: Descriptor.utf8Less)
  }

  /// Each key is what its map is keyed by: an `sdk` key a canonical ref,
  /// an `api` key a name (design 3.1). A key that is neither could never
  /// be reached by the ref an SDK binds under. Every profile is checked,
  /// sorted, so every port reports the same faults in the same order.
  static func checkKeys(_ config: Json) throws {
    var faults: [String] = []
    let profiles = config.get("profiles")
    for pname in mergedKeys(profiles) {
      let prof = profiles.get(pname)
      if !prof.isMap {
        continue
      }
      let place = "profile \"\(pname)\" "

      for key in mergedKeys(prof.get("api")) where !Station.checkInstanceName(key) {
        faults.append(
          "\(place)api \"\(key)\": an api block is keyed by a name, and \(Station.nameRule) (§3.1)")
      }

      for key in mergedKeys(prof.get("sdk")) {
        var name = key
        var tag = ""
        let cut = key.firstIndex(of: "$")
        if let cut = cut {
          name = String(key[..<cut])
          tag = String(key[key.index(after: cut)...])
        }
        if !Station.checkInstanceName(name) {
          faults.append(
            "\(place)sdk \"\(key)\": invalid instance name \"\(name)\": \(Station.nameRule) (§6.1)")
        } else if nil != cut && tag.isEmpty {
          faults.append(
            "\(place)sdk \"\(key)\": an empty tag is written without its `$`, so the key is \"\(name)\" (§6.1)")
        } else if !Station.checkInstanceTag(tag) {
          faults.append(
            "\(place)sdk \"\(key)\": invalid instance tag \"\(tag)\": \(Station.tagRule) (§6.1)")
        }
      }
    }
    if !faults.isEmpty {
      throw StationError("station_instance_api", faults.joined(separator: "; "))
    }
  }

  /// Merge the base profile ('default') with the selected overlay, on
  /// plugin's option ladder: each `api` block is a definition default
  /// and each `sdk` block an instance, in the base and then in the
  /// overlay.
  ///
  /// Design 3.3's total order for the two block levels, lowest
  /// precedence first:
  ///
  ///   base.api[<api>] + base.sdk[<ref>] + overlay.api[<api>] + overlay.sdk[<ref>]
  ///
  /// PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE
  /// FLAT LEFT-TO-RIGHT MERGE. It must not be reorganized into
  /// "collapse each namespace, then put instance over api" - that lets
  /// every instance value beat every api value, so a production
  /// `api.stripe.policy` would fail to override a default profile's
  /// `sdk.stripe$test.policy`, silently keeping the wider allowlist in
  /// production.
  ///
  /// `secrets.providers` replaces wholesale, never merges (design 3.5,
  /// 5.2). Returns {name, providers, api, sdk}; a configured secret
  /// name sekreto rejects, or a derived-name collision, fails here at
  /// profile load rather than first request (design 14).
  public static func resolveProfile(_ config: Json, _ profileName: String) throws -> Json {
    // plugin canonicalises every key it reads: a key it would refuse is
    // refused here first, in station's terms.
    try checkKeys(config)

    let profiles = config.get("profiles")
    let base = profiles.get("default")
    let overlay: Json = "default" == profileName ? .map([:]) : profiles.get(profileName)

    var providers = overlay.get("secrets").get("providers")
    if nil == providers.asList {
      providers = base.get("secrets").get("providers")
    }
    if nil == providers.asList {
      providers = .list([.map(["kind": .str("env")])])
    }

    let baseApi = base.get("api")
    let overApi = overlay.get("api")
    let baseSdk = base.get("sdk")
    let overSdk = overlay.get("sdk")
    let pname = "default" == profileName ? "" : profileName

    // The api-level defaults in effect for this profile, keyed by api
    // slug. A REPORT, not an input to the instance merge below -
    // collapsing each namespace first and composing at the end is the
    // exact algorithm design 3.3 forbids - and it takes NO block
    // defaults.
    var api: [String: Json] = [:]
    let apiDoc = ladderDoc(pname, baseApi, .null, overApi, .null)
    for slug in mergedKeys(baseApi, overApi) {
      api[slug] = .map(try ladder(slug, pname, apiDoc))
    }

    // Instances, keyed by REF. An api block declares no instance of its
    // own (design 3.1), so the ref set comes from the two sdk maps
    // alone.
    var sdk: [String: Json] = [:]
    let sdkDoc = ladderDoc(pname, baseApi, baseSdk, overApi, overSdk)
    for ref in mergedKeys(baseSdk, overSdk) {
      var merged = try ladder(ref, pname, sdkDoc)

      // Defaults are applied ONCE, to the fully merged instance. Had
      // the overlay block carried a synthesized `active` into the
      // merge, a one-key environment override would silently re-enable
      // an integration the base declared inactive. Key MEMBERSHIP, not
      // isNull on a get: an explicit false, {} - or JSON null - must
      // survive the merge untouched.
      for (key, entry) in blockDefaults() where nil == merged[key] {
        merged[key] = entry
      }

      sdk[ref] = .map(merged)
    }

    try checksecrets(sdk, profileName)

    return .map([
      "name": .str(profileName),
      "providers": .list((providers.asList ?? []).map(textValues)),
      "api": .map(api),
      "sdk": .map(sdk),
    ])
  }

  // sekreto's memory store takes text. A null is no value, and stays one.
  private static func textValues(_ provider: Json) -> Json {
    guard case .map(var spec) = provider, case .map(let held)? = spec["values"] else {
      return provider
    }
    spec["values"] = .map(held.mapValues { $0.isNull ? .null : .str(Attach.stringText($0)) })
    return .map(spec)
  }

  /// A configured secret name sekreto would reject is caught at profile
  /// load, not first request (design 14 station_secret_name) - and then
  /// the RESOLVED names are checked for uniqueness, because envToken is
  /// LOSSY: it collapses any run of non-alphanumerics to `_`, so
  /// `stripe$test` and an untagged instance of a `stripe-test` api both
  /// derive `stripe_test.apikey` and would silently share one
  /// credential.
  ///
  /// Two instances that EXPLICITLY name one secret are not a collision -
  /// that is the shared-key case the api-level `secret` exists for. Both
  /// positions count, the second derived as `.secret` (design 5.1).
  private static func checksecrets(_ sdk: [String: Json], _ profileName: String) throws {
    let refs = sdk.keys.sorted(by: Descriptor.utf8Less)

    for ref in refs {
      let secret = sdk[ref]?.get("secret") ?? .null
      if !secret.isNull {
        try Descriptor.checkSecret(secret, "profile \"" + profileName + "\" sdk \"" + ref + "\": ")
      }
    }

    // Every first name before any second, so a collision of first names
    // reads the same whatever the second names hold.
    var seen: [String: (ref: String, index: Int, derived: Bool)] = [:]
    for index in Descriptor.secretOrdinals.indices {
      for ref in refs {
        let written = Descriptor.writtenSecret(sdk[ref]?.get("secret") ?? .null, index)
        let derived = nil == written
        let name = written ?? Descriptor.secretnameDefault(ref, index)

        guard let prior = seen[name] else {
          seen[name] = (ref: ref, index: index, derived: derived)
          continue
        }
        if derived || prior.derived {
          throw StationError(
            "station_secret_collision",
            prior.ref == ref
              ? "profile \"" + profileName + "\": instance \"" + ref + "\" resolves "
                + "both its credentials to secret name \"" + name + "\", so they "
                + "would be one value; name the second explicitly too, as a list (§5.1)"
              : "profile \"" + profileName + "\": instances "
                + credentialOf(prior.ref, prior.index) + " and " + credentialOf(ref, index)
                + " both resolve to secret name \"" + name + "\", so they would share "
                + "one credential; name it explicitly on each, or at the api level to "
                + "share it deliberately (§5.1)")
        }
      }
    }
  }

  private static func credentialOf(_ ref: String, _ index: Int) -> String {
    return "\"" + ref + "\"" + (0 == index ? "" : " (second credential)")
  }
}
