// RUN: make test   (or: swift test --filter AttachDaemonTest)
//
// station-attach.md §8: the library against the real daemon from proxy/,
// built with `make -C proxy build`, skipping, and naming why, without it.
// Ported from java/test/com/voxgig/station/AttachDaemonTest.java.

import Foundation
import XCTest

@testable import VoxgigStation

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

let daemonValue = "sk_live_daemon_7"

func daemonBin() -> String {
  if let given = ProxyLink.env("STATION_PROXY_BIN"), !given.isEmpty {
    return given
  }
  return URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("proxy/voxgig-station").path
}

func requireDaemon() throws {
  let bin = daemonBin()
  guard FileManager.default.isExecutableFile(atPath: bin) else {
    throw XCTSkip("no daemon at " + bin + " (make -C proxy build)")
  }
}

func jsonText(_ value: Any?) -> String {
  guard let value = value,
    let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
  else {
    return "null"
  }
  return String(decoding: data, as: UTF8.self)
}

/// The daemon's own API, as a tool that holds its token calls it.
struct Wire {
  let url: String
  let token: String

  func call(_ method: String, _ path: String, _ body: String? = nil) throws -> [String: Any] {
    guard let base = Attach.httpBase(url) else {
      throw KitError("no base: " + url)
    }
    var headers = ["Authorization": "Bearer " + token, "Station-Protocol": "1"]
    if nil != body {
      headers["Content-Type"] = "application/json"
    }
    let ex = try Exchange.start(base, method, path, headers, body.map { Array($0.utf8) }, 10000, nil)
    return try jsonObject(String(decoding: try ex.readWhole(), as: UTF8.self))
  }

  func sessionIds() throws -> [String] {
    let sessions = try call("GET", "/v1/status")["sessions"] as? [[String: Any]] ?? []
    return sessions.compactMap { $0["session"] as? String }
  }
}

/// The API the daemon forwards to: `answer` replies to each request.
final class Upstream {
  private let answer: (Seen) -> Reply
  private let mu = NSLock()
  private var stopped = false
  private var listening: Int32 = -1
  private let finished = DispatchSemaphore(value: 0)
  private(set) var url = ""

  init(_ answer: @escaping (Seen) -> Reply) {
    self.answer = answer
  }

  func start() throws {
    let (fd, port) = try Net.listener(0)
    listening = fd
    url = "http://127.0.0.1:\(port)"
    ProxyLink.spawn { self.accepting() }
  }

  func stop() {
    mu.lock()
    let was = stopped
    stopped = true
    mu.unlock()
    if !was && 0 <= listening {
      finished.wait()
    }
  }

  private func isStopped() -> Bool {
    mu.lock()
    defer { mu.unlock() }
    return stopped
  }

  private func accepting() {
    while !isStopped() {
      var ready = pollfd(fd: listening, events: Int16(POLLIN), revents: 0)
      if 0 >= Sys.poll(&ready, 50) {
        continue
      }
      let conn = Net.accept(listening)
      if 0 > conn {
        continue
      }
      Net.quiet(conn)
      ProxyLink.spawn {
        defer { Sys.close(conn) }
        guard let req = Net.request(conn) else {
          return
        }
        let said = self.answer(req)
        var head = "HTTP/1.1 \(said.status) OK\r\n"
        for (name, value) in said.pairs {
          head += name + ": " + value + "\r\n"
        }
        head += "Content-Length: \(said.declared ?? said.body.count)\r\nConnection: close\r\n\r\n"
        _ = Net.write(conn, Array(head.utf8) + said.body)
      }
    }
    Sys.close(listening)
    finished.signal()
  }
}

