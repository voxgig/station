// The descriptor normalizer and canonical serializer (station design 4):
// a generated SDK's embedded config, normalized into descriptor v1 - a
// VIEW over the config, never a second model - plus the one canonical
// byte serialization every port must agree on.
//
// A port of typescript/src/descriptor.ts, which is canonical.

import Foundation

public enum Descriptor {

  /// The ONLY way to build an env-var token in station, mirroring
  /// sdkgen's packageMeta envToken exactly: 'gnarly-pets' ->
  /// 'GNARLY_PETS'. The `secretname` corpus section pins the round-trip
  /// against sekreto's envkey() and sdkgen's envName() - the one place
  /// three grammars meet.
  public static func envToken(_ name: String?) -> String {
    var out = ""
    var pendingSep = false
    for scalar in (name ?? "").uppercased().unicodeScalars {
      let isToken = ("A" <= scalar && scalar <= "Z") || ("0" <= scalar && scalar <= "9")
      if isToken {
        if pendingSep && !out.isEmpty {
          out.append("_")
        }
        pendingSep = false
        out.unicodeScalars.append(scalar)
      } else {
        pendingSep = true
      }
    }
    return out
  }

  /// The default sekreto name for a plugin's credential at a position
  /// (design 5.1): envToken(slug) lowercased, plus '.apikey', or '.secret'
  /// for the second. sekreto's envkey() then yields exactly the env var
  /// the SDK's README documents: gnarly_pets.apikey -> GNARLY_PETS_APIKEY.
  public static func secretnameDefault(_ slug: String, _ index: Int = 0) -> String {
    return envToken(slug).lowercased() + (1 == index ? ".secret" : ".apikey")
  }

  /// A block's `secret` names credentials by position; a string is a
  /// list of one.
  public static func writtenSecret(_ secret: Json, _ index: Int) -> String? {
    var name = 0 == index ? secret : .null
    if let items = secret.asList {
      name = index < items.count ? items[index] : .null
    }
    guard let text = name.asStr, !text.isEmpty else { return nil }
    return text
  }

  public static let secretOrdinals = ["first", "second"]

  /// A profile's `secret` and the station feature's option are checked
  /// alike: one name, or a list of at most two, each a name sekreto
  /// accepts.
  public static func checkSecret(_ secret: Json, _ prefix: String) throws {
    guard let items = secret.asList else {
      if !SecretBroker.validname(secret.asStr) {
        throw StationError(
          "station_secret_name",
          prefix + "secret name rejected by sekreto: " + canonicalSerialize(secret))
      }
      return
    }
    if secretOrdinals.count < items.count {
      throw StationError(
        "station_config_invalid",
        prefix + "secret lists " + String(items.count) + " secret names, but an "
          + "instance has at most two credentials (§5.1)")
    }
    for (index, name) in items.enumerated() where !SecretBroker.validname(name.asStr) {
      throw StationError(
        "station_secret_name",
        prefix + secretOrdinals[index] + " secret name rejected by sekreto: "
          + canonicalSerialize(name))
    }
  }

  /// The station feature's own `secret` option: unset when null or '', its
  /// default, and otherwise checked, since the SDK passes any value
  /// through.
  public static func secretOption(_ ref: String, _ option: Json) throws -> Json? {
    if option.isNull || "" == option.asStr {
      return nil
    }
    try checkSecret(option, "instance \"" + ref + "\" feature \"station\" option \"secret\": ")
    return option
  }

  /// The name of an instance's credential at a position: the one its
  /// block's `secret` writes there, else the one derived from its ref.
  public static func secretnameOf(_ ref: String, _ index: Int, _ secret: Json) -> String {
    return writtenSecret(secret, index) ?? secretnameDefault(ref, index)
  }

  /// The option replaces the block's whole wherever it is set.
  public static func secretnameOf(
    _ ref: String, _ index: Int, _ secret: Json, _ option: Json
  ) throws -> String {
    let governing = try secretOption(ref, option) ?? secret
    return secretnameOf(ref, index, governing)
  }

  /// The kinds of credential station knows how to place.
  static let kinds: Set<String> = ["apikey", "bearer", "basic", "hmac"]

