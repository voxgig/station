// The bound station side of one plugin (station design 3): the generated
// adapter forwards its hooks and transport calls here, so every rule -
// require fail-closed, hosts policy, injection, event shapes - is the
// library's, never the adapter's.
//
// A port of typescript/src/adapter.ts + the transport middleware of
// Station.ts, which are canonical, arranged along the seam the generated
// Swift SDKs force (see Station.swift's header): the adapter owns the
// physical fetcher wrap and the copy-on-inject deep clone; this class
// owns every decision.

import Foundation

/// What featureBinding() hands back for the adapter to apply - the one
/// mutation set the library cannot perform itself on the SDK's Value
/// maps.
public final class Bound {
  public let binding: Binding
  /// Plant into options.apikey (nil when the plugin's model opted out of
  /// auth - such plugins skip credential planning, design 5.3).
  public let placeholder: String?
  /// Apply to options.base (the profile's per-plugin base, design 3.5
  /// rung 4 - only handed back when the caller's own options carried no
  /// base, so an app-passed base always wins).
  public let base: String?

  init(binding: Binding, placeholder: String?, base: String?) {
    self.binding = binding
    self.placeholder = placeholder
    self.base = base
  }
}

public final class Binding {
  public let slug: String

  private let station: Station
  private let entry: Station.PluginEntry
  private let placeholder: String

  // Per-op correlation state, keyed by the SDK's own op context id:
  // (corr, start ms). Set at PrePoint, consumed at PreDone /
  // PreUnexpected; the transport reads it in between. Keyed by ctx id
  // rather than riding ctx.meta because the generated SDK's meta map is
  // inherited BY REFERENCE from the root context - per-op state stored
  // there would collide across concurrent operations (the rust port's
  // arrangement, for the same reason).
  private var corr: [String: (corr: String, start: Int64)] = [:]
  private let gate = NSLock()

  init(station: Station, entry: Station.PluginEntry) {
    self.station = station
    self.entry = entry
    self.slug = entry.slug
    self.placeholder = SecretBroker.placeholderFor(entry.slug)
  }

  // --- hook bridge (design 3 item 3) ---

  /// PrePoint: open the per-op correlation. The http events the
  /// middleware emits for this op context carry the same corr as the op
  /// event PreDone/PreUnexpected will emit.
  public func opStart(_ ctxId: String) {
    let next = station.nextCorr()
    gate.lock()
    corr[ctxId] = (corr: next, start: Station.now())
    gate.unlock()
  }

  /// The current op's correlation id, if PrePoint opened one (nil on the
  /// direct()/graphql() path, which skips the hook pipeline).
  public func corrOf(_ ctxId: String?) -> String? {
    guard let ctxId = ctxId else { return nil }
    gate.lock()
    defer { gate.unlock() }
    return corr[ctxId]?.corr
  }

  /// PreDone / PreUnexpected: close the op with the outcome the adapter
  /// read from the SDK result ('ok' | 'err' | 'unknown' | 'unexpected').
  /// PrePoint opens the operation; its first terminal stage alone emits.
  public func opDone(_ ctxId: String, _ entity: String, _ opname: String, _ outcome: String) {
    gate.lock()
    let removed = corr.removeValue(forKey: ctxId)
    gate.unlock()
    guard let opened = removed else {
      return
    }

    station.emit(station.event("op", slug, opened.corr, [
      "op": .map([
        "entity": .str(entity),
        "op": .str(opname),
        "outcome": .str(outcome),
        "durationMs": .num(Double(Station.now() - opened.start)),
      ])
    ]))
  }

  // --- the transport middleware (design 3.3, 5.3) ---

  /// One request as the transport sees it, carried down the routes.
  private struct Call {
    let corr: String?
    let fullurl: String
    let method: String
    let headers: [String: String]
    let policed: Bool
  }

  public typealias Send<R> = (
    _ place: (String) -> String, _ injected: [String: String]?, _ manualRedirect: Bool
  ) throws -> R

  public typealias Respond<R> = (
    _ status: Int, _ headers: [(String, String)], _ body: [UInt8]
  ) throws -> R