// The first line a process prints, its output drained after so it never
// blocks on a full pipe.
func firstLine(_ handle: FileHandle, _ ms: Int) throws -> String {
  let gate = NSLock()
  var buf: [UInt8] = []
  let got = DispatchSemaphore(value: 0)
  ProxyLink.spawn {
    var told = false
    while true {
      let data = handle.availableData
      if data.isEmpty {
        break
      }
      if !told {
        gate.lock()
        buf += data
        told = buf.contains(10)
        gate.unlock()
        if told {
          got.signal()
        }
      }
    }
    if !told {
      got.signal()
    }
  }
  guard .success == got.wait(timeout: .now() + .milliseconds(ms)) else {
    throw KitError("the process printed nothing in \(ms) ms")
  }
  gate.lock()
  defer { gate.unlock() }
  guard let end = buf.firstIndex(of: 10) else {
    throw KitError("the process ended without a line")
  }
  return String(decoding: buf[..<end], as: UTF8.self)
}

extension XCTestCase {
  func daemonHome() throws -> String {
    let home = FileManager.default.temporaryDirectory
      .appendingPathComponent("station-daemon-" + UUID().uuidString).path
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(atPath: home) }
    return home
  }

  /// HOME is `home` for the rest of the test.
  func useHome(_ home: String) {
    setenv("HOME", home, 1)
    addTeardownBlock { setenv("HOME", testHome, 1) }
  }

  func spawnDaemon(_ args: [String], _ home: String, output: Bool) throws -> Pipe? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: daemonBin())
    proc.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["HOME"] = home
    env["ACME_APIKEY"] = nil
    env["VOXGIG_STATION_URL"] = nil
    proc.environment = env
    proc.standardInput = FileHandle(forReadingAtPath: "/dev/null")
    proc.standardError = FileHandle(forWritingAtPath: "/dev/null")
    let out = output ? Pipe() : nil
    proc.standardOutput = out ?? FileHandle(forWritingAtPath: "/dev/null")
    try proc.run()
    addTeardownBlock {
      kill(proc.processIdentifier, SIGKILL)
      proc.waitUntilExit()
    }
    return out
  }

  /// A daemon whose config declares `sdk`, in front of an API that
  /// answers with `answer`.
  func withDaemon(_ sdk: String, _ answer: @escaping (Seen) -> Reply) throws -> (
    base: String, api: String, wire: Wire
  ) {
    let home = try daemonHome()
    let config = home + "/station.json"
    try (#"{"station":1,"profiles":{"default":{"sdk":"# + sdk + "}}}")
      .write(toFile: config, atomically: true, encoding: .utf8)
    let api = Upstream(answer)
    try api.start()
    addTeardownBlock { api.stop() }

    let (free, port) = try Net.listener(0)
    Sys.close(free)
    let base = "http://127.0.0.1:\(port)"
    _ = try spawnDaemon(
      ["run", "--listen", "127.0.0.1:\(port)", "--config", config], home, output: false)

    let tokenFile = home + "/.voxgig/station/token"
    try until("the daemon", 10000) {
      guard FileManager.default.fileExists(atPath: tokenFile), let at = Attach.httpBase(base),
        let ex = try? Exchange.start(at, "GET", "/v1/health", [:], nil, 1000, nil)
      else {
        return false
      }
      return 200 == ex.status
    }
    useHome(home)
    let token = Attach.jsTrim(try String(contentsOfFile: tokenFile, encoding: .utf8))
    return (base, api.url, Wire(url: base, token: token))
  }

  /// The daemon in testkit mode: its clock moves only when told, and the
  /// transcript answers for the API, so nothing reaches a network.
  func withTestkit(_ config: String, _ transcript: String) throws -> Wire {
    let home = try daemonHome()
    let configFile = home + "/station.json"
    let transcriptFile = home + "/transcript.json"
    try config.write(toFile: configFile, atomically: true, encoding: .utf8)
    try transcript.write(toFile: transcriptFile, atomically: true, encoding: .utf8)
    let out = try spawnDaemon(
      [
        "testkit", "--config", configFile, "--transcript", transcriptFile, "--session-ttl", "1h",
      ], home, output: true)
    let announced = try jsonObject(try firstLine(out!.fileHandleForReading, 10000))
    guard let url = announced["url"] as? String, let tokenFile = announced["tokenFile"] as? String
    else {
      throw KitError("the testkit announced no url and token file")
    }
    useHome(home)
    return Wire(url: url, token: Attach.jsTrim(try String(contentsOfFile: tokenFile, encoding: .utf8)))
  }
}

