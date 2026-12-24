// Binds this SDK to a voxgig/station control surface: registration,
// wire-truth http events, the allowlist, and placeholder credential
// injection. Thin by design - all logic it calls lives in the
// VoxgigStation library (station design 2): this file only translates the
// generated SDK's concrete types (Value, VMap, Context, FetcherFunc) into
// the library's constructPlan / featureBinding / Binding seams - never
// restate a binding rule here. The one physical duty the type boundary
// leaves on this side is the copy-on-inject clone (station design 5.3):
// the fetchdef is deep-cloned BEFORE the header set and urls the library
// hands back are applied, so the object graph reachable from
// ctx/spec/ctrl.explain keeps only the placeholder, ever (fetchdef.headers
// IS spec.headers by reference - Make.swift).
//
// An SDK reads its options once, at construction (station design 3.6), so
// nothing here writes into them: stationOptions() below takes the
// credential options out and puts the placeholder in before the SDK is
// built, and plants the handle that carries what it took as a native value.
// With no handle the adapter binds to the ambient Station.current(), and
// with no station open at all the feature is an inert no-op (station
// design 3.1). Misbinding - wrong wrap position, one client bound twice -
// fails loudly at construction (the library throws the catalog code;
// construction-time misconfiguration is fatal, the generated SDKs' idiom).

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import VoxgigStation

public final class StationFeature: BaseFeature {
  private var binding: VoxgigStation.Binding?

  public override init() {
    super.init()
    version = "0.0.1"
    name = "station"
    active = true
  }

  public override func initFeature(_ ctx: Context, _ options: VMap) {
    active = foptBool(options, "active", false)
    if !active {
      return
    }

    let handle = gp(options, "station").asNative
    guard
      let st = Station.from(handle),
      let client = ctx.client,
      let utility = ctx.utility
    else {
      return
    }

    // The client's feature list by name, in add order (= init order) -
    // the wrap-position guard's input (station design 3.3).
    let names = client.features.map { $0.getName() }

    let made: VoxgigStation.Binding?
    do {
      made = try st.featureBinding(
        client,
        names,
        stationValueJson(.map(ctx.config ?? VMap())),
        stationValueJson(.map(ctx.options ?? VMap())),
        stationValueJson(.map(options)),
        handle)
    } catch {
      fatalError(String(describing: error))
    }

    // Same construction, second arrival: inert (station design 10.2).
    guard let binding = made else {
      return
    }
    self.binding = binding

    // Wrap the transport: clone-and-replace like every transport feature
    // (RetryFeature's pattern). Position = init order, already verified.
    let inner = utility.fetcher!
    utility.fetcher = { ctx2, fullurl, fetchdef in
      try stationTransport(binding, inner, ctx2, fullurl, fetchdef)
    }
  }

  // Hook bridge (station design 3 item 3): operation semantics
  // correlated with the http events via the op context's own id (this
  // SDK's ctx.meta is inherited by reference from the root context, so
  // per-op state cannot ride it).

  // An entity operation the allowlist refuses stops here, through the
  // short-circuit makePoint reads (station design 16).
  public override func prePoint(_ ctx: Context) {
    guard let binding = binding else { return }
    if let refused = binding.opStart(ctx.id, stationOpRef(ctx)) {
      ctx.out["point"] = ctx.makeError(refused.code, refused.message)
    }
  }

  public override func preDone(_ ctx: Context) {
    guard let binding = binding else { return }
    let (entity, opname) = stationOpIdentity(ctx)
    binding.opDone(ctx.id, entity, opname, stationOutcome(ctx))
  }

  public override func preUnexpected(_ ctx: Context) {
    guard let binding = binding else { return }
    let (entity, opname) = stationOpIdentity(ctx)
    binding.opDone(ctx.id, entity, opname, "unexpected")
  }
}

// The inverted-binding sugar (station design 3.1): build the plain
// options map the generated constructor already accepts - the caller's
// options, the credential options taken out (station design 3.6), plus
// the station activation entry carrying the handle. The library's
// Station.options() is this same shape in native form; the spelling lives
// here because the library cannot construct this SDK's Value maps.
//
// The instance name is optional (station design 6.1): the named instance
// - `instance:`, else a top-level `instance` or full-ref `as`, else the
// station entry's own - is constructed with its block's `options` and
// `base` under the caller's options, one top-level key at a time (3.5),
// and the binding registers under that ref.
public func stationOptions(_ station: Station? = nil, _ extra: VMap? = nil) -> VMap {
  return stationOptionsFor(station, nil, extra)
}

