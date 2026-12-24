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

// A section this port does not run, named with the reason.
let pending: [(String, String)] = []

func flag(_ val: OJson) -> Bool {
  if case .bool(let set) = val {
    return set
  }
  return false
}

func whole(_ val: OJson) -> Int {
  return Int(val.asnum ?? 0)
}

func texts(_ val: OJson) -> [String] {
  return (val.aslist ?? []).compactMap { $0.asstr }
}

func textMap(_ headers: [String: String]) -> OJson {
  return .map(headers.keys.sorted().map { ($0, .str(headers[$0]!)) })
}

func fromHex(_ text: String) throws -> [UInt8] {
  let digits = Array(text.utf8)
  guard 0 == digits.count % 2 else {
    throw OmniError("odd hex: \(text)")
  }
  return try stride(from: 0, to: digits.count, by: 2).map { at in
    guard let byte = UInt8(String(decoding: digits[at..<at + 2], as: UTF8.self), radix: 16) else {
      throw OmniError("not hex: \(text)")
    }
    return byte
  }
}

func decision(_ next: Attach.Decision) -> OJson {
  var out: [(String, OJson)] = []
  if let then = next.then {
    out.append(("then", .str(then)))
  }
  if let raise = next.raise {
    out.append(("raise", .str(raise)))
  }
  if next.warn {
    out.append(("warn", .bool(true)))
  }
  if next.detach {
    out.append(("detach", .bool(true)))
  }
  return OJson.mapOf(out)
}

// The wire's decisions (station-attach.md). One entry shape per decision,
// each named by its key.
func degrade(_ entry: OJson) -> OJson {
  if entry.has("open") {
    let open = entry.get("open")
    let opened = Attach.opening(
      open.get("proxy").asstr ?? "", open.get("env").asstr, flag(open.get("token")))
    var out: [(String, OJson)] = [("link", .str(opened.link))]
    if let url = opened.url {
      out.append(("url", .str(url)))
    }
    if let cause = opened.cause {
      out.append(("cause", .str(cause)))
    }
    return OJson.mapOf(out)
  }
  if entry.has("probe") {
    let probe = entry.get("probe")
    let call = Attach.probeRequest(probe.get("token").asstr ?? "", probe.get("nonce").asstr ?? "")
    return OJson.mapOf([
      ("method", .str(call.method)), ("path", .str(call.path)), ("headers", textMap(call.headers)),
    ])
  }
  if entry.has("handshake") {
    let shake = entry.get("handshake")
    let got = shake.get("health")
    let health =
      got.isnone
      ? nil
      : Attach.Health(
        status: whole(got.get("status")), proof: got.get("proof").asstr, body: got.get("body").asstr)
    let judged = Attach.verdict(
      shake.get("token").asstr ?? "", shake.get("nonce").asstr ?? "", health)
    var out: [(String, OJson)] = [("link", .str(judged.link))]
    if let cause = judged.cause {
      out.append(("cause", .str(cause)))
    }
    return OJson.mapOf(out)
  }
  if entry.has("route") {
    let route = entry.get("route")
    return decision(
      Attach.route(
        route.get("proxy").asstr ?? "", route.get("link").asstr ?? "",
        route.get("rung").asstr ?? "", flag(route.get("live"))))
  }
  if entry.has("aside") {
    let aside = entry.get("aside")
    return decision(Attach.aside(aside.get("proxy").asstr ?? "", aside.get("rung").asstr ?? ""))
  }
  if entry.has("after") {
    let after = entry.get("after")
    let outcome: Attach.Outcome =
      after.has("lost")
      ? .lost(delivered: flag(after.get("lost").get("delivered")))
      : .refused(after.get("refused").asstr ?? "")
    return decision(
      Attach.after(
        after.get("proxy").asstr ?? "", after.get("rung").asstr ?? "",
        whole(after.get("attempt")), outcome))
  }
  if entry.has("reprobe") {
    let reprobe = entry.get("reprobe")
    return .bool(Attach.reprobes(reprobe.get("proxy").asstr ?? "", flag(reprobe.get("ever"))))
  }
  var waits: [OJson] = []
  var wait = Attach.backoffMin
  while waits.count < whole(entry.get("backoff")) {
    waits.append(.num(Double(wait)))
    wait = Attach.nextBackoff(wait)
  }
  return .list(waits)
}

