// RUN: make test   (or: swift test)
//
// The secret broker over sekreto (design 5): each built-in store, a vault
// read through sekreto's hashicorp kind, and what a store that misses,
// cannot answer or does not exist becomes. dart/test/station.dart holds
// the same cases for the other port that carries its own sekreto.

import Foundation
import XCTest

@testable import VoxgigStation

#if canImport(Glibc)
  import Glibc
#endif

/// A vault that speaks KV v2 as sekreto's hashicorp kind reads it: fields
/// by path. `body` or `status`, when set, answers every read, and `entering`
/// runs before each answer, with the request's count from 1.
final class StubVault {
  var secrets: [String: [String: String]] = [:]
  var body: String? = nil
  var status: Int? = nil
  var entering: ((Int) -> Void)? = nil
  private(set) var port: UInt16 = 0

  private let mu = NSLock()
  private var seen: [Seen] = []
  private var stopped = false
  private var listening: Int32 = -1
  private let finished = DispatchSemaphore(value: 0)

  func start() throws {
    (listening, port) = try Net.listener(0)
    ProxyLink.spawn { self.accepting() }
  }

  func stop() {
    mu.lock()
    stopped = true
    mu.unlock()
    finished.wait()
  }

  func calls() -> [Seen] {
    mu.lock()
    defer { mu.unlock() }
    return seen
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
      if 0 <= conn {
        Net.quiet(conn)
        answer(conn)
        Sys.close(conn)
      }
    }
    Sys.close(listening)
    finished.signal()
  }

  private func answer(_ conn: Int32) {
    guard let req = Net.request(conn) else {
      return
    }
    mu.lock()
    seen.append(req)
    let count = seen.count
    mu.unlock()
    entering?(count)

    let mark = "/v1/secret/data/"
    let fields = req.path.hasPrefix(mark) ? secrets[String(req.path.dropFirst(mark.count))] : nil
    let code = status ?? (nil == fields && nil == body ? 404 : 200)
    let rows = (fields ?? [:]).map { quoted($0.key) + ":" + quoted($0.value) }
    let body =
      self.body
      ?? (200 == code ? #"{"data":{"data":{"# + rows.joined(separator: ",") + "}}}" : "{}")
    let head =
      "HTTP/1.1 \(code) Answer\r\nContent-Type: application/json\r\n"
      + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
    _ = Net.write(conn, Array((head + body).utf8))
  }
}

final class SecretsTest: XCTestCase {

  override class func setUp() {
    super.setUp()
    isolateHome()
  }

  override func setUp() {
    super.setUp()
    Station.reset()
  }

  override func tearDown() {
    Station.reset()
    super.tearDown()
  }

  func env(_ key: String, _ value: String) {
    setenv(key, value, 1)
    addTeardownBlock { unsetenv(key) }
  }

  func folder() throws -> String {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("station-secrets-" + UUID().uuidString).path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
    return dir
  }

  func write(_ path: String, _ text: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
  }

  func vault(_ setup: ((StubVault) -> Void)? = nil) throws -> StubVault {
    let vault = StubVault()
    setup?(vault)
    try vault.start()
    addTeardownBlock { vault.stop() }
    return vault
  }

  func at(_ vault: StubVault) -> SJson {
    return .map([
      "kind": .str("hashicorp"), "addr": .str("http://127.0.0.1:\(vault.port)"),
      "token": .str("stub-token"),
    ])
  }

  func memory(_ values: [String: SJson]) -> SJson {
    return .map(["kind": .str("memory"), "values": .map(values)])
  }

  func broker(_ providers: SJson...) throws -> SecretBroker {
    return try SecretBroker(.list(providers))
  }

  func chain(_ providers: [SJson]) -> SJson {
    return .map([
      "station": .num(1),
      "profiles": .map(["default": .map(["secrets": .map(["providers": .list(providers)])])]),
    ])
  }