public func stationOptions(_ station: Station?, instance: String, _ extra: VMap? = nil) -> VMap {
  return stationOptionsFor(station, instance, extra)
}

private func stationOptionsFor(_ station: Station?, _ instance: String?, _ extra: VMap?) -> VMap {
  let given = extra ?? VMap()

  let names = VMap()
  for key in ["as", "instance"] {
    if let text = given.entries[key]?.asString {
      names.entries[key] = .string(text)
    }
  }
  if let instance = instance, !instance.isEmpty {
    names.entries["instance"] = .string(instance)
  }

  let named = VMap()
  if let em = stationEntryOf(given.entries["feature"]) {
    for (k, v) in em.entries {
      named.entries[k] = v
    }
  }
  for (k, v) in names.entries {
    named.entries[k] = v
  }

  let st = Station.from(station)
  let merged = VMap()
  if let st = st,
    let defaults = st.instanceDefaults(stationValueJson(.map(named))),
    case .map(let dm) = stationJsonValue(defaults)
  {
    for (k, v) in dm.entries {
      merged.entries[k] = v
    }
  }
  for (k, v) in given.entries where "as" != k && "instance" != k {
    merged.entries[k] = v
  }

  var out = merged
  var calleropts = merged
  var handle: Any? = station
  if let st = st {
    let plan = st.constructPlan(stationValueJson(.map(named)), stationValueJson(.map(merged)))
    var taken: [String: VoxgigStation.Json] = [:]
    for name in plan.take {
      if let got = stationTakeOut(out, stationPath(name)) {
        out = got.map
        taken[name] = stationValueJson(got.value)
      }
    }
    calleropts = out
    for name in plan.caller {
      calleropts = stationTakeOut(calleropts, stationPath(name))?.map ?? calleropts
    }
    for id in plan.place {
      out = stationPutIn(out, stationPath(id), .string(plan.placeholder))
    }
    handle = st.construction(plan, taken)
  } else {
    // The entry rides in options an app may print: it keeps no caller key.
    for name in ["apikey", "token", "username", "password", "secret", "key"] {
      calleropts = stationTakeOut(calleropts, [name])?.map ?? calleropts
    }
  }

  let entry = VMap()
  if let em = stationEntryOf(out.entries["feature"]) {
    for (k, v) in em.entries {
      entry.entries[k] = v
    }
  }
  entry.entries["active"] = .bool(true)
  if let handle = handle {
    entry.entries["station"] = .nat(handle)
  }
  for (k, v) in names.entries {
    entry.entries[k] = v
  }
  entry.entries["calleropts"] = .map(calleropts)

  let sent = VMap()
  for (k, v) in out.entries {
    sent.entries[k] = v
  }
  sent.entries["feature"] = stationPlaced(out.entries["feature"], entry)

  return sent
}

private func stationPath(_ name: String) -> [String] {
  return name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
}

// The map without the value at `keys`, and that value; a map left empty is
// removed with it. Nothing the caller holds is changed.
private func stationTakeOut(_ map: VMap, _ keys: [String]) -> (map: VMap, value: Value)? {
  guard let key = keys.first, let value = map.entries[key] else {
    return nil
  }
  var taken = value
  var rest: Value? = nil
  if 1 < keys.count {
    guard let inner = value.asMap, let got = stationTakeOut(inner, Array(keys.dropFirst())) else {
      return nil
    }
    taken = got.value
    if !got.map.entries.isEmpty {
      rest = .map(got.map)
    }
  }
  let out = VMap()
  for (k, v) in map.entries {
    if k != key {
      out.entries[k] = v
    } else if let rest = rest {
      out.entries[k] = rest
    }
  }
  return (out, taken)
}

private func stationPutIn(_ map: VMap, _ keys: [String], _ value: Value) -> VMap {
  let out = VMap()
  for (k, v) in map.entries {
    out.entries[k] = v
  }
  let key = keys[0]
  out.entries[key] =
    1 == keys.count
    ? value : .map(stationPutIn(map.entries[key]?.asMap ?? VMap(), Array(keys.dropFirst()), value))
  return out
}