  // Best-effort slug from a camel name, for SDKs whose embedded config
  // predates main.slug (design 4 legacy sentinels). The hyphen caveat is
  // real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT 'voxgig-solardemo'
  // - callers surface a warning event when this path is taken.
  static func legacySlug(_ name: String) -> String {
    return name.lowercased()
  }

  /// Normalize a generated SDK's embedded config into descriptor v1
  /// (design 4). The config is the one every SDK carries (Config.main /
  /// .feature / .options / .entity); the descriptor is a VIEW over it.
  /// Returns the descriptor plus any legacy warnings.
  public static func normalizeDescriptor(
    _ config: Json, _ activeFeatures: Json
  ) -> (descriptor: Json, warnings: [String]) {
    var warnings: [String] = []
    let main = config.get("main")
    let options = config.get("options")

    let name = main.text("name") ?? ""
    var slug = main.text("slug") ?? ""
    if slug.isEmpty {
      slug = legacySlug(name)
      warnings.append(
        "descriptor: legacy config has no main.slug; derived \"" + slug
          + "\" from the camel name - hyphens in the original name are lost")
    }

    let version = jsonText(main.get("version")) ?? "0.0.0"
    let target = jsonText(main.get("target")) ?? "unknown"

    var server: [Json] = []
    let variable = options.get("server").get("variable")
    if let svr = variable.isMap ? variable.asMap : options.get("server").asMap {
      for key in sortedKeys(svr) {
        server.append(.map([
          "name": .str(key),
          "value": .str(jsonText(svr[key] ?? .null) ?? ""),
        ]))
      }
    }

    let auth = authOf(config, slug)

    var entities: [String: Json] = [:]
    if let entdefs = config.get("entity").asMap {
      for ename in sortedKeys(entdefs) {
        let e = entdefs[ename] ?? .null

        var fields: [String: Json] = [:]
        if let fdefs = e.get("fields").asList {
          for f in fdefs {
            guard let fname = f.get("name").asStr else { continue }
            var field: [String: Json] = ["kind": .str(f.text("kind") ?? kindOf(f.get("type")))]
            if true == f.get("req").asBool {
              field["req"] = .bool(true)
            }
            fields[fname] = .map(field)
          }
        }

        var ops: [String: Json] = [:]
        if let opdefs = e.get("op").asMap {
          for opname in sortedKeys(opdefs) {
            let op = opdefs[opname] ?? .null
            var points: [Json] = []
            if let pdefs = op.get("points").asList {
              for p in pdefs {
                var path = p.get("orig")
                if path.isNull {
                  path = p.get("path")
                }

                var params: [Json] = []
                if let parts = p.get("parts").asList {
                  for part in parts {
                    if let param = paramOf(part) {
                      params.append(.str(param))
                    }
                  }
                }

                var point: [String: Json] = [
                  "method": .str(p.get("method").asStr ?? ""),
                  "path": .str(jsonText(path) ?? ""),
                  "params": .list(params),
                ]
                if p.has("select"), !p.get("select").isNull {
                  point["select"] = p.get("select")
                }
                points.append(.map(point))
              }
            }
            ops[opname] = .map(["points": .list(points)])
          }
        }

        entities[ename] = .map([
          "fields": .map(fields),
          "ops": .map(ops),
        ])
      }
    }

    // Design 7.4: each row carries the feature's declared schema and its
    // transport role.
    var features: [Json] = []
    if let featdefs = config.get("feature").asMap {
      for fname in sortedKeys(featdefs) {
        let active = true == activeFeatures.get(fname).get("active").asBool
        let fdef = featdefs[fname] ?? .null
        var row: [String: Json] = [
          "name": .str(fname),
          "active": .bool(active),
        ]
        for key in ["options", "optspec"] where fdef.get(key).isMap {
          row[key] = fdef.get(key)
        }
        if let strict = fdef.get("strict").asBool {
          row["strict"] = .bool(strict)
        }
        if let transport = jsonText(fdef.get("transport")) {
          row["transport"] = .str(transport)
        }
        features.append(.map(row))
      }
    }

    let descriptor: Json = .map([
      "station": .num(1),
      "name": .str(name),
      "slug": .str(slug),
      "envtoken": .str(envToken(slug)),
      "version": .str(version),
      "target": .str(target),
      "base": .str(options.get("base").asStr ?? ""),
      "server": .list(server),
      "auth": auth,
      "entities": .map(entities),
      "features": .list(features),
    ])

    return (descriptor, warnings)
  }