  /// The station middleware body, called by the generated wrap on every
  /// request: policy, injection, and the http event. `live` is whether
  /// the base transport is the real one (mock modes ride through
  /// untouched, so real credentials never enter in-memory mock stores,
  /// design 3.3); `ctxId` correlates with the op events (nil skips
  /// correlation).
  ///
  /// `send` performs the actual request: it receives `place`, which
  /// rewrites a URL's query for the wire (the URL it sends to, and the
  /// fetchdef's own url; identity when nothing is placed), the full
  /// injected header set (nil when nothing is to change) and the
  /// manual-redirect flag, MUST deep-clone the fetchdef - headers map
  /// included - before applying any of them (copy-on-inject, design 5.3:
  /// the generated request machinery shares references, fetchdef.headers
  /// IS spec.headers and ctrl.explain holds fetchdef by reference, so the
  /// real value only ever enters the clone), and returns the SDK-shaped
  /// response untouched. `inspect` reads (status, bytes) off that
  /// response for the http event - wire truth, one event per attempt
  /// (design 6).
  public func transport<R>(
    _ ctxId: String?,
    _ live: Bool,
    _ fullurl: String,
    _ method: String,
    _ headers: [String: String],
    _ send: Send<R>,
    _ inspect: (R) -> (status: Int64, bytes: Int64)
  ) throws -> R {
    return try transport(
      ctxId, live, fullurl, method, headers, body: .other, cancelled: nil,
      send: send, respond: nil, inspect: inspect)
  }

  /// As above, for an adapter that hands over the request body and builds
  /// the SDK-shaped response from a forward's status, header pairs and body,
  /// which an attached operation needs: without them it goes directly, with
  /// a warning, or fails where that is not allowed (station-attach.md §4).
  /// `cancelled` is polled while a forward waits.
  public func transport<R>(
    _ ctxId: String?,
    _ live: Bool,
    _ fullurl: String,
    _ method: String,
    _ headers: [String: String],
    body: Attach.Body,
    cancelled: (() -> Bool)?,
    send: Send<R>,
    respond: Respond<R>?,
    inspect: (R) -> (status: Int64, bytes: Int64)
  ) throws -> R {
    let corr = corrOf(ctxId)
    let rung = entry.rung

    // Fail-closed means traffic (design 2.1): under `require` every
    // operation waits, bounded, for attachment - the operation path, never
    // the constructor.
    if station.requireProxy && nil != station.routed(rung, live).raise {
      throw station.noProxyRequire(slug, corr)
    }

    let profilePlugin = station.blockFor(slug)

    // Policy mode (design 16): `block` is the kill switch, and record,
    // replay and mock need a proxy that serves them, so each fails closed
    // here.
    let mode = profilePlugin.get("policy").get("mode")
    if live, !mode.isNull, "live" != mode.asStr {
      let refused =
        "block" == mode.asStr
        ? StationError(
          "station_blocked",
          "egress denied: plugin \"" + slug + "\" is policy mode \"block\", the kill switch (§16)")
        : StationError(
          "station_no_proxy",
          "policy mode \"" + (mode.asStr ?? "") + "\" for plugin \"" + slug + "\" needs "
            + ((station.link?.isAttached() ?? false)
              ? "a proxy that serves it, and the attached one does not"
              : "an attached proxy, and none is attached"))
      station.emitErr(slug, corr, refused)
      throw refused
    }

    // Egress policy (design 16), solo half: the hosts allowlist is
    // enforced at the seam every request crosses. When a policy is
    // present, redirects come back manual - a 3xx is a response like any
    // other, so a Location off the allowlist cannot pull an automatic
    // credentialed follow-up to an unapproved host (design 8.2's rule,
    // applied at the library seam).
    let hosts = profilePlugin.get("policy").get("hosts").asList
    let policed = nil != hosts && live

    if let hosts = hosts, live {
      let host = Binding.hostname(fullurl)
      let allowed = hosts.contains { $0.asStr == host }
      if !allowed {
        let denied = StationError(
          "station_host_allow",
          "egress to \"" + host + "\" denied by the hosts policy of plugin \""
            + slug + "\"")
        station.emitErr(slug, corr, denied)
        throw denied
      }
    }

    let call = Call(corr: corr, fullurl: fullurl, method: method, headers: headers, policed: policed)
    let next = station.routed(rung, live)
    if nil != next.raise {
      throw station.requireProxy
        ? station.noProxyRequire(slug, corr) : station.noProxyR2(slug, corr)
    }
    if "forward" == next.then, let link = station.link {
      return try viaProxy(link, call, body, cancelled, send, respond, inspect)
    }
    return try direct(call, live, send, inspect)
  }

