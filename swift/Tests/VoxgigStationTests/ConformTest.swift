// RUN: make test   (or: swift test)
//
// The shared corpus, spec/station.json, through voxgig/omni. A failing
// check throws OmniError, which XCTest reports as a failure.

import Foundation
import Omni
import VoxgigStation
import XCTest

typealias OJson = Omni.Json
typealias SJson = VoxgigStation.Json

// The shared spec, at the repository root.
func specfile(_ name: String = "station.json") -> String {
  let here = URL(fileURLWithPath: #filePath)
  return here
    .deletingLastPathComponent()  // VoxgigStationTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // swift
    .deletingLastPathComponent()  // station
    .appendingPathComponent("spec/" + name).path
}

// Spec nulls arrive as omni's NULLMARK sentinel; restore them so the
// subjects see what the spec means.
func denull(_ val: OJson) -> OJson {
  if case .str(let text) = val, NULLMARK == text {
    return .null
  }
  if case .list(let items) = val {
    return .list(items.map(denull))
  }
  if case .map(let entries) = val {
    // omni's map is an insertion-ordered association list: rebuild it in
    // place so the spec's own key order survives the walk.
    return .map(entries.map { ($0.0, denull($0.1)) })
  }
  return val
}

// The omni value model as the station library's Json (absent -> null).
func stationJson(_ val: OJson) -> SJson {
  switch val {
  case .bool(let flag): return .bool(flag)
  case .num(let num): return .num(num)
  case .str(let text): return .str(text)
  case .list(let items): return .list(items.map(stationJson))
  case .map(let entries):
    var out: [String: SJson] = [:]
    for (key, entry) in entries {
      out[key] = stationJson(entry)
    }
    return .map(out)
  default: return .null
  }
}

// And back, for subject results.
func omniJson(_ val: SJson) -> OJson {
  switch val {
  case .null: return .null
  case .bool(let flag): return .bool(flag)
  case .num(let num): return .num(num)
  case .str(let text): return .str(text)
  case .list(let items): return .list(items.map(omniJson))
  case .map(let entries):
    // The library's map is an unordered Dictionary: sort by key so output
    // is stable from run to run, and a failure stays readable.
    return .map(entries.keys.sorted().map { ($0, omniJson(entries[$0]!)) })
  }
}

// absent, null and the spec's null sentinel all read as "not given".
func given(_ val: OJson) -> SJson? {
  let plain = denull(val)
  return plain.isnone ? nil : stationJson(plain)
}

let noWire = "no wire client yet: W5.8 attaches swift after its front door"
let pending: [(String, String)] = [
  ("degrade", noWire),
  ("envelope", noWire),
  ("redact", noWire),
]

// One driver per section this port RUNS. testSectionsCovered holds the
// table, with the pending pins, to exactly the corpus's sections.
func drivers() -> [(String, Subject)] {
  let secretname: Subject = { args in
    let slug = args[0].get("slug").asstr ?? ""
    let secretname = Descriptor.secretnameDefault(slug)
    return OJson.mapOf([
      ("envtoken", .str(Descriptor.envToken(slug))),
      ("secretname", .str(secretname)),
      ("envkey", .str(SecretBroker.envkey(secretname))),
    ])
  }

  let placeholder: Subject = { args in
    .str(SecretBroker.placeholderFor(args[0].asstr ?? ""))
  }

  let substitute: Subject = { args in
    var headers: [String: String] = [:]
    for (name, entry) in args[0].get("headers").asmap ?? [] {
      headers[name] = entry.asstr
    }
    let sent = SecretBroker.substitute(
      args[0].get("url").asstr ?? "", headers,
      args[0].get("placeholder").asstr ?? "", args[0].get("value").asstr ?? "")
    let pairs: [(String, OJson)] = sent.headers.keys.sorted().map {
      ($0, .str(sent.headers[$0] ?? ""))
    }
    return OJson.mapOf([("url", .str(sent.url)), ("headers", .map(pairs))])
  }

  let descriptor: Subject = { args in
    let (descriptor, _) = Descriptor.normalizeDescriptor(
      stationJson(denull(args[0].get("config"))),
      stationJson(denull(args[0].get("feature"))))
    return omniJson(descriptor)
  }

  let descriptorwarnings: Subject = { args in
    let (_, warnings) = Descriptor.normalizeDescriptor(
      stationJson(denull(args[0].get("config"))),
      stationJson(denull(args[0].get("feature"))))
    return .num(Double(warnings.count))
  }

  let canonical: Subject = { args in
    .str(Descriptor.canonicalSerialize(stationJson(denull(args[0]))))
  }

  // A string is the file's text, read as open() reads it.
  let config: Subject = { args in
    let raw: SJson
    if case .str(let text) = args[0] {
      raw = try Profile.parseConfig(text)
    } else {
      raw = stationJson(denull(args[0]))
    }
    return omniJson(try Shape.validateConfig(Shape.normalizeConfig(raw)))
  }

  // A `ref` asks for the options that named instance is constructed with.
  let instance: Subject = { args in
    let out = try Profile.resolveProfile(
      stationJson(denull(args[0].get("config"))),
      args[0].get("profile").asstr ?? "")
    guard let ref = args[0].get("ref").asstr else {
      return omniJson(out)
    }
    return omniJson(
      Profile.instanceOptions(
        Profile.blockOf(out, ref), stationJson(denull(args[0].get("opts")))))
  }

  let instanceref: Subject = { args in
    .str(
      try Station.instanceRef(
        args[0].get("api").asstr ?? "", stationJson(denull(args[0].get("opts")))))
  }

  // `check` selects the 8.5 checker, `merged` the resolver, anything
  // else the merge.
  let feature: Subject = { args in
    if let check = given(args[0].get("check")) {
      let faults = Feature.checkFeatures(
        check, .map(["features": stationJson(denull(args[0].get("features")))]))
      return .list(
        faults.map { fault in
          var one: [(String, OJson)] = [
            ("code", .str(fault.code)), ("feature", .str(fault.feature)),
          ]
          if let key = fault.key {
            one.append(("key", .str(key)))
          }
          return OJson.mapOf(one)
        })
    }
    if let merged = given(args[0].get("merged")) {
      let ordered = try Feature.resolveOrder(merged)
      try Feature.checkPin(ordered)
      return .list(Feature.featureNames(ordered).map { .str($0) })
    }
    let sources = Feature.featureSources(
      given(args[0].get("base")) ?? .null, given(args[0].get("overlay")) ?? .null,
      args[0].get("api").asstr ?? "", args[0].get("ref").asstr ?? "")
    return omniJson(Feature.mergeFeatures(sources))
  }

  let errors: Subject = { args in
    .bool(StationError.isKnownCode(args[0].asstr))
  }

  return [
    ("secretname", secretname),
    ("placeholder", placeholder),
    ("substitute", substitute),
    ("descriptor", descriptor),
    ("descriptorwarnings", descriptorwarnings),
    ("canonical", canonical),
    ("config", config),
    ("instance", instance),
    ("instanceref", instanceref),
    ("feature", feature),
    ("errors", errors),
  ]
}

final class ConformTest: XCTestCase {

  func testStationConformance() throws {
    let R = try makeRunner(specfile(), Provider()).runner("station")
    for (name, subject) in drivers() {
      let set = R.set(name)
      // A renamed section must not quietly match nothing.
      XCTAssertFalse(set.isnone, "corpus section missing: \(name)")
      do {
        try R.runset(set, subject)
      } catch {
        XCTFail("group \(name): \(error)")
      }
    }
  }

  func testSectionsCovered() throws {
    let text = try String(contentsOfFile: specfile(), encoding: .utf8)
    guard case .map(let sections) = try SJson.parse(text).get("primary").get("station") else {
      return XCTFail("station: spec has no primary.station")
    }
    let present = sections.keys.sorted()
    let covered = (drivers().map { $0.0 } + pending.map { $0.0 }).sorted()
    XCTAssertEqual(
      present, covered, "sections in spec/station.json vs sections run or pinned pending")
  }

  // The shape is mirrored into the library by `make sync-shape`, since a
  // package carries no spec/.
  func testShapeMirror() throws {
    let file = try String(contentsOfFile: specfile("config-shape.json"), encoding: .utf8)
    XCTAssertEqual(Shape.shapeText + "\n", file, "run `make sync-shape` in swift/")
  }
}
