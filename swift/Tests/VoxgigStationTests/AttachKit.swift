// What the attach suites share (station-attach.md §8): a fake proxy that
// speaks the wire, and acme bound to a station as the generated feature
// binds it. java/test/com/voxgig/station/AttachKit.java is the kit this
// one ports.

import Foundation
import XCTest

@testable import VoxgigStation

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

let attachToken = "token-attach-5f1e2d3c4b5a6978"
let attachValue = "sk_live_attach_1"

// Every suite runs under an empty HOME of its own, so a token a daemon on
// this machine wrote never reaches a station a test opens.
let testHome: String = {
  let dir = FileManager.default.temporaryDirectory
    .appendingPathComponent("station-home-" + UUID().uuidString).path
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  setenv("HOME", dir, 1)
  unsetenv("VOXGIG_STATION_URL")
  return dir
}()

func isolateHome() {
  _ = testHome
}

struct KitError: Error, CustomStringConvertible {
  let description: String

  init(_ description: String) {
    self.description = description
  }
}

func writeToken(_ home: String, _ token: String) {
  let dir = home + "/.voxgig/station"
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  _ = FileManager.default.createFile(atPath: dir + "/token", contents: Data((token + "\n").utf8))
}

func until(_ what: String, _ ms: Int, _ met: () -> Bool) throws {
  let end = Date().addingTimeInterval(Double(ms) / 1000)
  while !met() {
    if Date() > end {
      throw KitError("timed out waiting for " + what)
    }
    Thread.sleep(forTimeInterval: 0.01)
  }
}

func pause(_ ms: Int) {
  Thread.sleep(forTimeInterval: Double(ms) / 1000)
}

func one<T>(_ items: [T], _ at: Int = 0) throws -> T {
  guard at < items.count else {
    throw KitError("no item \(at) of \(items.count)")
  }
  return items[at]
}

func stationError(_ run: () throws -> Any) throws -> StationError {
  do {
    _ = try run()
  } catch let err as StationError {
    return err
  } catch {
    throw KitError("expected a station error, got \(error)")
  }
  throw KitError("expected a station error, got none")
}

func jsonObject(_ text: String) throws -> [String: Any] {
  guard let out = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
    throw KitError("not a JSON object: " + text)
  }
  return out
}

// A JSON string, written by hand: Foundation escapes a slash.
func quoted(_ text: String) -> String {
  var out = "\""
  for scalar in text.unicodeScalars {
    switch scalar {
    case "\"": out += "\\\""
    case "\\": out += "\\\\"
    case "\n": out += "\\n"
    case "\r": out += "\\r"
    case "\t": out += "\\t"
    default:
      if 0x20 > scalar.value {
        out += String(format: "\\u%04x", scalar.value)
      } else {
        out.unicodeScalars.append(scalar)
      }
    }
  }
  return out + "\""
}

func wireFailure(_ code: String, _ message: String) -> String {
  return #"{"error":{"code":"# + quoted(code) + #","message":"# + quoted(message) + "}}"
}

// As a form encodes a query value.
func qp(_ text: String) -> String {
  var out = ""
  for byte in Array(text.utf8) {
    switch byte {
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x2A:
      out.unicodeScalars.append(Unicode.Scalar(byte))
    case 0x20:
      out += "+"
    default:
      out += String(format: "%%%02X", byte)
    }
  }
  return out
}

func queryValue(_ query: String?, _ name: String) -> String {
  for part in (query ?? "").split(separator: "&") {
    let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
    if name == pair[0].removingPercentEncoding {
      return 1 < pair.count ? (pair[1].removingPercentEncoding ?? "") : ""
    }
  }
  return ""
}

/// One request as the fake proxy read it.
struct Seen {
  let method: String
  let path: String
  let query: String?
  let pairs: [(String, String)]
  let raw: [UInt8]

  var body: String {
    return String(decoding: raw, as: UTF8.self)
  }

  func get(_ name: String) -> String? {
    return values(name).first
  }

  func values(_ name: String) -> [String] {
    return pairs.filter { name.lowercased() == $0.0.lowercased() }.map { $0.1 }
  }
}