final class AttachDaemonTest: XCTestCase {

  override class func setUp() {
    super.setUp()
    isolateHome()
  }

  override func setUp() {
    super.setUp()
    Station.reset()
    Station.resetFactories()
  }

  override func tearDown() {
    Station.reset()
    Station.resetFactories()
    unsetenv("ACME_APIKEY")
    super.tearDown()
  }

  func testForwardsCapturesWithoutTheCredentialAndEndsTheSession() throws {
    try requireDaemon()
    // The API echoes the credential back: design 15's capture case.
    let up = try withDaemon(#"{"acme":{"capture":"full"}}"#) { req in
      reply(
        200, "you sent " + (req.get("authorization") ?? "nothing"), ("Content-Type", "text/plain"),
        ("X-Rep", "a"), ("X-Rep", "b"))
    }
    let st = try attachStation(up.base, value: daemonValue)
    try until("attached", 5000) { isAttached(st) }
    let acme = try Acme(st)

    acme.binding.opStart("ctx-d")
    let res = try acme.send(up.api + "/echo", ctx: "ctx-d")
    acme.binding.opDone("ctx-d", "echo", "load", "ok")
    XCTAssertEqual(200, res.status)
    XCTAssertEqual("a, b", res.headers["x-rep"], "repeated")
    XCTAssertEqual("you sent Bearer " + daemonValue, res.text, "the API got the real value")
    XCTAssertEqual(0, acme.direct.count, "nothing goes direct")

    let captures =
      try up.wire.call("GET", "/v1/traffic?plugin=acme")["captures"] as? [[String: Any]] ?? []
    XCTAssertEqual(1, captures.count)
    let capture = try one(captures)
    let corr = try one(httpEvents(st)).get("corr").asStr ?? ""
    XCTAssertFalse(corr.isEmpty, "corr")
    XCTAssertEqual(corr, capture["corr"] as? String, "the capture's corr")
    XCTAssertEqual(200, capture["status"] as? Int, "the capture's status")
    XCTAssertEqual(
      "full", capture["depth"] as? String, "Station-Redact let the daemon keep the bodies")
    XCTAssertFalse(jsonText(capture).contains(daemonValue), "the capture holds the value")

    XCTAssertTrue(
      jsonText(try up.wire.call("GET", "/v1/status")).contains("acme"),
      "the session is live in the daemon's status")
    st.close()
    XCTAssertFalse(
      jsonText(try up.wire.call("GET", "/v1/status")["sessions"]).contains("acme"),
      "close ended the session")
  }