// A request as the SDK hands it over, or the proxy's answer as raw header
// pairs. A body of bytes is spelled in hex.
func envelope(_ entry: OJson) throws -> OJson {
  if entry.has("answer") {
    let answer = entry.get("answer")
    let flat = (answer.get("headers").aslist ?? []).flatMap(texts)
    switch Attach.answerOf(flat, answer.get("body").asstr) {
    case .response(let status, let headers, let empty):
      return OJson.mapOf([
        (
          "response",
          OJson.mapOf([
            ("status", .num(Double(status))),
            ("headers", .list(headers.map { .list([.str($0.0), .str($0.1)]) })),
            ("empty", .bool(empty)),
          ])
        )
      ])
    case .refused(let code, let message):
      return OJson.mapOf([("refused", .str(code)), ("message", .str(message))])
    case .lost:
      return OJson.mapOf([("lost", OJson.mapOf([("delivered", .bool(true))]))])
    }
  }
  let request = entry.get("request")
  let raw = request.get("body")
  let body: Attach.Body
  if let coded = raw.get("hex").asstr {
    body = .bytes(try fromHex(coded))
  } else if let text = raw.asstr {
    body = .text(text)
  } else {
    body = raw.isnone ? .empty : .other
  }
  var headers: [String: SJson] = [:]
  for (name, value) in request.get("headers").asmap ?? [] {
    headers[name] = stationJson(value)
  }
  guard
    let sent = Attach.envelopeOf(
      request.get("url").asstr ?? "", request.get("method").asstr, headers, body,
      stationJson(request.get("carries")))
  else {
    return OJson.mapOf([("gap", .str("body"))])
  }
  let forward = Attach.forwardHeaders(
    request.get("session").asstr ?? "", request.get("instance").asstr ?? "",
    request.get("corr").asstr, request.get("grant").asstr, texts(request.get("redact")),
    request.get("credential").asstr)
  return OJson.mapOf([
    ("headers", textMap(Attach.wireHeaders(request.get("token").asstr ?? "", "/v1/forward", forward))),
    ("envelope", omniJson(sent)),
  ])
}

func redact(_ entry: OJson) -> OJson {
  var headers: [String: String] = [:]
  for (name, value) in entry.get("headers").asmap ?? [] {
    headers[name] = value.asstr
  }
  let put = Attach.placed(
    entry.get("rung").asstr ?? "", entry.get("url").asstr ?? "", headers,
    entry.get("placeholder").asstr ?? "", entry.get("value").asstr ?? "",
    stationJson(entry.get("carries")))
  if let gap = put.gap {
    return OJson.mapOf([("gap", .str(gap))])
  }
  var out: [(String, OJson)] = [
    ("headers", textMap(put.headers)), ("redact", .list(put.redact.map { .str($0) })),
  ]
  if let credential = put.credential {
    out.append(("credential", .str(credential)))
  }
  return OJson.mapOf(out)
}

