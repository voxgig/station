// RUN: make test   (or: swift test --filter AttachTest)
//
// station-attach.md §8: the library against a fake proxy that speaks the
// wire, ported from java/test/com/voxgig/station/AttachTest.java, less the
// cases on a raw answer read in parts, since this port reads one whole.

import Foundation
import XCTest

@testable import VoxgigStation

#if canImport(Glibc)
  import Glibc
#endif

final class AttachTest: XCTestCase {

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
    unsetenv("VOXGIG_STATION_URL")
    super.tearDown()
  }

  func testCarriesTheOperationAsAnEnvelope() throws {
    let home = withToken(attachToken)
    let app = home + "/app"
    try FileManager.default.createDirectory(atPath: app, withIntermediateDirectories: true)
    try "let package = Package(name: \"attach-app\", targets: [])\n"
      .write(toFile: app + "/Package.swift", atomically: true, encoding: .utf8)
    let fake = try self.fake()
    let st = try attachStation(fake.url, folder: app)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)

    acme.binding.opStart("ctx-1")
    let res = try acme.send("http://api.test/notes?q=1", ctx: "ctx-1")
    XCTAssertEqual(201, res.status)
    XCTAssertEqual("a, b", res.headers["x-rep"])
    XCTAssertEqual("application/json", res.headers["content-type"])
    XCTAssertEqual(#"{"echo":"http://api.test/notes?q=1"}"#, res.text)
    XCTAssertEqual(0, acme.direct.count, "nothing goes direct")
    acme.binding.opDone("ctx-1", "note", "list", "ok")

    let reg = try jsonObject(try one(fake.calls("/v1/register")).body)
    XCTAssertEqual("acme", reg["instance"] as? String)
    XCTAssertEqual("swift", (reg["process"] as? [String: Any])?["lang"] as? String)
    XCTAssertEqual("attach-app", (reg["process"] as? [String: Any])?["app"] as? String)
    XCTAssertEqual("acme", (reg["descriptor"] as? [String: Any])?["slug"] as? String)
    XCTAssertEqual(
      [], try one(fake.calls("/v1/health")).values("authorization"), "the probe carries no token")

    let fwd = try one(fake.calls("/v1/forward"))
    let https = httpEvents(st)
    XCTAssertEqual(1, https.count, "one http event")
    let event = try one(https)
    XCTAssertEqual(201, event.get("http").get("status").asNum)
    XCTAssertEqual(
      Double(res.body.count), event.get("http").get("bytes").asNum,
      "the event counts what inspect reads off the response the adapter built")
    XCTAssertEqual("s1", fwd.get("station-session"))
    XCTAssertEqual("acme", fwd.get("station-plugin"))
    XCTAssertNotNil(event.get("corr").asStr)
    XCTAssertEqual(event.get("corr").asStr, fwd.get("station-corr"))
    XCTAssertEqual("authorization", fwd.get("station-redact"))
    XCTAssertEqual([], fwd.values("station-grant"))
    let env = try envOf(fwd)
    XCTAssertEqual(["body", "headers", "method", "url"], env.keys.sorted())
    XCTAssertEqual("http://api.test/notes?q=1", env["url"] as? String)
    XCTAssertEqual("GET", env["method"] as? String)
    XCTAssertEqual(["authorization": "Bearer " + attachValue], env["headers"] as? [String: String])
    XCTAssertEqual("", env["body"] as? String)
    for call in fake.all() {
      XCTAssertEqual([], call.values("user-agent"), "the wire carries no agent: " + call.path)
    }
    XCTAssertFalse(eventsHold(st, attachValue), "no event carries the value")

    st.close()
    let ended = fake.calls("/v1/session")
    XCTAssertEqual(1, ended.count, "one session ended")
    XCTAssertEqual("DELETE", ended.first?.method)
    XCTAssertEqual("s1", ended.first?.get("station-session"))
    XCTAssertFalse(batchesWith(fake, "acme").isEmpty, "the events reached the proxy")
    XCTAssertFalse(
      fake.all().contains { $0.path.hasPrefix("/v1/policy/") }, "a binding without a version starts no poll")
    for call in fake.all() where "/v1/forward" != call.path {
      XCTAssertFalse(call.body.contains(attachValue), "only the envelope carries it: " + call.path)
    }
  }

  func testEventsReachTheProxyInABatchWhileTheStationIsOpen() throws {
    withToken(attachToken)
    let fake = try self.fake()
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    XCTAssertEqual(201, try acme.send("http://api.test/x").status)
    try until("the batch", 3000) { !batchesWith(fake, "acme").isEmpty }
    XCTAssertEqual("s1", try one(batchesWith(fake, "acme")).get("station-session"))
    XCTAssertTrue(isAttached(st), "still attached")
  }

  func testABatchTheProxyAnswers404RegistersItsSessionAgain() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.events = { n in 1 == n ? 404 : 200 } }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    XCTAssertEqual(201, try acme.send("http://api.test/x").status, "through the proxy")
    try until("a second registration", 3000) { 2 == fake.calls("/v1/register").count }
    try until("the new session", 3000) { hasSessions(st) }
    XCTAssertLessThan(0, proxyOf(st).get("events").get("dropped").asNum ?? 0, "its batch is dropped")
    XCTAssertEqual(201, try acme.send("http://api.test/x").status, "the next operation goes through")
    XCTAssertEqual(["s1", "s2"], sessionsSeen(fake.calls("/v1/forward")), "under the new session")
    XCTAssertEqual(0, acme.direct.count, "nothing goes around the proxy")
    XCTAssertTrue(isAttached(st), "still attached")
  }

  func testWithoutATokenIsSoloAtOnce() throws {
    withToken("")
    let st = try attachStation(nil)
    XCTAssertEqual(["proxy absent (not found); running solo"], try warnsOnce(st, 1))
    XCTAssertEqual("solo", st.status().get("mode").asStr)
    XCTAssertEqual("solo", proxyOf(st).get("state").asStr)
  }

  func testAProxyWhoseProofFailsReadsAsAbsence() throws {
    for proof in ["wrong", "none", "latin1"] {
      withToken(attachToken)
      let fake = try self.fake { $0.proof = proof }
      let st = try attachStation(fake.url)
      try until("solo", 3000) { isSolo(st) }
      XCTAssertEqual(
        ["proxy absent (proof-of-token failed); running solo"], try warnsOnce(st, 1), proof)
      let acme = try Acme(st)
      XCTAssertEqual("direct", try acme.send("http://api.test/x").text, proof)
      XCTAssertEqual(1, acme.direct.count, proof)
      XCTAssertEqual("Bearer " + attachValue, try one(acme.direct).headers["authorization"], proof)
      for call in fake.all() {
        XCTAssertEqual("/v1/health", call.path, "nothing but the probe reaches it: " + proof)
      }
    }
  }

  func testRequireFailsEachOperationNamingTheCause() throws {
    withToken(attachToken)
    let fake = try self.fake()
    fake.stop()
    setenv("VOXGIG_STATION_URL", fake.url, 1)
    let st = try attachStation("require")
    let acme = try Acme(st)
    let err = try stationError { try acme.send("http://api.test/x") }
    XCTAssertEqual("station_no_proxy", err.code)
    XCTAssertTrue(err.message.contains("(not found)"), err.message)
    XCTAssertEqual(0, acme.direct.count, "no request leaves the process unproxied")
  }

  func testRequireWaitsForTheProbeThenSendsThroughTheProxy() throws {
    withToken(attachToken)
    let fake = try self.fake()
    setenv("VOXGIG_STATION_URL", fake.url, 1)
    let st = try attachStation("require")
    let acme = try Acme(st)
    XCTAssertEqual(201, try acme.send("http://api.test/x").status)
    XCTAssertEqual(0, acme.direct.count)
    XCTAssertEqual(1, fake.calls("/v1/forward").count)
  }

  func testRequireReadsTheTokenFileAgainBeforeEachReprobe() throws {
    let home = withToken("")
    let fake = try self.fake()
    setenv("VOXGIG_STATION_URL", fake.url, 1)
    let st = try attachStation("require")
    let acme = try Acme(st)
    XCTAssertEqual("station_no_proxy", try stationError { try acme.send("http://api.test/x") }.code)
    writeToken(home, attachToken)
    pause(1100)
    XCTAssertEqual(201, try acme.send("http://api.test/x").status)
    XCTAssertEqual(0, acme.direct.count)
    XCTAssertEqual(1, fake.calls("/v1/forward").count)
  }

  func testR2NeverResolvesInProcess() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.binding = { _ in grantBinding } }
    let st = try attachStation(fake.url, sdk: viaProxy)
    let acme = try Acme(st)
    XCTAssertEqual(201, try acme.send("http://api.test/x").status)
    let fwd = try one(fake.calls("/v1/forward"))
    XCTAssertEqual("g1", fwd.get("station-grant"))
    XCTAssertEqual([], fwd.values("station-redact"))
    XCTAssertEqual(
      "Bearer [station:acme]", (try envOf(fwd)["headers"] as? [String: String])?["authorization"],
      "the placeholder travels")
    XCTAssertEqual("R2", try one(st.plugins()).get("rung").asStr)
  }

  func testR2WithoutAProxyFailsClosed() throws {
    withToken("")
    let st = try attachStation(nil, sdk: viaProxy)
    let acme = try Acme(st)
    let err = try stationError { try acme.send("http://api.test/x") }
    XCTAssertEqual("station_no_proxy", err.code)
    XCTAssertTrue(err.message.contains("resolve: proxy"), err.message)
    XCTAssertEqual(0, acme.direct.count, "never falls back to the chain")
  }

  func testR2PendingApprovalFailsClosedNamingTheApproval() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { _ in #"{"state":"pending","resolve":"library","ttlSeconds":300}"# }
    }
    let st = try attachStation(fake.url, sdk: viaProxy)
    let acme = try Acme(st)
    let err = try stationError { try acme.send("http://api.test/x") }
    XCTAssertEqual("station_no_proxy", err.code)
    XCTAssertTrue(err.message.contains("voxgig-station approve acme"), err.message)
    XCTAssertEqual(0, fake.calls("/v1/forward").count, "nothing is forwarded")
  }

  func testTheProxysRefusalsMapOntoTheCatalog() throws {
    withToken(attachToken)
    let answers = [
      "host": reply(403, wireFailure("station_host_allow", "egress denied")),
      "invalid": reply(400, wireFailure("station_forward_invalid", "bad envelope")),
      "upstream": reply(502, wireFailure("station_upstream", "upstream request failed: refused")),
    ]
    var next = "host"
    let fake = try self.fake { $0.forward = { _, _, _ in answers[next]! } }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)

    let host = try stationError { try acme.send("http://api.test/x") }
    XCTAssertEqual("station_host_allow", host.code)
    XCTAssertEqual("station_host_allow: egress denied", host.message)

    next = "invalid"
    XCTAssertEqual("station_protocol", try stationError { try acme.send("http://api.test/x") }.code)

    next = "upstream"
    XCTAssertThrowsError(try acme.send("http://api.test/x")) { err in
      XCTAssertFalse(err is StationError, "an upstream failure is no station error: \(err)")
      XCTAssertTrue("\(err)".contains("upstream request failed"), "\(err)")
    }
    XCTAssertEqual("attached", st.status().get("mode").asStr, "a refusal is not a lost proxy")
  }

  func testAnExpiredGrantReRegistersOnce() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { _ in
        #"{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g","grantTtlSeconds":900,"version":1}"#
      }
      $0.forward = { _, _, n in
        1 == n
          ? reply(403, wireFailure("station_grant_expired", "expired"))
          : reply(200, "ok", ("Station-Status", "200"))
      }
    }
    let st = try attachStation(fake.url, sdk: viaProxy)
    let acme = try Acme(st)
    try until("a poll", 3000) { 1 == fake.calls("/v1/policy/acme").count }
    XCTAssertEqual("ok", try acme.send("http://api.test/x").text)
    XCTAssertEqual(["s1", "s2"], sessionsSeen(fake.calls("/v1/forward")))
    try until("the old session is ended", 3000) { ended(fake, "s1") }
    try until("and its poll, while the new one holds", 3000) {
      2 == fake.calls("/v1/policy/acme").count && 1 == fake.cutPaths().count
    }
    XCTAssertEqual(["/v1/policy/acme"], fake.cutPaths(), "the old session's poll is cut")
  }

  func testAGrantTwoThirdsThroughItsLifeIsRenewedBeforeTheNextForward() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { n in
        #"{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g\#(n)","grantTtlSeconds":1.5}"#
      }
    }
    let st = try attachStation(fake.url, sdk: viaProxy)
    let acme = try Acme(st)
    _ = try acme.send("http://api.test/x")
    pause(1100)
    _ = try acme.send("http://api.test/y")
    let forwards = fake.calls("/v1/forward")
    XCTAssertEqual(["s1", "s2"], sessionsSeen(forwards), "the second forward goes under a new session")
    XCTAssertEqual(["g1", "g2"], forwards.map { $0.get("station-grant") ?? "" }, "and a renewed grant")
    XCTAssertEqual(2, fake.calls("/v1/register").count, "by registering again")
  }

  func testAGrantLifePastAnIntegersRangeIsKept() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { n in
        #"{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g\#(n)","grantTtlSeconds":1e11}"#
      }
    }
    let st = try attachStation(fake.url, sdk: viaProxy)
    let acme = try Acme(st)
    _ = try acme.send("http://api.test/x")
    _ = try acme.send("http://api.test/y")
    XCTAssertEqual(["s1", "s1"], sessionsSeen(fake.calls("/v1/forward")), "one session for both")
    XCTAssertEqual(1, fake.calls("/v1/register").count, "registered once")
  }

  // What String(value) gives in the canonical, for a number past an
  // integer's range and for those JSON cannot hold.
  func testAHeaderNumberIsTheCanonicalsTextOfIt() {
    XCTAssertEqual("9223372036854776000", Attach.stringText(.num(9_223_372_036_854_775_807.0)))
    XCTAssertEqual("1e+21", Attach.stringText(.num(1e21)))
    XCTAssertEqual("Infinity", Attach.stringText(.num(.infinity)))
    XCTAssertEqual("-Infinity", Attach.stringText(.num(-.infinity)))
    XCTAssertEqual("NaN", Attach.stringText(.num(.nan)))
  }

  func testAnEscapedSurrogateWithNoPartnerReadsAsTheReplacementCharacter() throws {
    for (escaped, text) in [
      (#"\ud83d"#, "\u{FFFD}"), (#"\uDE00x\ud83d\ud83d"#, "\u{FFFD}x\u{FFFD}\u{FFFD}"),
      (#"\ud83d\ude00"#, "\u{1F600}"), (#"\\ud83d"#, #"\ud83d"#),
    ] {
      let body = #"{"error":{"code":"c","message":""# + escaped + #""}}"#
      XCTAssertEqual(text, Attach.wireError(body)?.message, escaped)
    }
  }

  func testALostProxyDegradesR1ToDirect() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.closes = true }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    fake.stop()

    XCTAssertEqual("direct", try acme.send("http://api.test/x").text)
    XCTAssertEqual(1, acme.direct.count)
    XCTAssertEqual("solo", st.status().get("mode").asStr)
    XCTAssertTrue(
      warns(st).contains { $0.hasPrefix("proxy absent (lost: ECONNREFUSED)") }, "\(warns(st))")
  }

  func testACredentialInTheURLGoesDirectlyWithOneWarning() throws {
    withToken(attachToken)
    let fake = try self.fake()
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    let fullurl = "http://api.test/x?key=" + qp(acme.apikey)
    _ = try acme.send(fullurl)
    _ = try acme.send(fullurl)
    XCTAssertEqual(2, acme.direct.count, "both direct")
    XCTAssertEqual(0, fake.calls("/v1/forward").count, "the proxy never sees it")
    XCTAssertEqual(1, warnsWith(st, "goes in the URL"), "\(warns(st))")
  }

  func testAnR2PlaceholderInTheURLFailsClosed() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.binding = { _ in grantBinding } }
    let st = try attachStation(fake.url, sdk: viaProxy)
    let acme = try Acme(st)
    let err = try stationError { try acme.send("http://api.test/x?key=" + qp(acme.apikey)) }
    XCTAssertEqual("station_no_proxy", err.code)
    XCTAssertTrue(err.message.contains("goes in the URL"), err.message)
    XCTAssertEqual(0, acme.direct.count)
    XCTAssertEqual(0, fake.calls("/v1/forward").count, "nothing is sent")
  }

  func testACredentialInTheURLRidesAsStationCredential() throws {
    withToken(attachToken)
    let value = "sk live/1&é"
    let fake = try self.fake { $0.binding = { _ in carriesBinding } }
    let st = try attachStation(fake.url, value: value)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    let fullurl = "http://api.test/x?key=" + qp(acme.apikey) + "&q=1"
    XCTAssertEqual(201, try acme.send(fullurl).status)
    XCTAssertEqual(0, acme.direct.count)
    let fwd = try one(fake.calls("/v1/forward"))
    XCTAssertEqual("sk%20live%2F1%26%C3%A9", fwd.get("station-credential"))
    XCTAssertEqual("authorization", fwd.get("station-redact"))
    let env = try envOf(fwd)
    XCTAssertEqual(fullurl, env["url"] as? String, "the url keeps the placeholder")
    XCTAssertEqual("Bearer " + value, (env["headers"] as? [String: String])?["authorization"])
    XCTAssertEqual(0, warnsWith(st, "goes in the URL"))
    XCTAssertFalse(eventsHold(st, "sk%20live"), "no event carries the value")
  }

  func testAnR2PlaceholderInTheURLGoesToAProxyThatCarriesURL() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { _ in
        #"{"state":"approved","resolve":"proxy","ttlSeconds":300,"carries":["body","url"],"grant":"g1","grantTtlSeconds":900}"#
      }
    }
    let st = try attachStation(fake.url, sdk: viaProxy)
    let acme = try Acme(st)
    let fullurl = "http://api.test/x?key=" + qp(acme.apikey)
    XCTAssertEqual(201, try acme.send(fullurl).status)
    XCTAssertEqual(0, acme.direct.count)
    let fwd = try one(fake.calls("/v1/forward"))
    XCTAssertEqual("g1", fwd.get("station-grant"))
    XCTAssertEqual([], fwd.values("station-credential"), "the library holds no value to send")
    XCTAssertEqual(fullurl, try envOf(fwd)["url"] as? String)
  }

  func testBytesGoAsBase64ToAProxyThatCarriesBody() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.binding = { _ in carriesBinding } }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)

    var res = try acme.send(
      "http://api.test/up", method: "PUT", headers: ["content-type": "application/octet-stream"],
      body: .bytes([0, 1, 0xfe, 0xff]))
    XCTAssertEqual(201, res.status)
    var env = try envOf(try one(fake.calls("/v1/forward"), 0))
    XCTAssertEqual(["base64": "AAH+/w=="], env["body"] as? [String: String])
    XCTAssertEqual(
      "application/octet-stream", (env["headers"] as? [String: String])?["content-type"])

    res = try acme.send("http://api.test/up", method: "PUT", body: .bytes(Array(#"{"a":1}"#.utf8)))
    env = try envOf(try one(fake.calls("/v1/forward"), 1))
    XCTAssertEqual(#"{"a":1}"#, env["body"] as? String, "bytes that are UTF-8 stay text")
    XCTAssertNil((env["headers"] as? [String: String])?["content-type"], "a PUT names none")
    XCTAssertEqual(0, acme.direct.count)
  }

  func testBytesGoDirectlyPastAProxyThatDoesNotCarryBody() throws {
    withToken(attachToken)
    let fake = try self.fake()
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    _ = try acme.send("http://api.test/up", method: "PUT", body: .bytes([0xff, 0xfe]))
    _ = try acme.send("http://api.test/up", method: "PUT", body: .bytes([0xff, 0xfe]))
    XCTAssertEqual(2, acme.direct.count, "both direct")
    XCTAssertEqual(0, fake.calls("/v1/forward").count, "the proxy never sees it")
    XCTAssertEqual(1, warnsWith(st, "is not text"), "\(warns(st))")
  }

  func testABodyThatIsNeitherTextNorBytesIsCarriedByNoProxy() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.binding = { _ in carriesBinding } }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    _ = try acme.send("http://api.test/up", method: "PUT", body: .other)
    XCTAssertEqual(1, acme.direct.count)
    XCTAssertEqual(0, fake.calls("/v1/forward").count, "not forwarded")
    XCTAssertEqual(1, warnsWith(st, "neither text nor bytes"), "\(warns(st))")
  }

  // A body sent with no type gets the one the SDK's own send would give it.
  func testABodySentWithNoTypeGetsTheOneTheSDKsFetcherGives() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.binding = { _ in carriesBinding } }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    let typeOf = { (at: Int) throws -> [String: String] in
      try envOf(try one(fake.calls("/v1/forward"), at))["headers"] as? [String: String] ?? [:]
    }

    _ = try acme.send("http://api.test/form", method: "POST", body: .text("a=1"))
    XCTAssertEqual("a=1", try envOf(try one(fake.calls("/v1/forward"), 0))["body"] as? String)
    XCTAssertEqual("application/json", try typeOf(0)["content-type"])

    _ = try acme.send("http://api.test/up", method: "POST", body: .bytes([0xff, 1]))
    XCTAssertEqual("application/x-www-form-urlencoded", try typeOf(1)["content-type"])

    _ = try acme.send(
      "http://api.test/form", method: "POST", headers: ["Content-Type": "text/plain"],
      body: .text("a=1"))
    XCTAssertEqual(["Content-Type": "text/plain"], try typeOf(2).filter { "authorization" != $0.key })

    _ = try acme.send("http://api.test/x", method: "POST")
    XCTAssertNil(try typeOf(3)["content-type"], "no body, no type")
    XCTAssertEqual(0, acme.direct.count)
  }

  func testWhatAForwardCarriesFollowsTheRenewedBinding() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { n in
        1 == n ? carriesBinding : #"{"state":"approved","resolve":"library","ttlSeconds":300}"#
      }
      $0.forward = { _, _, _ in reply(404, wireFailure("station_no_session", "gone")) }
    }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    XCTAssertEqual("direct", try acme.send("http://api.test/x?key=" + qp(acme.apikey)).text)
    XCTAssertEqual(
      1, fake.calls("/v1/forward").count,
      "the renewed proxy does not carry url, so the second attempt never reaches it")
    XCTAssertEqual(["http://api.test/x?key=" + attachValue], acme.direct.map { $0.url })
    XCTAssertEqual(1, warnsWith(st, "goes in the URL"), "\(warns(st))")
  }

  func testAStatusWithNoBodyGetsAnEmptyOne() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.forward = { _, _, _ in reply(200, "", ("Station-Status", "204")) } }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    let res = try acme.send("http://api.test/x", method: "DELETE")
    XCTAssertEqual(204, res.status)
    XCTAssertEqual("", res.text)
  }

  func testAnAnswerCutShortFailsAsADirectReadWould() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.cuts = ["/v1/forward"] }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    XCTAssertThrowsError(try acme.send("http://api.test/x")) { err in
      XCTAssertTrue(err is TransportError, "\(err)")
      XCTAssertEqual("fetch: answer cut short", "\(err)")
    }
    XCTAssertEqual("attached", st.status().get("mode").asStr, "the upstream answered")
    XCTAssertEqual(0, acme.direct.count)
  }

  func testAnAdapterThatHandsOverNoBodyGoesDirectly() throws {
    withToken(attachToken)
    let fake = try self.fake()
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    XCTAssertEqual("direct", try acme.sendBare("http://api.test/x").text)
    XCTAssertEqual("direct", try acme.sendBare("http://api.test/x").text)
    XCTAssertEqual(2, acme.direct.count)
    XCTAssertEqual("Bearer " + attachValue, try one(acme.direct).headers["authorization"])
    XCTAssertEqual(0, fake.calls("/v1/forward").count)
    XCTAssertEqual(1, warnsWith(st, "cannot hand its request to the proxy"), "\(warns(st))")
    XCTAssertEqual(2, httpEvents(st).count, "each attempt is an event")
  }

  func testAnR2AdapterThatHandsOverNoBodyFailsClosed() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.binding = { _ in grantBinding } }
    let st = try attachStation(fake.url, sdk: viaProxy)
    let acme = try Acme(st)
    let err = try stationError { try acme.sendBare("http://api.test/x") }
    XCTAssertEqual("station_no_proxy", err.code)
    XCTAssertTrue(err.message.contains("cannot hand its request to the proxy"), err.message)
    XCTAssertEqual(0, acme.direct.count)
  }

  func testWarmNeverResolvesAnR2SecretInProcess() throws {
    withToken("")
    let st = try attachStation(
      nil, sdk: #"{"acme":{"resolve":"proxy"},"acme$later":{"resolve":"proxy"}}"#)
    _ = try Acme(st)
    let warm = st.warm(["acme", "acme$later"])
    XCTAssertEqual([], strings(warm.get("warmed")))
    XCTAssertEqual(
      ["acme", "acme$later"], strings(warm.get("missed")),
      "ACME_APIKEY is set, so a local resolution would have warmed it")
  }

  func testWarmReportsAnR2InstanceWarmOnceTheProxyHoldsAGrant() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { n in
        #"{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g\#(n)","grantTtlSeconds":900}"#
      }
    }
    let st = try attachStation(fake.url, sdk: viaProxy)
    _ = try Acme(st)
    let warm = st.warm(["acme"])
    XCTAssertEqual(["acme"], strings(warm.get("warmed")))
    XCTAssertEqual([], strings(warm.get("missed")))
    XCTAssertEqual(0, fake.calls("/v1/forward").count, "nothing is sent")
  }

  func testWarmReportsAnR2InstanceMissedWhileItsApprovalIsPending() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { _ in #"{"state":"pending","resolve":"library","ttlSeconds":300}"# }
    }
    let st = try attachStation(fake.url, sdk: viaProxy)
    _ = try Acme(st)
    let warm = st.warm(["acme"])
    XCTAssertEqual([], strings(warm.get("warmed")), "a session without a grant is not warm")
    XCTAssertEqual(["acme"], strings(warm.get("missed")))
    XCTAssertFalse(fake.calls("/v1/register").isEmpty, "it registered")
  }

  func testAnAutoStationReattachesOnceTheProxyIsBack() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.closes = true }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    fake.stop()
    _ = try acme.send("http://api.test/x")
    XCTAssertEqual("solo", st.status().get("mode").asStr)

    let back = try self.fake { $0.port = fake.port }
    pause(1100)
    _ = try acme.send("http://api.test/x")
    try until("attached again", 3000) { isAttached(st) }
    try until("a session again", 3000) { hasSessions(st) }
    XCTAssertEqual(201, try acme.send("http://api.test/x").status, "through the proxy")
    XCTAssertEqual(2, acme.direct.count, "only the operations before reattaching go direct")
    XCTAssertFalse(back.calls("/v1/forward").isEmpty, "the proxy that came back forwards")
  }

  func testAFailedReprobeWaitsOutTheNextBackoff() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.closes = true }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    fake.stop()
    _ = try acme.send("http://api.test/x")
    XCTAssertEqual("solo", st.status().get("mode").asStr)

    let back = try self.fake {
      $0.proof = "wrong"
      $0.port = fake.port
    }
    pause(1100)
    _ = try acme.send("http://api.test/x")
    try until("one failed reprobe", 3000) {
      1 == back.calls("/v1/health").count && isSolo(st)
    }
    pause(1100)
    for _ in 0..<5 {
      _ = try acme.send("http://api.test/x")
    }
    pause(100)
    XCTAssertEqual(1, back.calls("/v1/health").count, "the next probe waits for the doubled backoff")
  }

  func testHeartbeatsKeepAnIdleSessionInsideAShortTTL() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { _ in #"{"state":"approved","resolve":"library","ttlSeconds":0.3}"# }
    }
    let st = try attachStation(fake.url)
    _ = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    try until("two heartbeats", 2000) {
      2 <= fake.calls("/v1/events").filter { $0.raw.isEmpty && "s1" == $0.get("station-session") }.count
    }
  }

  func testACreateCloneRegistersAsTheDeclaredInstance() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.binding = { _ in grantBinding } }
    _ = try Station.provide("acme", Factory(acmeConfig()) { options in try AcmeSDK(options) })
    let st = try attachStation(fake.url, sdk: #"{"acme$prod":{"resolve":"proxy"}}"#)
    let client = try XCTUnwrap(try st.create("acme$prod") as? AcmeSDK)
    XCTAssertEqual(201, try client.fetch("http://api.test/x").status)
    let reg = try jsonObject(try one(fake.calls("/v1/register")).body)
    XCTAssertEqual("acme$prod", reg["instance"] as? String, "registered as the declared instance")
    XCTAssertEqual("acme$prod", try one(fake.calls("/v1/forward")).get("station-plugin"))
    XCTAssertEqual(["acme$1"], st.plugins().compactMap { $0.get("name").asStr }, "its own tag")
    XCTAssertEqual(0, client.direct.count)
  }

  func testAProbeThatStallsAfterItsHeadersFailsAtItsDeadline() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.stall = ["/v1/health"] }
    let st = try attachStation(fake.url)
    try until("solo", 3000) { isSolo(st) }
    XCTAssertEqual(["proxy absent (not found: timed out); running solo"], try warnsOnce(st, 1))
    try until("the probe cut", 3000) { fake.wasCut("/v1/health") }
  }

  func testALookupThatStallsEndsAtItsDeadline() throws {
    let fake = try self.fake()
    let saved = Exchange.lookup
    addTeardownBlock { Exchange.lookup = saved }
    let named = Attach.httpBase("http://proxy.example:\(fake.port)")!

    Exchange.lookup = { _, _ in
      pause(3000)
      throw VoxgigStation.WireError.notFound
    }
    let started = Date()
    XCTAssertThrowsError(try Exchange.start(named, "GET", "/v1/health", [:], nil, 300, nil)) {
      guard case VoxgigStation.WireError.timedOut = $0 else {
        return XCTFail("timed out, not \($0)")
      }
    }
    XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)

    let signalled = Date()
    let after = { Date().timeIntervalSince(signalled) > 0.2 }
    XCTAssertThrowsError(try Exchange.start(named, "GET", "/v1/health", [:], nil, 5000, after)) {
      guard case VoxgigStation.WireError.aborted = $0 else {
        return XCTFail("aborted, not \($0)")
      }
    }
    XCTAssertLessThan(Date().timeIntervalSince(signalled), 1.5)

    Exchange.lookup = { _, port in try Exchange.addresses("127.0.0.1", port, AI_NUMERICHOST) }
    let found = try Exchange.start(named, "GET", "/v1/health", [:], nil, 3000, nil)
    found.close()
    XCTAssertEqual(200, found.status, "the address the lookup gave is reached")

    Exchange.lookup = { _, _ in throw KitError("an address is looked up") }
    for literal in ["127.0.0.1", "[::1]"] {
      do {
        try Exchange.start(Attach.httpBase("http://\(literal):\(fake.port)")!, "GET", "/v1/health",
          [:], nil, 3000, nil).close()
      } catch {
        XCTAssertTrue(error is VoxgigStation.WireError, "\(literal): \(error)")
      }
    }
  }

  func testAProbeWhoseLookupStallsFailsAtItsDeadline() throws {
    withToken(attachToken)
    let fake = try self.fake()
    let saved = Exchange.lookup
    addTeardownBlock { Exchange.lookup = saved }
    Exchange.lookup = { _, port in
      pause(3000)
      return try Exchange.addresses("127.0.0.1", port, AI_NUMERICHOST)
    }
    let st = try attachStation("http://proxy.example:\(fake.port)")
    try until("solo", 2500) { isSolo(st) }
    XCTAssertEqual(["proxy absent (not found: timed out); running solo"], try warnsOnce(st, 1))
    XCTAssertEqual(0, fake.calls("/v1/health").count)
  }

  // The fake listens on 127.0.0.1 alone, so neither address before it answers.
  func testANamesAddressesAreTriedInTurnUntilOneAnswers() throws {
    withToken(attachToken)
    let fake = try self.fake()
    let saved = Exchange.lookup
    addTeardownBlock { Exchange.lookup = saved }
    Exchange.lookup = { _, port in
      try ["::1", "127.0.0.2", "127.0.0.1"].flatMap { try Exchange.addresses($0, port, AI_NUMERICHOST) }
    }
    let st = try attachStation("http://proxy.example:\(fake.port)")
    try until("attached", 3000) { isAttached(st) }
    XCTAssertEqual(201, try Acme(st).send("http://api.test/x").status)
  }

  // A byte comes sooner than any read's own bound, so only the deadline ends it.
  func testAProbeAnsweredOnAClosingConnectionFailsAtItsDeadline() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.trickle = ["/v1/health"]
      $0.closes = true
    }
    let st = try attachStation(fake.url)
    try until("solo", 3000) { isSolo(st) }
    XCTAssertEqual(["proxy absent (not found: timed out); running solo"], try warnsOnce(st, 1))
    try until("the probe cut", 3000) { fake.wasCut("/v1/health") }
  }

  func testARegistrationThatStallsDetachesAtItsDeadline() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.stall = ["/v1/register"] }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    _ = try Acme(st)
    try until("solo", 7000) { isSolo(st) }
    try until("the warning", 3000) {
      warns(st).contains("proxy absent (lost: timed out); running solo")
    }
    try until("the registration cut", 3000) { fake.wasCut("/v1/register") }
  }

  // A forward the signal outlived is no lost proxy.
  func testACallersCancellationLeavesTheLinkAttached() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.hold = [1] }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }

    let gate = NSLock()
    var signalled = false
    var outcome: Result<Res, Error>? = nil
    let done = DispatchSemaphore(value: 0)
    ProxyLink.spawn {
      let got = Result {
        try acme.send(
          "http://api.test/x",
          cancelled: {
            gate.lock()
            defer { gate.unlock() }
            return signalled
          })
      }
      gate.lock()
      outcome = got
      gate.unlock()
      done.signal()
    }
    try until("the forward", 3000) { !fake.calls("/v1/forward").isEmpty }
    gate.lock()
    signalled = true
    gate.unlock()
    let ended = done.wait(timeout: .now() + 5)
    fake.release()
    XCTAssertEqual(.success, ended, "the send ends while the proxy still holds its answer")
    if .success != ended {
      _ = done.wait(timeout: .now() + 10)
    }

    gate.lock()
    let result = outcome
    gate.unlock()
    guard case .failure(let err)? = result else {
      throw KitError("the send did not fail: \(String(describing: result))")
    }
    XCTAssertTrue(err is TransportError, "a cancellation raises as the SDK's own does: \(err)")
    XCTAssertEqual("fetch: request aborted", "\(err)")
    XCTAssertEqual("attached", st.status().get("mode").asStr)
    XCTAssertEqual(1, proxyOf(st).get("sessions").asList?.count, "the session stays")
    XCTAssertEqual(201, try acme.send("http://api.test/x").status, "the next goes through")
    XCTAssertEqual(0, acme.direct.count, "nothing goes around the proxy")
    for warn in warns(st) {
      XCTAssertFalse(warn.hasPrefix("proxy absent"), warn)
    }
  }

  func testACancellationAlreadySignalledOpensNoConnection() throws {
    withToken(attachToken)
    let fake = try self.fake()
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    XCTAssertThrowsError(try acme.send("http://api.test/x", cancelled: { true })) { err in
      XCTAssertTrue(err is TransportError, "\(err)")
      XCTAssertEqual("fetch: request aborted", "\(err)")
    }
    pause(300)
    XCTAssertEqual(0, fake.calls("/v1/forward").count, "nothing is sent")
    XCTAssertEqual(0, fake.emptyConnections(), "no connection is opened")
    XCTAssertEqual(0, acme.direct.count, "nothing goes around the proxy")
    XCTAssertTrue(isAttached(st), "still attached")
  }

  func testAnApprovalGivenAfterRegisteringTakesEffectAtTheNextOperation() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { n in
        1 == n
          ? #"{"state":"pending","resolve":"library","ttlSeconds":300}"#
          : #"{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g2","grantTtlSeconds":900}"#
      }
    }
    let st = try attachStation(fake.url, sdk: viaProxy)
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    XCTAssertEqual(201, try acme.send("http://api.test/x").status)
    XCTAssertEqual("g2", try one(fake.calls("/v1/forward")).get("station-grant"), "the new grant")
  }

  func testASessionPollsItsPolicyFromTheBindingsVersionAndRegistersAgainOnceItMoves() throws {
    withToken(attachToken)
    let polled = Recorded<String>()
    let approved = DispatchSemaphore(value: 0)
    let fake = try self.fake {
      $0.binding = { n in
        #"{"state":""# + (1 == n ? "pending" : "approved")
          + #"","resolve":"library","ttlSeconds":300,"version":\#(n)}"#
      }
      $0.policy = { instance, version, n in
        polled.add(instance + " " + Descriptor.canonicalSerialize(.num(version)))
        return 1 == n && .success == approved.wait(timeout: .now() + 5) ? ["version": 2] : nil
      }
    }
    let st = try attachStation(fake.url)
    _ = try Acme(st)
    try until("a poll", 3000) { 1 == polled.all.count }
    XCTAssertEqual(["pending"], states(st))
    approved.signal()
    try until("a poll from the version that moved", 3000) { 2 == polled.all.count }
    XCTAssertEqual(["acme 1", "acme 2"], polled.all)
    XCTAssertEqual(["approved"], states(st))
    try until("the session the old policy bound is ended", 3000) { ended(fake, "s1") }
    XCTAssertEqual([], fake.cutPaths(), "nothing cut")
    let started = Date()
    st.close()
    XCTAssertLessThan(Date().timeIntervalSince(started), 1, "close waits on no poll")
    try until("close ended the held poll", 1000) { 1 == fake.cutPaths().count }
    XCTAssertEqual(["/v1/policy/acme"], fake.cutPaths(), "the held poll is cut")
  }

  func testAPollAnsweredAtTheSameVersionIsHeldAgainAndOneThatFailsWaitsForTheHeartbeat() throws {
    for (how, failed) in [("refused", ["status": 500] as [String: Any]), ("cut short", ["cut": true])] {
      withToken(attachToken)
      let polled = Recorded<Double>()
      let fake = try self.fake {
        $0.binding = { _ in #"{"state":"approved","resolve":"library","ttlSeconds":300,"version":4}"# }
        $0.policy = { _, version, n in
          polled.add(version)
          if 3 > n {
            return ["version": version]
          }
          return 3 == n ? failed : nil
        }
      }
      let st = try attachStation(fake.url)
      _ = try Acme(st)
      try until("three polls, " + how, 3000) { 3 <= polled.all.count }
      pause(400)
      XCTAssertEqual([4, 4, 4], polled.all, "nothing polls again before the heartbeat, " + how)
      XCTAssertEqual(1, fake.calls("/v1/register").count, "an unmoved version registers nothing, " + how)
      XCTAssertTrue(isAttached(st), "a failed poll is not a lost proxy, " + how)
      st.close()
    }
  }

  func testTheHeartbeatStartsARefusedPollAgain() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { _ in #"{"state":"approved","resolve":"library","ttlSeconds":0.6,"version":1}"# }
      $0.policy = { _, _, _ in ["status": 500] }
    }
    let st = try attachStation(fake.url)
    _ = try Acme(st)
    try until("three polls", 2000) { 3 <= fake.calls("/v1/policy/acme").count }
  }

  func testLosingTheProxyEndsTheHeldPoll() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { _ in #"{"state":"approved","resolve":"library","ttlSeconds":300,"version":1}"# }
      $0.forward = { _, _, _ in reply(401, wireFailure("station_token_allow", "no")) }
    }
    let st = try attachStation(fake.url)
    let acme = try Acme(st)
    try until("a poll", 3000) { 1 == fake.calls("/v1/policy/acme").count }
    _ = try? acme.send("http://api.test/x")
    XCTAssertTrue(isSolo(st), "lost")
    try until("the poll is cut", 1000) { 1 == fake.cutPaths().count }
    XCTAssertEqual(["/v1/policy/acme"], fake.cutPaths(), "the poll is cut")
  }

  func testAStationLetGoEndsItsHeldPoll() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.binding = { _ in #"{"state":"approved","resolve":"library","ttlSeconds":300,"version":1}"# }
    }
    weak var link: ProxyLink?
    try {
      let st = try attachStation(fake.url, closeAtTeardown: false)
      _ = try Acme(st)
      try until("a poll", 3000) { 1 == fake.calls("/v1/policy/acme").count }
      link = st.link
    }()
    try until("the link is let go", 3000) { nil == link }
    try until("its poll is cut", 1000) { 1 == fake.cutPaths().count }
    XCTAssertEqual(["/v1/policy/acme"], fake.cutPaths(), "the held poll is cut")
  }

  func testStatusNamesTheProxyAndItsSessionsAndCloseEndsThem() throws {
    withToken(attachToken)
    let fake = try self.fake()
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    _ = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    let proxy = proxyOf(st)
    XCTAssertEqual(fake.url, proxy.get("url").asStr)
    XCTAssertEqual("attached", proxy.get("state").asStr)
    XCTAssertEqual(
      #"[{"instance":"acme","resolve":"library","state":"approved"}]"#,
      Descriptor.canonicalSerialize(proxy.get("sessions")))
    st.close()
    XCTAssertEqual("closed", proxyOf(st).get("state").asStr)
    XCTAssertEqual(1, fake.calls("/v1/session").count, "the session ended")
  }

  func testCloseSendsTheEventsQueuedBehindABatchInFlight() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.delay = { path, body, _ in "/v1/events" == path && body.contains("/one") ? 400 : 0 }
    }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    _ = try acme.send("http://api.test/one")
    try until("the first batch", 3000) { fake.postedPaths().contains("/one") }
    _ = try acme.send("http://api.test/two")
    st.close()
    XCTAssertEqual(["/one", "/two"], fake.postedPaths())
  }

  func testASessionThatRegistersWhileTheLinkClosesIsEnded() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.delay = { path, _, n in "/v1/register" == path && 2 == n ? 200 : 0 }
    }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    _ = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    _ = try Acme(st, slug: "beta")
    try until("the second registration", 3000) { 2 == fake.calls("/v1/register").count }
    st.close()
    XCTAssertEqual(
      ["DELETE s1", "DELETE s2"],
      fake.calls("/v1/session").map { $0.method + " " + ($0.get("station-session") ?? "") }.sorted())
  }

  func testARegistrationThatSettlesWhileTheLinkClosesPostsItsEventsThenEnds() throws {
    withToken(attachToken)
    let fake = try self.fake {
      $0.delay = { path, _, n in "/v1/register" == path && 2 == n ? 300 : 0 }
    }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    _ = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    _ = try Acme(st, slug: "beta")
    try until("the second registration", 3000) { 2 == fake.calls("/v1/register").count }
    let started = Date()
    st.close()
    XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
    let seen = fake.all()
    let under = seen.indices.filter { "s2" == seen[$0].get("station-session") }
    let posted = under.first { "/v1/events" == seen[$0].path }
    let ended = under.first { "/v1/session" == seen[$0].path }
    guard let at = posted, let end = ended, at < end else {
      return XCTFail("posted at \(String(describing: posted)), ended at \(String(describing: ended))")
    }
    let got = seen[at].body.split(separator: "\n").compactMap { line -> String? in
      guard let ev = try? jsonObject(String(line)) else {
        return nil
      }
      return "\(ev["kind"] as? String ?? "") \(ev["plugin"] as? String ?? "")"
    }
    XCTAssertEqual(["construct beta"], got)
  }

  func testAnEventQueuedWhileTheLinkClosesStartsNoFlush() throws {
    withToken(attachToken)
    let fake = try self.fake { $0.delay = { path, _, _ in "/v1/session" == path ? 600 : 0 } }
    let st = try attachStation(fake.url)
    try until("attached", 3000) { isAttached(st) }
    let acme = try Acme(st)
    try until("a session", 3000) { hasSessions(st) }
    let closed = DispatchSemaphore(value: 0)
    ProxyLink.spawn {
      st.close()
      closed.signal()
    }
    try until("the close's end of the session", 3000) { !fake.calls("/v1/session").isEmpty }
    _ = try acme.send("http://api.test/late")
    closed.wait()
    XCTAssertFalse(fake.postedPaths().contains("/late"))
  }
}

