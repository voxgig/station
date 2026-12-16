// The library's half of the wire (design 8, docs/design/station-attach.md):
// discovery, the proof-of-token handshake, and the /v1/forward envelope.
// A port of typescript/src/attach.ts. The decisions are pure, so the
// corpus's degrade, envelope and redact sections run them as they are.

import Foundation

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

public enum Attach {

  public static let wireProtocol = "1"
  public static let defaultURL = "http://127.0.0.1:8299"
  public static let probeTimeout = 1000
  public static let attachWait = 3000
  public static let callTimeout = 5000
  // The proxy's own upstream timeout is 30s.
  public static let forwardTimeout = 35000
  public static let flushDelay = 250
  public static let queueMax = 1000
  public static let closeWait = 1000
  public static let backoffMin = 1000
  public static let backoffMax = 30000
  // The proxy holds a long-poll for 25s by default.
  public static let pollTimeout = 35000

  /// Where the link starts: `off`, `probing`, or `solo` with a cause.
  public struct Opening {
    public let link: String
    public let url: String?
    public let cause: String?
  }

  public struct ProbeCall {
    public let method: String
    public let path: String
    public let headers: [String: String]
  }

  /// The proxy's answer to the probe.
  public struct Health {
    public let status: Int
    public let proof: String?
    public let body: String?

    public init(status: Int, proof: String?, body: String?) {
      self.status = status
      self.proof = proof
      self.body = body
    }
  }

  /// `attached`, or `solo` with a cause.
  public struct Verdict {
    public let link: String
    public let cause: String?
  }

  /// What route, aside and after decide: a `then`, or a code to raise.
  public struct Decision: Equatable {
    public var then: String? = nil
    public var raise: String? = nil
    public var detach = false
    public var warn = false
  }

  /// A forward that did not answer: refused with a code, or lost.
  public enum Outcome {
    case refused(String)
    case lost(delivered: Bool)
  }

  /// An attached operation's headers, and what Station-Redact and
  /// Station-Credential carry; or the gap that keeps it from the proxy.
  public struct Placement {
    public let gap: String?
    public let headers: [String: String]
    public let redact: [String]
    public let credential: String?
  }

  /// A request body as the transport holds it. `other` is one the
  /// envelope cannot carry.
  public enum Body {
    case empty
    case text(String)
    case bytes([UInt8])
    case other
  }

  /// The proxy's answer to a forward.
  public enum Answer {
    case response(status: Int, headers: [(String, String)], empty: Bool)
    case refused(code: String, message: String)
    case lost
  }

  public static func tokenPath() -> String {
    return homeDirectory() + "/.voxgig/station/token"
  }

  public static func proof(_ token: String, _ nonce: String) -> String {
    return hex(Sha256.hmac(Array(token.utf8), Array(nonce.utf8)))
  }

  /// The `app` a registration names: the literal name of the nearest
  /// Package.swift up from the application root, within its repository,
  /// else the main executable's file name. A manifest is read, never run.
  public static func appName(_ root: String?, _ main: String? = nil) -> String {
    let fm = FileManager.default
    var dir = URL(
      fileURLWithPath: (root?.isEmpty ?? true) ? fm.currentDirectoryPath : root!
    ).standardizedFileURL.path
    while true {
      if let name = packageName(dir + "/Package.swift") {
        return name
      }
      let parent = (dir as NSString).deletingLastPathComponent
      if fm.fileExists(atPath: dir + "/.git") || parent == dir || parent.isEmpty {
        break
      }
      dir = parent
    }
    var base = main ?? CommandLine.arguments.first ?? ""
    while base.hasSuffix("/") {
      base.removeLast()
    }
    return base.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
  }

  /// Design 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.
  public static func discover(_ proxy: String, _ env: String?) -> String {
    if "auto" != proxy && "require" != proxy {
      return proxy
    }
    if let env = env, !env.isEmpty {
      return env
    }
    return defaultURL
  }

  public static func opening(_ proxy: String, _ env: String?, _ token: Bool) -> Opening {
    if "off" == proxy {
      return Opening(link: "off", url: nil, cause: nil)
    }
    let url = discover(proxy, env)
    if nil == httpBase(url) {
      return Opening(link: "solo", url: url, cause: "not found: \"" + url + "\" is not an http(s) URL")
    }
    return token
      ? Opening(link: "probing", url: url, cause: nil)
      : Opening(link: "solo", url: url, cause: "not found")
  }