  // sdkgen writes `name` and `in` only where they differ from a header
  // named Authorization; 5.0.0 writes `in` on the scheme alone.
  static func authOf(_ config: Json, _ slug: String) -> Json {
    let opts = config.get("options").get("auth")
    let active = opts.isMap && false != opts.get("active").asBool
    var auth: [String: Json] = [
      "active": .bool(active),
      "prefix": .str(opts.get("prefix").asStr ?? ""),
      "secretname": .str(secretnameDefault(slug)),
      "credential": .list([]),
    ]
    if !active {
      return .map(auth)
    }

    let primary = primaryScheme(config)
    if let name = opts.text("name") {
      auth["name"] = .str(name)
    }
    let place = opts.text("in") ?? primary.get("auth").get("in").asStr
    if let place = place, !place.isEmpty {
      auth["in"] = .str(place)
    }
    let kind = credentialKind(primary.get("kind").asStr, opts, place)
    auth["kind"] = .str(kind)

    var options = ["apikey"]
    if let needs = config.get("needs").asList, !needs.isEmpty {
      options = needs.prefix(2).map { $0.asStr ?? jsonText($0) ?? canonicalSerialize($0) }
    } else if "basic" == kind {
      options = ["apikey", "secret"]
    }
    auth["credential"] = .list(
      options.enumerated().map { at, option in
        .map(["option": .str(option), "secretname": .str(secretnameDefault(slug, at))])
      })
    return .map(auth)
  }

  // The scheme whose `needs` are the config's, else the first.
  static func primaryScheme(_ config: Json) -> Json {
    let schemes = (config.get("schemes").asList ?? []).filter { $0.isMap }
    let needs = canonicalSerialize(config.get("needs"))
    return schemes.first {
      nil != $0.get("needs").asList && canonicalSerialize($0.get("needs")) == needs
    } ?? schemes.first ?? .null
  }

  static func credentialKind(_ declared: String?, _ opts: Json, _ place: String?) -> String {
    if let declared = declared, kinds.contains(declared) {
      return declared
    }
    if true == opts.get("basic").asBool {
      return "basic"
    }
    let prefix = (opts.get("prefix").asStr ?? "").lowercased()
    if "bearer" == prefix && (nil == place || "header" == place) {
      return "bearer"
    }
    return "apikey"
  }

  /// Canonical serialization (design 4): UTF-8, object keys sorted
  /// bytewise, no insignificant whitespace, minimal JSON escaping. The
  /// proxy dedupes registrations by a hash of this, so every language
  /// must produce identical bytes - the `canonical-serialize` corpus
  /// section carries the adversarial cases.
  public static func canonicalSerialize(_ value: Json) -> String {
    var out = ""
    serialize(value, &out)
    return out
  }

  private static func serialize(_ value: Json, _ out: inout String) {
    switch value {
    case .null:
      out += "null"
    case .bool(let flag):
      out += flag ? "true" : "false"
    case .num(let num):
      out += num.isFinite ? numStr(num) : "null"
    case .str(let text):
      quote(text, &out)
    case .list(let items):
      out += "["
      for (index, item) in items.enumerated() {
        if 0 < index {
          out += ","
        }
        serialize(item, &out)
      }
      out += "]"
    case .map(let entries):
      let keys = entries.keys.sorted(by: utf8Less)
      out += "{"
      var first = true
      for key in keys {
        if !first {
          out += ","
        }
        first = false
        quote(key, &out)
        out += ":"
        serialize(entries[key] ?? .null, &out)
      }
      out += "}"
    }
  }

