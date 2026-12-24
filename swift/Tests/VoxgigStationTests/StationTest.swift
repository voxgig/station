// RUN: make test   (or: swift test)
//
// Focused unit cases: the station mechanics the corpus cannot reach
// without an SDK - the event ring, the env-only broker's miss-vs-error
// and floor-less scrub, the binding guards, and the transport
// middleware's injection plan (the copy-on-inject CLONE itself is the
// generated adapter's one physical duty, exercised in the consumer
// end-to-end flow; what these cases pin is that the caller's header map
// is never mutated and only the sent set carries the value).

import Foundation
import VoxgigStation
import XCTest

#if canImport(Glibc)
  import Glibc
#endif

// A station over an in-memory profile, isolated from the ambient
// instance and from any station.json on disk. Secrets ride the process
// environment - the env provider is the only one this port has (station
// design 2.2).
func memStation(_ plugin: SJson? = nil, proxy: String? = nil) throws -> Station {
  var profile: [String: SJson] = [
    "secrets": .map(["providers": .list([.map(["kind": .str("env")])])])
  ]
  if let plugin = plugin {
    profile["sdk"] = plugin
  }
  var opts: [String: SJson] = [
    "config": .map([
      "station": .num(1),
      "profiles": .map(["default": .map(profile)]),
    ])
  ]
  if let proxy = proxy {
    opts["proxy"] = .str(proxy)
  }
  return try Station(.map(opts))
}

// The embedded-config shape a generated SDK carries, small.
func sdkConfig(_ name: String, _ slug: String?) -> SJson {
  var main: [String: SJson] = ["name": .str(name)]
  if let slug = slug {
    main["slug"] = .str(slug)
    main["version"] = .str("0.0.1")
    main["target"] = .str("swift")
  }
  return .map([
    "main": .map(main),
    "feature": .map(["test": .map([:])]),
    "options": .map([
      "base": .str("http://localhost:8000"),
      "auth": .map(["prefix": .str("")]),
      "entity": .map(["todo": .map([:])]),
    ]),
    "entity": .map([
      "todo": .map([
        "name": .str("todo"),
        "fields": .list([.map(["name": .str("title"), "kind": .str("String")])]),
        "op": .map([
          "list": .map([
            "points": .list([
              .map([
                "method": .str("GET"),
                "orig": .str("/api/todo"),
                "parts": .list([.str("api"), .str("todo")]),
              ])
            ])
          ])
        ]),
      ])
    ]),
  ])
}

@discardableResult
func bind(
  _ st: Station, _ client: AnyObject,
  _ featureOpts: SJson = .map([:]),
  _ featureNames: [String] = ["station"],
  handle: Any? = nil
) throws -> Binding? {
  return try st.featureBinding(
    client, featureNames, sdkConfig("TestPlug", "test-plug"), .map([:]), featureOpts, handle)
}

// The station entry of options() output as the Json the generated
// adapter hands featureBinding: the handle dropped, as its
// stationValueJson drops native values.
func entryJson(_ options: [String: Any?]) -> SJson {
  return constructed(options).entry
}

// That entry, and the handle it carries, which holds what construction
// took out of the options.
func constructed(_ options: [String: Any?]) -> (entry: SJson, handle: Any?) {
  let fmap = options["feature"] as? [String: Any?]
  let entry = fmap?["station"] as? [String: Any?]
  return (nativeJson(entry), entry?["station"] ?? nil)
}

func nativeJson(_ val: Any?) -> SJson {
  guard let val = val else {
    return .null
  }
  switch val {
  case let text as String:
    return .str(text)
  case let flag as Bool:
    return .bool(flag)
  case let num as Double:
    return .num(num)
  case let items as [Any?]:
    return .list(items.map(nativeJson))
  case let entries as [String: Any?]:
    var out: [String: SJson] = [:]
    for (key, entry) in entries where !(entry is Station || entry is Construction) {
      out[key] = nativeJson(entry)
    }
    return .map(out)
  default:
    return .null
  }
}

// A transport failure that quotes the URL it was sent to.
struct WireError: Error, CustomStringConvertible {
  let description: String
}

// Reads clean, and holds the error that quotes the URL.
struct FetchFailed: Error, CustomStringConvertible {
  let cause: Error
  var description: String { return "fetch failed" }
}

func eventText(_ st: Station) -> String {
  return st.events().map { Descriptor.canonicalSerialize($0) }.joined(separator: "\n")
}

func hasWarn(_ st: Station, _ needle: String) -> Bool {
  for ev in st.events() {
    if let warn = ev.get("meta").get("warn").asStr, warn.contains(needle) {
      return true
    }
  }
  return false
}

final class StationTest: XCTestCase {

  override class func setUp() {
    super.setUp()
    isolateHome()
  }

  override func setUp() {
    super.setUp()
    Station.reset()
    unsetenv("TEST_PLUG_APIKEY")
  }

  override func tearDown() {
    Station.reset()
    unsetenv("TEST_PLUG_APIKEY")
    super.tearDown()
  }

  func testEventsRingOverflowDropsOldestCounted() {
    let buffer = EventBuffer(2)
    buffer.emit(.map(["t": .num(1), "kind": .str("station")]))
    buffer.emit(.map(["t": .num(2), "kind": .str("station")]))
    buffer.emit(.map(["t": .num(3), "kind": .str("station")]))
    let events = buffer.events()
    XCTAssertEqual(2, events.count, "ring bounded")
    XCTAssertEqual(2, events[0].get("t").asNum, "oldest dropped")
    XCTAssertEqual(1, buffer.status().get("dropped").asNum, "drop counted")
  }

  func testEventsTapUnsubscribes() {
    let buffer = EventBuffer()
    var seen = 0
    let off = buffer.tap { _ in seen += 1 }
    buffer.emit(.map(["kind": .str("station")]))
    XCTAssertEqual(1, seen, "tap saw the event")
    off()
    buffer.emit(.map(["kind": .str("station")]))
    XCTAssertEqual(1, seen, "unsubscribed")
  }

  func testBrokerEnvResolveMissAndFloorlessScrub() throws {
    setenv("A_APIKEY", "xy", 1)
    defer { unsetenv("A_APIKEY") }

    let broker = SecretBroker(.list([.map(["kind": .str("env")])]))
    XCTAssertEqual("xy", try broker.value("a", "a.apikey"), "resolves from env")
    // Exact-value scrub, even below sekreto's four-character floor.
    XCTAssertEqual("k=[redacted];", broker.scrub("k=xy;"), "floor-less scrub")

    do {
      _ = try broker.value("b", "b.apikey")
      XCTFail("miss should throw")
    } catch let err as StationError {
      XCTAssertEqual("station_secret_no_value", err.code, "miss code")
    }
  }