  /// The probe carries a nonce for the proof, and no token.
  public static func probeRequest(_ token: String, _ nonce: String) -> ProbeCall {
    let path = "/v1/health?nonce=" + nonce
    return ProbeCall(method: "GET", path: path, headers: wireHeaders(token, path, [:]))
  }

  /// The link after the probe's answer, or after none.
  public static func verdict(_ token: String, _ nonce: String, _ health: Health?) -> Verdict {
    guard let health = health else {
      return Verdict(link: "solo", cause: "not found")
    }
    if 401 == health.status || 403 == health.status {
      return Verdict(link: "solo", cause: "auth failed")
    }
    if "station_protocol" == wireError(health.body)?.code {
      return Verdict(link: "solo", cause: "protocol " + wireProtocol + " not accepted")
    }
    let got = Array((health.proof ?? "").utf8)
    let want = Array(proof(token, nonce).utf8)
    let shaped = 64 == got.count && got.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    if !shaped || !sameBytes(got, want) {
      return Verdict(link: "solo", cause: "proof-of-token failed")
    }
    return Verdict(link: "attached", cause: nil)
  }

  /// How one operation goes, by the link's state.
  public static func route(_ proxy: String, _ link: String, _ rung: String, _ live: Bool) -> Decision {
    if "attached" == link {
      return Decision(then: live ? "forward" : "direct")
    }
    if "require" != proxy && !(live && "R2" == rung) {
      return Decision(then: "direct")
    }
    return "probing" == link ? Decision(then: "wait") : Decision(raise: "station_no_proxy")
  }

  /// An operation the envelope cannot carry.
  public static func aside(_ proxy: String, _ rung: String) -> Decision {
    return strict(proxy, rung)
      ? Decision(raise: "station_no_proxy") : Decision(then: "direct", warn: true)
  }

  /// What is left to do after a forward that did not answer.
  public static func after(_ proxy: String, _ rung: String, _ attempt: Int, _ outcome: Outcome) -> Decision {
    let strictly = strict(proxy, rung)
    switch outcome {
    case .lost(let delivered):
      return strictly
        ? Decision(raise: "station_no_proxy", detach: true)
        : Decision(then: delivered ? "transport" : "direct", detach: true)
    case .refused(let code):
      if 0 == attempt && ("station_no_session" == code || "station_grant_expired" == code) {
        return Decision(then: "renew")
      }
      if "station_upstream" == code {
        return Decision(then: "transport")
      }
      if StationError.isKnownCode(code) {
        return Decision(raise: code)
      }
      if "station_forward_invalid" == code || "station_register_invalid" == code {
        return Decision(raise: "station_protocol")
      }
      return strictly
        ? Decision(raise: "station_no_proxy", detach: true) : Decision(then: "direct", detach: true)
    }
  }

  /// Under auto, a link that never attached is not probed again.
  public static func reprobes(_ proxy: String, _ ever: Bool) -> Bool {
    return ever || "require" == proxy
  }

  public static func nextBackoff(_ wait: Int) -> Int {
    return min(wait * 2, backoffMax)
  }

  public static func placed(
    _ rung: String, _ url: String, _ headers: [String: String],
    _ placeholder: String, _ value: String, _ carries: Json
  ) -> Placement {
    let urls = carried(carries, "url")
    if "R1" == rung {
      let sent = SecretBroker.substitute(url, headers, placeholder, value)
      let query = sent.url != url
      if query && !urls {
        return Placement(gap: "url", headers: [:], redact: [], credential: nil)
      }
      let names = redactNames(sent.headers.keys.filter { sent.headers[$0] != headers[$0] })
      return Placement(gap: nil, headers: sent.headers, redact: names, credential: query ? value : nil)
    }
    if "R2" == rung && !urls && SecretBroker.substitute(url, nil, placeholder, "\u{0}").url != url {
      return Placement(gap: "url", headers: [:], redact: [], credential: nil)
    }
    return Placement(gap: nil, headers: headers, redact: [], credential: nil)
  }