  private func direct<R>(
    _ call: Call, _ live: Bool, _ send: Send<R>,
    _ inspect: (R) -> (status: Int64, bytes: Int64)
  ) throws -> R {
    if live && "R2" == entry.rung {
      throw station.noProxyR2(slug, call.corr)
    }

    // Injection: at the last boundary, below every recording feature,
    // and never into mock transports (design 3.3).
    var injected: [String: String]? = nil
    var placed = false
    var place: (String) -> String = { $0 }
    if live && "R1" == entry.rung {
      let secretname = station.secretnameOf(slug)

      let value: String
      do {
        value = try station.broker.value(slug, secretname)
      } catch {
        station.emitErr(slug, call.corr, error)
        throw error
      }

      let mark = placeholder
      injected = SecretBroker.substitute(call.fullurl, call.headers, mark, value).headers
      place = { url in
        let sent = SecretBroker.substitute(url, nil, mark, value).url
        placed = placed || sent != url
        return sent
      }
    }

    let started = Station.now()

    let res: R
    do {
      res = try send(place, injected, call.policed)
    } catch {
      // The attempt is still wire truth (status 0), and the failure
      // enters the event stream scrubbed.
      emitHttp(call.corr, call.method, call.fullurl, started, 0, 0)
      station.emitErr(slug, call.corr, error)
      throw scrubbed(error, placed)
    }

    let (status, bytes) = inspect(res)
    emitHttp(call.corr, call.method, call.fullurl, started, status, bytes)

    return res
  }

