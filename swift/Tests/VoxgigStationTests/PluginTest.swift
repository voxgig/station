// RUN: make test   (or: swift test)
//
// W8.4: the ref grammar, the feature order and the option ladder are
// voxgig/plugin's. These hold station's side of each call.

import Foundation
import XCTest

@testable import VoxgigStation

private func orderOf(_ text: String, _ declared: [String]) throws -> String {
  let rows = try Feature.resolveOrder(try SJson.parse(text), declared)
  return Feature.featureNames(rows).joined(separator: ",")
}

// The station error a call refuses with, if it is one.
private func refusal(_ call: () throws -> Void) -> StationError? {
  do {
    try call()
  } catch {
    return error as? StationError
  }
  return nil
}

private func banded(_ band: Double) -> SJson {
  return .map(["order": .map(["band": .num(band)])])
}

private func bandText(_ band: Double) -> String {
  return (0 == band && .minus == band.sign ? "-" : "") + Descriptor.canonicalSerialize(.num(band))
}

private func bandsOf(_ merged: [String: SJson], _ declared: [String]) throws -> String {
  return try Feature.resolveOrder(.map(merged), declared)
    .map { $0.name + ":" + bandText($0.band) }.joined(separator: " ")
}

private func serial(_ val: SJson) -> String {
  return Descriptor.canonicalSerialize(val)
}

// A shape node that takes a map: `$MAP`, a map of its own, or a `$NOF`
// with such an alternative.
private func mapish(_ node: SJson) -> Bool {
  switch node {
  case .str(let text):
    return "`$MAP`" == text
  case .map:
    return true
  case .list(let items):
    return 2 < items.count && "`$NOF`" == items[0].asStr && items[2...].contains(where: mapish)
  default:
    return false
  }
}

// The map-valued keys of a block under `api` or `sdk`, in the grammar.
private func mapKeys(_ level: String) throws -> [String] {
  let text = try String(contentsOfFile: specfile("config-shape.json"), encoding: .utf8)
  let block = try SJson.parse(text)
    .get("profiles").get("`$CHILD`").get(level).get("`$CHILD`")
  return (block.asMap ?? [:]).filter { mapish($0.value) }.keys.sorted()
}

final class PluginTest: XCTestCase {