  func testBrokerScrubMatchesEveryFormAgainstTheOriginalText() {
    for held in [["%", "secret!"], ["secret!", "%"]] {
      let broker = SecretBroker(.null)
      broker.hoist("a", held[0])
      broker.hoist("b", held[1])
      XCTAssertEqual(
        "token=[redacted]", broker.scrub("token=secret%21"), held.joined(separator: " "))
    }
    let broker = SecretBroker(.null)
    broker.hoist("a", "ab!")
    broker.hoist("b", "!c")
    XCTAssertEqual(
      "x=[redacted]&y=[redacted]", broker.scrub("x=ab%21c&y=!c"),
      "forms that overlap in the text are one span")
  }

  func testBrokerRefusesNonEnvProviderKinds() {
    // Env-only honesty (design 2.2/5.2): a store this port cannot answer
    // from is an ERROR, never a fall-through to a weaker store.
    let broker = SecretBroker(
      .list([
        .map(["kind": .str("hashicorp"), "addr": .str("https://v")]),
        .map(["kind": .str("env")]),
      ]))
    do {
      _ = try broker.value("a", "a.apikey")
      XCTFail("non-env provider must refuse")
    } catch let err as StationError {
      XCTAssertEqual("station_secret_error", err.code, "refusal code")
      XCTAssertTrue(err.message.contains("no swift sekreto port"), "says so")
    } catch {
      XCTFail("unexpected error type")
    }
    XCTAssertEqual(["hashicorp"], broker.unsupportedKinds(), "kinds listed")
  }

  func testBrokerRefreshDropsCacheKeepsHoisted() throws {
    setenv("A_APIKEY", "one", 1)
    defer { unsetenv("A_APIKEY") }

    let broker = SecretBroker(.null)
    XCTAssertEqual("one", try broker.value("a", "a.apikey"))
    setenv("A_APIKEY", "two", 1)
    XCTAssertEqual("one", try broker.value("a", "a.apikey"), "cached")
    broker.refresh()
    XCTAssertEqual("two", try broker.value("a", "a.apikey"), "re-resolved")

    broker.hoist("h", "hoisted")
    broker.refresh()
    XCTAssertEqual("hoisted", try broker.value("h", "h.apikey"), "override survives")
  }

  func testOpenIdempotentAmbientConflictingReopenFails() throws {
    Station.reset()
    defer { Station.reset() }

    let one = try Station.open(.map(["config": .null]))
    XCTAssertTrue(one === (try Station.open(.map(["config": .null]))), "same instance")
    XCTAssertTrue(one === Station.current(), "current() is the ambient")

    do {
      _ = try Station.open(.map(["config": .null, "profile": .str("prod")]))
      XCTFail("conflicting open must fail")
    } catch let err as StationError {
      XCTAssertEqual("station_open_conflict", err.code, "conflict code")
    }

    one.close()
    XCTAssertNil(Station.current(), "close() of the ambient resets it")
  }

  func testOptionsActivationEntryCarriesHandle() throws {
    let st = try memStation()
    let options = st.options(["base": "http://x:1"])
    let fmap = options["feature"] as? [String: Any?]
    let entry = fmap?["station"] as? [String: Any?]
    XCTAssertEqual(true, entry?["active"] as? Bool, "active")
    let handle = entry?["station"] ?? nil
    XCTAssertTrue(st === (handle as? Construction)?.station, "handle rides the options")
    XCTAssertTrue(st === Station.from(handle), "the handle resolves to its station")
    XCTAssertEqual("http://x:1", options["base"] as? String, "caller opts kept")
    XCTAssertNotNil(entry?["calleropts"] as? [String: Any?], "calleropts marker")
  }

  func testOptionsTakeTheCredentialOutAndTheEntryKeepsNoCallerKey() throws {
    let st = try memStation()
    let options = st.options(["apikey": "exposure-key-101", "key": "k-101", "prefix": "/p"])
    XCTAssertFalse(options.keys.contains("apikey"), "the SDK is constructed without its key")
    XCTAssertEqual("k-101", options["key"] as? String, "key is no credential option")
    let fmap = options["feature"] as? [String: Any?]
    let entry = fmap?["station"] as? [String: Any?]
    XCTAssertTrue((entry?["station"] ?? nil) is Construction, "the handle holds what was taken")
    let calleropts = entry?["calleropts"] as? [String: Any?]
    XCTAssertEqual(["prefix"], calleropts.map { Array($0.keys) }, "the entry keeps no key")
  }

  func testDumpShowsNoHeldValue() {
    let broker = SecretBroker(.null)
    broker.hoist("test-plug", "exposure-key-101")
    var shown = ""
    dump(broker, to: &shown)
    XCTAssertFalse(shown.contains("exposure-key-101"), "dump shows no held value")
  }

  func testOptionsNamedInstanceIsConstructedWithItsBlockOptions() throws {
    setenv("TEST_PLUG_EU_APIKEY", "eu-key", 1)
    defer { unsetenv("TEST_PLUG_EU_APIKEY") }
    let st = try memStation(
      .map([
        "test-plug": .map(["options": .map(["prefix": .str("/default")])]),
        "test-plug$eu": .map([
          "base": .str("http://eu.example:1"),
          "options": .map(["prefix": .str("/eu"), "suffix": .str(".json")]),
        ]),
      ]))

    let options = st.options("test-plug$eu", ["suffix": ".xml"])
    XCTAssertEqual("/eu", options["prefix"] as? String, "the block's options reach the SDK")
    XCTAssertEqual(".xml", options["suffix"] as? String, "the caller's options win, key by key")
    XCTAssertEqual("http://eu.example:1", options["base"] as? String, "the block's base")

    let made = constructed(options)
    let binding = try bind(st, NSObject(), made.entry, handle: made.handle)
    XCTAssertEqual("test-plug$eu", binding?.slug, "registered under the named ref")

    var sent: String? = nil
    let res: [String: Any] = try binding!.transport(
      nil, true, "http://eu.example:1/api/todo", "GET",
      ["authorization": "[station:test-plug$eu]"],
      { _, injected, _ in
        sent = injected?["authorization"]
        return ["status": 200]
      },
      { _ in (200, 0) })
    XCTAssertEqual(200, res["status"] as? Int, "response returned")
    XCTAssertEqual("eu-key", sent, "the instance's credential on the wire")

    XCTAssertEqual(
      "test-plug", try bind(st, NSObject(), entryJson(st.options()))?.slug,
      "the default instance keeps its slug")
  }