// One instance of a fake SDK, solo: one request through its transport, or one
// operation through its hooks, as the generated feature calls them. The events
// of that kind, less clock and corr.
func eventsOf(_ entry: OJson) throws -> OJson {
  let st = try memStation()
  defer { st.close() }
  let plugin = entry.get("plugin").asstr ?? ""
  guard
    let binding = try st.featureBinding(
      NSObject(), ["station"], sdkConfig(plugin, plugin), .map([:]), .map([:]))
  else {
    return .list([])
  }

  let http = entry.get("http")
  let kind = http.isnone ? "op" : "http"
  if "http" == kind {
    _ = try binding.transport(
      nil, false, http.get("url").asstr ?? "", http.get("method").asstr ?? "", [:],
      { _, _, _ in true }, { _ in (200, 0) })
  } else {
    let op = entry.get("op")
    let entity = op.get("entity").asstr ?? ""
    let name = op.get("name").asstr ?? ""
    if case .list(let stages) = op.get("stages") {
      for stage in stages {
        let hook = (stage.asstr ?? "").split(separator: ":").map(String.init)
        if "PrePoint" == hook[0] {
          binding.opStart("op")
        } else {
          binding.opDone("op", entity, name, "PreDone" == hook[0] ? hook[1] : "unexpected")
        }
      }
    }
  }

  var shown: [OJson] = []
  for ev in st.events() where kind == ev.get("kind").asStr {
    let body = ev.get(kind)
    let keys = "http" == kind ? ["method", "host", "path", "status"] : ["entity", "op", "outcome"]
    shown.append(
      OJson.mapOf([
        ("kind", .str(kind)),
        ("plugin", omniJson(ev.get("plugin"))),
        ("api", omniJson(ev.get("api"))),
        (kind, OJson.mapOf(keys.map { ($0, omniJson(body.get($0))) })),
      ]))
  }
  return .list(shown)
}

// One request through a fake SDK's transport, its credentials held by
// position, which construction took out: what the inner transport is
// handed, and what the SDK's own fetchdef and options hold after it.
func injectOf(_ entry: OJson) throws -> OJson {
  let st = try memStation()
  defer { st.close() }
  let plugin = entry.get("plugin").asstr ?? ""
  var main = stationJson(entry.get("config")).asMap ?? [:]
  main["main"] = .map([
    "name": .str(plugin), "slug": .str(plugin), "version": .str("1.0.0"), "target": .str("swift"),
  ])
  main["entity"] = .map([:])
  let config: SJson = .map(main)

  let (descriptor, _) = Descriptor.normalizeDescriptor(config, .null)
  let ids = Construct.ids(descriptor.get("auth"))
  var held: [String: Any?] = [:]
  for (i, value) in (entry.get("held").aslist ?? []).enumerated() where i < ids.count {
    held.updateValue(value.asstr, forKey: ids[i])
  }
  let made = constructed(st.options(held))
  let options = stationJson(entry.get("options"))
  guard
    let binding = try st.featureBinding(
      NSObject(), ["station"], config, options, made.entry, made.handle)
  else {
    return .null
  }

  let fetchdef = entry.get("fetchdef")
  let defurl = fetchdef.get("url").asstr ?? ""
  let fullurl = entry.get("url").asstr ?? ""
  var headers: [String: String] = [:]
  if case .map(let hm) = stationJson(fetchdef.get("headers")) {
    for (k, v) in hm {
      headers[k] = v.asStr
    }
  }

  var sent: SJson = .null
  _ = try binding.transport(
    nil, "live" == entry.get("mode").asstr, fullurl, fetchdef.get("method").asstr ?? "GET",
    headers, defurl: defurl,
    { place, injected, _ in
      sent = .map([
        "url": .str(place(fullurl)),
        "defurl": .str(place(defurl)),
        "headers": .map((injected ?? headers).mapValues { SJson.str($0) }),
      ])
      return true
    }, { _ in (200, 0) })
  return omniJson(
    .map([
      "sent": sent,
      "kept": .map([
        "headers": .map(headers.mapValues { SJson.str($0) }),
        "options": options,
        "url": .str(defurl),
      ]),
    ]))
}