// sdkgen's ordered form of options.feature is a list of named entries.
private func stationEntryOf(_ feature: Value?) -> VMap? {
  if let flist = feature?.asList {
    return flist.items.first(where: { "station" == $0.asMap?.entries["name"]?.asString })?.asMap
  }
  return feature?.asMap?.entries["station"]?.asMap
}

// A list is init order as given, so station takes its pinned place itself.
private func stationPlaced(_ feature: Value?, _ entry: VMap) -> Value {
  guard let flist = feature?.asList else {
    let fmap = VMap()
    if let fm = feature?.asMap {
      for (k, v) in fm.entries {
        fmap.entries[k] = v
      }
    }
    fmap.entries["station"] = .map(entry)
    return .map(fmap)
  }
  var rest = flist.items.filter { "station" != $0.asMap?.entries["name"]?.asString }
  let at = (rest.firstIndex(where: { "test" == $0.asMap?.entries["name"]?.asString }) ?? -1) + 1
  let named = VMap()
  named.entries["name"] = .string("station")
  for (k, v) in entry.entries {
    named.entries[k] = v
  }
  rest.insert(.map(named), at: at)
  return .list(rest)
}

// The transport middleware shell: extract what the library's per-request
// decisions need, apply its plan, return the SDK-shaped response
// untouched. All decisions (require, hosts policy, injection, event
// shapes) are the library's; the deep clone below is this SDK's one
// physical duty (copy-on-inject, station design 5.3).
private func stationTransport(
  _ binding: VoxgigStation.Binding, _ inner: @escaping FetcherFunc,
  _ ctx: Context, _ fullurl: String, _ fetchdef: VMap
) throws -> Value {
  let live = ctx.client?.mode == "live"

  var headers: [String: String] = [:]
  if let hm = gp(fetchdef, "headers").asMap {
    for (k, v) in hm.entries {
      if let text = v.asString {
        headers[k] = text
      }
    }
  }

  var method = gp(fetchdef, "method").asString ?? ""
  if method.isEmpty {
    method = "GET"
  }

  let defurl = gp(fetchdef, "url").asString

  do {
    return try binding.transport(
      ctx.id, live, fullurl, method, headers,
      defurl: defurl,
      op: stationOpRef(ctx),
      body: stationBody(gp(fetchdef, "body")),
      cancelled: fsignal(fetchdef),
      send: { place, injected, manualRedirect in
        var senddef = fetchdef
        let placed = defurl.map(place)
        if nil != injected || manualRedirect || placed != defurl {
          let cloned = clone(.map(fetchdef)).asMap ?? VMap()
          if let injected = injected {
            // The whole header set as it goes on: a text header it lacks
            // is one the library moved to another name.
            let hm = cloned.entries["headers"]?.asMap ?? VMap()
            for k in hm.entries.keys where nil != hm.entries[k]?.asString && nil == injected[k] {
              hm.entries.removeValue(forKey: k)
            }
            for (k, v) in injected {
              hm.entries[k] = .string(v)
            }
            cloned.entries["headers"] = .map(hm)
          }
          if let placed = placed {
            cloned.entries["url"] = .string(placed)
          }
          if manualRedirect {
            // In-band annotation on the sent copy only: with a hosts
            // policy, redirects come back manual (station design 8.2).
            cloned.entries["redirect"] = .string("manual")
          }
          senddef = cloned
        }
        return try inner(ctx, place(fullurl), senddef)
      },
      respond: { status, pairs, bytes in
        stationResponse(ctx, status, pairs, bytes)
      },
      inspect: { res in
        let (status, _) = fresStatus(res)
        let (lenText, hasLen) = fresHeader(res, "content-length")
        let bytes = hasLen ? fparseInt(lenText, 0) : 0
        return (Int64(status), Int64(bytes))
      })
  } catch let err as StationError {
    // Surface the failure through the SDK's own error path with the
    // catalog code intact (the library already emitted the error event).
    throw ctx.makeError(err.code, err.message)
  }
}

// The request body as the fetcher sends it: text, bytes, or none. Any
// other value is one the library's envelope cannot carry.
private func stationBody(_ body: Value) -> VoxgigStation.Attach.Body {
  if isNil(body) {
    return .empty
  }
  if let text = body.asString {
    return text.isEmpty ? .empty : .text(text)
  }
  if case .native(let ref) = body {
    if let data = ref.value as? Data {
      return .bytes([UInt8](data))
    }
    if let bytes = ref.value as? [UInt8] {
      return .bytes(bytes)
    }
  }
  return .other
}