  func testPlacesACredentialInTheQueryAndCarriesBytesCapturingNeither() throws {
    try requireDaemon()
    let gate = NSLock()
    var got: [[UInt8]] = []
    let up = try withDaemon(#"{"acme":{"capture":"full"}}"#) { req in
      gate.lock()
      got.append(req.raw)
      gate.unlock()
      return reply(
        200, "you sent " + req.path + (req.query.map { "?" + $0 } ?? ""),
        ("Content-Type", "text/plain"))
    }
    let st = try attachStation(up.base, value: daemonValue)
    try until("attached", 5000) { isAttached(st) }
    let acme = try Acme(st)

    let target = up.api + "/up?key=" + qp(acme.apikey)
    let sent: [UInt8] = [0, 0xff, 0xfe, 1]
    let res = try acme.send(
      target, method: "PUT", headers: ["content-type": "application/octet-stream"],
      body: .bytes(sent))
    XCTAssertEqual(200, res.status)
    XCTAssertEqual(
      "you sent /up?key=" + daemonValue, res.text, "the API got the value in its query")
    gate.lock()
    let bodies = got
    gate.unlock()
    XCTAssertEqual([sent], bodies, "one request, with the bytes as the SDK sent them")
    XCTAssertEqual(0, acme.direct.count, "nothing goes direct")

    let capture = try one(
      try up.wire.call("GET", "/v1/traffic?plugin=acme")["captures"] as? [[String: Any]] ?? [])
    XCTAssertEqual(target, capture["reqUrl"] as? String, "the capture keeps the placeholder")
    XCTAssertEqual(true, capture["reqBinary"] as? Bool, "reqBinary")
    XCTAssertEqual(4, capture["reqBodyBytes"] as? Int, "reqBodyBytes")
    XCTAssertEqual(false, capture["replayable"] as? Bool, "replayable")
    XCTAssertNil(capture["reqBody"], "bytes are recorded by their size alone")
    XCTAssertEqual("you sent /up?key=[redacted]", capture["resBody"] as? String, "resBody")
    XCTAssertFalse(jsonText(capture).contains(daemonValue), "the capture holds the value")
  }