  func testAnEnvStoreReadsUnderItsPrefix() throws {
    env("STATIONTEST_ONE_APIKEY", "prefixed")
    let broker = try broker(
      .map(["kind": .str("env"), "prefix": .str("ABSENT_")]),
      .map(["kind": .str("env"), "prefix": .str("STATIONTEST_")]))
    XCTAssertEqual("prefixed", try broker.value("p", "one.apikey"), "the second store's prefix")
  }

  func testDotenvMemoryAndFileStoresAnswer() throws {
    let dir = try folder()
    try write(dir + "/.env", "export STATIONTEST_DOT_APIKEY='dot value'\n")
    try write(dir + "/STATIONTEST_FILE_APIKEY", "file-value\n")
    let broker = try broker(
      .map(["kind": .str("dotenv"), "file": .str(dir + "/.env")]),
      memory(["STATIONTEST_MEM_APIKEY": .str("mem-value")]),
      .map(["kind": .str("file"), "dir": .str(dir)]))
    XCTAssertEqual("dot value", try broker.value("p", "stationtest_dot.apikey"), "dotenv")
    XCTAssertEqual("mem-value", try broker.value("p", "stationtest_mem.apikey"), "memory")
    XCTAssertEqual("file-value", try broker.value("p", "stationtest_file.apikey"), "file")
    XCTAssertEqual(
      "station_secret_no_value",
      try stationError { try broker.value("p", "stationtest_none.apikey") }.code, "a miss")
  }

  func testAMemoryStoresNumberIsItsTextAndItsNullFallsThrough() throws {
    let stores = [
      memory(["PAD_APIKEY": .num(5), "ODD_APIKEY": .null]),
      memory(["PAD_APIKEY": .str("weaker"), "ODD_APIKEY": .str("odd-key")]),
    ]
    let broker = try SecretBroker(
      Profile.resolveProfile(chain(stores), "default").get("providers"))
    XCTAssertEqual("5", try broker.value("pad", "pad.apikey"), "the number")
    XCTAssertEqual("odd-key", try broker.value("odd", "odd.apikey"), "the null")
    XCTAssertEqual("k=[redacted]", broker.scrub("k=5"), "scrubbed as it was sent")
  }

  func testAResolvedValueIsScrubbedInItsEncodedFormToo() throws {
    let broker = try broker(memory(["STATIONTEST_ENC_APIKEY": .str("a b/c!")]))
    XCTAssertEqual("a b/c!", try broker.value("p", "stationtest_enc.apikey"), "resolved")
    XCTAssertEqual(
      "q=[redacted]&r=[redacted]", broker.scrub("q=a%20b%2Fc%21&r=a b/c!"),
      "the placed form and the value")
  }

  func testSekretosRedactRunsAfterStations() throws {
    let broker = try broker(memory(["STATIONTEST_ONE_APIKEY": .str("abcd")]))
    XCTAssertEqual("abcd", try broker.value("p", "stationtest_one.apikey"))
    broker.hoist("q", "abcd!x")
    XCTAssertEqual(
      "k=[redacted]", broker.scrub("k=abcd%21x"), "run first, it would split the encoded form")
  }

  func testAnEmptyChainHasNoStore() throws {
    env("STATIONTEST_ONE_APIKEY", "from-env")
    XCTAssertEqual(
      "from-env", try SecretBroker(.null).value("p", "stationtest_one.apikey"),
      "no chain is the environment")
    let empty = try SecretBroker(.list([]))
    XCTAssertEqual(
      "station_secret_no_value",
      try stationError { try empty.value("p", "stationtest_one.apikey") }.code,
      "an empty one asks no store")
  }

  func testAStoreThatCannotAnswerErrsAndNeverFallsThrough() throws {
    let dir = try folder()
    let broker = try broker(
      .map(["kind": .str("dotenv"), "file": .str(dir)]),
      memory(["STATIONTEST_CHAIN_APIKEY": .str("weaker")]))
    let err = try stationError { try broker.value("p", "stationtest_chain.apikey") }
    XCTAssertEqual("station_secret_error", err.code)
    XCTAssertTrue(err.message.contains("dotenv provider cannot read"), err.message)
  }