  // The envelope (design 8.2, station-attach.md §4). A gap the wire cannot
  // carry goes direct with a warning, or refuses where that would leak.
  private func viaProxy<R>(
    _ link: ProxyLink, _ call: Call, _ body: Attach.Body, _ cancelled: (() -> Bool)?,
    _ send: Send<R>, _ respond: Respond<R>?,
    _ inspect: (R) -> (status: Int64, bytes: Int64)
  ) throws -> R {
    let rung = entry.rung
    let r2 = "R2" == rung

    guard let respond = respond else {
      return try sideways(
        call, "the adapter of \"" + slug + "\" cannot hand its request to the proxy "
          + "(station-attach.md §7)", send, inspect)
    }
    guard var session = link.session(slug, Attach.attachWait) else {
      return try sideways(
        call, "instance \"" + slug + "\" is not registered with the proxy" + station.causeOf(),
        send, inspect)
    }

    var value = ""
    if "R1" == rung {
      do {
        value = try station.broker.value(slug, station.secretnameOf(slug))
      } catch {
        station.emitErr(slug, call.corr, error)
        throw error
      }
    }
    let implicit = Binding.implicitType(body, call.method)
    let started = Station.now()

    // A grant comes only with a registration, so an approval given since
    // the last one shows up only on the next.
    if r2 && nil == session.binding.grant {
      session = link.renew(slug) ?? session
    }

    var attempt = 0
    while true {
      if r2 && link.ageing(session) {
        session = link.renew(slug) ?? session
      }

      // What a forward can carry is the binding's to say, and a renewal
      // may change it.
      let carries = session.binding.carries
      let put = Attach.placed(rung, call.fullurl, call.headers, placeholder, value, carries)
      if nil != put.gap {
        return try sideways(
          call, "the credential of \"" + slug + "\" goes in the URL, where the proxy "
            + (r2 ? "cannot place it" : "would capture it") + " (station-attach.md §7)",
          send, inspect)
      }
      var headers: [String: Json] = [:]
      for (name, text) in put.headers {
        headers[name] = .str(text)
      }
      if let implicit = implicit, !put.headers.keys.contains(where: { "content-type" == $0.lowercased() }) {
        headers["content-type"] = .str(implicit)
      }
      guard let env = Attach.envelopeOf(call.fullurl, call.method, headers, body, carries) else {
        return try sideways(
          call, "the request body of \"" + slug + "\" is "
            + (Attach.carried(carries, "body") ? "neither text nor bytes" : "not text")
            + ", which the proxy cannot carry (station-attach.md §7)", send, inspect)
      }
      let secret = !put.redact.isEmpty || nil != put.credential

      if r2 && nil == session.binding.grant {
        let err = StationError(
          "station_no_proxy",
          "the proxy holds no grant for \"" + slug + "\": it reports state \""
            + session.binding.state + "\" and resolve \"" + session.binding.resolve + "\""
            + ("pending" == session.binding.state
              ? "; approve it with `voxgig-station approve " + slug + "`" : ""))
        station.emitErr(slug, call.corr, err)
        throw err
      }

      let out = link.forward(
        session, call.corr, env, r2 ? session.binding.grant : nil, put.redact, put.credential,
        cancelled)

      switch out {
      case .response(let status, let pairs, let bytes):
        let res = try respond(status, pairs, bytes)
        let (shown, counted) = inspect(res)
        emitHttp(call.corr, call.method, call.fullurl, started, shown, counted)
        return res
      // Cancelled as a direct send would be, and the link stays as it is.
      case .aborted:
        let err = TransportError("fetch: request aborted")
        emitHttp(call.corr, call.method, call.fullurl, started, 0, 0)
        station.emitErr(slug, call.corr, err)
        throw err
      // The upstream answered, and its body was cut short, as a direct read may be.
      case .failed(let message):
        let err = TransportError("fetch: " + message)
        emitHttp(call.corr, call.method, call.fullurl, started, 0, 0)
        station.emitErr(slug, call.corr, err)
        throw scrubbed(err, secret)
      case .refused, .lost:
        break
      }

      var next = Attach.after(station.proxyMode, rung, attempt, out.outcome)
      if "renew" == next.then {
        if let fresh = link.renew(slug) {
          session = fresh
          attempt += 1
          continue
        }
        next = Attach.after(station.proxyMode, rung, attempt + 1, out.outcome)
      }
      if next.detach {
        if case .lost(_, let message) = out {
          link.lose("lost: " + message)
        } else if case .refused(let code, _) = out {
          link.lose("refused: " + code)
        }
      }
      if "direct" == next.then {
        return try direct(call, true, send, inspect)
      }

      if case .lost(_, let message) = out {
        emitHttp(call.corr, call.method, call.fullurl, started, 0, 0)
        if nil != next.raise {
          let err = StationError(
            "station_no_proxy", "the proxy was lost during the operation (" + message + ")")
          station.emitErr(slug, call.corr, err)
          throw err
        }
        let err = TransportError("proxy lost during the operation: " + message)
        station.emitErr(slug, call.corr, err)
        throw scrubbed(err, secret)
      }

      guard case .refused(let code, let refusal) = out else {
        throw TransportError("fetch: the proxy gave no answer")
      }
      let message = station.redact(refusal)
      guard let raise = next.raise else {
        emitHttp(call.corr, call.method, call.fullurl, started, 0, 0)
        let err = TransportError(message)
        station.emitErr(slug, call.corr, err)
        throw err
      }
      let err = StationError(
        raise,
        next.detach
          ? "the proxy refused the operation (" + code + ": " + message + ")"
          : raise == code ? message : "the proxy refused a request this library built: " + message)
      station.emitErr(slug, call.corr, err)
      throw err
    }
  }

  private func sideways<R>(
    _ call: Call, _ why: String, _ send: Send<R>,
    _ inspect: (R) -> (status: Int64, bytes: Int64)
  ) throws -> R {
    if nil != Attach.aside(station.proxyMode, entry.rung).raise {
      let err = StationError("station_no_proxy", why)
      station.emitErr(slug, call.corr, err)
      throw err
    }
    station.warnOnce(slug, why + "; it goes directly instead")
    return try direct(call, true, send, inspect)
  }

  // The type URLSession and the SDK's fetcher give a body sent without
  // one: JSON for text, and a form for the bytes of a POST.
  static func implicitType(_ body: Attach.Body, _ method: String) -> String? {
    switch body {
    case .text(let text) where !text.isEmpty:
      return "application/json"
    case .bytes(let bytes) where !bytes.isEmpty && "POST" == method.uppercased():
      return "application/x-www-form-urlencoded"
    default:
      return nil
    }
  }