/// `declared`, when set, is the length its head claims in place of the
/// body's own.
struct Reply {
  let status: Int
  let pairs: [(String, String)]
  let body: [UInt8]
  var declared: Int? = nil
}

func reply(_ status: Int, _ body: String, _ pairs: (String, String)...) -> Reply {
  return Reply(status: status, pairs: pairs, body: Array(body.utf8))
}

let carriesBinding =
  #"{"state":"approved","resolve":"library","ttlSeconds":300,"carries":["body","url"]}"#

let grantBinding =
  #"{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g1","grantTtlSeconds":900}"#

// The socket calls the fake needs, named by module: the test target's own
// `bind` would shadow the C one.
enum Net {
  static func bind(_ fd: Int32, _ addr: UnsafePointer<sockaddr>, _ len: socklen_t) -> Int32 {
    #if canImport(Glibc)
      return Glibc.bind(fd, addr, len)
    #else
      return Darwin.bind(fd, addr, len)
    #endif
  }

  static func listen(_ fd: Int32) -> Int32 {
    #if canImport(Glibc)
      return Glibc.listen(fd, 64)
    #else
      return Darwin.listen(fd, 64)
    #endif
  }

  static func accept(_ fd: Int32) -> Int32 {
    #if canImport(Glibc)
      return Glibc.accept(fd, nil, nil)
    #else
      return Darwin.accept(fd, nil, nil)
    #endif
  }

  static func shutdown(_ fd: Int32) {
    #if canImport(Glibc)
      _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
    #else
      _ = Darwin.shutdown(fd, SHUT_RDWR)
    #endif
  }

  static func quiet(_ fd: Int32) {
    #if canImport(Darwin)
      var one: Int32 = 1
      _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif
  }

  /// A loopback listener on `port` (0 for any), and the port it took.
  static func listener(_ port: UInt16) throws -> (fd: Int32, port: UInt16) {
    let fd = Sys.socket(AF_INET, Sys.stream, 0)
    guard 0 <= fd else {
      throw KitError("socket: errno \(errno)")
    }
    var on: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    #if canImport(Darwin)
      addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
    }
    guard 0 == bound, 0 == listen(fd) else {
      let code = errno
      Sys.close(fd)
      throw KitError("listen on port \(port): errno \(code)")
    }
    _ = withUnsafeMutablePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
    }
    return (fd, UInt16(bigEndian: addr.sin_port))
  }

  static func recvSome(_ fd: Int32, _ into: inout [UInt8]) -> Int {
    while true {
      let count = into.withUnsafeMutableBytes { Sys.recv(fd, $0.baseAddress!, $0.count) }
      if 0 > count && EINTR == errno {
        continue
      }
      return count
    }
  }

  static func write(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var at = 0
    while at < bytes.count {
      let sent = bytes[at...].withUnsafeBytes { Sys.send(fd, $0.baseAddress!, $0.count) }
      if 0 > sent {
        if EINTR == errno {
          continue
        }
        return false
      }
      at += sent
    }
    return true
  }

  // Until the client hangs up, or a shutdown does it for them.
  static func drain(_ fd: Int32) {
    var chunk = [UInt8](repeating: 0, count: 1024)
    while 0 < recvSome(fd, &chunk) {}
  }

  /// One request: its head, then a body of its declared length.
  static func request(_ fd: Int32) -> Seen? {
    var buf: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 4096)
    var end: Int? = nil
    while nil == end {
      let count = recvSome(fd, &chunk)
      if 0 >= count {
        return nil
      }
      buf += chunk[0..<count]
      end = find(buf, [13, 10, 13, 10])
    }
    let rows = Exchange.latin1(Array(buf[0..<end!])).components(separatedBy: "\r\n")
    var body = Array(buf[(end! + 4)...])
    let first = rows[0].split(separator: " ", omittingEmptySubsequences: false).map(String.init)
    let target = 1 < first.count ? first[1] : "/"
    var pairs: [(String, String)] = []
    var length = 0
    for row in rows.dropFirst() {
      guard let colon = row.firstIndex(of: ":"), colon != row.startIndex else {
        continue
      }
      let name = row[..<colon].trimmingCharacters(in: .whitespaces)
      let value = row[row.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      pairs.append((name, value))
      if "content-length" == name.lowercased() {
        length = Int(value) ?? 0
      }
    }
    while body.count < length {
      let count = recvSome(fd, &chunk)
      if 0 >= count {
        return nil
      }
      body += chunk[0..<count]
    }
    let mark = target.firstIndex(of: "?")
    return Seen(
      method: first[0], path: mark.map { String(target[..<$0]) } ?? target,
      query: mark.map { String(target[target.index(after: $0)...]) }, pairs: pairs,
      raw: Array(body.prefix(length)))
  }

  static func find(_ buf: [UInt8], _ pattern: [UInt8]) -> Int? {
    guard pattern.count <= buf.count else {
      return nil
    }
    for at in 0...(buf.count - pattern.count) where Array(buf[at..<(at + pattern.count)]) == pattern {
      return at
    }
    return nil
  }
}