  func testAStoreThatCannotBeReadErrsAndAnAbsentOneIsAMiss() throws {
    let dir = try folder()
    let files = FileManager.default
    for at in ["/folder/STATIONTEST_DEEP_APIKEY", "/folder/.env", "/locked/deep"] {
      try files.createDirectory(atPath: dir + at, withIntermediateDirectories: true)
    }
    try files.createSymbolicLink(atPath: dir + "/loop", withDestinationPath: dir + "/loop")
    try write(dir + "/plain", "")
    XCTAssertEqual(0, chmod(dir + "/locked", 0))
    addTeardownBlock { chmod(dir + "/locked", 0o700) }

    // Root enters any folder.
    let unread = ["/loop", "/loop/deep", "/folder"] + (0 == geteuid() ? [] : ["/locked", "/locked/deep"])
    for at in unread + ["/absent/deep", "/plain", "/plain/deep"] {
      for store in [
        SJson.map(["kind": .str("file"), "dir": .str(dir + at)]),
        .map(["kind": .str("dotenv"), "file": .str(dir + at + "/.env")]),
        .map(["kind": .str("dotenv"), "file": .str(dir + at)]),
      ] {
        let broker = try broker(store, memory(["STATIONTEST_DEEP_APIKEY": .str("weaker")]))
        guard unread.contains(at) else {
          XCTAssertEqual("weaker", try broker.value("p", "stationtest_deep.apikey"), at)
          continue
        }
        let err = try stationError { try broker.value("p", "stationtest_deep.apikey") }
        XCTAssertEqual("station_secret_error", err.code, at)
        XCTAssertTrue(err.message.contains("provider cannot read"), err.message)
      }
    }
  }

  func testASecretFileLosesOneLineEnd() throws {
    let dir = try folder()
    for (text, want) in [
      ("value\r\n", "value"), ("value\n", "value"), ("value", "value"), ("value\n\n", "value\n"),
      ("value\r\n\r\n", "value\r\n"),
    ] {
      try write(dir + "/STATIONTEST_END_APIKEY", text)
      let broker = try broker(.map(["kind": .str("file"), "dir": .str(dir)]))
      XCTAssertEqual(want, try broker.value("p", "stationtest_end.apikey"), text.debugDescription)
    }
  }

  func testAnEarlierHitNeverReachesALaterStore() throws {
    env("STATIONTEST_ONE_APIKEY", "from-env")
    let vault = try vault()
    let broker = try broker(.map(["kind": .str("env")]), at(vault))
    XCTAssertEqual("from-env", try broker.value("p", "stationtest_one.apikey"))
    XCTAssertEqual(0, vault.calls().count, "the vault was not asked")
  }

  func testNamesAreSekretos() throws {
    XCTAssertEqual("STATIONTEST_ONE_APIKEY", try SecretBroker.envkey("stationtest_one.apikey"))
    XCTAssertEqual(
      "PRE_ONE_APIKEY", try SecretBroker.envkey("one.apikey", "PRE_"), "under a prefix")
    XCTAssertTrue(SecretBroker.validname("one.apikey"))
    XCTAssertFalse(SecretBroker.validname("Not A Name"))
    XCTAssertFalse(SecretBroker.validname(nil))

    let store = try broker(memory([:]))
    for run in [
      { try SecretBroker.envkey("Not A Name") }, { try store.value("p", "Not A Name") },
    ] {
      let err = try stationError(run)
      XCTAssertEqual("station_secret_error", err.code)
      XCTAssertTrue(err.message.contains("invalid name"), err.message)
    }
  }

  func testARefreshReadsARotatedStoreAgain() throws {
    let dir = try folder()
    let file = dir + "/STATIONTEST_ROT_APIKEY"
    try write(file, "one\n")
    let broker = try broker(.map(["kind": .str("file"), "dir": .str(dir)]))
    XCTAssertEqual("one", try broker.value("p", "stationtest_rot.apikey"), "read")
    try write(file, "two\n")
    XCTAssertEqual("one", try broker.value("p", "stationtest_rot.apikey"), "cached")
    broker.refresh()
    XCTAssertEqual("two", try broker.value("p", "stationtest_rot.apikey"), "rotated")
    XCTAssertEqual("[redacted] [redacted]", broker.scrub("one two"), "both scrubbed")
  }