  func testCutsShortABodyTheAPICutsShortAndStaysAttached() throws {
    try requireDaemon()
    let up = try withDaemon(#"{"acme":{"capture":"full"}}"#) { req in
      switch req.path {
      case "/short":
        var cut = reply(200, #"{"partial":"seven"#, ("Content-Type", "application/json"))
        cut.declared = 100
        return cut
      case "/gzip":
        return reply(
          200, "this is not gzip", ("Content-Type", "text/plain"), ("Content-Encoding", "gzip"))
      default:
        return reply(200, "whole", ("Content-Type", "text/plain"))
      }
    }
    let st = try attachStation(up.base, value: daemonValue)
    try until("attached", 5000) { isAttached(st) }
    let acme = try Acme(st)

    for path in ["/short", "/gzip"] {
      XCTAssertThrowsError(try acme.send(up.api + path), path) { err in
        XCTAssertEqual("fetch: answer cut short", "\(err)", path)
      }
    }
    XCTAssertTrue(isAttached(st), "the daemon answered")
    XCTAssertEqual("whole", try acme.send(up.api + "/whole").text)
    XCTAssertEqual(0, acme.direct.count, "nothing goes direct")

    let captures =
      try up.wire.call("GET", "/v1/traffic?plugin=acme")["captures"] as? [[String: Any]] ?? []
    XCTAssertEqual(
      2, captures.filter { ($0["reason"] as? String ?? "").contains("upstream body failed") }.count,
      "the daemon says why in its capture")
  }

  func testRenewsAGrantTheTestkitClockExpiresAndSendsOnceMore() throws {
    try requireDaemon()
    let exchanges = ["first", "second"].map { name in
      #"{"name":"\#(name)","request":{"method":"GET","url":"https://api.acme.test/item","#
        + #""headers":{"authorization":"Bearer \#(daemonValue)"}},"#
        + #""response":{"headers":{"content-type":"text/plain"},"body":"\#(name)"}}"#
    }
    let wire = try withTestkit(
      #"{"station":1,"profiles":{"default":{"secrets":{"providers":[{"kind":"memory","#
        + #""values":{"ACME_APIKEY":"\#(daemonValue)"}}]},"sdk":{"acme":{"resolve":"proxy","#
        + #""capture":"full","policy":{"hosts":["api.acme.test"]}}}}}}"#,
      #"{"transcript":1,"exchanges":["# + exchanges.joined(separator: ",") + "]}")

    _ = try wire.call("POST", "/v1/approve/acme")
    let st = try Station(
      .map([
        "proxy": .str(wire.url),
        "config": try SJson.parse(
          #"{"station":1,"profiles":{"default":{"sdk":{"acme":{"resolve":"proxy"}}}}}"#),
      ]))
    addTeardownBlock { st.close() }
    try until("attached", 5000) { isAttached(st) }
    let acme = try Acme(st)
    XCTAssertFalse(acme.apikey.contains(daemonValue), "the application never holds the value")

    XCTAssertEqual("first", try acme.send("https://api.acme.test/item").text)
    let before = try wire.sessionIds()

    let clock = try wire.call("POST", "/v1/testkit/clock", #"{"advance":"16m"}"#)["clock"]
    XCTAssertEqual("2026-01-01T00:16:00Z", clock as? String)
    XCTAssertEqual(
      "second", try acme.send("https://api.acme.test/item").text,
      "the daemon refused the expired grant, and the library renewed it and sent once more")

    XCTAssertTrue(
      try wire.sessionIds().contains { !before.contains($0) }, "renewal registered a new session")
    let kit = try wire.call("GET", "/v1/testkit")
    XCTAssertEqual(
      [true, true], (kit["exchanges"] as? [[String: Any]] ?? []).map { $0["used"] as? Bool },
      "every exchange used")
    XCTAssertEqual(
      0, kit["unmatched"] as? Int, "every request the daemon sent was one the transcript expected")
    let traffic = try wire.call("GET", "/v1/traffic?plugin=acme")
    XCTAssertEqual(2, (traffic["captures"] as? [Any])?.count, "captures")
    XCTAssertFalse(jsonText(traffic).contains(daemonValue), "the traffic holds the value")
    XCTAssertEqual(0, acme.direct.count, "nothing goes direct")
  }

  func testAnApprovalAndARevocationReachARunningStationThroughItsPolicyPoll() throws {
    try requireDaemon()
    let wire = try withTestkit(
      #"{"station":1,"profiles":{"default":{"secrets":{"providers":[{"kind":"memory","#
        + #""values":{"ACME_APIKEY":"\#(daemonValue)"}}]},"sdk":{"acme":{"resolve":"proxy","#
        + #""capture":"full","policy":{"hosts":["api.acme.test"]}}}}}}"#,
      #"{"transcript":1,"exchanges":[{"name":"item","request":{"method":"GET","#
        + #""url":"https://api.acme.test/item","headers":{"authorization":"Bearer \#(daemonValue)"}},"#
        + #""response":{"headers":{"content-type":"text/plain"},"body":"item"}}]}"#)
    let st = try Station(
      .map([
        "proxy": .str(wire.url),
        "config": try SJson.parse(
          #"{"station":1,"profiles":{"default":{"sdk":{"acme":{"resolve":"proxy"}}}}}"#),
      ]))
    addTeardownBlock { st.close() }
    try until("attached", 5000) { isAttached(st) }
    let acme = try Acme(st)
    try until("pending", 5000) { ["pending"] == states(st) }
    let pending = try wire.sessionIds()

    _ = try wire.call("POST", "/v1/approve/acme")
    try until("approved", 5000) { ["approved"] == states(st) }
    try until("the session the pending policy bound is ended", 5000) {
      1 == (try? wire.sessionIds())?.count
    }
    let approved = try wire.sessionIds()
    XCTAssertFalse(
      pending.contains(approved[0]), "the approval registered the instance again, before any call")

    XCTAssertEqual("item", try acme.send("https://api.acme.test/item").text)
    XCTAssertEqual(
      approved, try wire.sessionIds(), "the call went with the grant that registration brought")

    _ = try wire.call("DELETE", "/v1/grants/acme")
    try until("registered again", 5000) {
      guard let now = try? wire.sessionIds() else {
        return false
      }
      return 1 == now.count && !approved.contains(now[0])
    }
    XCTAssertEqual(
      ["approved"], states(st),
      "a revocation ends the grant, and the instance registers again under its approval")
  }
}