  func testANameOutsideTheRefGrammarOrdersLikeAnyOther() throws {
    XCTAssertEqual(
      try orderOf(
        #"""
        { "two words": { "order": { "after": "Cache!" } }, "Cache!": {},
          "retry": { "order": { "before": "two words" } } }
        """#, ["two words", "Cache!", "retry"]),
      "Cache!,retry,two words")

    // A constraint names a feature, and plugin would match a ref's name
    // part too.
    XCTAssertEqual(
      try orderOf(
        #"{ "cache$eu": {}, "log": { "order": { "before": "cache" } }, "cache": {} }"#,
        ["cache$eu", "log", "cache"]),
      "cache$eu,log,cache")

    // `f1` is no feature here, and is the ref the second one goes under.
    XCTAssertEqual(
      try orderOf(
        #"""
        { "first": { "order": { "after": "f1" } }, "second": {},
          "f1": { "active": false } }
        """#, ["first", "second", "f1"]),
      "first,second")

    // Declared `z!` first, and named in station's order all the same.
    let cycle = refusal {
      _ = try orderOf(
        #"""
        { "z!": { "order": { "after": "x y" } }, "x y": { "order": { "after": "z!" } },
          "free": {} }
        """#, ["z!", "x y", "free"])
    }
    XCTAssertEqual(cycle?.code, "station_feature_order")
    XCTAssertEqual(
      cycle?.message,
      "station_feature_order: feature ordering constraints form a cycle among [x y, z!]")
  }

  func testABandOrdersByItsValueAndKeepsIt() throws {
    let rows = try bandsOf(
      [
        "far": banded(1e12), "test": .map([:]), "station": .map([:]), "whole": banded(7),
        "retry": banded(0.5), "late": banded(0.1 + 0.2), "soon": banded(0.3),
        "cache": banded(-3), "log": .map([:]), "flat": banded(0.0), "minus": banded(-0.0),
        "trace": .map([:]),
      ],
      [
        "far", "test", "station", "whole", "retry", "late", "soon", "cache", "log", "flat",
        "minus", "trace",
      ])
    XCTAssertEqual(
      rows,
      "cache:-3 log:0 flat:0 minus:-0 trace:0 soon:0.3 late:0.30000000000000004 "
        + "retry:0.5 whole:7 station:100 test:200 far:1000000000000")
  }

  // An older plugin's Swift port turns a whole band into an `Int`, which
  // stops the process past an `Int`'s range. A rank is never past it.
  func testABandPastAnIntegersRangeOrdersAndKeepsIt() throws {
    let rows = try Feature.resolveOrder(
      .map([
        "huge": banded(1e300), "mid": .map([:]), "tiny": banded(-1e300), "edge": banded(1e19),
      ]), ["huge", "edge", "mid", "tiny"])
    XCTAssertEqual(rows.map { $0.name }, ["tiny", "mid", "edge", "huge"])
    XCTAssertEqual(rows.map { $0.band }, [-1e300, 0, 1e19, 1e300])
  }

  func testAFeatureFreedLateTakesItsDeclaredPlace() throws {
    // `first` waits for `early`, then goes ahead of `second`, declared
    // after it.
    XCTAssertEqual(
      try orderOf(
        #"""
        { "first": { "order": { "after": "early" } }, "second": {},
          "early": { "order": { "band": -1 } } }
        """#, ["first", "second", "early"]),
      "early,first,second")

    // Past nine features a position is two digits long.
    let names = (0..<12).map { "n\($0)" }
    var twelve: [String: SJson] = [:]
    for name in names {
      twelve[name] = .map([:])
    }
    XCTAssertEqual(
      Feature.featureNames(try Feature.resolveOrder(.map(twelve), names)), names)
  }

  func testABlocksValuesComeBackAsTheyWereGiven() throws {
    let given: SJson = .map([
      "zeta": .num(1e300),
      "alpha": .list([.map(["half": .num(1.5), "none": .null]), .list([]), .str("x")]),
      "nested": .map([
        "m": .map(["z": .bool(true), "a": .bool(false)]), "third": .num(0.1 + 0.2),
      ]),
      "none": .null,
      "text": .str(""),
      "minus": .num(-0.0),
      "edge": .num(1e19),
      "mark": .str("e\u{301}"),
    ])
    let config: SJson = .map([
      "station": .num(1),
      "profiles": .map([
        "default": .map([
          "api": .map([
            "pad": .map([
              "base": .str("http://base"),
              "options": .map(["kept": .str("base"), "zeta": .num(1)]),
            ])
          ])
        ]),
        "live": .map(["sdk": .map(["pad": .map(["options": given])])]),
      ]),
    ])

    let profile = try Profile.resolveProfile(config, "live")
    let block = profile.get("sdk").get("pad")
    let options = block.get("options")

    // The overlay's options take the place of the base's, whole.
    XCTAssertEqual(serial(options), serial(given))
    XCTAssertEqual(options.get("minus").asNum?.sign, .minus)
    XCTAssertEqual(block.get("base").asStr, "http://base")

    // The api level is a report of its own, and holds no instance's block.
    XCTAssertEqual(
      serial(profile.get("api").get("pad")),
      #"{"base":"http://base","options":{"kept":"base","zeta":1}}"#)
  }

  func testAProfileResolvedWithoutValidationRefusesAKeyNoRefCanBe() throws {
    for (kind, key) in [("sdk", "bad key"), ("api", "a b")] {
      let config: SJson = .map([
        "station": .num(1),
        "profiles": .map(["default": .map([kind: .map([key: .map([:])])])]),
      ])
      let err = refusal { _ = try Profile.resolveProfile(config, "default") }
      XCTAssertEqual(err?.code, "station_instance_api")
      let want = "station_instance_api: profile \"default\" \(kind) \"\(key)\""
      XCTAssertTrue(err?.message.hasPrefix(want) ?? false, err?.message ?? "no refusal")
    }

    // Both faults, in one refusal.
    let both = refusal {
      _ = try Profile.resolveProfile(
        try SJson.parse(
          #"""
          { "station": 1, "profiles": {
            "default": { "sdk": { "bad key": {} } }, "live": { "api": { "a b": {} } } } }
          """#), "default")
    }
    let faults = both?.message ?? ""
    XCTAssertTrue(faults.contains("sdk \"bad key\""), faults)
    XCTAssertTrue(faults.contains("; profile \"live\" api \"a b\""), faults)
  }

  func testALadderRefusalIsStationsOwn() throws {
    let empty = Profile.ladderDoc("", .null, .null, .null, .null)
    let err = refusal { _ = try Profile.ladder("bad ref", "", empty) }
    XCTAssertEqual(err?.code, "station_instance_api")
    XCTAssertTrue(
      err?.message.hasPrefix("station_instance_api: plugin/plugin_bad_name: ") ?? false,
      err?.message ?? "no refusal")
  }

  func testEveryMapValuedBlockKeyReplacesAndOnlyThose() throws {
    // plugin merges a map deeply unless the shape says otherwise, so a
    // map-valued key missing here would widen an overlay silently.
    let replaces = Profile.BLOCK_REPLACES.sorted()
    for level in ["api", "sdk"] {
      let keys = try mapKeys(level)
      XCTAssertFalse(keys.isEmpty, level)
      XCTAssertEqual(replaces, keys, level)
    }

    for key in try mapKeys("sdk") {
      let config = try SJson.parse(
        #"{ "station": 1, "profiles": { "default": { "api": { "pad": { ""# + key
          + #"": { "a": 1, "b": { "c": 2 } } } }, "sdk": { "pad": {} } }, "#
          + #""live": { "api": { "pad": { ""# + key + #"": { "b": { "d": 3 } } } } } } }"#)
      let profile = try Profile.resolveProfile(config, "live")
      XCTAssertEqual(serial(profile.get("sdk").get("pad").get(key)), #"{"b":{"d":3}}"#, key)
      XCTAssertEqual(serial(profile.get("api").get("pad").get(key)), #"{"b":{"d":3}}"#, key)
    }
  }

  func testABlockThatIsNoMapIsSkipped() throws {
    let profile = try Profile.resolveProfile(
      try SJson.parse(
        #"""
        { "station": 1, "profiles": {
          "default": { "api": { "pad": 5, "pod": { "base": "http://pod" } },
                       "sdk": { "pad": "text", "pod": [1] } },
          "live": { "api": { "pod": true }, "sdk": { "pod": null } } } }
        """#), "live")
    XCTAssertEqual(serial(profile.get("api")), #"{"pad":{},"pod":{"base":"http://pod"}}"#)
    XCTAssertEqual(
      serial(profile.get("sdk")),
      #"{"pad":{"active":true,"feature":{}},"#
        + #""pod":{"active":true,"base":"http://pod","feature":{}}}"#)
  }

  func testTheSelectedProfileOverlaysTheBaseAndNoOtherDoes() throws {
    let config = try SJson.parse(
      #"""
      { "station": 1, "profiles": {
        "default": { "api": { "pad": { "base": "http://api", "secret": "pad.base" } },
                     "sdk": { "pad$eu": { "base": "http://eu" } } },
        "live": { "api": { "pad": { "base": "http://live" } },
                  "sdk": { "pad$eu": { "secret": "pad.live" } } },
        "other": { "api": { "pad": { "base": "http://other" } },
                   "sdk": { "pad$eu": { "base": "http://other-eu" } } } } }
      """#)

    // base.api + base.sdk + overlay.api + overlay.sdk, lowest first: the
    // overlay's api block outranks the base's sdk block.
    let live = try Profile.resolveProfile(config, "live")
    XCTAssertEqual(
      serial(live.get("sdk").get("pad$eu")),
      #"{"active":true,"base":"http://live","feature":{},"secret":"pad.live"}"#)
    XCTAssertEqual(
      serial(live.get("api").get("pad")), #"{"base":"http://live","secret":"pad.base"}"#)

    let base = try Profile.resolveProfile(config, "default")
    XCTAssertEqual(
      serial(base.get("sdk").get("pad$eu")),
      #"{"active":true,"base":"http://eu","feature":{},"secret":"pad.base"}"#)
    XCTAssertEqual(
      serial(base.get("api").get("pad")), #"{"base":"http://api","secret":"pad.base"}"#)
  }

  func testANameReachesTheGrammarWhole() throws {
    XCTAssertFalse(Station.checkInstanceName("a\u{0}b"))
    XCTAssertFalse(Station.checkInstanceTag("1\u{0}"))
    XCTAssertFalse(Station.checkInstanceName(nil))
    XCTAssertFalse(Station.checkInstanceTag(nil))
    XCTAssertFalse(Station.checkInstanceName(""))
    XCTAssertTrue(Station.checkInstanceTag(""))
    XCTAssertTrue(Station.checkInstanceName(String(repeating: "a", count: 1024)))
    XCTAssertFalse(Station.checkInstanceName(String(repeating: "a", count: 1025)))
    XCTAssertTrue(Station.checkInstanceTag(String(repeating: "0", count: 1024)))
    XCTAssertFalse(Station.checkInstanceTag(String(repeating: "0", count: 1025)))

    // A letter is an ASCII letter. The Kelvin sign equals `K` as a Swift
    // string, and is no letter here.
    XCTAssertEqual("\u{212A}", "K")
    for name in ["caf\u{E9}", "cafe\u{301}", "\u{212A}", "\u{FF41}"] {
      XCTAssertFalse(Station.checkInstanceName(name), name)
      XCTAssertFalse(Station.checkInstanceTag(name), name)
    }
  }
}