  func testOptionsKeepsTheListFormWithStationInItsPinnedPlace() throws {
    let st = try memStation(
      .map(["test-plug$eu": .map(["options": .map(["prefix": .str("/eu")])])]))
    let retry: [String: Any?] = ["name": "retry", "active": true]
    let test: [String: Any?] = ["name": "test", "active": true]
    let own: [String: Any?] = ["name": "station", "instance": "test-plug$eu"]
    func entry(_ feature: Any??, _ i: Int) -> [String: Any?] {
      let list = ((feature ?? nil) as? [Any?]) ?? []
      return (i < list.count ? list[i] as? [String: Any?] : nil) ?? [:]
    }
    func names(_ feature: Any??) -> [String] {
      let list = ((feature ?? nil) as? [Any?]) ?? []
      return list.indices.map { (entry(feature, $0)["name"] as? String) ?? "?" }
    }

    let bare = st.options(["feature": [retry] as [Any?]])["feature"]
    XCTAssertEqual(["station", "retry"], names(bare), "station first without test")
    XCTAssertEqual(true, entry(bare, 0)["active"] as? Bool, "station is active")

    let tested = st.options(["feature": [test, retry] as [Any?]])["feature"]
    XCTAssertEqual(["test", "station", "retry"], names(tested), "station right after test")

    let moved = st.options(["feature": [retry, own, test] as [Any?]])
    XCTAssertEqual(
      ["retry", "test", "station"], names(moved["feature"]), "the caller's entry moves")
    XCTAssertEqual(
      "test-plug$eu", entry(moved["feature"], 2)["instance"] as? String, "and is kept")
    XCTAssertEqual("/eu", moved["prefix"] as? String, "the instance is read from the list")
  }

  func testOptionsTopLevelInstanceOrFullRefAsNamesTheInstance() throws {
    let st = try memStation(
      .map(["test-plug$eu": .map(["options": .map(["prefix": .str("/eu")])])]))

    for key in ["instance", "as"] {
      let options = st.options([key: "test-plug$eu"])
      XCTAssertEqual("/eu", options["prefix"] as? String, "named by " + key)
      XCTAssertNil(options["instance"] ?? nil, key + ": instance is not an SDK option")
      XCTAssertNil(options["as"] ?? nil, key + ": as is not an SDK option")
      XCTAssertEqual(
        "test-plug$eu", entryJson(options).get(key).asStr, key + " rides the station entry")
    }

    let lead = st.options("test-plug$eu", ["instance": "test-plug$us"])
    XCTAssertEqual(
      "/eu", lead["prefix"] as? String, "the leading name outranks a top-level instance")

    let tagged = st.options(["as": "eu"])
    XCTAssertNil(tagged["prefix"] ?? nil, "a bare tag waits for the SDK's api")
    XCTAssertEqual(
      "test-plug$eu", try bind(st, NSObject(), entryJson(tagged))?.slug,
      "and resolves against it at binding")

    do {
      _ = try bind(st, NSObject(), entryJson(st.options("other$eu")))
      XCTFail("a ref naming another api must fail")
    } catch let err as StationError {
      XCTAssertEqual("station_instance_api", err.code, "instance api code")
    }
  }

  func testOpenRefusesAKeyNoSdkCouldBindUnder() throws {
    func refusal(_ profiles: [String: SJson]) -> String {
      do {
        _ = try Station(.map(["config": .map(["station": .num(1), "profiles": .map(profiles)])]))
        XCTFail("refused")
      } catch let err as StationError {
        XCTAssertEqual("station_instance_api", err.code, "code")
        return err.message
      } catch {
        XCTFail("a StationError: \(error)")
      }
      return ""
    }

    let nameRule = "a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024"

    XCTAssertEqual(
      "station_instance_api: profile \"default\" sdk \"stripe$\": an empty tag is written "
        + "without its `$`, so the key is \"stripe\" (§6.1)",
      refusal(["default": .map(["sdk": .map(["stripe$": .map(["secret": .str("custom.apikey")])])])]))

    XCTAssertEqual(
      "station_instance_api: profile \"default\" sdk \"bad key\": invalid instance name "
        + "\"bad key\": \(nameRule) (§6.1)",
      refusal(["default": .map(["sdk": .map(["bad key": .map([:])])])]))

    XCTAssertEqual(
      "station_instance_api: profile \"default\" sdk \"stripe$a/b\": invalid instance tag "
        + "\"a/b\": a tag uses `[a-zA-Z0-9.~_-]`, max 1024 (§6.1)",
      refusal(["default": .map(["sdk": .map(["stripe$a/b": .map([:])])])]))

    XCTAssertEqual(
      "station_instance_api: profile \"default\" api \"stripe$live\": an api block is keyed "
        + "by a name, and \(nameRule) (§3.1)",
      refusal(["default": .map(["api": .map(["stripe$live": .map([:])])])]))

    let together = refusal([
      "prod": .map(["sdk": .map(["bad key": .map([:])])]),
      "default": .map(["sdk": .map(["x$": .map([:])]), "api": .map(["a$b": .map([:])])]),
    ])
    XCTAssertTrue(
      together.hasPrefix("station_instance_api: profile \"default\" api \"a$b\""), together)
    XCTAssertTrue(together.contains("; profile \"default\" sdk \"x$\""), together)
    XCTAssertTrue(
      together.hasSuffix("profile \"prod\" sdk \"bad key\": invalid instance name "
        + "\"bad key\": \(nameRule) (§6.1)"), together)

    let ok = try Station(
      .map([
        "config": .map([
          "station": .num(1),
          "profiles": .map(["default": .map(["sdk": .map(["stripe$live": .map([:])])])]),
        ])
      ]))
    ok.close()
  }

  func testBindingRegistersAndHoistsWhatConstructionTook() throws {
    setenv("TEST_PLUG_APIKEY", "real-key-1", 1)
    let st = try memStation()
    let client = NSObject()

    let options = st.options(["apikey": "resident-key"])
    XCTAssertNil(options["apikey"] ?? nil, "construction takes the credential out")
    let made = constructed(options)
    let binding = try bind(st, client, made.entry, handle: made.handle)
    XCTAssertEqual("test-plug", binding?.slug, "slug")
    XCTAssertTrue(hasWarn(st, "hoisted"), "hoist warning emitted")
    XCTAssertEqual("x [redacted] y", st.redact("x resident-key y"), "hoisted value scrubbed")

    var sent: String? = nil
    let _: Bool = try binding!.transport(
      nil, true, "http://localhost:8000/api/todo", "GET", [:],
      { _, injected, _ in
        sent = injected?["authorization"]
        return true
      }, { _ in (200, 0) })
    XCTAssertEqual("resident-key", sent, "the hoisted credential is placed where the SDK put none")

    var sawConstruct = false
    for ev in st.events() where "construct" == ev.get("kind").asStr {
      sawConstruct = true
      XCTAssertEqual("test-plug", ev.get("plugin").asStr)
      XCTAssertEqual("R1", ev.get("meta").get("rung").asStr)
    }
    XCTAssertTrue(sawConstruct, "construct event emitted")

    // Same client, second arrival: inert.
    XCTAssertNil(try bind(st, client), "idempotent per client")

    // A second client of the same SDK: refused.
    do {
      _ = try bind(st, NSObject())
      XCTFail("second client must fail")
    } catch let err as StationError {
      XCTAssertEqual("station_bound_twice", err.code, "bound twice code")
    }
  }