// A fake SDK whose features init in the order given, each wrapping the
// transport the one before it left, then each request as one operation, as
// the generated feature calls them: what reached the wire, and the http and
// op events station saw.
func orderOf(_ entry: OJson) throws -> OJson {
  let st = try memStation()
  defer { st.close() }
  let plugin = entry.get("plugin").asstr ?? ""
  let names = (entry.get("features").aslist ?? []).map { $0.asstr ?? "" }
  let config: SJson = .map([
    "main": .map([
      "name": .str(plugin), "slug": .str(plugin), "version": .str("1.0.0"),
      "target": .str("swift"),
    ]),
    "options": .map(["server": .map([:])]),
    "entity": .map([:]),
  ])
  guard let binding = try st.featureBinding(NSObject(), names, config, .map([:]), .map([:])) else {
    return .null
  }

  let statuses = (entry.get("statuses").aslist ?? []).map { Int64($0.asnum ?? 200) }
  let live = !names.contains("test")
  var sent = 0
  var transport: (String) throws -> Int64 = { _ in
    let status: Int64 = sent < statuses.count ? statuses[sent] : 200
    sent += 1
    return status
  }
  for name in names {
    let inner = transport
    switch name {
    case "test":
      transport = { _ in 200 }
    case "station":
      transport = { url in
        try binding.transport("op", live, url, "GET", [:], { _, _, _ in try inner(url) }, { ($0, 0) })
      }
    case "retry":
      transport = { url in
        var status = try inner(url)
        var again = 0
        while again < 2 && 503 == status {
          status = try inner(url)
          again += 1
        }
        return status
      }
    case "cache":
      var memo: [String: Int64] = [:]
      transport = { url in
        if let hit = memo[url] {
          return hit
        }
        let status = try inner(url)
        memo[url] = status
        return status
      }
    default:
      break
    }
  }

  let requests = Int(entry.get("requests").asnum ?? 0)
  for _ in 0..<requests {
    binding.opStart("op")
    let status = try transport("https://api.example.com/v1/notes")
    binding.opDone("op", "note", "list", 400 > status ? "ok" : "err")
  }

  var events: [OJson] = []
  for ev in st.events() {
    let kind = ev.get("kind").asStr ?? ""
    if "http" == kind {
      events.append(OJson.mapOf([("kind", .str(kind)), ("status", omniJson(ev.get("http").get("status")))]))
    } else if "op" == kind {
      events.append(OJson.mapOf([("kind", .str(kind)), ("outcome", omniJson(ev.get("op").get("outcome")))]))
    }
  }
  return OJson.mapOf([("sent", .num(Double(sent))), ("events", .list(events))])
}

// Held values over a text, or one request through a fake SDK's transport
// with its credential resident or kept in its own options, the plan applied
// as the generated adapter applies it, its failure quoting a header where
// one is named: the failure as the SDK sees it, and the http and error
// events station recorded.
func scrubOf(_ entry: OJson) throws -> OJson {
  let st = try memStation()
  defer { st.close() }
  if let text = entry.get("text").asstr {
    for (i, value) in (entry.get("held").aslist ?? []).enumerated() {
      _ = try bindResident(st, "held\(i)", value.asstr ?? "")
    }
    return .str(st.redact(text))
  }

  let plugin = entry.get("plugin").asstr ?? ""
  let bound =
    nil == entry.get("apikey").asstr
    ? try bindOwn(st, plugin, entry.get("config"), entry.get("options"))
    : try bindResident(st, plugin, entry.get("apikey").asstr ?? "")
  guard let binding = bound else {
    return .null
  }
  let fetchdef = entry.get("fetchdef")
  let defurl = fetchdef.get("url").asstr ?? ""
  let fullurl = entry.get("url").asstr ?? ""
  var headers: [String: String] = [:]
  if case .map(let hm) = stationJson(fetchdef.get("headers")) {
    for (k, v) in hm {
      headers[k] = v.asStr
    }
  }
  let answer = entry.get("answer")
  let send: Binding.Send<(Int64, Int64)> = { place, injected, _ in
    let sendurl = place(fullurl)
    let senddef = place(defurl)
    if case .bool(true) = answer.get("fail") {
      let quoted = answer.get("quote").asstr.map { " \($0): \((injected ?? headers)[$0] ?? "")" }
      throw WireError(description: "failed: GET \(sendurl) (\(senddef))" + (quoted ?? ""))
    }
    let body = answer.get("body").asstr ?? ""
    return (Int64(answer.get("status").asnum ?? 0), Int64(body.utf8.count))
  }

  var shown: [(String, OJson)] = []
  do {
    _ = try binding.transport(nil, true, fullurl, "GET", headers, defurl: defurl, send) {
      ($0.0, $0.1)
    }
  } catch {
    shown.append(("err", .str("\(error)")))
  }

  let every = eventText(st)
  var events: [OJson] = []
  for ev in st.events() {
    let kind = ev.get("kind").asStr ?? ""
    if "http" == kind {
      events.append(OJson.mapOf([("kind", .str(kind)), ("status", omniJson(ev.get("http").get("status")))]))
    } else if "error" == kind {
      events.append(OJson.mapOf([("kind", .str(kind)), ("message", omniJson(ev.get("err").get("message")))]))
    }
  }
  shown.append(("events", .list(events)))
  shown.append(("clean", .bool(every == st.redact(every))))
  return OJson.mapOf(shown)
}