  // ECMAScript's Number::toString, which JSON.stringify writes a finite
  // number with: the shortest digits that read back as the value. No
  // integer conversion, as one past an integer's range stops the process.
  static func numStr(_ num: Double) -> String {
    if num.isNaN {
      return "NaN"
    }
    if num.isInfinite {
      return num < 0 ? "-Infinity" : "Infinity"
    }

    // Swift's own text holds the shortest digits: value = 0.digits x
    // 10^point. A text that leads with zeros, as 0.001 does, has no
    // exponent, and the second layout writes it as it stands.
    let parts = "\(num.magnitude)".split(separator: "e", maxSplits: 1)
    let mantissa = Array(parts[0])
    let exponent = 1 < parts.count ? Int(parts[1]) ?? 0 : 0
    var digits = mantissa.filter { "." != $0 }
    let point = (mantissa.firstIndex(of: ".") ?? mantissa.count) + exponent
    while 1 < digits.count, "0" == digits[digits.count - 1] {
      digits.removeLast()
    }
    let count = digits.count

    var out = num < 0 ? "-" : ""
    if count <= point && point <= 21 {
      out += String(digits) + String(repeating: "0", count: point - count)
    } else if 0 < point && point <= 21 {
      out += String(digits[..<point]) + "." + String(digits[point...])
    } else if -6 < point && point <= 0 {
      out += "0." + String(repeating: "0", count: -point) + String(digits)
    } else {
      let shown = point - 1
      out += String(digits[0])
      if 1 < count {
        out += "." + String(digits[1...])
      }
      out += (shown < 0 ? "e-" : "e+") + String(shown.magnitude)
    }
    return out
  }

  // Minimal JSON escaping: quote, backslash, and control characters
  // only; everything else (non-ASCII included) passes through as UTF-8.
  static func quote(_ text: String, _ out: inout String) {
    out += "\""
    for ch in text.unicodeScalars {
      switch ch {
      case "\"":
        out += "\\\""
      case "\\":
        out += "\\\\"
      case "\u{8}":
        out += "\\b"
      case "\u{c}":
        out += "\\f"
      case "\n":
        out += "\\n"
      case "\r":
        out += "\\r"
      case "\t":
        out += "\\t"
      default:
        if ch.value < 0x20 {
          out += String(format: "\\u%04x", ch.value)
        } else {
          out.unicodeScalars.append(ch)
        }
      }
    }
    out += "\""
  }

  // Bytewise key order: compare UTF-8 byte sequences, not code points or
  // locale collation. (UTF-8 bytewise order equals code-point order, but
  // stating it as bytes is the corpus's contract.)
  static func utf8Less(_ a: String, _ b: String) -> Bool {
    let ab = Array(a.utf8)
    let bb = Array(b.utf8)
    let n = min(ab.count, bb.count)
    var index = 0
    while index < n {
      if ab[index] != bb[index] {
        return ab[index] < bb[index]
      }
      index += 1
    }
    return ab.count < bb.count
  }

  // A string form of a scalar (string or number), or nil - the config's
  // version may legally be a number in a hand-written config.
  static func jsonText(_ val: Json) -> String? {
    if let text = val.asStr {
      return text.isEmpty ? nil : text
    }
    if let num = val.asNum {
      return numStr(num)
    }
    return nil
  }

  // A path parameter is written `:name`, or `{name}` as sdkgen writes it.
  static func paramOf(_ part: Json) -> String? {
    guard let text = part.asStr else { return nil }
    let bytes = Array(text.utf8)
    if UInt8(ascii: ":") == bytes.first {
      return String(decoding: bytes.dropFirst(), as: UTF8.self)
    }
    if 2 <= bytes.count && UInt8(ascii: "{") == bytes.first && UInt8(ascii: "}") == bytes.last {
      return String(decoding: bytes.dropFirst().dropLast(), as: UTF8.self)
    }
    return nil
  }

  // A type is a backticked struct sentinel, or a `$ONE` list of them.
  static func kindOf(_ type: Json) -> String {
    if let text = type.asStr {
      let bytes = Array(text.utf8)
      if 3 <= bytes.count && UInt8(ascii: "`") == bytes[0] && UInt8(ascii: "$") == bytes[1]
        && UInt8(ascii: "`") == bytes[bytes.count - 1]
      {
        return String(decoding: bytes[2..<(bytes.count - 1)], as: UTF8.self)
      }
      return text
    }
    if let list = type.asList, 2 == list.count, "`$ONE`" == list[0].asStr,
      let members = list[1].asList
    {
      return members.map { kindOf($0) }.joined(separator: "|")
    }
    return ""
  }

  static func sortedKeys(_ entries: [String: Json]) -> [String] {
    return entries.keys.sorted(by: utf8Less)
  }
}