/// A proxy that speaks the wire: it proves the token, registers, takes
/// events, and forwards by echoing the envelope's url. delay gives the
/// milliseconds to wait before answering a request, from its path, its body
/// and its count on that path from 1; a stop cuts the wait short. policy
/// answers a long-poll, from its instance, the version it holds from and its
/// count from 1: a version, a status, a cut, or nil, which holds it until it
/// is cut.
final class FakeProxy {
  var proof = "good"
  var binding: ((Int) -> String)? = nil
  var policy: ((String, Double, Int) -> [String: Any]?)? = nil
  var events: ((Int) -> Int)? = nil
  var forward: (([String: Any], Seen, Int) -> Reply)? = nil
  var stall: Set<String> = []
  var trickle: Set<String> = []
  var cuts: Set<String> = []
  var hold: Set<Int> = []
  var closes = false
  var delay: ((String, String, Int) -> Int)? = nil
  var port: UInt16 = 0
  private(set) var url = ""

  private let mu = NSLock()
  private var seen: [Seen] = []
  private var counts: [String: Int] = [:]
  private var cut: [String] = []
  private var conns: Set<Int32> = []
  private var sessions = 0
  private var batches = 0
  private var forwards = 0
  private var polls = 0
  private var empties = 0
  private var stopped = false
  private var released = false
  private var listening: Int32 = -1
  private let finished = DispatchSemaphore(value: 0)

  func start() throws {
    let (fd, taken) = try Net.listener(port)
    listening = fd
    port = taken
    url = "http://127.0.0.1:\(taken)"
    ProxyLink.spawn { self.accepting() }
  }

  /// The listener closes, and every open connection is hung up on.
  func stop() {
    mu.lock()
    if stopped {
      mu.unlock()
      return
    }
    stopped = true
    released = true
    for conn in conns {
      Net.shutdown(conn)
    }
    mu.unlock()
    if 0 <= listening {
      finished.wait()
    }
  }

  /// The held forwards end, unanswered.
  func release() {
    locked { released = true }
  }

  func calls(_ path: String) -> [Seen] {
    return locked { seen.filter { path == $0.path } }
  }

  func all() -> [Seen] {
    return locked { seen }
  }

  /// The paths of the http events posted to /v1/events, in the order posted.
  func postedPaths() -> [String] {
    return calls("/v1/events").flatMap { call in
      call.body.split(separator: "\n").compactMap { line -> String? in
        guard let ev = try? jsonObject(String(line)), "http" == ev["kind"] as? String else {
          return nil
        }
        return (ev["http"] as? [String: Any])?["path"] as? String
      }
    }
  }

  func wasCut(_ path: String) -> Bool {
    return locked { cut.contains(path) }
  }

  func cutPaths() -> [String] {
    return locked { cut }
  }

  func openConnections() -> Int {
    return locked { conns.count }
  }

  /// Connections that closed before sending a request.
  func emptyConnections() -> Int {
    return locked { empties }
  }

  private func locked<T>(_ body: () -> T) -> T {
    mu.lock()
    defer { mu.unlock() }
    return body()
  }