// One request through a fake SDK's transport with no proxy to reach:
// refused, with its error event, or sent, with its http event.
func soloOf(_ entry: OJson) throws -> OJson {
  let plugin = entry.get("plugin").asstr ?? ""
  var sdk: [String: SJson] = [:]
  if case .map = entry.get("block") {
    sdk[plugin] = stationJson(entry.get("block"))
  }
  let st = try Station(
    .map([
      "proxy": .str(entry.get("proxy").asstr ?? ""),
      "config": .map([
        "station": .num(1), "profiles": .map(["default": .map(["sdk": .map(sdk)])]),
      ]),
    ]))
  defer { st.close() }
  var options: [String: SJson] = ["server": .map([:])]
  if case .bool(true) = entry.get("auth") {
    options["auth"] = .map(["prefix": .str("Bearer")])
  }
  let config: SJson = .map([
    "main": .map([
      "name": .str(plugin), "slug": .str(plugin), "version": .str("1.0.0"), "target": .str("swift"),
    ]),
    "options": .map(options),
    "entity": .map([:]),
  ])
  guard let binding = try st.featureBinding(NSObject(), ["station"], config, .map([:]), .map([:]))
  else {
    return .null
  }

  var sent = 0
  let send: Binding.Send<(Int64, Int64)> = { _, _, _ in
    sent += 1
    return (200, 0)
  }
  var shown: [(String, OJson)] = []
  do {
    _ = try binding.transport(
      nil, "live" == entry.get("mode").asstr, entry.get("url").asstr ?? "", "GET", [:],
      op: opRef(entry.get("op")), send
    ) { ($0.0, $0.1) }
  } catch {
    shown.append(("err", .str("\(error)")))
  }

  var events: [OJson] = []
  for ev in st.events() {
    let kind = ev.get("kind").asStr ?? ""
    if "http" == kind {
      events.append(OJson.mapOf([("kind", .str(kind)), ("status", omniJson(ev.get("http").get("status")))]))
    } else if "error" == kind {
      events.append(
        OJson.mapOf([
          ("kind", .str(kind)), ("code", omniJson(ev.get("err").get("code"))),
          ("message", omniJson(ev.get("err").get("message"))),
        ]))
    }
  }
  shown.append(("sent", .num(Double(sent))))
  shown.append(("events", .list(events)))
  return OJson.mapOf(shown)
}

// One instance of a fake SDK, live with auth, constructed through st with a
// resident credential, which the binding hoists.
func bindResident(_ st: Station, _ name: String, _ apikey: String) throws -> Binding? {
  let config: SJson = .map([
    "main": .map([
      "name": .str(name), "slug": .str(name), "version": .str("1.0.0"), "target": .str("swift"),
    ]),
    "options": .map(["server": .map([:]), "auth": .map(["prefix": .str("Bearer")])]),
    "entity": .map([:]),
  ])
  let made = constructed(st.options(["apikey": apikey]))
  return try st.featureBinding(
    NSObject(), ["station"], config, .map(["feature": .map(["station": made.entry])]), made.entry,
    made.handle)
}