/// The wire's framing, against a server written by hand.
final class AttachWireTest: XCTestCase {

  override class func setUp() {
    super.setUp()
    isolateHome()
  }

  // One connection, answered by `script` with the request already read.
  func once(_ script: @escaping (Int32) -> Void) throws -> String {
    let (fd, port) = try Net.listener(0)
    addTeardownBlock {
      Net.shutdown(fd)
      Sys.close(fd)
    }
    ProxyLink.spawn {
      let conn = Net.accept(fd)
      if 0 > conn {
        return
      }
      Net.quiet(conn)
      _ = Net.request(conn)
      script(conn)
      Sys.close(conn)
    }
    return "http://127.0.0.1:\(port)"
  }

  func exchange(_ url: String, _ method: String) throws -> Exchange {
    guard let base = Attach.httpBase(url) else {
      throw KitError("no base: " + url)
    }
    return try Exchange.start(base, method, "/v1/x", [:], nil, 2000, nil)
  }

  func whole(_ url: String, _ method: String = "GET") throws -> String {
    return String(decoding: try exchange(url, method).readWhole(), as: UTF8.self)
  }

  func testABodyFramedByItsLength() throws {
    let url = try once { conn in
      _ = Net.write(conn, Array("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-A: 1\r\nX-A: 2\r\n\r\nhelloEXTRA".utf8))
    }
    let ex = try exchange(url, "GET")
    XCTAssertEqual(200, ex.status)
    XCTAssertEqual("hello", String(decoding: try ex.readWhole(), as: UTF8.self), "the length, no more")
    XCTAssertEqual("Content-Length|5|X-A|1|X-A|2", ex.pairs.joined(separator: "|"), "repeats kept")
  }