  // An SDK holding a credential station did not put there places it
  // itself; station holds it only to scrub.
  func testBindingHoldsACredentialTheSdkKeeps() throws {
    let st = try memStation()
    _ = try st.featureBinding(
      NSObject(), ["station"], sdkConfig("TestPlug", "test-plug"),
      .map(["apikey": .str("kept-key")]), .map([:]))
    XCTAssertTrue(hasWarn(st, "the SDK's options [apikey] hold a credential"), "said")
    XCTAssertTrue(
      hasWarn(st, "construct the SDK through station to have it hold the credential"), "and the fix")
    XCTAssertEqual("x [redacted] y", st.redact("x kept-key y"), "held to scrub")
  }

  // A Basic SDK's embedded config, which names both its credentials.
  static let basicConfig: SJson = .map([
    "main": .map([
      "name": .str("lob"), "slug": .str("lob"), "version": .str("1.0.0"), "target": .str("swift"),
    ]),
    "needs": .list([.str("username"), .str("password")]),
    "options": .map(["auth": .map(["prefix": .str("Basic")]), "server": .map([:])]),
    "schemes": .list([
      .map([
        "kind": .str("basic"), "name": .str("BasicAuth"),
        "needs": .list([.str("username"), .str("password")]),
        "auth": .map(["prefix": .str("Basic")]),
      ])
    ]),
    "entity": .map([:]),
  ])

  func testBasicNamesBothCredentialsByPositionAndTheOptionReplacesThemWhole() throws {
    let values = [
      "LOB_USER": "alice", "LOB_PASS": "open sesame", "LOB_ADMIN": "root", "LOB_SECRET": "derived",
    ]
    for (key, value) in values {
      setenv(key, value, 1)
    }
    defer {
      for key in values.keys {
        unsetenv(key)
      }
    }

    func sent(_ secret: SJson, _ option: SJson? = nil) throws -> [String] {
      let st = try memStation(.map(["lob": .map(["secret": secret])]))
      var fopts: [String: SJson] = ["instance": .str("lob")]
      if let option = option {
        fopts["secret"] = option
      }
      let binding = try XCTUnwrap(
        try st.featureBinding(NSObject(), ["station"], StationTest.basicConfig, .map([:]), .map(fopts)))
      var authorization = ""
      let _: Bool = try binding.transport(
        nil, true, "https://api.example.com/v1/notes", "GET", [:],
        { _, injected, _ in
          authorization = injected?["authorization"] ?? ""
          return true
        }, { _ in (200, 0) })
      let first = st.plugins().first?.get("secretname").asStr ?? ""
      st.close()
      let composite = Data(base64Encoded: String(authorization.dropFirst("Basic ".count))) ?? Data()
      return [first, String(decoding: composite, as: UTF8.self)]
    }

    let pair: SJson = .list([.str("lob.user"), .str("lob.pass")])
    XCTAssertEqual(["lob.user", "alice:open sesame"], try sent(pair))
    XCTAssertEqual(["lob.user", "alice:derived"], try sent(.list([.str("lob.user")])))
    XCTAssertEqual(["lob.user", "alice:derived"], try sent(.str("lob.user")))
    XCTAssertEqual(["lob.admin", "root:derived"], try sent(pair, .str("lob.admin")))
    XCTAssertEqual(["lob.user", "alice:open sesame"], try sent(pair, .str("")))
    XCTAssertEqual(
      ["lob.admin", "root:open sesame"],
      try sent(.str("lob.user"), .list([.str("lob.admin"), .str("lob.pass")])))
  }

  func testAStationSecretOptionThatIsNotANameOrAListOfNamesFailsConstruction() throws {
    let st = try memStation()
    let prefix = #"instance "lob" feature "station" option "secret": "#
    let cases: [(SJson, String)] = [
      (.num(3), "station_secret_name: " + prefix + "secret name rejected by sekreto: 3"),
      (
        .list([.str("lob.user"), .num(7)]),
        "station_secret_name: " + prefix + "second secret name rejected by sekreto: 7"
      ),
      (
        .list([.str("a.b"), .str("c.d"), .str("e.f")]),
        "station_config_invalid: " + prefix + "secret lists 3 secret names"
      ),
    ]
    for (secret, message) in cases {
      XCTAssertThrowsError(
        try st.featureBinding(
          NSObject(), ["station"], StationTest.basicConfig, .map([:]),
          .map(["instance": .str("lob"), "secret": secret]))
      ) { err in
        let text = (err as? StationError)?.message ?? "\(err)"
        XCTAssertTrue(text.hasPrefix(message), text)
      }
    }
    XCTAssertTrue(st.plugins().isEmpty, "nothing was registered")
  }

  func testBindingInertBaseEntriesAreSkippedByGuard() throws {
    // The generated makeFeature's default case absorbs an unknown
    // activation name as an inert BaseFeature (name "base") - it
    // occupies a features slot but never wraps the transport, so the
    // position guard must tolerate it wherever it sits.
    let st = try memStation()
    let binding = try bind(st, NSObject(), .map([:]), ["test", "base", "station"])
    XCTAssertNotNil(binding, "stray base between test and station tolerated")
  }

  // An SDK reads its options once, so a block's base reaches it only
  // through the options of an instance named before construction.
  func testProfileBaseReachesOnlyANamedInstance() throws {
    let st = try memStation(.map(["test-plug": .map(["base": .str("http://profile:9")])]))
    XCTAssertNil(st.options()["base"] ?? nil, "unnamed: the api is not known yet")
    XCTAssertEqual(
      "http://profile:9", st.options("test-plug")["base"] as? String, "named: the block's base")
    XCTAssertEqual(
      "http://caller:1", st.options("test-plug", ["base": "http://caller:1"])["base"] as? String,
      "the caller's base wins")
  }