  /// Protocol 1's envelope, or nil for a body it cannot carry.
  public static func envelopeOf(
    _ url: String, _ method: String?, _ headers: [String: Json], _ body: Body, _ carries: Json
  ) -> Json? {
    guard let sent = envelopeBody(body, carried(carries, "body")) else {
      return nil
    }
    let verb = method ?? ""
    return .map([
      "url": .str(url),
      "method": .str((verb.isEmpty ? "GET" : verb).uppercased()),
      "headers": .map(envelopeHeaders(headers)),
      "body": sent,
    ])
  }

  /// Does the binding say the proxy carries this?
  public static func carried(_ carries: Json, _ what: String) -> Bool {
    return carries.asList?.contains { what == $0.asStr } ?? false
  }

  /// The headers one POST /v1/forward adds.
  public static func forwardHeaders(
    _ session: String, _ instance: String, _ corr: String?, _ grant: String?,
    _ redact: [String]?, _ credential: String?
  ) -> [String: String] {
    var headers: [String: String] = [
      "station-session": session,
      "station-plugin": instance,
      "content-type": "application/json",
    ]
    if let corr = corr, !corr.isEmpty {
      headers["station-corr"] = corr
    }
    if let grant = grant {
      headers["station-grant"] = grant
    }
    let names = redactNames(redact ?? [])
    if !names.isEmpty {
      headers["station-redact"] = names.joined(separator: ", ")
    }
    if let credential = credential {
      headers["station-credential"] = SecretBroker.encodeQueryValue(credential)
    }
    return headers
  }

  /// Every call names the protocol, and every call but the probe carries the token.
  public static func wireHeaders(
    _ token: String, _ path: String, _ headers: [String: String]
  ) -> [String: String] {
    var all = headers
    all["station-protocol"] = wireProtocol
    if !path.hasPrefix("/v1/health") {
      all["authorization"] = "Bearer " + token
    }
    return all
  }

  /// The proxy's answer to a forward, from its raw header pairs.
  public static func answerOf(_ raw: [String], _ body: String?) -> Answer {
    guard let statusText = header(raw, "station-status") else {
      guard let err = wireError(body) else {
        return .lost
      }
      return .refused(code: err.code, message: err.message)
    }
    let digits = !statusText.isEmpty && statusText.unicodeScalars.allSatisfy { (0x30...0x39).contains($0.value) }
    guard digits, let status = Int(statusText), 200 <= status && status <= 599 else {
      return .refused(
        code: "station_upstream", message: "upstream status " + statusText + " cannot be carried")
    }
    var headers: [(String, String)] = []
    var index = 0
    while index + 1 < raw.count {
      let name = raw[index].lowercased()
      if name.hasPrefix("station-up-") {
        headers.append((String(name.dropFirst("station-up-".count)), raw[index + 1]))
      }
      index += 2
    }
    return .response(status: status, headers: headers, empty: [204, 205, 304].contains(status))
  }

  // --- internals ---

  // R2 and `require` never send around the proxy.
  static func strict(_ proxy: String, _ rung: String) -> Bool {
    return "require" == proxy || "R2" == rung
  }

  /// The parts of an http(s) URL the link connects to.
  struct Base {
    let secure: Bool
    let host: String
    let port: Int
    let authority: String
    let path: String
  }