  private func accepting() {
    while !locked({ stopped }) {
      var ready = pollfd(fd: listening, events: Int16(POLLIN), revents: 0)
      if 0 >= Sys.poll(&ready, 50) {
        continue
      }
      let conn = Net.accept(listening)
      if 0 > conn {
        continue
      }
      Net.quiet(conn)
      let taken: Bool = locked {
        if stopped {
          return false
        }
        conns.insert(conn)
        return true
      }
      if !taken {
        Sys.close(conn)
        break
      }
      ProxyLink.spawn { self.serve(conn) }
    }
    Sys.close(listening)
    finished.signal()
  }

  // A connection leaves the set before it closes, so stop() never shuts a
  // descriptor the process has since reused.
  private func serve(_ conn: Int32) {
    defer {
      locked { _ = conns.remove(conn) }
      Sys.close(conn)
    }
    guard let req = Net.request(conn) else {
      locked { empties += 1 }
      return
    }
    if handle(conn, req) && !closes {
      Net.drain(conn)
    }
  }

  // Whether the answer went whole.
  private func handle(_ conn: Int32, _ req: Seen) -> Bool {
    let n: Int = locked {
      seen.append(req)
      counts[req.path, default: 0] += 1
      return counts[req.path] ?? 0
    }
    if let ms = delay?(req.path, req.body, n), 0 < ms, !waited(ms) {
      return false
    }
    let json = [("Content-Type", "application/json")]

    if "/v1/health" == req.path {
      let nonce = queryValue(req.query, "nonce")
      var extra: [(String, String)] = []
      switch proof {
      // What a server writing UTF-8 into a header sends.
      case "latin1": extra.append(("Station-Proof", String(repeating: "é", count: 64)))
      case "wrong": extra.append(("Station-Proof", Attach.proof("not-the-token", nonce)))
      case "none": break
      default: extra.append(("Station-Proof", Attach.proof(attachToken, nonce)))
      }
      return answer(conn, req.path, 200, json + extra, #"{"ok":true,"protocol":1}"#)
    }
    if "Bearer " + attachToken != req.get("authorization") || "1" != req.get("station-protocol") {
      return answer(conn, req.path, 401, json, wireFailure("station_token_allow", "no"))
    }
    if req.path.hasPrefix("/v1/policy/") {
      return polled(conn, req)
    }

    switch req.path {
    case "/v1/register":
      let n: Int = locked {
        sessions += 1
        return sessions
      }
      let bound = binding?(n) ?? #"{"state":"approved","resolve":"library","ttlSeconds":300}"#
      return answer(conn, req.path, 200, json, #"{"session":"s\#(n)","binding":"# + bound + "}")
    case "/v1/events":
      let n: Int = locked {
        batches += 1
        return batches
      }
      if 404 == events?(n) {
        return answer(conn, req.path, 404, json, wireFailure("station_no_session", "gone"))
      }
      let lines = req.body.split(separator: "\n").count
      return answer(conn, req.path, 200, json, #"{"accepted":\#(lines)}"#)
    case "/v1/session":
      return answer(conn, req.path, 200, json, #"{"ok":true,"removed":true}"#)
    case "/v1/forward":
      return forwarded(conn, req)
    default:
      return answer(conn, req.path, 404, json, wireFailure("station_no_route", req.path))
    }
  }

  // Whether the wait ran its course: a stop cuts it short.
  private func waited(_ ms: Int) -> Bool {
    let end = Date().addingTimeInterval(Double(ms) / 1000)
    while Date() < end {
      if locked({ stopped }) {
        return false
      }
      pause(10)
    }
    return true
  }

  private func polled(_ conn: Int32, _ req: Seen) -> Bool {
    let instance = String(req.path.dropFirst("/v1/policy/".count)).removingPercentEncoding ?? ""
    let version = Double(queryValue(req.query, "version")) ?? .nan
    let n: Int = locked {
      polls += 1
      return polls
    }
    guard let got = policy?(instance, version, n) else {
      Net.drain(conn)
      locked { cut.append(req.path) }
      return false
    }
    let json = [("Content-Type", "application/json")]
    if true == got["cut"] as? Bool {
      return false
    }
    if let status = got["status"] as? Int {
      return answer(conn, req.path, status, json, wireFailure("station_no_route", "no"))
    }
    let moved = got["version"] as? Double ?? Double(got["version"] as? Int ?? 0)
    return answer(
      conn, req.path, 200, json,
      #"{"ref":"# + quoted(instance) + #","version":"# + Descriptor.canonicalSerialize(.num(moved))
        + #","state":"approved"}"#)
  }

  private func forwarded(_ conn: Int32, _ req: Seen) -> Bool {
    let n: Int = locked {
      forwards += 1
      return forwards
    }
    if hold.contains(n) {
      let end = Date().addingTimeInterval(30)
      while !locked({ released }) && Date() < end {
        pause(20)
      }
      return false
    }
    let env = (try? jsonObject(req.body)) ?? [:]
    let given =
      forward?(env, req, n)
      ?? reply(
        200, #"{"echo":"# + quoted(env["url"] as? String ?? "") + "}",
        ("Station-Status", "201"), ("Station-Up-Content-Type", "application/json"),
        ("Station-Up-X-Rep", "a"), ("Station-Up-X-Rep", "b"))
    return answer(conn, req.path, given.status, given.pairs, given.body)
  }

  private func answer(
    _ conn: Int32, _ path: String, _ status: Int, _ pairs: [(String, String)], _ text: String
  ) -> Bool {
    return answer(conn, path, status, pairs, Array(text.utf8))
  }

  private func answer(
    _ conn: Int32, _ path: String, _ status: Int, _ pairs: [(String, String)], _ data: [UInt8]
  ) -> Bool {
    var head = "HTTP/1.1 \(status) \(200 == status ? "OK" : "Status")\r\n"
    for (name, value) in pairs {
      head += name + ": " + value + "\r\n"
    }
    head += "Content-Length: \(data.count)\r\n"
    if closes {
      head += "Connection: close\r\n"
    }
    head += "\r\n"
    guard Net.write(conn, Array(head.utf8)) else {
      return false
    }
    if stall.contains(path) {
      _ = Net.write(conn, Array(data.prefix(4)))
      Net.drain(conn)
    } else if cuts.contains(path) {
      _ = Net.write(conn, Array(data.prefix(4)))
    } else if trickle.contains(path) {
      if dribbled(conn, data) {
        return true
      }
    } else {
      return Net.write(conn, data)
    }
    locked { cut.append(path) }
    return false
  }

  // Whether every byte went before the client hung up.
  private func dribbled(_ conn: Int32, _ data: [UInt8]) -> Bool {
    var one = [UInt8](repeating: 0, count: 1)
    for byte in data {
      if !Net.write(conn, [byte]) {
        return false
      }
      var ready = pollfd(fd: conn, events: Int16(POLLIN), revents: 0)
      if 0 < Sys.poll(&ready, 300) && 0 >= Net.recvSome(conn, &one) {
        return false
      }
    }
    return true
  }
}

func acmeConfig(_ slug: String = "acme") -> SJson {
  return .map([
    "main": .map([
      "name": .str(slug.prefix(1).uppercased() + slug.dropFirst()), "slug": .str(slug),
      "version": .str("0.0.1"), "target": .str("swift"),
    ]),
    "feature": .map([:]),
    "options": .map([
      "base": .str("http://api.test"), "auth": .map(["prefix": .str("Bearer")]),
      "entity": .map([:]),
    ]),
    "entity": .map([:]),
  ])
}

/// What the SDK's fetcher hands back.
struct Res {
  let status: Int
  let headers: [String: String]
  let body: [UInt8]

  var text: String {
    return String(decoding: body, as: UTF8.self)
  }
}

/// What went around the proxy, as the SDK's own transport saw it.
struct Direct {
  let url: String
  let headers: [String: String]
  let body: Attach.Body
}

func directRes() -> Res {
  return Res(status: 200, headers: [:], body: Array("direct".utf8))
}

// An answer the proxy relayed, in the shape the SDK's fetcher gives one:
// repeats joined.
func relayedRes(_ status: Int, _ pairs: [(String, String)], _ bytes: [UInt8]) -> Res {
  var headers: [String: String] = [:]
  for (name, value) in pairs {
    headers[name] = headers[name].map { $0 + ", " + value } ?? value
  }
  return Res(status: status, headers: headers, body: bytes)
}

/// acme bound to a station as the generated feature binds it, sending as
/// the SDK's pipeline does: the placeholder in its auth header. What goes
/// around the proxy answers "direct".
final class Acme {
  final class Client {}

  let st: Station
  let binding: Binding
  let client: Client
  private let gate = NSLock()
  private var sent: [Direct] = []

  init(_ st: Station, _ fopts: SJson = .map([:]), slug: String = "acme") throws {
    let client = Client()
    guard let made = try st.featureBinding(client, ["station"], acmeConfig(slug), .map([:]), fopts)
    else {
      throw KitError("acme was bound already")
    }
    self.st = st
    self.client = client
    self.binding = made
  }

  var apikey: String {
    return SecretBroker.placeholderFor(binding.slug)
  }

  var direct: [Direct] {
    gate.lock()
    defer { gate.unlock() }
    return sent
  }

  func send(
    _ fullurl: String, method: String = "GET", headers extra: [String: String] = [:],
    body: Attach.Body = .empty, cancelled: (() -> Bool)? = nil, ctx: String? = nil
  ) throws -> Res {
    let headers = self.headers(extra)
    return try binding.transport(
      ctx, true, fullurl, method, headers, body: body, cancelled: cancelled,
      send: { place, injected, _ in self.went(place(fullurl), injected ?? headers, body) },
      respond: { status, pairs, bytes in relayedRes(status, pairs, bytes) },
      inspect: { res in (Int64(res.status), Int64(res.body.count)) })
  }

  /// As an adapter that hands over no body sends.
  func sendBare(_ fullurl: String) throws -> Res {
    let headers = self.headers([:])
    return try binding.transport(
      nil, true, fullurl, "GET", headers,
      { place, injected, _ in self.went(place(fullurl), injected ?? headers, .empty) },
      { res in (Int64(res.status), Int64(res.body.count)) })
  }

  private func headers(_ extra: [String: String]) -> [String: String] {
    var headers = ["authorization": "Bearer " + apikey]
    for (name, value) in extra {
      headers[name] = value
    }
    return headers
  }

  private func went(_ url: String, _ headers: [String: String], _ body: Attach.Body) -> Res {
    gate.lock()
    sent.append(Direct(url: url, headers: headers, body: body))
    gate.unlock()
    return directRes()
  }
}

/// A generated swift SDK in miniature: it binds with the station entry its
/// options carry, as the generated feature does.
final class AcmeSDK {
  let options: [String: Any?]
  var binding: Binding? = nil
  var direct: [String] = []

  init(_ options: [String: Any?]) throws {
    self.options = options
    let entry = featureEntry(options["feature"] ?? nil, "station") ?? [:]
    let handle = entry["station"] ?? nil
    guard nil != handle, let st = Station.from(handle) else {
      throw StationError("station_no_plugin", "the options carry no station")
    }
    binding = try st.featureBinding(
      self, ["station"], acmeConfig(), nativeJson(options), nativeJson(entry), handle)
  }

  func fetch(_ fullurl: String) throws -> Res {
    guard let binding = binding else {
      throw KitError("not bound")
    }
    let headers = ["authorization": "Bearer " + SecretBroker.placeholderFor(binding.slug)]
    return try binding.transport(
      nil, true, fullurl, "GET", headers, body: .empty, cancelled: nil,
      send: { place, _, _ in
        self.direct.append(place(fullurl))
        return directRes()
      },
      respond: { status, pairs, bytes in relayedRes(status, pairs, bytes) },
      inspect: { res in (Int64(res.status), Int64(res.body.count)) })
  }
}

extension XCTestCase {
  /// A HOME holding `token` (none when empty), for this test alone.
  @discardableResult
  func withToken(_ token: String) -> String {
    let home = FileManager.default.temporaryDirectory
      .appendingPathComponent("station-attach-" + UUID().uuidString).path
    try? FileManager.default.createDirectory(
      atPath: home + "/.voxgig/station", withIntermediateDirectories: true)
    if !token.isEmpty {
      writeToken(home, token)
    }
    setenv("HOME", home, 1)
    addTeardownBlock {
      setenv("HOME", testHome, 1)
      try? FileManager.default.removeItem(atPath: home)
    }
    return home
  }

  func fake(_ setup: ((FakeProxy) -> Void)? = nil) throws -> FakeProxy {
    let fake = FakeProxy()
    setup?(fake)
    try fake.start()
    addTeardownBlock { fake.stop() }
    return fake
  }

  /// A station over the env provider, its secret in ACME_APIKEY; `sdk` is
  /// the profile's sdk blocks, as JSON text.
  func attachStation(
    _ proxy: String?, folder: String? = nil, value: String = attachValue, sdk: String? = nil,
    closeAtTeardown: Bool = true
  ) throws -> Station {
    setenv("ACME_APIKEY", value, 1)
    var text = #"{"station":1,"profiles":{"default":{"secrets":{"providers":[{"kind":"env"}]}"#
    if let sdk = sdk {
      text += #","sdk":"# + sdk
    }
    text += "}}}"
    var opts: [String: SJson] = ["config": try SJson.parse(text)]
    if let proxy = proxy {
      opts["proxy"] = .str(proxy)
    }
    if let folder = folder {
      opts["folder"] = .str(folder)
    }
    let st = try Station(.map(opts))
    if closeAtTeardown {
      addTeardownBlock { st.close() }
    }
    return st
  }
}

let viaProxy = #"{"acme":{"resolve":"proxy"}}"#

func warns(_ st: Station) -> [String] {
  return st.events().compactMap {
    "station" == $0.get("kind").asStr ? $0.get("meta").get("warn").asStr : nil
  }
}

// The link hands a warning over after releasing its lock, so its state can be seen first.
func warnsOnce(_ st: Station, _ count: Int) throws -> [String] {
  try until("the warning", 3000) { warns(st).count >= count }
  return warns(st)
}

func warnsWith(_ st: Station, _ part: String) -> Int {
  return warns(st).filter { $0.contains(part) }.count
}

func httpEvents(_ st: Station) -> [SJson] {
  return st.events().filter { "http" == $0.get("kind").asStr }
}

func eventsHold(_ st: Station, _ text: String) -> Bool {
  return eventText(st).contains(text)
}

func proxyOf(_ st: Station) -> SJson {
  return st.status().get("proxy")
}

func isAttached(_ st: Station) -> Bool {
  return "attached" == st.status().get("mode").asStr
}

func isSolo(_ st: Station) -> Bool {
  return "solo" == proxyOf(st).get("state").asStr
}

func hasSessions(_ st: Station) -> Bool {
  return !(proxyOf(st).get("sessions").asList ?? []).isEmpty
}

func states(_ st: Station) -> [String] {
  return (proxyOf(st).get("sessions").asList ?? []).map { $0.get("state").asStr ?? "" }
}

func ended(_ fake: FakeProxy, _ sid: String) -> Bool {
  return fake.calls("/v1/session").contains { "DELETE" == $0.method && sid == $0.get("station-session") }
}

/// What the fake's handlers saw, each on a thread of its own.
final class Recorded<T> {
  private let mu = NSLock()
  private var items: [T] = []

  func add(_ one: T) {
    mu.lock()
    items.append(one)
    mu.unlock()
  }

  var all: [T] {
    mu.lock()
    defer { mu.unlock() }
    return items
  }
}

func envOf(_ call: Seen) throws -> [String: Any] {
  return try jsonObject(call.body)
}

func sessionsSeen(_ calls: [Seen]) -> [String] {
  return calls.map { $0.get("station-session") ?? "" }
}

func batchesWith(_ fake: FakeProxy, _ plugin: String) -> [Seen] {
  return fake.calls("/v1/events").filter { call in
    call.body.split(separator: "\n").contains { line in
      guard let ev = try? jsonObject(String(line)) else {
        return false
      }
      return "http" == ev["kind"] as? String && plugin == ev["plugin"] as? String
    }
  }
}
