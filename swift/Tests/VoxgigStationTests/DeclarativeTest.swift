// RUN: make test   (or: swift test)
//
// The declarative front door (station design 6.2, 6.4, 8.7): the cases
// that need a constructor to call. The pure halves are the corpus's.

import Foundation
import VoxgigStation
import XCTest

#if canImport(Glibc)
  import Glibc
#endif

// A station over one profile, the env provider first: `extra` is the rest
// of the profile, as JSON text.
func profileStation(_ extra: String) throws -> Station {
  let text =
    #"{ "station": 1, "profiles": { "default": { "secrets": { "providers": [ { "kind": "env" } ] }"#
    + extra + " } } }"
  return try Station(.map(["config": try SJson.parse(text)]))
}

func configStation(_ text: String) throws -> Station {
  return try Station(.map(["config": try SJson.parse(text)]))
}

// A generated client, standing in: it keeps the options it was built with.
final class FakeClient {
  let options: [String: Any?]

  init(_ options: [String: Any?]) {
    self.options = options
  }

  var featureNames: [String] {
    return ((options["feature"] as? [Any?]) ?? []).compactMap {
      ($0 as? [String: Any?])?["name"] as? String
    }
  }

  func feature(_ name: String) -> SJson {
    return nativeJson(featureEntry(options["feature"] ?? nil, name))
  }
}

// One entry of options.feature, read as a generated SDK reads it: from
// sdkgen's ordered list by name, or from a map by key.
func featureEntry(_ feature: Any?, _ name: String) -> [String: Any?]? {
  guard let items = feature as? [Any?] else {
    return (feature as? [String: Any?])?[name] as? [String: Any?]
  }
  for item in items {
    if let entry = item as? [String: Any?], name == entry["name"] as? String {
      return entry
    }
  }
  return nil
}

// A generated package's constructor, as station calls it. It binds with
// the station entry station built, which is where the instance name
// rides (design 7.5), as the generated adapter does.
func fakeFactory(_ config: SJson = sdkConfig("Taskpad", "taskpad")) -> Factory {
  return Factory(config) { options in
    let client = FakeClient(options)
    let entry = featureEntry(options["feature"] ?? nil, "station") ?? [:]
    let handle = entry["station"] ?? nil
    guard nil != handle, let st = Station.from(handle) else {
      throw StationError("station_no_plugin", "the options carry no station")
    }
    _ = try st.featureBinding(
      client, ["test", "station"], config, nativeJson(options), nativeJson(entry), handle)
    return client
  }
}

func names(_ rows: [SJson], _ key: String = "name") -> [String] {
  return rows.compactMap { $0.get(key).asStr }
}

func strings(_ val: SJson) -> [String] {
  return (val.asList ?? []).compactMap { $0.asStr }
}

func code(_ run: () throws -> Any) -> (String, String) {
  do {
    _ = try run()
    return ("", "")
  } catch let err as StationError {
    return (err.code, err.message)
  } catch {
    return ("?", "\(error)")
  }
}