  func testAVaultReadAnswersThroughSekretosHashicorpKind() throws {
    let vault = try vault { $0.secrets = ["stationtest_vault": ["apikey": "vault-value"]] }
    let broker = try broker(at(vault))
    XCTAssertEqual("vault-value", try broker.value("p", "stationtest_vault.apikey"), "a hit")
    XCTAssertEqual("vault-value", try broker.value("q", "stationtest_vault.apikey"), "cached")
    XCTAssertEqual(1, vault.calls().count, "one read for the name")
    XCTAssertEqual("stub-token", vault.calls().first?.get("x-vault-token"), "the vault's token")
    XCTAssertEqual(
      "station_secret_no_value",
      try stationError { try broker.value("p", "stationtest_absent.apikey") }.code, "a miss")
  }

  // An accent after a quote makes one Character with it, as "\r\n" does.
  func testAVaultsAnswerIsReadAsJavaScriptReadsIt() throws {
    let answer = { (value: String) in
      "{\r\n  \"data\": {\r\n    \"data\": { \"apikey\": \"\(value)\" }\r\n  }\r\n}\r\n"
    }
    for (sent, want) in [
      ("k", "k"), (#"\ud83d\ude00"#, "\u{1F600}"), (#"\ud83d\u0041"#, "\u{FFFD}A"),
      ("\u{301}k", "\u{301}k"), (#"\u0041"# + "\u{301}", "A\u{301}"), (#"\r\n"#, "\r\n"),
    ] {
      let broker = try broker(at(try vault { $0.body = answer(sent) }))
      let got = try broker.value("p", "stationtest_vault.apikey")
      XCTAssertEqual(Array(want.utf8), Array(got.utf8), sent)
    }
    let broken = try broker(at(try vault { $0.body = answer(#"\u+041"#) }))
    let err = try stationError { try broken.value("p", "stationtest_vault.apikey") }
    XCTAssertTrue(err.message.contains("malformed response"), err.message)
  }

  func testAVaultThatCannotAnswerErrsAndNeverFallsThrough() throws {
    let vault = try vault { $0.status = 500 }
    let broker = try broker(at(vault), memory(["STATIONTEST_VAULT_APIKEY": .str("weaker")]))
    let err = try stationError { try broker.value("p", "stationtest_vault.apikey") }
    XCTAssertEqual("station_secret_error", err.code)
    XCTAssertTrue(err.message.contains("hashicorp error: 500"), err.message)
    XCTAssertFalse(err.message.contains("stub-token"), "the token stays out")
  }

  func testARefreshDuringALookupLeavesNothingStaleCached() throws {
    let entered = DispatchSemaphore(value: 0)
    let released = DispatchSemaphore(value: 0)
    let vault = try vault {
      $0.secrets = ["held": ["apikey": "old"]]
      $0.entering = { count in
        if 1 == count {
          entered.signal()
          released.wait()
        }
      }
    }
    let broker = try broker(at(vault))

    let answered = Recorded<String>()
    let looked = DispatchSemaphore(value: 0)
    let refreshed = DispatchSemaphore(value: 0)
    ProxyLink.spawn {
      answered.add((try? broker.value("p", "held.apikey")) ?? "no answer")
      looked.signal()
    }
    entered.wait()
    ProxyLink.spawn {
      broker.refresh()
      refreshed.signal()
    }
    pause(50)
    released.signal()
    looked.wait()
    refreshed.wait()

    XCTAssertEqual(["old"], answered.all, "the overtaken lookup answers")
    vault.secrets = ["held": ["apikey": "new"]]
    XCTAssertEqual("new", try broker.value("p", "held.apikey"), "read again")
    XCTAssertEqual("[redacted] [redacted]", broker.scrub("old new"), "both scrubbed")
  }

  func testAVaultValueIsPlacedOnTheWireAndRedacted() throws {
    let vault = try vault { $0.secrets = ["test_plug": ["apikey": "vault key/1"]] }
    let st = try Station(.map(["proxy": .str("off"), "config": chain([at(vault)])]))
    let binding = try bind(st, NSObject())

    let url = "http://api.example:1/api/todo?key=%5Bstation%3Atest-plug%5D"
    var sent: (header: String?, url: String?) = (nil, nil)
    let res: [String: Any] = try binding!.transport(
      nil, true, url, "GET", ["authorization": "Bearer [station:test-plug]"],
      { place, injected, _ in
        sent = (injected?["authorization"], place(url))
        return ["status": 200]
      },
      { _ in (200, 0) })

    XCTAssertEqual(200, res["status"] as? Int)
    XCTAssertEqual("Bearer vault key/1", sent.header, "the header")
    XCTAssertEqual("http://api.example:1/api/todo?key=vault%20key%2F1", sent.url, "the query")
    XCTAssertEqual("v=[redacted]&e=[redacted]", st.redact("v=vault key/1&e=vault%20key%2F1"))
    XCTAssertFalse(eventText(st).contains("vault key"), "no event holds it")
  }

  func testEveryKindSekretoHasOpensWithNoWarning() throws {
    let st = try Station(
      .map([
        "proxy": .str("off"),
        "config": try SJson.parse(
          #"""
          { "station": 1, "profiles": { "default": { "secrets": { "providers": [
            { "kind": "env" }, { "kind": "memory", "values": {} },
            { "kind": "dotenv", "file": "absent.env" }, { "kind": "file", "dir": "absent" },
            { "kind": "hashicorp", "addr": "https://vault.example", "token": "t" },
            { "kind": "boru", "command": "absent" },
            { "kind": "awssecrets", "region": "eu-west-1", "keyid": "k", "secret": "s" },
            { "kind": "awsparams", "region": "eu-west-1", "keyid": "k", "secret": "s" },
            { "kind": "gcpsecrets", "project": "p", "token": "t" },
            { "kind": "azuresecrets", "vault": "v", "token": "t" },
            { "kind": "onepassword", "addr": "https://op.example", "token": "t", "vault": "v" },
            { "kind": "doppler", "token": "t", "project": "p", "config": "c" },
            { "kind": "infisical", "token": "t", "project": "p", "environment": "e" },
            { "kind": "secretspec", "command": "absent" }
          ] } } } }
          """#),
      ]))
    XCTAssertEqual(0, st.events().count, "no warning")
  }

  func testAKindSekretoLacksIsRefusedAtOpenInItsWords() throws {
    let err = try stationError {
      try Station.open(
        .map([
          "proxy": .str("off"),
          "config": self.chain([
            .map(["kind": .str("env")]),
            .map(["kind": .str("minivault"), "file": .str("secrets.vault")]),
          ]),
        ]))
    }
    XCTAssertEqual("station_secret_error", err.code)
    XCTAssertTrue(err.message.contains("sekreto: unknown provider kind: minivault"), err.message)
    XCTAssertNil(Station.current(), "no ambient station")
  }

  func testAKvVersionThatIsNoVersionIsRefused() throws {
    func open(_ kind: String, _ kv: SJson) throws -> SecretBroker {
      return try broker(
        .map([
          "kind": .str(kind), "addr": .str("https://vault.example"), "token": .str("t"), "kv": kv,
        ]))
    }
    let refused: [(SJson, String)] = [
      (.num(3), "3"), (.num(1.5), "1.5"), (.num(1e300), "1e+300"), (.str("1"), "1"),
    ]
    for (kv, text) in refused {
      let err = try stationError { try open("hashicorp", kv) }
      XCTAssertEqual("station_secret_error", err.code)
      XCTAssertTrue(
        err.message.hasSuffix("sekreto: hashicorp: unsupported kv version: " + text), err.message)
    }
    for kv in [SJson.null, .num(1), .num(2)] {
      XCTAssertNoThrow(try open("hashicorp", kv))
    }
    XCTAssertNoThrow(try open("env", .num(1e300)), "another kind reads no version")
  }
}