// One instance of a fake SDK constructed without station: its config's
// options, needs and schemes as given, else auth with the prefix Bearer,
// and the credential its own options keep.
func bindOwn(_ st: Station, _ name: String, _ given: OJson, _ options: OJson) throws -> Binding? {
  var config: [String: SJson] = [
    "options": .map(["server": .map([:]), "auth": .map(["prefix": .str("Bearer")])])
  ]
  config.merge(stationJson(given).asMap ?? [:]) { _, mine in mine }
  config["main"] = .map([
    "name": .str(name), "slug": .str(name), "version": .str("1.0.0"), "target": .str("swift"),
  ])
  config["entity"] = .map([:])
  return try st.featureBinding(
    NSObject(), ["station"], .map(config), stationJson(options), .map(["active": .bool(true)]))
}

// The operation a case names: an entity operation, or raw access.
func opRef(_ op: OJson) -> OpRef? {
  guard case .map = op else {
    return nil
  }
  return OpRef(
    entity: op.get("entity").asstr, name: op.get("name").asstr ?? "",
    action: op.get("action").asstr)
}

// One driver per section this port RUNS. testSectionsCovered holds the
// table, with the pending pins, to exactly the corpus's sections.
func drivers() -> [(String, Subject)] {
  let secretname: Subject = { args in
    let slug = args[0].get("slug").asstr ?? ""
    let secretname = try Descriptor.secretnameOf(
      slug, whole(args[0].get("index")), given(args[0].get("secret")) ?? .null,
      given(args[0].get("option")) ?? .null)
    return OJson.mapOf([
      ("envtoken", .str(Descriptor.envToken(slug))),
      ("secretname", .str(secretname)),
      ("envkey", .str(try SecretBroker.envkey(secretname))),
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

  let construct: Subject = { args in
    let spec = stationJson(denull(args[0]))
    return omniJson(
      Construct.construct(spec, SecretBroker.placeholderFor(spec.get("plugin").asStr ?? "")))
  }

  let fill: Subject = { args in
    let spec = stationJson(denull(args[0]))
    let at = spec.get("place")
    let place =
      at.isMap
      ? Place(
        at.get("in").asStr ?? "", at.get("name").asStr ?? "", at.get("prefix").asStr ?? "")
      : nil
    var headers: [String: String] = [:]
    for (name, entry) in spec.get("headers").asMap ?? [:] {
      headers[name] = entry.asStr
    }
    let out = SecretBroker.fill(
      place, spec.get("placeholder").asStr ?? "", spec.get("url").asStr ?? "",
      spec.get("defurl").asStr, headers)
    var shown: [(String, OJson)] = [("headers", textMap(out.headers)), ("url", .str(out.url))]
    if let defurl = out.defurl {
      shown.insert(("defurl", .str(defurl)), at: 0)
    }
    return OJson.mapOf(shown)
  }

  let allow: Subject = { args in
    .str(
      Allow.check(
        stationJson(denull(args[0].get("allow"))), opRef(args[0].get("op")),
        args[0].get("method").asstr))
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
          if case .bool(true) = args[0].get("message") {
            one.append(("message", .str(fault.message)))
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
    ("construct", construct),
    ("fill", fill),
    ("allow", allow),
    ("descriptor", descriptor),
    ("descriptorwarnings", descriptorwarnings),
    ("canonical", canonical),
    ("config", config),
    ("instance", instance),
    ("instanceref", instanceref),
    ("feature", feature),
    ("errors", errors),
    ("event", { args in try eventsOf(denull(args[0])) }),
    ("inject", { args in try injectOf(denull(args[0])) }),
    ("order", { args in try orderOf(denull(args[0])) }),
    ("scrub", { args in try scrubOf(denull(args[0])) }),
    ("solo", { args in try soloOf(denull(args[0])) }),
    ("degrade", { args in degrade(denull(args[0])) }),
    ("envelope", { args in try envelope(denull(args[0])) }),
    ("redact", { args in redact(args[0]) }),
  ]
}

final class ConformTest: XCTestCase {

  override class func setUp() {
    super.setUp()
    isolateHome()
  }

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