// An answer the proxy relayed, in the shape this SDK's fetcher gives one:
// header names lower-cased and repeats joined, a raw success body as the
// bytes that came, any other as text beside its JSON.
private func stationResponse(
  _ ctx: Context, _ status: Int, _ pairs: [(String, String)], _ bytes: [UInt8]
) -> Value {
  let headers = VMap()
  for (name, value) in pairs {
    if let seen = headers.entries[name]?.asString {
      headers.entries[name] = .string(seen + ", " + value)
    } else {
      headers.entries[name] = .string(value)
    }
  }
  let res = VMap()
  res.entries["status"] = .int(Int64(status))
  res.entries["statusText"] = .string(HTTPURLResponse.localizedString(forStatusCode: status))
  res.entries["headers"] = .map(headers)
  if gpath(ctx.point, "response", "kind").asString == "raw", 200 <= status, status < 300 {
    res.entries["body"] = .nat(Data(bytes))
    return .map(res)
  }
  let text = String(decoding: bytes, as: UTF8.self)
  var json: Value = .noval
  var unreadable = false
  if !text.allSatisfy({ $0.isWhitespace }) {
    if let parsed = try? JSON.parse(text) { json = parsed } else { unreadable = true }
  }
  let captured = json
  res.entries["json"] = .nat({ () -> Value in captured } as NativeCall0)
  res.entries["body"] = .string(text)
  res.entries["unreadable"] = .bool(unreadable)
  return .map(res)
}

// The operation the allowlist reads (station design 16): the op's own
// entity, never the client's, and the action its input carries ("_" is
// this SDK's unset marker; direct and graphql both run as "direct").
private func stationOpRef(_ ctx: Context) -> VoxgigStation.OpRef? {
  guard let op = ctx.op else {
    return nil
  }
  let input = "data" == op.input ? ctx.reqdata : ctx.reqmatch
  return VoxgigStation.OpRef.of(
    entity: op.entity, name: op.name, action: gp(input, "$action").asString)
}

// The op identity from the SDK context - the one extraction the type
// boundary keeps out of the library ("_" is this SDK's unset marker).
private func stationOpIdentity(_ ctx: Context) -> (String, String) {
  var entity = ctx.op?.entity ?? ""
  var opname = ctx.op?.name ?? ""
  if "_" == entity { entity = "" }
  if "_" == opname { opname = "" }
  if entity.isEmpty, let ent = ctx.entity {
    entity = ent.getName()
  }
  return (entity, opname)
}

private func stationOutcome(_ ctx: Context) -> String {
  guard let result = ctx.result else {
    return "unknown"
  }
  if nil != result.err || !result.ok {
    return "err"
  }
  return "ok"
}

// Station Json as this SDK's Value, the inverse of stationValueJson: a
// declared block's options enter the SDK options through it. JSON has one
// number kind; an integral one is this SDK's int.
private func stationJsonValue(_ json: VoxgigStation.Json) -> Value {
  switch json {
  case .null:
    return .null
  case .bool(let flag):
    return .bool(flag)
  case .num(let num):
    if num.rounded() == num && abs(num) < 9.0e15 {
      return .int(Int64(num))
    }
    return .double(num)
  case .str(let text):
    return .string(text)
  case .list(let items):
    return .list(items.map(stationJsonValue))
  case .map(let entries):
    let out = VMap()
    for key in entries.keys.sorted() {
      out.entries[key] = stationJsonValue(entries[key]!)
    }
    return .map(out)
  }
}

// The SDK's Value tree as the station library's Json (functions, native
// values and absent entries dropped, an absent item as null) - the
// embedded config and options cross the seam once, at init.
private func stationValueJson(_ val: Value) -> VoxgigStation.Json {
  switch val {
  case .bool(let flag):
    return .bool(flag)
  case .int(let num):
    return .num(Double(num))
  case .double(let num):
    return .num(num)
  case .string(let text):
    return .str(text)
  case .list(let items):
    return .list(items.items.map(stationValueJson))
  case .map(let entries):
    var out: [String: VoxgigStation.Json] = [:]
    for (key, entry) in entries.entries {
      switch entry {
      case .noval, .function, .native, .sentinel:
        continue
      default:
        out[key] = stationValueJson(entry)
      }
    }
    return .map(out)
  default:
    return .null
  }
}