  func testTransportInjectsOnlyTheSentSet() throws {
    setenv("TEST_PLUG_APIKEY", "real-key-2", 1)
    let st = try memStation()
    let binding = try bind(st, NSObject())!

    binding.opStart("ctx1")

    let headers = ["authorization": "[station:test-plug]"]
    var sent: String? = nil
    let res: [String: Any] = try binding.transport(
      "ctx1", true, "http://localhost:8000/api/todo", "GET", headers,
      { _, injected, _ in
        sent = injected?["authorization"]
        return ["status": 200]
      },
      { _ in (200, 12) })

    XCTAssertEqual("real-key-2", sent, "real value on the wire")
    XCTAssertEqual("[station:test-plug]", headers["authorization"],
      "caller's header map keeps the placeholder")
    XCTAssertEqual(200, res["status"] as? Int, "response returned")

    var http: SJson? = nil
    for ev in st.events() where "http" == ev.get("kind").asStr {
      http = ev
    }
    XCTAssertNotNil(http, "http event emitted")
    XCTAssertEqual(binding.corrOf("ctx1"), http?.get("corr").asStr, "correlated")
    XCTAssertEqual(200, http?.get("http").get("status").asNum, "wire status")
    XCTAssertEqual(12, http?.get("http").get("bytes").asNum, "bytes")
    XCTAssertEqual("localhost:8000", http?.get("http").get("host").asStr, "host")
    XCTAssertEqual("/api/todo", http?.get("http").get("path").asStr, "path")

    binding.opDone("ctx1", "todo", "list", "ok")
    var op: SJson? = nil
    for ev in st.events() where "op" == ev.get("kind").asStr {
      op = ev
    }
    XCTAssertEqual("ok", op?.get("op").get("outcome").asStr, "op event outcome")
    XCTAssertNotNil(op?.get("corr").asStr, "op event correlated")
    XCTAssertNil(binding.corrOf("ctx1"), "correlation closed")
  }