  func testACodingOtherThanChunkedIsFramedByTheConnectionsEnd() throws {
    let url = try once { conn in
      _ = Net.write(conn, Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\nto the end".utf8))
    }
    XCTAssertEqual("to the end", try whole(url))
  }

  func testAChunkedBody() throws {
    let url = try once { conn in
      _ = Net.write(
        conn,
        Array(
          ("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
            + "3;x=y\r\nabc\r\n2\r\nde\r\n0\r\nT: 1\r\n\r\n").utf8))
    }
    XCTAssertEqual("abcde", try whole(url), "chunks joined, extensions and trailers left out")
  }

  func testABodyFramedByTheConnectionsEnd() throws {
    let url = try once { conn in _ = Net.write(conn, Array("HTTP/1.1 200 OK\r\n\r\nto the end".utf8)) }
    XCTAssertEqual("to the end", try whole(url))
  }

  func testAnAnswerWithNoBodyIsReadWithoutWaitingForOne() throws {
    for (method, status) in [("HEAD", "200"), ("GET", "204"), ("GET", "304")] {
      let url = try once { conn in
        _ = Net.write(conn, Array("HTTP/1.1 \(status) X\r\nContent-Length: 9\r\n\r\n".utf8))
        pause(3000)
      }
      let started = Date()
      XCTAssertEqual("", try whole(url, method), method + " " + status)
      XCTAssertLessThan(Date().timeIntervalSince(started), 1, "no wait: " + method + " " + status)
    }
  }

  func testAMalformedAnswerFails() throws {
    let answers = [
      "a status line that is not HTTP": "SMTP ready\r\n\r\n",
      "a length that is not a number": "HTTP/1.1 200 OK\r\nContent-Length: 1x\r\n\r\nx",
      "two lengths that disagree":
        "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nxx",
      "two lengths that agree": "HTTP/1.1 200 OK\r\nContent-Length: 2\r\ncontent-length: 2\r\n\r\nxx",
      "a length beside a transfer coding":
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nxx\r\n0\r\n\r\n",
      "a chunk size that is not hex": "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
      "a length with a sign": "HTTP/1.1 200 OK\r\nContent-Length: +2\r\n\r\nxx",
      "a chunk size with a sign":
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n+2\r\nxx\r\n0\r\n\r\n",
      "a body cut short": "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nshort",
    ]
    for (what, text) in answers {
      let url = try once { conn in _ = Net.write(conn, Array(text.utf8)) }
      XCTAssertThrowsError(try whole(url), what)
    }
  }

  func testABaseWithoutAHostIsNoBase() {
    XCTAssertNil(Attach.httpBase("http://:8299"), "empty host")
    XCTAssertNil(Attach.httpBase("http://user@:8299"), "empty host after userinfo")
    XCTAssertNil(Attach.httpBase("http://h:99999"), "port out of range")
    XCTAssertNil(Attach.httpBase("ftp://h"), "not http")
    XCTAssertEqual(443, Attach.httpBase("https://h")?.port, "https default port")
    XCTAssertEqual("[::1]", Attach.httpBase("http://[::1]:9/p/")?.host, "an IPv6 host")
    XCTAssertEqual("/p", Attach.httpBase("http://[::1]:9/p/")?.path, "the path without its slash")
  }

  func testTheTokenFileIsReadAtEachCallAndOnlyUTF8() throws {
    let home = withToken("")
    XCTAssertNil(Attach.readToken(), "no file")
    writeToken(home, "  tok  ")
    XCTAssertEqual("tok", Attach.readToken(), "trimmed")
    writeToken(home, "\u{FEFF}tok\u{2028}")
    XCTAssertEqual("tok", Attach.readToken(), "trimmed as JavaScript trims")
    _ = FileManager.default.createFile(atPath: Attach.tokenPath(), contents: Data([0xff, 0x74]))
    XCTAssertNil(Attach.readToken(), "not UTF-8")
    writeToken(home, "")
    XCTAssertNil(Attach.readToken(), "blank")
  }

  // Python's hashlib and hmac computed each answer.
  func testTheProofDigestsMatchKnownAnswers() {
    let hash = { (text: String) in Attach.hex(Sha256.hash(Array(text.utf8))) }
    XCTAssertEqual("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", hash(""))
    XCTAssertEqual("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", hash("abc"))
    let padded = [
      55: "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318",
      56: "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a",
      63: "7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34",
      64: "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb",
      65: "635361c48bb9eab14198e76ea8ab7f1a41685d6ad62aa9146d301d4f17eb0ae0",
      1000: "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3",
    ]
    for (count, want) in padded {
      XCTAssertEqual(want, hash(String(repeating: "a", count: count)), "\(count) bytes")
    }

    let mac = { (key: String, text: String) in
      Attach.hex(Sha256.hmac(Array(key.utf8), Array(text.utf8)))
    }
    XCTAssertEqual(
      "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7",
      Attach.hex(Sha256.hmac([UInt8](repeating: 0x0b, count: 20), Array("Hi There".utf8))),
      "RFC 4231 case 1")
    XCTAssertEqual(
      "b563f92fb1a114877408fa27ee56cdc4a0b2dd30807de9559d4bff27f5a2c1fb",
      mac(String(repeating: "k", count: 64), "exact block key"))
    XCTAssertEqual(
      "5903eedefe0bba3f15b658715e41d71f1848739bddf19e497e968df5723dcd56",
      mac(String(repeating: "k", count: 100), "long key"), "a key longer than a block is hashed")
    XCTAssertEqual(
      "d5f235e5b14c8291a022e0b480a8db119da5ff14a4c172c3d383513e1db72d0e", mac("té", "né"))
    XCTAssertEqual(
      "54cca52dcfe7a3e5d997c6c5e7641d793e4899ecf732afcd991b7a1ce8767ea9",
      Attach.proof("tok-1", "0123456789abcdef"))
  }

  func testTheAppNameIsTheLiteralNameOfTheNearestPackage() throws {
    let top = FileManager.default.temporaryDirectory
      .appendingPathComponent("station-app-" + UUID().uuidString).path
    addTeardownBlock { try? FileManager.default.removeItem(atPath: top) }
    for folder in [
      "repo/.git", "repo/a/b/c", "bare/.git", "bare/src", "repo/inner", "repo/escaped",
      "repo/interpolated", "repo/empty",
    ] {
      try FileManager.default.createDirectory(
        atPath: top + "/" + folder, withIntermediateDirectories: true)
    }
    let manifests = [
      "repo/Package.swift": "// swift-tools-version:5.9\nlet package = Package(name: \"outer\")\n",
      "repo/inner/Package.swift": "let package = Package(\n  name : \"inner\",\n  products: []\n)\n",
      "repo/escaped/Package.swift": "let package = Package(name: \"a\\\"b\")\n",
      "repo/interpolated/Package.swift": "let package = Package(name: \"\\(prefix)-x\")\n",
      "repo/empty/Package.swift": "let package = Package(name: \"\")\n",
      "Package.swift": "let package = Package(name: \"beyond-the-repository\")\n",
    ]
    for (path, text) in manifests {
      try text.write(toFile: top + "/" + path, atomically: true, encoding: .utf8)
    }
    let cases: [(String, String, String)] = [
      ("repo/inner", "/srv/bin/app", "inner"),
      ("repo/a/b/c", "/srv/bin/app", "outer"),
      ("repo/escaped", "/srv/bin/app", "outer"),
      ("repo/interpolated", "/srv/bin/app", "outer"),
      ("repo/empty", "/srv/bin/app", "outer"),
      ("bare/src", "/srv/bin/app", "app"),
      ("bare/src", "/srv/bin/app/", "app"),
      ("bare/src", "", ""),
    ]
    for (folder, main, want) in cases {
      XCTAssertEqual(want, Attach.appName(top + "/" + folder, main), folder + " " + main)
    }
  }
}