  // A transport error may quote its URL, which carries a query-placed value,
  // and so may anything it holds: an underlying error, or a field its text
  // leaves out. Swift errors cannot be rewritten, so one holding a value
  // anywhere a Mirror reaches comes back as a ScrubbedError.
  private func scrubbed(_ err: Error, _ placed: Bool) -> Error {
    if !placed {
      return err
    }
    let text = errMessage(err)
    let clean = station.redact(text)
    var seen = Set<ObjectIdentifier>()
    if clean == text && !holdsValue(err, &seen) {
      return err
    }
    return ScrubbedError(clean)
  }

  private func holdsValue(_ value: Any, _ seen: inout Set<ObjectIdentifier>) -> Bool {
    if let text = value as? String {
      return station.redact(text) != text
    }
    let mirror = Mirror(reflecting: value)
    if mirror.displayStyle == .class,
      !seen.insert(ObjectIdentifier(value as AnyObject)).inserted
    {
      return false
    }
    var level: Mirror? = mirror
    while let current = level {
      for child in current.children {
        if holdsValue(child.value, &seen) {
          return true
        }
      }
      level = current.superclassMirror
    }
    return false
  }

  private func emitHttp(
    _ corr: String?, _ method: String, _ fullurl: String,
    _ started: Int64, _ status: Int64, _ bytes: Int64
  ) {
    let (host, path) = Binding.hostAndPath(fullurl)
    var ev = station.event("http", slug, corr, [
      "http": .map([
        "method": .str(method.isEmpty ? "GET" : method),
        "host": .str(host),
        "path": .str(path),
        "status": .num(Double(status)),
        "durationMs": .num(Double(Station.now() - started)),
        "bytes": .num(Double(bytes)),
      ])
    ])
    // The event's t is the attempt's start, not the emit time.
    if case .map(var entries) = ev {
      entries["t"] = .num(Double(started))
      ev = .map(entries)
    }
    station.emit(ev)
  }

  /// The hostname (no port) of a URL, '' when unparseable - the hosts
  /// policy's comparison key, mirroring the canonical port's
  /// `new URL(u).hostname`, which keeps an IPv6 host's brackets.
  public static func hostname(_ url: String) -> String {
    let (host, _) = hostAndPath(url)
    if host.hasPrefix("[") {
      guard let end = host.firstIndex(of: "]") else {
        return ""
      }
      return String(host[...end])
    }
    return String(host.split(separator: ":").first ?? "")
  }

  /// (host[:port], path) of a URL; ('', url) when unparseable - the http
  /// event's fields, mirroring `new URL(u).host` / `.pathname`.
  static func hostAndPath(_ url: String) -> (String, String) {
    guard let schemeEnd = url.range(of: "://") else {
      return ("", url)
    }
    let rest = url[schemeEnd.upperBound...]
    let hostEnd = rest.firstIndex { "/" == $0 || "?" == $0 || "#" == $0 } ?? rest.endIndex
    let host = urlHost(url[..<schemeEnd.lowerBound], rest[..<hostEnd])
    let tail = rest[hostEnd...]
    if tail.first == "/" {
      let path = tail.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
        .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
      return (host, String(path))
    }
    return (host, "/")
  }

  /// The host follows the last '@', so a raw '@' in a password stays out
  /// of it. As in URL.host, an ASCII host is lower-cased, the port is read
  /// as a number, and a port equal to the scheme's default is dropped.
  static func urlHost(_ scheme: Substring, _ authority: Substring) -> String {
    var hostport = authority
    if let at = hostport.lastIndex(of: "@") {
      hostport = hostport[hostport.index(after: at)...]
    }
    var host = String(hostport)
    var port = ""
    if let colon = hostport.lastIndex(of: ":"), nil == hostport[colon...].firstIndex(of: "]") {
      host = String(hostport[..<colon])
      port = String(hostport[hostport.index(after: colon)...])
    }
    host = host.lowercased()
    if let number = Int(port) {
      port = String(number)
    }
    let lower = scheme.lowercased()
    let defaultPort = "http" == lower ? "80" : ("https" == lower ? "443" : "")
    return port.isEmpty || defaultPort == port ? host : host + ":" + port
  }
}