  // The corpus runs these through parseConfig; the refusal loadConfig
  // raises names the file, which no corpus entry can.
  func testAnUnpairedSurrogateEscapeIsRefused() throws {
    let literals = [
      #""joplin$a\ud800""#, #""x\uDC00y""#, #""\ud83d\ud83d""#, #""\ude00\ud83d""#,
    ]
    for literal in literals {
      do {
        _ = try Profile.parseConfig(#"{"station": 1, "profiles": {"# + literal + ": {}}}")
        XCTFail("refused: " + literal)
      } catch let err as StationError {
        XCTAssertEqual("station_config_invalid", err.code, "code")
        XCTAssertEqual(
          "station_config_invalid: station.json has an unpaired surrogate escape in " + literal,
          err.message)
      }
    }
    let config = try Profile.parseConfig(#"{"pair": "\ud83d\ude00", "text": "\\ud800"}"#)
    XCTAssertEqual("\u{1F600}", config.get("pair").asStr, "an escaped pair is one character")
    XCTAssertEqual(#"\ud800"#, config.get("text").asStr, "an escaped backslash is no escape")

    let dir = NSTemporaryDirectory() + "station-surrogate-" + UUID().uuidString
    try FileManager.default.createDirectory(
      atPath: dir + "/.git", withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let file = dir + "/station.json"
    try #"{"station": 1, "profiles": {"x\ud800": {}}}"#.write(
      toFile: file, atomically: true, encoding: .utf8)
    do {
      _ = try Profile.loadConfig(dir)
      XCTFail("loadConfig refuses it")
    } catch let err as StationError {
      XCTAssertEqual(
        "station_config_invalid: station.json at " + file
          + #" has an unpaired surrogate escape in "x\ud800""#, err.message)
    }
  }

  // The corpus is JSON text, so it cannot carry these bytes.
  func testStationJsonIsReadAsUTF8AndRefusedWhenItIsNot() throws {
    let dir = NSTemporaryDirectory() + "station-utf8-" + UUID().uuidString
    try FileManager.default.createDirectory(
      atPath: dir + "/.git", withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let file = dir + "/station.json"
    func write(_ note: [UInt8], _ head: [UInt8] = []) {
      let doc = Array(#"{ "station": 1, "profiles": { "default": { "sdk": { "joplin": { "options": { "note": ""#.utf8)
        + note + Array(#"" } } } } } }"#.utf8)
      XCTAssertTrue(FileManager.default.createFile(atPath: file, contents: Data(head + doc)))
    }

    write(Array("\u{e9}\u{1F600}".utf8))
    let note = try Profile.loadConfig(dir)?.get("profiles").get("default").get("sdk")
      .get("joplin").get("options").get("note").asStr
    XCTAssertEqual("\u{e9}\u{1F600}", note, "raw UTF-8 reads as its characters")

    let notUtf8: KeyValuePairs<String, [UInt8]> = [
      "stray": [0xe9], "overlong": [0xc0, 0xaf], "surrogate": [0xed, 0xa0, 0x80],
      "outofrange": [0xf4, 0x90, 0x80, 0x80], "truncated": [0xf0, 0x9f, 0x98],
    ]
    for (shape, bytes) in notUtf8 {
      write(bytes)
      do {
        _ = try Profile.loadConfig(dir)
        XCTFail(shape + " is refused, not read as no config")
      } catch let err as StationError {
        XCTAssertEqual(
          "station_config_invalid: station.json at " + file + " is not UTF-8", err.message, shape)
      }
    }

    write(Array("ok".utf8), [0xef, 0xbb, 0xbf])
    do {
      _ = try Profile.loadConfig(dir)
      XCTFail("a byte order mark is refused")
    } catch let err as StationError {
      XCTAssertTrue(err.message.contains(" is not valid JSON: "), err.message)
    }
  }

  func testStationJsonIsReadWithAnyLineEnding() throws {
    let dir = NSTemporaryDirectory() + "station-lines-" + UUID().uuidString
    try FileManager.default.createDirectory(
      atPath: dir + "/.git", withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let lines = [
      "{", #"  "station": 1,"#, #"  "tags": ["#, #"    "a","#, "    true", "  ]", "}", "",
    ]
    for ending in ["\n", "\r\n", "\r", "\n\r", "\t\r\n\r\n "] {
      let doc = Data(lines.joined(separator: ending).utf8)
      XCTAssertTrue(FileManager.default.createFile(atPath: dir + "/station.json", contents: doc))
      let config = try Profile.loadConfig(dir)
      XCTAssertEqual(
        #"{"station":1,"tags":["a",true]}"#, config.map(Descriptor.canonicalSerialize),
        ending.debugDescription)
    }
  }

  // Swift counts a quote and a mark that combines with it as one Character.
  func testAStringThatBeginsWithACombiningMarkIsRead() throws {
    for mark in ["\u{301}", "\u{200d}", "\u{1F3FB}", "\u{FE0F}", "\u{20E3}"] {
      let text = "{\"" + mark + "k\":[\"" + mark + "\",\"\\n" + mark + "\"]}"
      XCTAssertEqual(
        text, Descriptor.canonicalSerialize(try SJson.parse(text)), mark.debugDescription)
    }
  }

  // Node's JSON.parse gave each of these answers.
  func testATextIsJsonIfJsonParseTakesIt() throws {
    let taken = [
      "0": "0", "-0": "0", "-1.50": "-1.5", "1E5": "100000", "1e+05": "100000", "0.5e-0": "0.5",
      "0e0": "0", "1e400": "null", "\t\r\n null \n": "null", "[ ]": "[]", "{\r\n}": "{}",
      #""\"\\\/\b\f\n\r\t\u00E9\u00e9""#: #""\"\\/\b\f\n\r\t"# + "\u{e9}\u{e9}\"",
      "\"\u{7f}\u{2028}\"": "\"\u{7f}\u{2028}\"",
      #"{"a":1,"b":2,"a":3}"#: #"{"a":3,"b":2}"#,
    ]
    for (text, read) in taken {
      XCTAssertEqual(
        read, Descriptor.canonicalSerialize(try SJson.parse(text)), text.debugDescription)
    }

    let refused = [
      "+1", "01", "-01", "00", "1.", ".5", "-.5", "1.e5", "1e", "1e+", "1e5.5", "-", "--1", "0x10",
      "1_000", "NaN", "Infinity", "\u{661}", "nul", "nulls", "True", "\"a\tb\"", "\"a\nb\"",
      "\"a\r\nb\"", "\"\u{0}\"", "\"\u{1f}\"", #""\v""#, #""\x41""#, #""\'""#, #""\0""#, #""\u12""#,
      #""\u12G4""#, #""\u+123""#, #""\u 123""#, #""a"#, #""\""#, "'a'", "[1,]", "[,1]",
      "[1 2]", "[1", "[1}", #"{"a":1,}"#, #"{"a":}"#, #"{"a"}"#, #"{"a" 1}"#, "{a:1}", "{1:2}",
      "1 // c", "/* c */1", "1 1", "\u{a0}1", "\u{b}1", "\u{feff}1", "1\u{0}", "", " ",
    ]
    for text in refused {
      XCTAssertThrowsError(try SJson.parse(text), text.debugDescription) { err in
        XCTAssertTrue(err is JsonError, text.debugDescription)
      }
    }
    // JSON.parse takes this one; a Swift string cannot hold it.
    XCTAssertThrowsError(try SJson.parse(#""\ud800""#))
  }

  func testTransportPlacesAQueryCredentialEncodedAndNothingElse() throws {
    setenv("TEST_PLUG_APIKEY", "tok!en 1", 1)
    let st = try memStation()
    let binding = (try bind(st, NSObject()))!

    let url = "http://localhost:8000/api/todo?fields=id%2Ctitle&token=%5Bstation%3Atest-plug%5D"
    var wire: String? = nil
    let ok: Bool = try binding.transport(
      nil, true, url, "GET", [:],
      { place, _, _ in
        wire = place(url)
        return true
      },
      { _ in (200, 0) })

    XCTAssertTrue(ok, "response returned")
    XCTAssertEqual(
      "http://localhost:8000/api/todo?fields=id%2Ctitle&token=tok%21en%201", wire,
      "the value reaches the wire encoded")
    let text = eventText(st)
    XCTAssertFalse(text.contains("tok%21en%201"), "no encoded value in events")
    XCTAssertFalse(text.contains("tok!en 1"), "no raw value in events")
  }

  func testTransportErrorQuotingThePlacedUrlIsScrubbed() throws {
    setenv("TEST_PLUG_APIKEY", "tok!en 1", 1)
    let st = try memStation()
    let binding = (try bind(st, NSObject()))!

    let url = "http://localhost:8000/api/todo?token=%5Bstation%3Atest-plug%5D"
    do {
      let _: Bool = try binding.transport(
        nil, true, url, "GET", [:],
        { place, _, _ in throw WireError(description: "failed: GET " + place(url)) },
        { _ in (200, 0) })
      XCTFail("the transport error must surface")
    } catch {
      let text = "\(error)"
      XCTAssertTrue(error is ScrubbedError, "a scrubbed copy: " + text)
      XCTAssertFalse(text.contains("tok%21en%201"), text)
      XCTAssertTrue(text.contains("[redacted]"), text)
    }
    XCTAssertFalse(eventText(st).contains("tok%21en%201"), "no encoded value in events")
  }

  func testTransportErrorHoldingThePlacedUrlIsScrubbed() throws {
    setenv("TEST_PLUG_APIKEY", "tok!en 1", 1)
    let st = try memStation()
    let binding = (try bind(st, NSObject()))!

    let url = "http://localhost:8000/api/todo?token=%5Bstation%3Atest-plug%5D"
    do {
      let _: Bool = try binding.transport(
        nil, true, url, "GET", [:],
        { place, _, _ in
          throw FetchFailed(cause: WireError(description: "GET " + place(url)))
        },
        { _ in (200, 0) })
      XCTFail("the transport error must surface")
    } catch {
      var shown = ""
      dump(error, to: &shown)
      XCTAssertTrue(error is ScrubbedError, "a scrubbed copy: " + shown)
      XCTAssertFalse(shown.contains("tok%21en%201"), shown)
      XCTAssertEqual("fetch failed", "\(error)", "the text reads as it did")
    }
  }

  func testTransportErrorQuotingOnlyTheFetchdefUrlIsScrubbed() throws {
    setenv("TEST_PLUG_APIKEY", "tok!en 1", 1)
    let st = try memStation()
    let binding = (try bind(st, NSObject()))!

    let url = "http://localhost:8000/api/todo"
    let defurl = url + "?token=%5Bstation%3Atest-plug%5D"
    do {
      let _: Bool = try binding.transport(
        nil, true, url, "GET", [:], defurl: defurl,
        { place, _, _ in
          _ = place(url)
          throw WireError(description: "failed: GET " + place(defurl))
        },
        { _ in (200, 0) })
      XCTFail("the transport error must surface")
    } catch {
      let text = "\(error)"
      XCTAssertFalse(text.contains("tok%21en%201"), text)
      XCTAssertTrue(text.contains("[redacted]"), text)
    }
  }

  func testTransportNoInjectionIntoMocks() throws {
    setenv("TEST_PLUG_APIKEY", "real-key-3", 1)
    let st = try memStation()
    let binding = (try bind(st, NSObject()))!

    var sawInjected = false
    _ = try binding.transport(
      nil, false, "http://localhost:8000/api/todo", "GET",
      ["authorization": "[station:test-plug]"],
      { _, injected, _ in
        sawInjected = nil != injected
        return true
      },
      { _ in (200, 0) })
    XCTAssertFalse(sawInjected, "placeholder rides through untouched in mock mode")
  }

  func testTransportHttpEventUserinfoRunsToTheLastAt() throws {
    let st = try memStation()
    let binding = (try bind(st, NSObject()))!

    let cases = [
      ("https://u:p@ss@h/x", "h", "/x"),
    ]
    for (url, _, _) in cases {
      _ = try binding.transport(
        nil, false, url, "GET", [:], { _, _, _ in true }, { _ in (200, 0) })
    }

    var got: [String] = []
    for ev in st.events() where "http" == ev.get("kind").asStr {
      let http = ev.get("http")
      got.append((http.get("host").asStr ?? "") + " " + (http.get("path").asStr ?? ""))
    }
    XCTAssertEqual(cases.map { $0.1 + " " + $0.2 }, got, "host and path of each request")
  }

  func testTransportHttpEventKeepsNoUserinfoOfAURLReportedWhole() throws {
    let st = try memStation()
    let binding = (try bind(st, NSObject()))!

    for url in ["https://u:s3cret@h x/y", "https://u:p@h:99999/x"] {
      _ = try binding.transport(
        nil, false, url, "GET", [:], { _, _, _ in true }, { _ in (200, 0) })
    }

    for ev in st.events() where "http" == ev.get("kind").asStr {
      let http = ev.get("http")
      let shown = (http.get("host").asStr ?? "") + " " + (http.get("path").asStr ?? "")
      XCTAssertFalse(shown.contains("s3cret") || shown.contains("u:p@"), shown)
    }
  }

  func testTransportMissingSecretFailsTheOpWithCode() throws {
    let st = try memStation()
    let binding = (try bind(st, NSObject()))!

    do {
      _ = try binding.transport(
        nil, true, "http://localhost:8000/api/todo", "GET", [:],
        { _, _, _ in true }, { _ in (200, 0) })
      XCTFail("missing secret must throw")
    } catch let err as StationError {
      XCTAssertEqual("station_secret_no_value", err.code, "miss code")
    }

    var recorded = false
    for ev in st.events() where "error" == ev.get("kind").asStr {
      recorded = recorded
        || "station_secret_no_value" == ev.get("err").get("code").asStr
    }
    XCTAssertTrue(recorded, "error event recorded")
  }

  func testTransportHostsPolicyDeniesOffListLiveOnly() throws {
    setenv("TEST_PLUG_APIKEY", "k", 1)
    let st = try memStation(
      .map([
        "test-plug": .map([
          "policy": .map(["hosts": .list([.str("api.good.example")])])
        ])
      ]))
    let binding = (try bind(st, NSObject()))!

    do {
      _ = try binding.transport(
        nil, true, "http://evil.example/x", "GET", [:],
        { _, _, _ in true }, { _ in (200, 0) })
      XCTFail("off-list host must be denied")
    } catch let err as StationError {
      XCTAssertEqual("station_host_allow", err.code, "host code")
    }

    do {
      _ = try binding.transport(
        nil, true, "http://api.good.example:x@evil.example/x", "GET", [:],
        { _, _, _ in true }, { _ in (200, 0) })
      XCTFail("the listed host as the user name must be denied")
    } catch let err as StationError {
      XCTAssertEqual("station_host_allow", err.code, "userinfo host code")
    }

    // A mock-transport call is not egress; the policy does not fire.
    let ok: Bool = try binding.transport(
      nil, false, "http://evil.example/x", "GET", [:],
      { _, _, _ in true }, { _ in (200, 0) })
    XCTAssertTrue(ok, "mock path unaffected")
  }

  func modeRequest(_ policy: SJson, _ live: Bool) throws -> (Station, StationError?, Bool) {
    setenv("TEST_PLUG_APIKEY", "k", 1)
    let st = try memStation(.map(["test-plug": .map(["policy": policy])]))
    let binding = (try bind(st, NSObject()))!
    var called = false
    var refused: StationError? = nil
    do {
      let _: Bool = try binding.transport(
        nil, live, "http://api.good.example/x", "GET", [:],
        { _, _, _ in
          called = true
          return true
        }, { _ in (200, 0) })
    } catch let err as StationError {
      refused = err
    }
    return (st, refused, called)
  }

  func testPolicyModeBlockRefusesWithItsOwnCode() throws {
    let policies: [SJson] = [
      .map(["mode": .str("block")]),
      .map(["mode": .str("block"), "hosts": .list([.str("api.good.example")])]),
    ]
    for policy in policies {
      let (st, refused, called) = try modeRequest(policy, true)
      XCTAssertFalse(called, "the transport is not called")
      XCTAssertEqual("station_blocked", refused?.code, "code")
      XCTAssertTrue(refused?.message.contains("mode \"block\"") ?? false, "message")
      var codes: [String] = []
      for ev in st.events() where "error" == ev.get("kind").asStr {
        codes.append(ev.get("err").get("code").asStr ?? "")
      }
      XCTAssertEqual(["station_blocked"], codes, "one error event")
    }
  }

  func testPolicyModesThatNeedAProxyFailStationNoProxy() throws {
    for mode in ["record", "replay", "mock"] {
      let (_, refused, called) = try modeRequest(.map(["mode": .str(mode)]), true)
      XCTAssertFalse(called, mode)
      XCTAssertEqual("station_no_proxy", refused?.code, mode)
    }
  }

  func testPolicyModeLiveOrAbsentPassesAndOnlyLiveIsGated() throws {
    let cases: [(SJson, Bool)] = [
      (.map(["mode": .str("live")]), true),
      (.map(["hosts": .list([.str("api.good.example")])]), true),
      (.map(["mode": .str("block")]), false),
    ]
    for (policy, live) in cases {
      let (_, refused, called) = try modeRequest(policy, live)
      XCTAssertNil(refused, "no refusal")
      XCTAssertTrue(called, "the transport is called")
    }
  }

  // An IPv6 host keeps its brackets, and neither a port nor the userinfo,
  // a raw `@` in its password among it, reaches the host.
  func testTransportHostsPolicyComparesTheHostnameURLHostnameReads() throws {
    setenv("TEST_PLUG_APIKEY", "k", 1)
    let cases: [(String, String, Bool)] = [
      ("[::1]", "http://[::1]:8080/x", true),
      ("[::1]", "http://[::2]:8080/x", false),
      ("api.test", "https://api.test:443/x", true),
      ("api.test", "https://evil.test:443/x", false),
      ("api.test", "https://u:p@ss@api.test/x", true),
      ("api.test", "https://api.test:x@evil.test/x", false),
      ("api.test", "https://API.TEST/x", true),
      ("api.test", "https://EVIL.TEST/x", false),
    ]
    for (host, url, allowed) in cases {
      let st = try memStation(
        .map(["test-plug": .map(["policy": .map(["hosts": .list([.str(host)])])])]))
      let binding = (try bind(st, NSObject()))!
      var code: String? = nil
      do {
        _ = try binding.transport(
          nil, true, url, "GET", [:], { _, _, _ in true }, { _ in (200, 0) })
      } catch let err as StationError {
        code = err.code
      }
      XCTAssertEqual(allowed ? nil : "station_host_allow", code, host + " against " + url)
    }
  }

  func testTransportManualRedirectUnderHostsPolicy() throws {
    setenv("TEST_PLUG_APIKEY", "k", 1)
    let st = try memStation(
      .map([
        "test-plug": .map([
          "policy": .map(["hosts": .list([.str("api.good.example")])])
        ])
      ]))
    let binding = (try bind(st, NSObject()))!

    var manual = false
    _ = try binding.transport(
      nil, true, "http://api.good.example/x", "GET", [:],
      { _, _, manualRedirect in
        manual = manualRedirect
        return true
      },
      { _ in (200, 0) })
    XCTAssertTrue(manual, "redirect: manual instructed under a hosts policy")
  }

  func testTransportRequireProxyFailsClosedOnOperationPath() throws {
    let st = try memStation(nil, proxy: "require")
    let binding = (try bind(st, NSObject()))!

    do {
      _ = try binding.transport(
        nil, true, "http://localhost:1/x", "GET", [:],
        { _, _, _ in true }, { _ in (200, 0) })
      XCTFail("require must fail traffic")
    } catch let err as StationError {
      XCTAssertEqual("station_no_proxy", err.code, "no proxy code")
    }
  }

  func testEnvOnlyChainIsSaidAtConstruction() throws {
    let st = try Station(
      .map([
        "config": .map([
          "station": .num(1),
          "profiles": .map([
            "default": .map([
              "secrets": .map([
                "providers": .list([
                  .map(["kind": .str("hashicorp"), "addr": .str("https://v")])
                ])
              ])
            ])
          ]),
        ])
      ]))
    XCTAssertTrue(hasWarn(st, "no swift sekreto port"), "env-only chain said at construction")
  }

  func testCloseWarnsOfADeclaredInstanceNeverBuilt() throws {
    let st = try memStation(.map(["typoed": .map(["base": .str("http://x")])]))
    let before = st.events().count
    st.close()
    XCTAssertEqual(
      ["declared instance \"typoed\" was never built"],
      st.events().dropFirst(before).compactMap { $0.get("meta").get("warn").asStr })
  }

  func testCloseWarnsOfWhatNoInstanceUsed() throws {
    let profile: [String: SJson] = [
      "secrets": .map(["providers": .list([.map(["kind": .str("env")])])]),
      "api": .map([
        "test-plug": .map(["base": .str("http://s")]),
        "test-pulg": .map(["base": .str("http://t")]),
        "pets": .map([:]),
        "billing": .map([:]),
      ]),
      "sdk": .map([
        "test-plug": .map([:]),
        "test-plug$us": .map([:]),
        "pets$off": .map(["active": .bool(false)]),
      ]),
    ]
    let st = try Station(
      .map([
        "config": .map([
          "station": .num(1),
          "profiles": .map(["default": .map(profile)]),
        ])
      ]))
    _ = try bind(st, NSObject())
    _ = try st.featureBinding(
      NSObject(), ["station"], sdkConfig("Billing", "billing"), .map([:]), .map([:]))
    let before = st.events().count
    st.close()
    XCTAssertEqual(
      [
        "declared instance \"test-plug$us\" was never built",
        "api block \"test-pulg\" is referenced by no instance",
      ],
      st.events().dropFirst(before).compactMap { $0.get("meta").get("warn").asStr })
  }

  func testDescriptorSurface() throws {
    let st = try memStation()
    _ = try bind(st, NSObject())

    let descriptor = try st.descriptorOf("test-plug")
    XCTAssertEqual("TEST_PLUG", descriptor.get("envtoken").asStr)
    XCTAssertTrue(
      (try st.canonicalDescriptor("test-plug")).contains("\"slug\":\"test-plug\""))

    XCTAssertEqual(1, st.plugins().count, "registry queryable")
    XCTAssertEqual("solo", st.status().get("mode").asStr, "solo mode")

    do {
      _ = try st.descriptorOf("nope")
      XCTFail("unknown plugin must fail")
    } catch let err as StationError {
      XCTAssertEqual("station_no_plugin", err.code)
      XCTAssertTrue(err.message.contains("test-plug"), "candidates listed")
    }
  }

  // Each text is the canonical's, from JSON.stringify.
  func testANumberIsWrittenAsTheCanonicalWritesIt() throws {
    let cases: [(Double, String)] = [
      (9_223_372_036_854_775_807.0, "9223372036854776000"),
      (-9_223_372_036_854_775_808.0, "-9223372036854776000"),
      (9_007_199_254_740_991.0, "9007199254740991"),
      (4_611_686_018_427_387_904.0, "4611686018427388000"),
      (18_446_744_073_709_551_615.0, "18446744073709552000"),
      (1e19, "10000000000000000000"),
      (1e20, "100000000000000000000"),
      (1e21, "1e+21"),
      (9.5e21, "9.5e+21"),
      (1.5e300, "1.5e+300"),
      (Double.greatestFiniteMagnitude, "1.7976931348623157e+308"),
      (Double.leastNonzeroMagnitude, "5e-324"),
      (1e-7, "1e-7"),
      (-2.5e-10, "-2.5e-10"),
      (0.000001, "0.000001"),
      (0.1 + 0.2, "0.30000000000000004"),
      (123456.789, "123456.789"),
      (-123.456, "-123.456"),
      (1.5, "1.5"),
      (100, "100"),
      (-0.0, "0"),
      (.infinity, "null"),
      (-.infinity, "null"),
      (.nan, "null"),
    ]
    for (num, text) in cases {
      XCTAssertEqual(text, Descriptor.canonicalSerialize(.num(num)), "\(num)")
    }

    // The text of Int64's maximum reads as one past its range.
    XCTAssertEqual(
      #"{"limit":9223372036854776000,"over":null}"#,
      Descriptor.canonicalSerialize(
        try SJson.parse(#"{ "limit": 9223372036854775807, "over": 1e400 }"#)))
  }
}
