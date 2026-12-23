// The station JSON value model, with a small in-tree parser.
//
// The library reads station.json and normalizes embedded SDK configs, and
// must add no third-party dependencies (station design 10), so it carries
// its own JSON support. A hand-written model also keeps booleans and
// numbers distinct, which Foundation's NSNumber bridge does not guarantee
// on every platform - the same reason the omni Swift port carries one.

import Foundation

/// A JSON value. There is no `absent` case: the library's data is always
/// concrete JSON; "no value" is a missing map key, read back as `.null`.
public indirect enum Json {
  case null
  case bool(Bool)
  case num(Double)
  case str(String)
  case list([Json])
  case map([String: Json])

  public var isNull: Bool {
    if case .null = self { return true }
    return false
  }

  public var isMap: Bool {
    if case .map = self { return true }
    return false
  }

  public var asBool: Bool? {
    if case .bool(let val) = self { return val }
    return nil
  }

  public var asNum: Double? {
    if case .num(let val) = self { return val }
    return nil
  }

  public var asStr: String? {
    if case .str(let val) = self { return val }
    return nil
  }

  public var asList: [Json]? {
    if case .list(let val) = self { return val }
    return nil
  }

  public var asMap: [String: Json]? {
    if case .map(let val) = self { return val }
    return nil
  }

  /// Read a map entry; `.null` when missing or not a map.
  public func get(_ key: String) -> Json {
    if case .map(let entries) = self, let entry = entries[key] {
      return entry
    }
    return .null
  }

  /// Is a map key present at all (even holding null)?
  public func has(_ key: String) -> Bool {
    if case .map(let entries) = self {
      return nil != entries[key]
    }
    return false
  }

  /// A non-empty string entry, or nil.
  public func text(_ key: String) -> String? {
    if let text = get(key).asStr, !text.isEmpty {
      return text
    }
    return nil
  }

  // ---- parsing (station.json, and the proxy's answers) ----

  /// Takes the texts JSON.parse takes, but for an escape of an unpaired
  /// surrogate, which a Swift string cannot hold. Read by byte, as a
  /// Character can be a carriage return and its line feed, or a quote and
  /// the combining mark after it.
  public static func parse(_ text: String) throws -> Json {
    let bytes = Array(text.utf8)
    var pos = 0

    skipws(bytes, &pos)
    let val = try parseval(bytes, &pos)
    skipws(bytes, &pos)

    if pos < bytes.count {
      throw JsonError("station: trailing JSON content at \(pos)")
    }

    return val
  }

  private static func skipws(_ bytes: [UInt8], _ pos: inout Int) {
    while isnext(bytes, pos, " ") || isnext(bytes, pos, "\t")
      || isnext(bytes, pos, "\n") || isnext(bytes, pos, "\r")
    {
      pos += 1
    }
  }

  private static func isnext(_ bytes: [UInt8], _ pos: Int, _ ch: Unicode.Scalar) -> Bool {
    return pos < bytes.count && UInt8(ascii: ch) == bytes[pos]
  }

  private static func parseval(_ bytes: [UInt8], _ pos: inout Int) throws -> Json {
    guard pos < bytes.count else {
      throw JsonError("station: unexpected end of JSON")
    }

    switch bytes[pos] {
    case UInt8(ascii: "{"): return try parsemap(bytes, &pos)
    case UInt8(ascii: "["): return try parselist(bytes, &pos)
    case UInt8(ascii: "\""): return .str(try parsestr(bytes, &pos))
    case UInt8(ascii: "t"):
      try parseword(bytes, &pos, "true")
      return .bool(true)
    case UInt8(ascii: "f"):
      try parseword(bytes, &pos, "false")
      return .bool(false)
    case UInt8(ascii: "n"):
      try parseword(bytes, &pos, "null")
      return .null
    default: return try parsenum(bytes, &pos)
    }
  }

  private static func parseword(_ bytes: [UInt8], _ pos: inout Int, _ word: String) throws {
    guard bytes[pos...].starts(with: word.utf8) else {
      throw JsonError("station: bad JSON literal at \(pos)")
    }
    pos += word.utf8.count
  }

  private static func parsemap(_ bytes: [UInt8], _ pos: inout Int) throws -> Json {
    var out: [String: Json] = [:]
    pos += 1  // {

    skipws(bytes, &pos)
    if isnext(bytes, pos, "}") {
      pos += 1
      return .map(out)
    }

    while true {
      skipws(bytes, &pos)
      let key = try parsestr(bytes, &pos)
      skipws(bytes, &pos)

      guard isnext(bytes, pos, ":") else {
        throw JsonError("station: expected ':' at \(pos)")
      }
      pos += 1

      skipws(bytes, &pos)
      out[key] = try parseval(bytes, &pos)
      skipws(bytes, &pos)

      guard pos < bytes.count else {
        throw JsonError("station: unterminated JSON object")
      }
      if isnext(bytes, pos, ",") {
        pos += 1
        continue
      }
      if isnext(bytes, pos, "}") {
        pos += 1
        return .map(out)
      }
      throw JsonError("station: expected ',' or '}' at \(pos)")
    }
  }

  private static func parselist(_ bytes: [UInt8], _ pos: inout Int) throws -> Json {
    var out: [Json] = []
    pos += 1  // [

    skipws(bytes, &pos)
    if isnext(bytes, pos, "]") {
      pos += 1
      return .list(out)
    }

    while true {
      skipws(bytes, &pos)
      out.append(try parseval(bytes, &pos))
      skipws(bytes, &pos)

      guard pos < bytes.count else {
        throw JsonError("station: unterminated JSON array")
      }
      if isnext(bytes, pos, ",") {
        pos += 1
        continue
      }
      if isnext(bytes, pos, "]") {
        pos += 1
        return .list(out)
      }
      throw JsonError("station: expected ',' or ']' at \(pos)")
    }
  }

  private static func parsestr(_ bytes: [UInt8], _ pos: inout Int) throws -> String {
    guard isnext(bytes, pos, "\"") else {
      throw JsonError("station: expected string at \(pos)")
    }
    pos += 1

    var out: [UInt8] = []

    while pos < bytes.count {
      let byte = bytes[pos]
      pos += 1

      if UInt8(ascii: "\"") == byte {
        return String(decoding: out, as: UTF8.self)
      }
      if byte < 0x20 {
        throw JsonError("station: raw control character in a JSON string at \(pos - 1)")
      }
      if UInt8(ascii: "\\") != byte {
        out.append(byte)
        continue
      }

      guard pos < bytes.count else { break }

      let escape = bytes[pos]
      pos += 1

      switch escape {
      case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(escape)
      case UInt8(ascii: "b"): out.append(0x08)
      case UInt8(ascii: "f"): out.append(0x0C)
      case UInt8(ascii: "n"): out.append(0x0A)
      case UInt8(ascii: "r"): out.append(0x0D)
      case UInt8(ascii: "t"): out.append(0x09)
      case UInt8(ascii: "u"):
        var code = Profile.escapedUnit(bytes, pos - 2)
        pos += 4
        // An escaped pair is one character; a lone surrogate is no scalar.
        let low = Profile.escapedUnit(bytes, pos)
        if Profile.isHighSurrogate(code) && Profile.isLowSurrogate(low) {
          code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
          pos += 6
        }
        guard let scalar = Unicode.Scalar(code) else {
          throw JsonError("station: bad JSON unicode escape")
        }
        out.append(contentsOf: String(scalar).utf8)
      default:
        throw JsonError("station: bad JSON escape at \(pos)")
      }
    }

    throw JsonError("station: unterminated JSON string")
  }

  private static func skipdigits(_ bytes: [UInt8], _ pos: inout Int) -> Int {
    let start = pos
    while pos < bytes.count, 0x30...0x39 ~= bytes[pos] {
      pos += 1
    }
    return pos - start
  }

  private static func parsenum(_ bytes: [UInt8], _ pos: inout Int) throws -> Json {
    let start = pos

    if isnext(bytes, pos, "-") {
      pos += 1
    }
    let zeroled = isnext(bytes, pos, "0")
    let whole = skipdigits(bytes, &pos)
    var valid = 1 == whole || (1 < whole && !zeroled)
    if valid && isnext(bytes, pos, ".") {
      pos += 1
      valid = 0 < skipdigits(bytes, &pos)
    }
    if valid && (isnext(bytes, pos, "e") || isnext(bytes, pos, "E")) {
      pos += 1
      if isnext(bytes, pos, "+") || isnext(bytes, pos, "-") {
        pos += 1
      }
      valid = 0 < skipdigits(bytes, &pos)
    }

    let span = String(decoding: bytes[start..<pos], as: UTF8.self)
    guard valid, let val = Double(span) else {
      throw JsonError("station: bad JSON number [\(span)] at \(start)")
    }

    return .num(val)
  }
}