  static func httpBase(_ url: String) -> Base? {
    guard let colon = url.firstIndex(of: ":") else {
      return nil
    }
    let scheme = url[..<colon].lowercased()
    let rest = url[url.index(after: colon)...]
    guard "http" == scheme || "https" == scheme, rest.hasPrefix("//") else {
      return nil
    }
    let after = rest.dropFirst(2)
    let end = after.firstIndex { "/" == $0 || "?" == $0 || "#" == $0 || "\\" == $0 } ?? after.endIndex
    let authority = after[..<end]
    let hostport = authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] } ?? authority
    var host = hostport
    var port: Substring = ""
    if let at = hostport.lastIndex(of: ":"), !hostport[at...].contains("]") {
      host = hostport[..<at]
      port = hostport[hostport.index(after: at)...]
    }
    let bracketed = host.hasPrefix("[") == host.hasSuffix("]")
    guard !host.isEmpty, bracketed, port.count <= 5,
      port.unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) })
    else {
      return nil
    }
    let number = port.isEmpty ? ("https" == scheme ? 443 : 80) : Int(port)!
    if 65535 < number {
      return nil
    }
    let tail = after[end...]
    var path = String(tail[..<(tail.firstIndex { "?" == $0 || "#" == $0 } ?? tail.endIndex)])
    while path.hasSuffix("/") {
      path.removeLast()
    }
    return Base(
      secure: "https" == scheme, host: String(host), port: number,
      authority: String(hostport), path: path)
  }

  // The proxy reads the names case-insensitively; one spelling and order keeps ports alike.
  static func redactNames(_ names: [String]) -> [String] {
    return Set(names.map { $0.lowercased() }).sorted(by: Descriptor.utf8Less)
  }

  // Text travels as a JSON string, and so do bytes that are UTF-8, byte order
  // mark included; other bytes only as base64.
  static func envelopeBody(_ body: Body, _ bytesCarried: Bool) -> Json? {
    switch body {
    case .empty:
      return .str("")
    case .text(let text):
      return .str(text)
    case .bytes(let bytes):
      if let text = utf8(bytes) {
        return .str(text)
      }
      return bytesCarried ? .map(["base64": .str(Data(bytes).base64EncodedString())]) : nil
    case .other:
      return nil
    }
  }

  // The proxy's client negotiates compression itself and hands back plain bytes.
  static func envelopeHeaders(_ headers: [String: Json]) -> [String: Json] {
    var out: [String: Json] = [:]
    for (name, value) in headers where !value.isNull && "accept-encoding" != name.lowercased() {
      if let items = value.asList {
        out[name] = .list(items.map { .str(headerText($0)) })
      } else {
        out[name] = .str(headerText(value))
      }
    }
    return out
  }

  // What String(value) gives in the canonical.
  static func headerText(_ value: Json) -> String {
    switch value {
    case .null: return "null"
    case .bool(let flag): return flag ? "true" : "false"
    case .num(let num): return Descriptor.numStr(num)
    case .str(let text): return text
    case .list(let items): return items.map { $0.isNull ? "" : headerText($0) }.joined(separator: ",")
    case .map: return "[object Object]"
    }
  }

  static func header(_ raw: [String], _ name: String) -> String? {
    var index = 0
    while index + 1 < raw.count {
      if raw[index].lowercased() == name {
        return raw[index + 1]
      }
      index += 2
    }
    return nil
  }

  // The code and message of a proxy's refusal, or nil for a body that is not one.
  static func wireError(_ body: String?) -> (code: String, message: String)? {
    guard let body = body, let parsed = try? Json.parse(body) else {
      return nil
    }
    let failure = parsed.get("error")
    guard let code = failure.get("code").asStr else {
      return nil
    }
    return (code: code, message: failure.get("message").asStr ?? "")
  }

  static func utf8(_ bytes: [UInt8]) -> String? {
    let text = String(decoding: bytes, as: UTF8.self)
    return Array(text.utf8) == bytes ? text : nil
  }

  static func hex(_ bytes: [UInt8]) -> String {
    let digits = Array("0123456789abcdef")
    var out = ""
    for byte in bytes {
      out.append(digits[Int(byte >> 4)])
      out.append(digits[Int(byte & 0x0F)])
    }
    return out
  }

  static func sameBytes(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    if a.count != b.count {
      return false
    }
    var diff: UInt8 = 0
    for index in 0..<a.count {
      diff |= a[index] ^ b[index]
    }
    return 0 == diff
  }

  /// The token the daemon wrote, or nil for none.
  static func readToken() -> String? {
    guard let data = FileManager.default.contents(atPath: tokenPath()),
      let text = utf8(Array(data))
    else {
      return nil
    }
    let token = jsTrim(text)
    return token.isEmpty ? nil : token
  }

  // JavaScript's trim: its white space and line terminators, the byte order mark among them.
  static func jsTrim(_ text: String) -> String {
    let scalars = Array(text.unicodeScalars)
    let blank: (Unicode.Scalar) -> Bool = { scalar in
      switch scalar.value {
      case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F,
        0x3000, 0xFEFF:
        return true
      default:
        return false
      }
    }
    guard let first = scalars.firstIndex(where: { !blank($0) }),
      let last = scalars.lastIndex(where: { !blank($0) })
    else {
      return ""
    }
    var out = String.UnicodeScalarView()
    out.append(contentsOf: scalars[first...last])
    return String(out)
  }

  static func homeDirectory() -> String {
    if let home = getenv("HOME"), 0 != home.pointee {
      return String(cString: home)
    }
    return NSHomeDirectory()
  }

  // `Package(name: "...")` with a plain literal; an escape or an
  // interpolation is not the literal name.
  private static func packageName(_ file: String) -> String? {
    guard let data = FileManager.default.contents(atPath: file),
      let text = utf8(Array(data)),
      let found = packagePattern.firstMatch(
        in: text, range: NSRange(text.startIndex..., in: text)),
      let range = Range(found.range(at: 1), in: text)
    else {
      return nil
    }
    let name = String(text[range])
    return name.isEmpty ? nil : name
  }

  private static let packagePattern = try! NSRegularExpression(
    pattern: "Package\\s*\\(\\s*name\\s*:\\s*\"([^\"\\\\\\n]*)\"")
}