final class DeclarativeTest: XCTestCase {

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
    unsetenv("SHARED_APIKEY")
    super.tearDown()
  }

  func testProvideIsIdempotentAndConflictsLoudly() throws {
    let factory = fakeFactory()
    let first = try Station.provide("taskpad", factory)
    let again = try Station.provide("taskpad", factory)
    XCTAssertTrue(first === again, "one entry, not two")
    XCTAssertEqual(["taskpad"], Station.provided())

    // Normalized at provide time, so check() reads the feature schema
    // with nothing constructed.
    XCTAssertEqual("taskpad", first.descriptor.get("slug").asStr)

    XCTAssertEqual(
      "station_factory_conflict", code { try Station.provide("taskpad", fakeFactory()) }.0)
  }

  func testTheDeclaredOrderReachesTheConstructorAsInitOrder() throws {
    var config = sdkConfig("Taskpad", "taskpad").asMap ?? [:]
    config["feature"] = .map(["ratelimit": .map([:]), "retry": .map([:]), "test": .map([:])])
    try Station.provide("taskpad", fakeFactory(.map(config)))
    let st = try profileStation(
      #", "sdk": { "taskpad": { "feature": { "retry": { "retries": 2 },"#
        + #" "ratelimit": { "order": { "before": "retry" } } } } }"#)

    // ratelimit outside retry, so retry initialises first.
    let built = try XCTUnwrap(try st.sdk("taskpad") as? FakeClient)
    XCTAssertEqual(["station", "retry", "ratelimit"], built.featureNames)

    let tuned = try XCTUnwrap(
      try st.create("taskpad", SJson.parse(#"{ "feature": { "retry": { "retries": 5 }, "test": {} } }"#))
        as? FakeClient)
    XCTAssertEqual(["test", "station", "retry", "ratelimit"], tuned.featureNames)
    XCTAssertEqual(5, tuned.feature("retry").get("retries").asNum)
    XCTAssertEqual(true, tuned.feature("retry").get("active").asBool)

    let listed = try XCTUnwrap(
      try st.create("taskpad", SJson.parse(#"{ "feature": [{ "name": "retry", "retries": 7 }] }"#))
        as? FakeClient)
    XCTAssertEqual(7, listed.feature("retry").get("retries").asNum)
  }

  func testCloseWarnsOfWhatNoInstanceUsed() throws {
    try Station.provide("taskpad", fakeFactory())
    let st = try profileStation(
      #", "api": { "taskpad": { "base": "http://s" }, "tsakpad": { "base": "http://t" },"#
        + #" "pets": {}, "billing": {} },"#
        + #" "sdk": { "taskpad$eu": {}, "taskpad$us": {}, "taskpad$ca": {},"#
        + #" "pets$off": { "active": false } }"#)
    _ = try st.sdk("taskpad$eu")
    _ = try st.create("taskpad$ca")
    _ = try st.featureBinding(
      NSObject(), ["station"], sdkConfig("Billing", "billing"), .map([:]), .map([:]))

    let before = st.events().count
    st.close()
    XCTAssertEqual(
      [
        "declared instance \"taskpad$us\" was never built",
        "api block \"tsakpad\" is referenced by no instance",
      ],
      st.events().dropFirst(before).compactMap { $0.get("meta").get("warn").asStr })
  }

  func testSdkCachesCreateAutotagsAndTheAliasCarriesTheBlock() throws {
    try Station.provide("taskpad", fakeFactory())
    let st = try profileStation(
      #", "sdk": { "taskpad": { "base": "http://declared", "secret": "declared.name","#
        + #" "policy": { "hosts": ["api.test"] } } }"#)

    let one = try st.sdk("taskpad")
    XCTAssertTrue(one === (try st.sdk("taskpad")), "sdk() caches by name")

    // The registry is keyed by the INSTANCE.
    XCTAssertEqual(["taskpad"], names(st.plugins()))
    XCTAssertEqual("declared.name", st.plugins()[0].get("secretname").asStr)

    // create() is UNCACHED and takes the lowest free integer tag.
    let extra = try st.create("taskpad")
    XCTAssertFalse(one === extra, "create() is uncached")
    XCTAssertEqual(["taskpad", "taskpad$1"], names(st.plugins()).sorted())

    // The alias carries the block, not just the secret.
    XCTAssertEqual("taskpad", st.declaredRef("taskpad$1"))
    XCTAssertEqual("http://declared", st.blockFor("taskpad$1").text("base"))
    let tagged = st.plugins().first { "taskpad$1" == $0.get("name").asStr }
    XCTAssertEqual(
      "declared.name", tagged?.get("secretname").asStr,
      "the derived name follows the DECLARED ref, not the assigned tag")

    // A tag a profile declares is never assigned to another client.
    let reserved = try profileStation(#", "sdk": { "taskpad": {}, "taskpad$1": {} }"#)
    _ = try reserved.create("taskpad")
    XCTAssertEqual(["taskpad$2"], names(reserved.plugins()))
    XCTAssertEqual(
      Descriptor.secretnameDefault("taskpad"), reserved.plugins()[0].get("secretname").asStr)
    st.close()
    reserved.close()
  }

  func testBuildRefusesUnknownInactiveAndFactorylessInstances() throws {
    let st = try profileStation(#", "sdk": { "taskpad": {}, "off": { "active": false } }"#)

    let unknown = code { try st.sdk("nope") }
    XCTAssertEqual("station_no_instance", unknown.0)
    XCTAssertTrue(unknown.1.contains("declared: [off, taskpad]"), unknown.1)

    XCTAssertEqual("station_instance_inactive", code { try st.sdk("off") }.0)

    // The message names the remedy this port offers, and says plainly
    // that `package` is not honoured here.
    let factoryless = code { try st.sdk("taskpad") }
    XCTAssertEqual("station_no_factory", factoryless.0)
    XCTAssertTrue(factoryless.1.contains("Station.provide"), factoryless.1)
    XCTAssertTrue(factoryless.1.contains("`package` is not honoured"), factoryless.1)

    st.close()
    XCTAssertEqual("station_no_plugin", code { try st.sdk("taskpad") }.0)
  }

  func testAConfiguredPackageWarnsOnceAtOpen() throws {
    let st = try profileStation(
      #", "api": { "taskpad": { "package": "@acme/taskpad-sdk" } },"#
        + #" "sdk": { "taskpad": {}, "taskpad$eu": {} }"#)
    let warns = st.events().filter {
      $0.get("meta").get("warn").asStr?.contains("`package` is not honoured") ?? false
    }
    XCTAssertEqual(1, warns.count, "one event per api, at open, once")
    XCTAssertEqual("taskpad", warns.first?.get("api").asStr)
  }

  func testFeaturesOfMergesLevelsAndRecordsProvenance() throws {
    let st = try configStation(
      #"{ "station": 1, "profiles": { "default": {"#
        + #" "feature": { "retry": { "max": 1, "wait": 100 } },"#
        + #" "api": { "taskpad": { "feature": { "retry": { "max": 2 } } } },"#
        + #" "sdk": { "taskpad$test": { "feature": { "retry": { "max": 3 } } } } } } }"#)

    let set = try st.featuresOf("taskpad$test")
    XCTAssertEqual(3, set.get("merged").get("retry").get("max").asNum)
    XCTAssertEqual(100, set.get("merged").get("retry").get("wait").asNum)
    XCTAssertEqual("default.sdk", set.get("from").get("retry").get("max").asStr, "last writer wins")
    XCTAssertEqual("default.feature", set.get("from").get("retry").get("wait").asStr)

    // The implicit `station` row is for ordering only.
    XCTAssertEqual(["retry", "station"], strings(set.get("ordered")))
    XCTAssertFalse(set.get("merged").has("station"), "station is not merged")
  }

  func testFeaturesOfComposesThePolicyBudgetIntoRatelimit() throws {
    let st = try configStation(
      #"{ "station": 1, "profiles": { "default": { "sdk": { "taskpad": {"#
        + #" "feature": { "ratelimit": { "spread": true } },"#
        + #" "policy": { "budget": { "rps": 5, "concurrency": 2 } } } } } } }"#)

    let set = try st.featuresOf("taskpad")
    let ratelimit = set.get("merged").get("ratelimit")
    XCTAssertEqual(true, ratelimit.get("active").asBool)
    XCTAssertEqual(5, ratelimit.get("rate").asNum)
    XCTAssertEqual(2, ratelimit.get("burst").asNum)
    XCTAssertEqual(true, ratelimit.get("spread").asBool, "other tuning keys survive")
    XCTAssertEqual("policy.budget", set.get("from").get("ratelimit").get("rate").asStr)
    XCTAssertEqual("policy.budget", set.get("from").get("ratelimit").get("burst").asStr)
  }

  func testCheckFeaturesCatchesUnknownFeaturesAndOptions() throws {
    let (descriptor, _) = Descriptor.normalizeDescriptor(
      try SJson.parse(
        #"{ "main": { "name": "Pad", "slug": "pad" }, "feature": { "retry": {"#
          + #" "options": { "max": 1, "spread": true }, "strict": true } } }"#),
      .null)
    XCTAssertTrue(
      descriptor.get("features").asList?.first?.has("options") ?? false, "options carried")

    let faults = Feature.checkFeatures(
      try SJson.parse(#"{ "nope": {}, "retry": { "active": true, "max": "three", "retires": 5 } }"#),
      descriptor)
    XCTAssertEqual(
      ["station_feature_unknown", "station_feature_option", "station_feature_option"],
      faults.map { $0.code }, "sorted by feature, then by option key")
    XCTAssertTrue(faults[0].message.contains("it declares [retry]"), faults[0].message)
    XCTAssertTrue(
      faults[1].message.contains("expects number, but found string"), faults[1].message)
    XCTAssertTrue(faults[2].message.contains("declares no option \"retires\""), faults[2].message)
    XCTAssertFalse(faults.contains { "active" == $0.key }, "reserved keys are never options")
  }

  func testCheckFeaturesReadsOptspecAndStrict() throws {
    let (descriptor, _) = Descriptor.normalizeDescriptor(
      try SJson.parse(
        #"{ "main": { "name": "Joplin", "slug": "joplin" }, "feature": {"#
          + #" "test": { "options": { "active": false },"#
          + #" "optspec": { "entity": "`$MAP`", "net": "`$MAP`" },"#
          + #" "strict": false, "transport": "base" },"#
          + #" "retry": { "options": { "retries": 2 } } } }"#),
      .null)

    let accepted = try SJson.parse(
      #"{ "test": { "active": true, "entity": { "note": {} }, "net": { "offline": true } },"#
        + #" "retry": { "retires": 5 } }"#)
    XCTAssertTrue(
      Feature.checkFeatures(accepted, descriptor).isEmpty,
      "optspec keys are declared, and a feature with no strict is open")

    let faults = Feature.checkFeatures(
      try SJson.parse(#"{ "test": { "net": "offline" } }"#), descriptor)
    XCTAssertEqual(1, faults.count)
    XCTAssertTrue(faults.first?.message.contains("expects map, but found string") ?? false)
  }

  func testBuildRunsTheFeatureCheck() throws {
    try Station.provide("taskpad", fakeFactory())
    let st = try profileStation(
      #", "sdk": { "taskpad": { "feature": { "nosuch": { "active": true } } } }"#)
    let refused = code { try st.sdk("taskpad") }
    XCTAssertEqual("station_feature_unknown", refused.0)
    XCTAssertTrue(refused.1.contains("no feature \"nosuch\""), refused.1)
    XCTAssertTrue(st.plugins().isEmpty, "nothing was constructed")
  }

  func testCreateHoldsTheCallsOwnOrderAgainstStationsPin() throws {
    var config = sdkConfig("Taskpad", "taskpad").asMap ?? [:]
    config["feature"] = .map(["ratelimit": .map([:]), "retry": .map([:])])
    let fake = fakeFactory(.map(config))
    var built = 0
    try Station.provide(
      "taskpad",
      Factory(.map(config)) { options in
        built += 1
        return try fake.construct(options)
      })
    let st = try profileStation(#", "sdk": { "taskpad": {} }"#)

    for feature in [
      #"{ "retry": { "order": { "after": "station" } } }"#,
      #"[{ "name": "ratelimit", "order": { "band": 150 } }]"#,
    ] {
      let refused = code { try st.create("taskpad", SJson.parse(#"{ "feature": "# + feature + " }")) }
      XCTAssertEqual("station_feature_order", refused.0, feature)
    }
    XCTAssertEqual(0, built, "nothing was constructed")

    let kept = try XCTUnwrap(
      try st.create(
        "taskpad",
        SJson.parse(
          #"{ "feature": [{ "name": "retry", "active": true },"#
            + #" { "name": "ratelimit", "order": { "before": "station" } }] }"#))
        as? FakeClient)
    XCTAssertEqual(["station", "ratelimit", "retry"], kept.featureNames)
  }

  func testCreateChecksTheCallsOwnFeaturesBeforeConstructing() throws {
    var config = sdkConfig("Taskpad", "taskpad").asMap ?? [:]
    config["feature"] = try SJson.parse(
      #"{ "retry": { "options": { "max": 3, "wait": 100 }, "strict": true }, "test": {} }"#)
    let fake = fakeFactory(.map(config))
    var built = 0
    try Station.provide(
      "taskpad",
      Factory(.map(config)) { options in
        built += 1
        return try fake.construct(options)
      })
    let st = try profileStation(#", "sdk": { "taskpad": {}, "taskpad$t": {} }"#)

    let unknown = code {
      try st.create("taskpad", SJson.parse(#"{ "feature": { "ratelimt": { "active": true } } }"#))
    }
    XCTAssertEqual("station_feature_unknown", unknown.0, "an unknown per-call feature")
    XCTAssertTrue(unknown.1.contains("no feature \"ratelimt\""), unknown.1)

    let option = code {
      try st.create(
        "taskpad$t", SJson.parse(#"{ "feature": [{ "name": "retry", "retires": 5 }] }"#))
    }
    XCTAssertEqual("station_feature_option", option.0, "an unknown per-call option")
    XCTAssertTrue(option.1.contains("no option \"retires\""), option.1)
    XCTAssertEqual(0, built, "nothing was constructed")

    // Station's own entry is station's to place, so an SDK that declares
    // no station feature still takes one per call.
    let made = try XCTUnwrap(
      try st.create(
        "taskpad",
        SJson.parse(#"{ "feature": { "station": { "active": true }, "retry": { "max": 5 } } }"#))
        as? FakeClient)
    XCTAssertEqual(1, built, "the checked call builds")
    XCTAssertEqual(5, made.feature("retry").get("max").asNum, "the per-call option reaches the SDK")
  }

  func testFeaturesOfAnswersAnAutoTaggedClientFromItsDeclaration() throws {
    var config = sdkConfig("Taskpad", "taskpad").asMap ?? [:]
    config["feature"] = try SJson.parse(#"{ "retry": {}, "test": {} }"#)
    try Station.provide("taskpad", fakeFactory(.map(config)))
    let st = try profileStation(
      #", "api": { "taskpad": { "feature": { "retry": { "active": true, "max": 1 } } } },"#
        + #" "sdk": { "taskpad$eu": { "feature": { "retry": { "max": 4 } } } }"#)

    let made = try XCTUnwrap(try st.create("taskpad$eu") as? FakeClient)
    let own = featureEntry(made.options["feature"] ?? nil, "station") ?? [:]
    XCTAssertEqual("taskpad$1", own["instance"] as? String, "the tag")
    XCTAssertEqual(4, made.feature("retry").get("max").asNum, "built from its declaration")
    XCTAssertEqual("taskpad$eu", st.declaredRef("taskpad$1"), "the tag names its declaration")

    let set = try st.featuresOf("taskpad$1")
    XCTAssertEqual(
      4, set.get("merged").get("retry").get("max").asNum,
      "the tag answers from the block it was built from")
    XCTAssertEqual("default.sdk", set.get("from").get("retry").get("max").asStr)
    XCTAssertEqual("default.api", set.get("from").get("retry").get("active").asStr)
  }

  func testInstancesReportsDeclaredAndCheckConstructsTheActive() throws {
    try Station.provide("taskpad", fakeFactory())
    let st = try profileStation(#", "sdk": { "taskpad": {}, "taskpad$off": { "active": false } }"#)

    let rows = st.instances()
    XCTAssertEqual(["taskpad", "taskpad$off"], names(rows), "one row per DECLARED instance")
    XCTAssertEqual(true, rows[0].get("active").asBool)
    XCTAssertEqual(false, rows[0].get("live").asBool, "declared, not yet live")
    XCTAssertEqual(false, rows[1].get("active").asBool, "`active: false` is visible")

    let result = st.check()
    XCTAssertEqual(["taskpad"], strings(result.get("ok")))
    XCTAssertEqual(0, result.get("failed").asList?.count)
    XCTAssertEqual(true, st.instances()[0].get("live").asBool, "check() constructed it")
    XCTAssertEqual("R1", st.instances()[0].get("rung").asStr)
  }

  func testCheckTurnsADeferredFailureIntoOneReport() throws {
    let st = try profileStation(#", "sdk": { "taskpad": {} }"#)
    let result = st.check()
    XCTAssertEqual([], strings(result.get("ok")))
    let failed = result.get("failed").asList ?? []
    XCTAssertEqual(1, failed.count)
    XCTAssertEqual("taskpad", failed.first?.get("name").asStr)
    XCTAssertEqual("station_no_factory", failed.first?.get("code").asStr)
  }

  func testCheckReportsAFeatureFaultWithoutConstructing() throws {
    try Station.provide("taskpad", fakeFactory())
    let st = try profileStation(
      #", "sdk": { "taskpad": { "feature": { "nosuch": { "active": true } } } }"#)
    let failed = st.check().get("failed").asList ?? []
    XCTAssertEqual("station_feature_unknown", failed.first?.get("code").asStr)
    XCTAssertTrue(st.plugins().isEmpty, "nothing was constructed")
  }

  // Env-only here, so the shared credential rides the process environment.
  func testWarmResolvesDeclaredNamesAndMissesTheRest() throws {
    let blocks =
      #", "api": { "taskpad": { "secret": "shared.apikey" } },"#
      + #" "sdk": { "taskpad": {}, "taskpad$eu": {}, "taskpad$off": { "active": false } }"#
    let cold = try profileStation(blocks)
    XCTAssertEqual(["taskpad", "taskpad$eu"], strings(cold.warm().get("missed")), "unresolved")

    setenv("SHARED_APIKEY", "one-value", 1)
    let st = try profileStation(blocks)

    let warm = st.warm()
    XCTAssertEqual(["taskpad", "taskpad$eu"], strings(warm.get("warmed")))
    XCTAssertEqual([], strings(warm.get("missed")))

    // An explicit name is an explicit request, inactive included.
    XCTAssertEqual(["taskpad$off"], strings(st.warm(["taskpad$off"]).get("warmed")))

    // A name nobody declared is a miss, not a lookup.
    let undeclared = st.warm(["taskpad$prodd"])
    XCTAssertEqual([], strings(undeclared.get("warmed")))
    XCTAssertEqual(["taskpad$prodd"], strings(undeclared.get("missed")))
  }

  // A hoisted credential answers for its own instance alone, so the
  // instance sharing its secret name warms only off the store.
  func testWarmAnswersAHoistedCredentialForItsOwnInstanceAlone() throws {
    let blocks =
      #", "api": { "taskpad": { "secret": "shared.apikey" } },"#
      + #" "sdk": { "taskpad$a": {}, "taskpad$b": {} }"#
    func warm(_ names: [String]) throws -> SJson {
      let st = try profileStation(blocks)
      let made = constructed(st.options("taskpad$a", ["apikey": "sk-resident-a"]))
      _ = try st.featureBinding(
        FakeClient([:]), ["station"], sdkConfig("Taskpad", "taskpad"), .map([:]), made.entry,
        made.handle)
      return st.warm(names)
    }

    unsetenv("SHARED_APIKEY")
    for names in [["taskpad$a", "taskpad$b"], ["taskpad$b", "taskpad$a"]] {
      let out = try warm(names)
      XCTAssertEqual(["taskpad$a"], strings(out.get("warmed")), "\(names)")
      XCTAssertEqual(["taskpad$b"], strings(out.get("missed")), "\(names)")
    }

    setenv("SHARED_APIKEY", "sk-shared", 1)
    let both = try warm(["taskpad$a", "taskpad$b"])
    XCTAssertEqual(["taskpad$a", "taskpad$b"], strings(both.get("warmed")))
  }

  func testWarmAsksForTheFirstNameAListOfSecretNamesWrites() throws {
    setenv("SHARED_APIKEY", "sk-shared", 1)
    let st = try profileStation(
      #", "api": { "taskpad": { "secret": ["shared.apikey", "shared.pass"] } },"#
        + #" "sdk": { "taskpad$a": {}, "taskpad$b": { "secret": [] } }"#)
    let warm = st.warm()
    XCTAssertEqual(["taskpad$a"], strings(warm.get("warmed")))
    XCTAssertEqual(["taskpad$b"], strings(warm.get("missed")))
  }

  // Warm resolves one secret once, for every instance that reads it.
  func testWarmFillsTheValueEveryInstanceSharingTheSecretReads() throws {
    let blocks =
      #", "api": { "taskpad": { "secret": "shared.apikey" } },"#
      + #" "sdk": { "taskpad": {}, "taskpad$eu": {} }"#
    setenv("SHARED_APIKEY", "one-value", 1)
    let st = try profileStation(blocks)
    XCTAssertEqual(["taskpad", "taskpad$eu"], strings(st.warm().get("warmed")))
    unsetenv("SHARED_APIKEY")

    for name in ["taskpad", "taskpad$eu"] {
      let binding = try XCTUnwrap(
        try st.featureBinding(
          FakeClient([:]), ["station"], sdkConfig("Taskpad", "taskpad"), .map([:]),
          .map(["instance": .str(name)])))
      var sent: [String: String]? = nil
      _ = try binding.transport(
        nil, true, "http://localhost:8000/api/todo", "GET",
        ["authorization": SecretBroker.placeholderFor(name)],
        { _, injected, _ in
          sent = injected
          return 0
        },
        { _ in (200, 0) })
      XCTAssertEqual("one-value", sent?["authorization"], name)
    }
  }

  func testFeaturesViewNarrowsRowsToTheNamedFeature() throws {
    let st = try configStation(
      #"{ "station": 1, "profiles": { "default": { "sdk": {"#
        + #" "pad": { "feature": { "debug": { "level": 2 }, "retry": {} } },"#
        + #" "pad$eu": { "feature": { "retry": {} } },"#
        + #" "other": { "feature": { "debug": { "level": 9 } } } } } } }"#)

    XCTAssertEqual(3, try st.features().count, "one row per declared instance")

    // The string shorthand is loose: this instance or this api.
    XCTAssertEqual(["pad", "pad$eu"], names(try st.features("pad"), "instance"))

    let rows = try st.features(FeatureFilter(feature: "debug"))
    XCTAssertEqual(["other", "pad"], names(rows, "instance"))
    XCTAssertEqual(["debug"], strings(rows[1].get("ordered")))
    XCTAssertFalse(rows[1].get("merged").has("retry"), "the row is narrowed to the feature")
    XCTAssertEqual("default.sdk", rows[1].get("from").get("debug").get("level").asStr)
  }

  func testBlockForPrefersTheDeclaredInstanceOverTheApi() throws {
    let st = try configStation(
      #"{ "station": 1, "profiles": { "default": {"#
        + #" "api": { "pad": { "base": "http://api", "policy": { "hosts": ["wide.test"] } } },"#
        + #" "sdk": { "pad$eu": { "policy": { "hosts": ["eu.test"] } } } } } }"#)

    let declared = st.blockFor("pad$eu")
    XCTAssertEqual("http://api", declared.text("base"))
    XCTAssertEqual(["eu.test"], strings(declared.get("policy").get("hosts")))

    // Never declared: an imperative instance still gets the api block.
    let adhoc = st.blockFor("pad$adhoc")
    XCTAssertEqual("http://api", adhoc.text("base"))
    XCTAssertEqual(["wide.test"], strings(adhoc.get("policy").get("hosts")))
  }
}