/// SHA-256 and HMAC-SHA256 (FIPS 180-4, RFC 2104): the proof of token needs
/// them, and Foundation outside Apple platforms carries neither.
enum Sha256 {
  private static let rounds: [UInt32] = [
    0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4,
    0xab1c_5ed5, 0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe,
    0x9bdc_06a7, 0xc19b_f174, 0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f,
    0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da, 0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7,
    0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967, 0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc,
    0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85, 0xa2bf_e8a1, 0xa81a_664b,
    0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070, 0x19a4_c116,
    0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
    0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7,
    0xc671_78f2,
  ]

  static func hash(_ message: [UInt8]) -> [UInt8] {
    var state: [UInt32] = [
      0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a, 0x510e_527f, 0x9b05_688c, 0x1f83_d9ab,
      0x5be0_cd19,
    ]
    var data = message
    let bits = UInt64(message.count) &* 8
    data.append(0x80)
    while 56 != data.count % 64 {
      data.append(0)
    }
    for shift in stride(from: 56, through: 0, by: -8) {
      data.append(UInt8(truncatingIfNeeded: bits >> UInt64(shift)))
    }
    var word = [UInt32](repeating: 0, count: 64)
    for chunk in stride(from: 0, to: data.count, by: 64) {
      for i in 0..<16 {
        let at = chunk + i * 4
        word[i] =
          UInt32(data[at]) << 24 | UInt32(data[at + 1]) << 16 | UInt32(data[at + 2]) << 8
          | UInt32(data[at + 3])
      }
      for i in 16..<64 {
        let s0 = rotr(word[i - 15], 7) ^ rotr(word[i - 15], 18) ^ (word[i - 15] >> 3)
        let s1 = rotr(word[i - 2], 17) ^ rotr(word[i - 2], 19) ^ (word[i - 2] >> 10)
        word[i] = word[i - 16] &+ s0 &+ word[i - 7] &+ s1
      }
      var v = state
      for i in 0..<64 {
        let s1 = rotr(v[4], 6) ^ rotr(v[4], 11) ^ rotr(v[4], 25)
        let choose = (v[4] & v[5]) ^ (~v[4] & v[6])
        let t1 = v[7] &+ s1 &+ choose &+ rounds[i] &+ word[i]
        let s0 = rotr(v[0], 2) ^ rotr(v[0], 13) ^ rotr(v[0], 22)
        let major = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2])
        v = [t1 &+ s0 &+ major, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
      }
      for i in 0..<8 {
        state[i] = state[i] &+ v[i]
      }
    }
    var out: [UInt8] = []
    for value in state {
      out += [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }
    return out
  }

  static func hmac(_ key: [UInt8], _ message: [UInt8]) -> [UInt8] {
    var block = 64 < key.count ? hash(key) : key
    block += [UInt8](repeating: 0, count: 64 - block.count)
    return hash(block.map { $0 ^ 0x5C } + hash(block.map { $0 ^ 0x36 } + message))
  }

  private static func rotr(_ value: UInt32, _ count: UInt32) -> UInt32 {
    return value >> count | value << (32 - count)
  }
}
