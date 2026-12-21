// The link to the local proxy (docs/design/station-attach.md): the probe,
// registration, the event queue and the forward, each call on a connection
// of its own. A port of the canonical's link, arranged as the java port
// arranges it, on POSIX sockets: Foundation's URLSession adds headers of
// its own and reads no answer it has not framed itself.

import Foundation

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

final class ProxyLink {

  /// What the proxy says of one registration (station-attach.md §3).
  struct ProxyBinding {
    let state: String
    let resolve: String
    let ttlSeconds: Double
    let grantTtlSeconds: Double
    let grant: String?
    let carries: Json
    // What the long-poll holds from; an approval or a revocation moves it.
    let version: Double?

    init(_ raw: Json) {
      state = raw.get("state").asStr ?? ""
      resolve = raw.get("resolve").asStr ?? "library"
      ttlSeconds = raw.get("ttlSeconds").asNum ?? 0
      grantTtlSeconds = raw.get("grantTtlSeconds").asNum ?? 0
      grant = raw.get("grant").asStr
      carries = raw.get("carries")
      version = raw.get("version").asNum
    }
  }

  // A create() clone runs under its own ref; instance is the declared one
  // the proxy's config names (design 6.1).
  final class Session {
    let id: String
    let ref: String
    let instance: String
    let binding: ProxyBinding
    let at: UInt64
    let seq: Int64
    var poll: Poll?

    init(id: String, ref: String, instance: String, binding: ProxyBinding, at: UInt64, seq: Int64) {
      self.id = id
      self.ref = ref
      self.instance = instance
      self.binding = binding
      self.at = at
      self.seq = seq
    }

    func unfollow() {
      poll?.stop()
      poll = nil
    }
  }

  // Read by the poll's exchange on its own thread, and set under the link's lock.
  final class Poll {
    private let gate = NSLock()
    private var stopped = false

    var cancelled: Bool {
      gate.lock()
      defer { gate.unlock() }
      return stopped
    }

    func stop() {
      gate.lock()
      stopped = true
      gate.unlock()
    }
  }

  /// What a forward came to.
  enum Forwarded {
    case response(status: Int, headers: [(String, String)], body: [UInt8])
    case refused(code: String, message: String)
    case lost(delivered: Bool, message: String)
    case aborted
    case failed(String)

    var outcome: Attach.Outcome {
      switch self {
      case .lost(let delivered, _):
        return .lost(delivered: delivered)
      case .refused(let code, _):
        return .refused(code)
      default:
        return .refused("")
      }
    }
  }

  struct Reply {
    let status: Int
    let pairs: [String]
    let body: [UInt8]
  }

  private final class Token {}

  private let lock = NSLock()
  private var warns: [String] = []
  private let warn: (String) -> Void
  private let app: String
  private let mode: String

  private var state = "probing"
  private var cause = ""
  private(set) var url = ""
  private var base: Attach.Base?
  private var token: String?
  private var probing: Pending<Bool>?
  private var everAttached = false
  private var nextProbe: UInt64 = 0
  private var backoff = Attach.backoffMin

  private var known: [String: (descriptor: Json, instance: String)] = [:]
  private var sessions: [String: Session] = [:]
  private var registering: [String: Pending<Session?>] = [:]
  private var seq: Int64 = 0

  private var queue: [(line: String, ref: String?)] = []
  private var drops: Int64 = 0
  private var flushing: Pending<Bool>?
  private var closing = false
  private var flushTimer: Token?
  private var beat: Beat?

  deinit {
    for s in sessions.values {
      s.unfollow()
    }
  }

  init(_ proxy: String, _ app: String, _ warn: @escaping (String) -> Void) {
    self.warn = warn
    self.app = app
    self.mode = "require" == proxy ? "require" : "auto"
    locked { () -> Void in
      token = Attach.readToken()
      let open = Attach.opening(proxy, ProxyLink.env("VOXGIG_STATION_URL"), nil != token)
      if "off" != open.link {
        url = open.url ?? ""
      }
      base = Attach.httpBase(url)
      if "off" == open.link {
        state = "closed"
      } else if "solo" == open.link {
        soloLocked(open.cause ?? "")
      } else {
        probeLocked()
      }
    }
  }

  // Warnings wait for the lock's release: the callback emits, and an
  // emitted event comes back through queueEvent.
  private func locked<T>(_ body: () -> T) -> T {
    lock.lock()
    let out = body()
    let due = warns
    warns = []
    lock.unlock()
    for one in due {
      warn(one)
    }
    return out
  }

  /// The state route() reads; a probe that outlived its wait counts as
  /// failed once settled.
  func linkState(_ settled: Bool) -> String {
    return locked {
      "closed" == state || (settled && "probing" == state) ? "solo" : state
    }
  }

  func isAttached() -> Bool {
    return locked { "attached" == state }
  }

  func currentCause() -> String {
    return locked { cause }
  }

  /// Attached within the wait? A probe that already failed answers at once.
  func attached(_ wait: Int) -> Bool {
    let (now, pending): (Bool, Pending<Bool>?) = locked {
      maybeReprobeLocked()
      return ("attached" == state, probing)
    }
    if now {
      return true
    }
    guard let pending = pending else {
      return false
    }
    return pending.wait(wait, false) && isAttached()
  }

  func bind(_ ref: String, _ descriptor: Json, _ instance: String?) {
    locked { () -> Void in
      known[ref] = (descriptor, instance ?? ref)
      if "attached" == state {
        sessionStartLocked(ref)
      }
    }
  }

  /// A lost proxy is probed again, with backoff, without making anyone wait.
  func poke() {
    locked { maybeReprobeLocked() }
  }

  func session(_ ref: String, _ wait: Int) -> Session? {
    let (have, pending): (Session?, Pending<Session?>?) = locked {
      if let have = sessions[ref] {
        return (have, nil)
      }
      return (nil, sessionStartLocked(ref))
    }
    if let have = have {
      return have
    }
    return pending?.wait(wait, nil) ?? nil
  }

  /// A fresh session and grant (station-attach.md §3: a grant renews only
  /// by registering again).
  func renew(_ ref: String) -> Session? {
    let old: Session? = locked {
      let old = sessions.removeValue(forKey: ref)
      old?.unfollow()
      return old
    }
    if let old = old {
      ProxyLink.spawn { self.end(old.id) }
    }
    return session(ref, Attach.attachWait)
  }

  func ageing(_ s: Session) -> Bool {
    let ttl = s.binding.grantTtlSeconds
    return 0 < ttl && Double(ProxyLink.clock() - s.at) > ttl * 1e9 * 2 / 3
  }

  /// Lost after attaching (design 14): solo now, and probed again with backoff.
  func lose(_ why: String) {
    locked { loseLocked(why) }
  }

  func queueEvent(_ ev: Json, _ ref: String?) {
    locked { () -> Void in
      if "closed" == state || ("solo" == state && !Attach.reprobes(mode, everAttached)) {
        return
      }
      queue.append((Descriptor.canonicalSerialize(ev), ref))
      while queue.count > Attach.queueMax {
        queue.removeFirst()
        drops += 1
      }
      scheduleFlushLocked()
    }
  }

  func status() -> Json {
    return locked {
      var out: [String: Json] = ["url": .str(url), "state": .str(state)]
      if !cause.isEmpty {
        out["cause"] = .str(cause)
      }
      let rows = sessions.values.sorted { Descriptor.utf8Less($0.ref, $1.ref) }
      out["sessions"] = .list(
        rows.map {
          .map([
            "instance": .str($0.ref), "state": .str($0.binding.state),
            "resolve": .str($0.binding.resolve),
          ])
        })
      out["events"] = .map([
        "queued": .num(Double(queue.count)), "dropped": .num(Double(drops)),
      ])
      return .map(out)
    }
  }

  func close() {
    let was: String? = locked {
      if "closed" == state {
        return nil
      }
      closing = true
      stopTimersLocked()
      for s in sessions.values {
        s.unfollow()
      }
      return state
    }
    guard let was = was else {
      return
    }
    if "attached" == was {
      let done = Pending<Bool>()
      ProxyLink.spawn {
        self.flush()
        let inFlight = self.locked { Array(self.registering.values) }
        self.eachSession { self.end($0) }
        // A registration still in flight ends its own session.
        for one in inFlight {
          _ = one.wait()
        }
        done.complete(true)
      }
      _ = done.wait(Attach.closeWait, false)
    }
    locked { () -> Void in
      state = "closed"
      sessions = [:]
    }
  }

  /// One operation through POST /v1/forward (station-attach.md §4 and §5).
  func forward(
    _ s: Session, _ corr: String?, _ env: Json, _ grant: String?, _ redact: [String],
    _ credential: String?, _ cancelled: (() -> Bool)?
  ) -> Forwarded {
    if cancelled?() ?? false {
      return .aborted
    }
    let headers = Attach.forwardHeaders(s.id, s.instance, corr, grant, redact, credential)
    let ex: Exchange
    do {
      ex = try startExchange(
        "POST", "/v1/forward", headers, Array(Descriptor.canonicalSerialize(env).utf8),
        Attach.forwardTimeout, cancelled)
    } catch {
      return ProxyLink.unanswered(error, cancelled)
    }

    if nil == Attach.header(ex.pairs, "station-status") {
      let text: [UInt8]
      do {
        text = try ex.readWhole()
      } catch {
        return ProxyLink.unanswered(error, cancelled)
      }
      if case .refused(let code, let message) = Attach.answerOf(ex.pairs, String(decoding: text, as: UTF8.self)) {
        return .refused(code: code, message: message)
      }
      return .lost(delivered: true, message: "proxy answered \(ex.status) without an upstream status")
    }

    // A relayed body may outlast the deadline; the caller's signal still holds.
    ex.relayed()
    switch Attach.answerOf(ex.pairs, nil) {
    case .refused(let code, let message):
      ex.close()
      return .refused(code: code, message: message)
    case .lost:
      ex.close()
      return .lost(delivered: true, message: "proxy answered \(ex.status) without an upstream status")
    case .response(let status, let headers, let empty):
      if empty {
        ex.close()
        return .response(status: status, headers: headers, body: [])
      }
      do {
        return .response(status: status, headers: headers, body: try ex.readWhole())
      } catch {
        return (cancelled?() ?? false) || ProxyLink.isAborted(error)
          ? .aborted : .failed(ProxyLink.describe(error))
      }
    }
  }

  // --- the state machine ---

  private func loseLocked(_ why: String) {
    if "attached" != state {
      return
    }
    for s in sessions.values {
      s.unfollow()
    }
    sessions = [:]
    registering = [:]
    soloLocked(why)
  }

  @discardableResult
  private func sessionStartLocked(_ ref: String) -> Pending<Session?> {
    if let have = registering[ref] {
      return have
    }
    let pending = Pending<Session?>()
    registering[ref] = pending
    ProxyLink.spawn {
      let s = self.register(ref, pending)
      self.locked { self.settledLocked(ref, pending) }
      pending.complete(s)
    }
    return pending
  }

  private func settledLocked(_ ref: String, _ registration: Pending<Session?>) {
    if registering[ref] === registration {
      registering[ref] = nil
    }
  }

  private func soloLocked(_ why: String) {
    state = "solo"
    cause = why
    stopTimersLocked()
    if Attach.reprobes(mode, everAttached) {
      nextProbe = ProxyLink.clock() + UInt64(backoff) * 1_000_000
      backoff = Attach.nextBackoff(backoff)
    }
    warns.append(why)
  }

  private func maybeReprobeLocked() {
    guard "solo" == state, nil != base else {
      return
    }
    guard Attach.reprobes(mode, everAttached), ProxyLink.clock() >= nextProbe else {
      return
    }
    // A proxy started since the last probe may have written the token, or a new one.
    token = Attach.readToken()
    if nil == token {
      failedLocked("not found")
      return
    }
    state = "probing"
    probeLocked()
  }

  private func probeLocked() {
    let pending = Pending<Bool>()
    probing = pending
    let held = token ?? ""
    ProxyLink.spawn {
      pending.complete(self.probeOnce(held))
    }
  }

  private func probeOnce(_ held: String) -> Bool {
    let nonce = Attach.hex((0..<32).map { _ in UInt8.random(in: 0...255) })
    let ask = Attach.probeRequest(held, nonce)
    let reply: Reply
    do {
      reply = try call(ask.method, ask.path, ask.headers, nil, Attach.probeTimeout)
    } catch {
      let none = Attach.verdict(held, nonce, nil).cause ?? "not found"
      let why = ProxyLink.undelivered(error) ? none : none + ": " + ProxyLink.describe(error)
      return locked { failedLocked(why) }
    }
    let answer = Attach.verdict(
      held, nonce,
      Attach.Health(
        status: reply.status, proof: Attach.header(reply.pairs, "station-proof"),
        body: String(decoding: reply.body, as: UTF8.self)))

    return locked {
      if "solo" == answer.link {
        return failedLocked(answer.cause ?? "")
      }
      if "closed" == state || closing {
        return false
      }
      state = "attached"
      cause = ""
      everAttached = true
      backoff = Attach.backoffMin
      for ref in known.keys.sorted(by: Descriptor.utf8Less) {
        sessionStartLocked(ref)
      }
      startBeatLocked()
      scheduleFlushLocked()
      return true
    }
  }

  @discardableResult
  private func failedLocked(_ why: String) -> Bool {
    if "closed" != state {
      soloLocked(why)
    }
    return false
  }

  private func register(_ ref: String, _ registration: Pending<Session?>) -> Session? {
    let (now, pending): (Bool, Pending<Bool>?) = locked { ("attached" == state, probing) }
    if !now {
      guard let pending = pending, pending.wait() else {
        return nil
      }
    }
    guard let one = locked({ known[ref] }) else {
      return nil
    }

    let payload: Json = .map([
      "descriptor": one.descriptor,
      "process": .map([
        "pid": .num(Double(getpid())), "lang": .str("swift"), "app": .str(app),
      ]),
      "instance": .str(one.instance),
    ])
    let reply: Reply
    do {
      reply = try call(
        "POST", "/v1/register", ["content-type": "application/json"],
        Array(Descriptor.canonicalSerialize(payload).utf8), Attach.callTimeout)
    } catch {
      lose("lost: " + ProxyLink.describe(error))
      return nil
    }

    let text = String(decoding: reply.body, as: UTF8.self)
    let parsed = (try? Json.parse(text)) ?? .null
    let (made, orphan, own): (Session?, String?, [String]) = locked {
      guard 200 == reply.status, let id = parsed.get("session").asStr else {
        let code = Attach.wireError(text)?.code ?? "status \(reply.status)"
        loseLocked("register refused: " + code)
        return (nil, nil, [])
      }
      if "attached" != state || closing {
        return (nil, id, "attached" == state ? takeOwnLocked(ref) : [])
      }
      seq += 1
      let s = Session(
        id: id, ref: ref, instance: one.instance, binding: ProxyBinding(parsed.get("binding")),
        at: ProxyLink.clock(), seq: seq)
      sessions[ref] = s
      // Settled with the session it publishes, so a renewal from here on registers afresh.
      settledLocked(ref, registration)
      startBeatLocked()
      scheduleFlushLocked()
      followLocked(s)
      return (s, nil, [])
    }
    if let orphan = orphan {
      if !own.isEmpty {
        post(orphan, own)
      }
      end(orphan)
    }
    return made
  }

  // Held open while the session lives: a version that moves registers the
  // instance again, and a poll that fails waits for the next heartbeat.
  private func followLocked(_ s: Session) {
    guard !closing, "attached" == state, nil == s.poll, let version = s.binding.version,
      sessions[s.ref] === s, let at = base
    else {
      return
    }
    let poll = Poll()
    s.poll = poll
    let path =
      "/v1/policy/" + ProxyLink.escaped(s.instance) + "?version="
      + Descriptor.canonicalSerialize(.num(version))
    let headers = Attach.wireHeaders(token ?? "", path, [:])
    // The exchange holds no link, so a link let go ends its polls.
    ProxyLink.spawn { [weak self] in
      var answered: Double?
      do {
        let ex = try Exchange.start(at, "GET", path, headers, nil, Attach.pollTimeout) {
          poll.cancelled
        }
        let text = try ex.readWhole()
        if 200 == ex.status {
          answered = ((try? Json.parse(String(decoding: text, as: UTF8.self))) ?? .null)
            .get("version").asNum
        }
      } catch {
        // Followed again at the next heartbeat.
      }
      guard let self = self else {
        return
      }
      let moved: Bool = self.locked {
        if s.poll === poll {
          s.poll = nil
        }
        guard let answered = answered, !self.closing, self.sessions[s.ref] === s else {
          return false
        }
        if answered != version {
          return true
        }
        self.followLocked(s)
        return false
      }
      if moved {
        _ = self.renew(s.ref)
      }
    }
  }

  private static let unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

  static func escaped(_ text: String) -> String {
    return text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? text
  }

  // The events that waited for this instance's session, which a close ends at once.
  private func takeOwnLocked(_ ref: String) -> [String] {
    let own = queue.filter { ref == $0.ref }.map { $0.line }
    queue.removeAll { ref == $0.ref }
    return own
  }

  private func end(_ id: String) {
    // A session the call does not end lapses at the proxy by its TTL.
    _ = try? call("DELETE", "/v1/session", ["station-session": id], nil, Attach.closeWait)
  }

  // --- the event queue ---

  private func scheduleFlushLocked() {
    guard !closing, nil == flushTimer, "attached" == state, !queue.isEmpty else {
      return
    }
    let timer = Token()
    flushTimer = timer
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Attach.flushDelay)) {
      ProxyLink.spawn { self.flushDue(timer) }
    }
  }

  private func flushDue(_ timer: Token) {
    let mine: Bool = locked {
      if flushTimer !== timer {
        return false
      }
      flushTimer = nil
      return true
    }
    if mine {
      flush()
    }
  }

  // What was queued behind a batch in flight goes once that batch settles.
  private func flush() {
    let mine = Pending<Bool>()
    while let current = locked({ () -> Pending<Bool>? in
      let current = flushing
      if nil == current {
        flushing = mine
      }
      return current
    }) {
      _ = current.wait()
    }
    sendQueued()
    locked { () -> Void in flushing = nil }
    mine.complete(true)
  }

  // An event goes with its instance's session; one whose instance has none
  // yet waits for it, and one with no instance goes with the oldest.
  private func sendQueued() {
    var batches: [(id: String, lines: [String])] = []
    locked { () -> Void in
      guard "attached" == state, let first = sessions.values.min(by: { $0.seq < $1.seq }) else {
        return
      }
      var keep: [(line: String, ref: String?)] = []
      for item in queue {
        var to: Session? = first
        if let ref = item.ref, !ref.isEmpty {
          if let have = sessions[ref] {
            to = have
          } else if nil != known[ref] {
            to = nil
          }
        }
        guard let s = to else {
          keep.append(item)
          continue
        }
        if let at = batches.firstIndex(where: { $0.id == s.id }) {
          batches[at].lines.append(item.line)
        } else {
          batches.append((s.id, [item.line]))
        }
      }
      queue = keep
    }
    ProxyLink.parallel(batches.map { batch in { self.post(batch.id, batch.lines) } })
  }

  private func post(_ id: String, _ lines: [String]) {
    let body = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    let reply: Reply
    do {
      reply = try call(
        "POST", "/v1/events", ["station-session": id, "content-type": "application/x-ndjson"],
        Array(body.utf8), Attach.callTimeout)
    } catch {
      locked { () -> Void in drops += Int64(lines.count) }
      return
    }
    locked { () -> Void in
      if 404 == reply.status {
        for (ref, s) in sessions where s.id == id {
          sessions[ref] = nil
          s.unfollow()
          sessionStartLocked(ref)
        }
      }
      if 200 != reply.status {
        drops += Int64(lines.count)
      }
    }
  }

  // Every third of the shortest session TTL, so none lapses while idle.
  private func startBeatLocked() {
    guard "attached" == state else {
      return
    }
    var every = 60000.0
    for s in sessions.values where 0 < s.binding.ttlSeconds {
      every = min(every, s.binding.ttlSeconds * 1000 / 3)
    }
    let interval = Int(max(every, 1))
    if let beat = beat {
      if interval >= beat.every {
        return
      }
      beat.stop()
    }
    let next = Beat(interval, self)
    beat = next
    next.schedule()
  }

  private final class Beat {
    let every: Int
    private weak var link: ProxyLink?
    private var stopped = false
    private let gate = NSLock()

    init(_ every: Int, _ link: ProxyLink) {
      self.every = every
      self.link = link
    }

    func schedule() {
      gate.lock()
      defer { gate.unlock() }
      if stopped {
        return
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(every)) { [weak self] in
        ProxyLink.spawn { self?.run() }
      }
    }

    func stop() {
      gate.lock()
      stopped = true
      gate.unlock()
    }

    private func run() {
      gate.lock()
      let live = !stopped
      gate.unlock()
      guard live, let link = link else {
        return
      }
      link.locked { () -> Void in
        for s in link.sessions.values {
          link.followLocked(s)
        }
      }
      link.flush()
      link.eachSession { link.post($0, []) }
      schedule()
    }
  }

  private func stopTimersLocked() {
    flushTimer = nil
    beat?.stop()
    beat = nil
  }

  private func eachSession(_ fn: @escaping (String) -> Void) {
    let ids: [String] = locked { sessions.values.map { $0.id } }
    ProxyLink.parallel(ids.map { id in { fn(id) } })
  }

  // --- the wire ---

  /// One call to the proxy, read whole within the timeout.
  private func call(
    _ method: String, _ path: String, _ headers: [String: String], _ body: [UInt8]?,
    _ timeout: Int
  ) throws -> Reply {
    let ex = try startExchange(method, path, headers, body, timeout, nil)
    let text = try ex.readWhole()
    return Reply(status: ex.status, pairs: ex.pairs, body: text)
  }

  private func startExchange(
    _ method: String, _ path: String, _ headers: [String: String], _ body: [UInt8]?,
    _ timeout: Int, _ cancelled: (() -> Bool)?
  ) throws -> Exchange {
    let (at, held): (Attach.Base?, String?) = locked { (base, token) }
    guard let at = at else {
      throw WireError.broken("no proxy URL")
    }
    return try Exchange.start(
      at, method, path, Attach.wireHeaders(held ?? "", path, headers), body, timeout, cancelled)
  }

  static func unanswered(_ err: Error, _ cancelled: (() -> Bool)?) -> Forwarded {
    if (cancelled?() ?? false) || isAborted(err) {
      return .aborted
    }
    return .lost(delivered: !undelivered(err), message: describe(err))
  }

  static func isAborted(_ err: Error) -> Bool {
    if case .aborted? = err as? WireError {
      return true
    }
    return false
  }

  // Refused before a byte left the process, so a direct send cannot repeat it.
  static func undelivered(_ err: Error) -> Bool {
    return ["ECONNREFUSED", "ENOTFOUND", "EHOSTUNREACH", "ENETUNREACH", "EADDRNOTAVAIL"]
      .contains(describe(err))
  }

  /// Node's code for a socket error where there is one, as the canonical gives.
  static func describe(_ err: Error) -> String {
    guard let wire = err as? WireError else {
      return "\(err)"
    }
    switch wire {
    case .timedOut: return "timed out"
    case .hungUp: return "ECONNRESET"
    case .notFound: return "ENOTFOUND"
    case .cutShort: return "answer cut short"
    case .aborted: return "request aborted"
    case .broken(let message): return message
    case .errno(let code): return errnoName(code)
    }
  }

  static func errnoName(_ code: Int32) -> String {
    switch code {
    case ECONNREFUSED: return "ECONNREFUSED"
    case ECONNRESET: return "ECONNRESET"
    case EHOSTUNREACH: return "EHOSTUNREACH"
    case ENETUNREACH: return "ENETUNREACH"
    case EADDRNOTAVAIL: return "EADDRNOTAVAIL"
    case EPIPE: return "EPIPE"
    case ETIMEDOUT: return "ETIMEDOUT"
    default: return String(cString: strerror(code))
    }
  }

  static func env(_ name: String) -> String? {
    guard let raw = getenv(name) else {
      return nil
    }
    return String(cString: raw)
  }

  static func clock() -> UInt64 {
    return DispatchTime.now().uptimeNanoseconds
  }

  // Blocking socket work runs on threads of its own, never on a dispatch queue.
  static func spawn(_ work: @escaping () -> Void) {
    let job = Job(work)
    Thread.detachNewThread { job.run() }
  }

  private final class Job: @unchecked Sendable {
    let run: () -> Void

    init(_ run: @escaping () -> Void) {
      self.run = run
    }
  }

  static func parallel(_ calls: [() -> Void]) {
    if calls.isEmpty {
      return
    }
    if 1 == calls.count {
      calls[0]()
      return
    }
    let all = calls.map { call -> Pending<Bool> in
      let done = Pending<Bool>()
      spawn {
        call()
        done.complete(true)
      }
      return done
    }
    for done in all {
      _ = done.wait()
    }
  }
}

/// A value one thread waits on and another settles, once.
final class Pending<T> {
  private let cond = NSCondition()
  private var value: T?
  private var settled = false

  func complete(_ value: T) {
    cond.lock()
    if !settled {
      self.value = value
      settled = true
      cond.broadcast()
    }
    cond.unlock()
  }

  func wait() -> T {
    cond.lock()
    defer { cond.unlock() }
    while !settled {
      cond.wait()
    }
    return value!
  }

  func wait(_ ms: Int, _ otherwise: T) -> T {
    let until = Date(timeIntervalSinceNow: Double(max(0, ms)) / 1000)
    cond.lock()
    defer { cond.unlock() }
    while !settled {
      if !cond.wait(until: until) {
        break
      }
    }
    return settled ? value! : otherwise
  }
}

/// Why an exchange with the proxy ended without an answer.
enum WireError: Error {
  case errno(Int32)
  case notFound
  case timedOut
  case cutShort
  case hungUp
  case aborted
  case broken(String)
}

/// One address a lookup gave, copied out of the resolver's list.
struct Address {
  let family: Int32
  let type: Int32
  let proto: Int32
  var storage = sockaddr_storage()
  let size: socklen_t

  init(_ ai: addrinfo) {
    family = ai.ai_family
    type = ai.ai_socktype
    proto = ai.ai_protocol
    size = min(ai.ai_addrlen, socklen_t(MemoryLayout<sockaddr_storage>.size))
    let from = UnsafeRawBufferPointer(start: ai.ai_addr, count: Int(size))
    withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: from) }
  }
}

/// One call: its own connection, the request, and the answer's framing,
/// refused as Node's parser refuses it, since the canonical reads no other.
final class Exchange {
  static let headMax = 65536
  static let readSize = 16384

  /// How a name is looked up: the system's resolver, but in tests.
  static var lookup: (String, Int) throws -> [Address] = { try addresses($0, $1, 0) }

  static func addresses(_ host: String, _ port: Int, _ flags: Int32) throws -> [Address] {
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = Sys.stream
    hints.ai_flags = flags
    var list: UnsafeMutablePointer<addrinfo>? = nil
    guard 0 == getaddrinfo(host, String(port), &hints, &list), let first = list else {
      throw WireError.notFound
    }
    defer { freeaddrinfo(first) }
    var out: [Address] = []
    var next: UnsafeMutablePointer<addrinfo>? = first
    while let ai = next {
      out.append(Address(ai.pointee))
      next = ai.pointee.ai_next
    }
    return out
  }

  private static let crlf: [UInt8] = [13, 10]
  private static let blank: [UInt8] = [13, 10, 13, 10]

  private var fd: Int32 = -1
  private var buf: [UInt8] = []
  private var head = 0
  private var heard = false
  private var framing = "close"
  private var left: Int64 = 0
  private var done = false
  private var until: UInt64?
  private let idle: UInt64
  private let cancelled: (() -> Bool)?
  private(set) var status = 0
  private(set) var pairs: [String] = []

  private init(_ timeout: Int, _ cancelled: (() -> Bool)?) {
    let span = UInt64(max(1, timeout)) * 1_000_000
    idle = span
    until = ProxyLink.clock() + span
    self.cancelled = cancelled
  }

  deinit {
    close()
  }

  static func start(
    _ base: Attach.Base, _ method: String, _ path: String, _ headers: [String: String],
    _ body: [UInt8]?, _ timeout: Int, _ cancelled: (() -> Bool)?
  ) throws -> Exchange {
    let ex = Exchange(timeout, cancelled)
    do {
      if base.secure {
        throw WireError.broken("swift attaches over http only")
      }
      let bytes = try request(base, method, path, headers, body)
      try ex.connect(base)
      try ex.transmit(bytes)
      try ex.readHead(method)
    } catch {
      ex.close()
      throw error
    }
    return ex
  }

  /// The answer is relayed: each read is bounded, the whole is not.
  func relayed() {
    until = nil
  }

  func readWhole() throws -> [UInt8] {
    defer { close() }
    var out: [UInt8] = []
    while let data = try pull(Exchange.readSize) {
      out += data
    }
    return out
  }

  func close() {
    done = true
    if 0 <= fd {
      Sys.close(fd)
      fd = -1
    }
  }

  // The proxy is reached directly, whatever the environment's proxy settings.
  private func connect(_ base: Attach.Base) throws {
    var host = base.host
    if host.hasPrefix("[") && host.hasSuffix("]") {
      host = String(host.dropFirst().dropLast())
    }
    var last: Error = WireError.notFound
    for var one in try resolve(host, base.port) {
      let sock = Sys.socket(one.family, one.type, one.proto)
      if 0 > sock {
        last = WireError.errno(errno)
        continue
      }
      Sys.prepare(sock)
      fd = sock
      let size = one.size
      let started = withUnsafeMutablePointer(to: &one.storage) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Sys.connect(sock, $0, size) }
      }
      if 0 == started {
        return
      }
      var code = errno
      if EINPROGRESS == code || EINTR == code {
        try waitFor(Int16(POLLOUT))
        code = Sys.pending(sock)
        if 0 == code {
          return
        }
      }
      Sys.close(sock)
      fd = -1
      last = WireError.errno(code)
    }
    throw last
  }

  private func transmit(_ bytes: [UInt8]) throws {
    var sent = 0
    while sent < bytes.count {
      let count = bytes.withUnsafeBytes { raw in
        Sys.send(fd, raw.baseAddress! + sent, bytes.count - sent)
      }
      if 0 < count {
        sent += count
        continue
      }
      let code = errno
      if EAGAIN == code || EWOULDBLOCK == code {
        try waitFor(Int16(POLLOUT))
      } else if EINTR != code {
        throw WireError.errno(code)
      }
    }
  }

  // The system resolver takes no deadline, so a name is looked up on a
  // thread of its own, waited for only as long as the time left.
  private func resolve(_ host: String, _ port: Int) throws -> [Address] {
    if let found = try? Exchange.addresses(host, port, AI_NUMERICHOST) {
      return found
    }
    let found = Pending<Result<[Address], Error>?>()
    let lookup = Exchange.lookup
    ProxyLink.spawn { found.complete(Result { try lookup(host, port) }) }
    let started = ProxyLink.clock()
    while true {
      if let result = found.wait(Int(try slice(started)), nil) {
        return try result.get()
      }
    }
  }

  private func waitFor(_ events: Int16) throws {
    let started = ProxyLink.clock()
    while true {
      let ms = try slice(started)
      var poll = pollfd(fd: fd, events: events, revents: 0)
      let ready = Sys.poll(&poll, ms)
      if 0 < ready {
        return
      }
      if 0 > ready && EINTR != errno {
        throw WireError.errno(errno)
      }
    }
  }

  // The tighter of the overall deadline and the per-read bound, in slices
  // short enough to see the caller's signal.
  private func slice(_ started: UInt64) throws -> Int32 {
    if cancelled?() ?? false {
      throw WireError.aborted
    }
    let now = ProxyLink.clock()
    var remaining = idle > now - started ? idle - (now - started) : 0
    if let until = until {
      remaining = min(remaining, until > now ? until - now : 0)
    }
    if 0 == remaining {
      throw WireError.timedOut
    }
    return Int32(min(remaining / 1_000_000 + 1, nil == cancelled ? 1000 : 20))
  }

  private func readHead(_ method: String) throws {
    while true {
      guard let at = find(Exchange.blank) else {
        if Exchange.headMax < buffered {
          throw WireError.broken("answer head too long")
        }
        if !(try fill()) {
          throw heard ? WireError.cutShort : WireError.hungUp
        }
        continue
      }
      try parse(take(at + Exchange.blank.count))
      if !(100...199).contains(status) {
        break
      }
    }
    try frame(method)
  }

  // Header bytes read as Latin-1, as the other ports' clients read them.
  private func parse(_ lines: [UInt8]) throws {
    let rows = Exchange.latin1(lines).components(separatedBy: "\r\n")
    guard let code = Exchange.statusOf(rows[0]) else {
      throw WireError.broken("not an HTTP answer")
    }
    status = code
    pairs = []
    for row in rows.dropFirst() where !row.isEmpty {
      guard let colon = row.firstIndex(of: ":"), colon != row.startIndex else {
        throw WireError.broken("a malformed header")
      }
      let name = Exchange.trim(String(row[..<colon]))
      if name.isEmpty {
        throw WireError.broken("a malformed header")
      }
      pairs.append(name)
      pairs.append(Exchange.trim(String(row[row.index(after: colon)...])))
    }
  }

  private func frame(_ method: String) throws {
    let coding = Attach.header(pairs, "transfer-encoding")
    var length: String? = nil
    var index = 0
    while index + 1 < pairs.count {
      if "content-length" == pairs[index].lowercased() {
        if nil != length {
          throw WireError.broken("a repeated content-length")
        }
        length = pairs[index + 1]
      }
      index += 2
    }
    if nil != coding && nil != length {
      throw WireError.broken("a content-length beside a transfer-encoding")
    }
    if "HEAD" == method || 204 == status || 304 == status {
      close()
    } else if let coding = coding {
      let last = coding.split(separator: ",", omittingEmptySubsequences: false).last ?? ""
      if "chunked" == Exchange.trim(String(last)).lowercased() {
        framing = "chunked"
        left = -1
      }
    } else if let length = length {
      guard Exchange.digits(length, 18, false), let count = Int64(length) else {
        throw WireError.broken("a malformed content-length")
      }
      framing = "length"
      left = count
      if 0 == left {
        close()
      }
    }
  }

  private func pull(_ max: Int) throws -> [UInt8]? {
    if done {
      return nil
    }
    var data: [UInt8]?
    if "length" == framing {
      data = try some(Int(min(Int64(max), left)))
      left -= Int64(data!.count)
    } else if "chunked" == framing {
      data = try chunk(max)
    } else {
      let drained = try 0 == buffered && !fill()
      data = drained ? nil : take(min(max, buffered))
    }
    if nil == data || ("length" == framing && 0 == left) {
      close()
    }
    return data
  }

  private func chunk(_ max: Int) throws -> [UInt8]? {
    if 0 >= left {
      if 0 == left {
        _ = try line()
      }
      let size = Exchange.trim(String(try line().split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]))
      guard Exchange.digits(size, 15, true), let count = Int64(size, radix: 16) else {
        throw WireError.broken("a malformed chunk size")
      }
      left = count
      if 0 == left {
        // Trailers are not carried.
        while !(try line()).isEmpty {}
        return nil
      }
    }
    let data = try some(Int(min(Int64(max), left)))
    left -= Int64(data.count)
    return data
  }

  private func line() throws -> String {
    while true {
      if let at = find(Exchange.crlf) {
        let row = take(at + Exchange.crlf.count)
        return Exchange.latin1(Array(row[0..<at]))
      }
      if Exchange.headMax < buffered {
        throw WireError.broken("answer line too long")
      }
      if !(try fill()) {
        throw WireError.cutShort
      }
    }
  }

  private func some(_ max: Int) throws -> [UInt8] {
    if try 0 == buffered && !fill() {
      throw WireError.cutShort
    }
    return take(min(max, buffered))
  }

  private var buffered: Int {
    return buf.count - head
  }

  private func find(_ pattern: [UInt8]) -> Int? {
    var index = head
    while index + pattern.count <= buf.count {
      var matched = 0
      while matched < pattern.count && buf[index + matched] == pattern[matched] {
        matched += 1
      }
      if matched == pattern.count {
        return index - head
      }
      index += 1
    }
    return nil
  }

  private func take(_ count: Int) -> [UInt8] {
    let out = Array(buf[head..<(head + count)])
    head += count
    if head == buf.count {
      buf.removeAll(keepingCapacity: true)
      head = 0
    }
    return out
  }

  private func fill() throws -> Bool {
    if Exchange.readSize < head {
      buf.removeSubrange(0..<head)
      head = 0
    }
    var chunk = [UInt8](repeating: 0, count: Exchange.readSize)
    while true {
      if cancelled?() ?? false {
        throw WireError.aborted
      }
      if let until = until, ProxyLink.clock() >= until {
        throw WireError.timedOut
      }
      let count = chunk.withUnsafeMutableBytes { raw in
        Sys.recv(fd, raw.baseAddress!, Exchange.readSize)
      }
      if 0 < count {
        buf += chunk[0..<count]
        heard = true
        return true
      }
      if 0 == count {
        return false
      }
      let code = errno
      if EAGAIN == code || EWOULDBLOCK == code {
        try waitFor(Int16(POLLIN))
      } else if EINTR != code {
        throw WireError.errno(code)
      }
    }
  }

  private static func request(
    _ base: Attach.Base, _ method: String, _ path: String, _ headers: [String: String],
    _ body: [UInt8]?
  ) throws -> [UInt8] {
    var text = method + " " + base.path + path + " HTTP/1.1\r\n"
    text += "host: " + (try field(base.authority)) + "\r\n"
    for name in headers.keys.sorted() {
      text += (try field(name)) + ": " + (try field(headers[name] ?? "")) + "\r\n"
    }
    if let body = body {
      text += "content-length: \(body.count)\r\n"
    }
    text += "connection: close\r\n\r\n"
    return Array(text.utf8) + (body ?? [])
  }

  private static func field(_ text: String) throws -> String {
    if text.unicodeScalars.contains(where: { "\r" == $0 || "\n" == $0 || "\0" == $0 }) {
      throw WireError.broken("a header holds a line break")
    }
    return text
  }

  static func latin1(_ bytes: [UInt8]) -> String {
    var out = String.UnicodeScalarView()
    out.append(contentsOf: bytes.map { Unicode.Scalar($0) })
    return String(out)
  }

  // `HTTP/d.d ddd`, then nothing or a space and a reason on one line.
  static func statusOf(_ row: String) -> Int? {
    let s = Array(row.unicodeScalars)
    let digit: (Unicode.Scalar) -> Bool = { (0x30...0x39).contains($0.value) }
    guard 12 <= s.count, "HTTP/" == String(String.UnicodeScalarView(s[0..<5])),
      digit(s[5]), "." == s[6], digit(s[7]), " " == s[8], digit(s[9]), digit(s[10]), digit(s[11])
    else {
      return nil
    }
    if 12 < s.count
      && (" " != s[12] || s[13...].contains { "\n" == $0 || "\r" == $0 || "\u{85}" == $0 })
    {
      return nil
    }
    return Int(String(String.UnicodeScalarView(s[9..<12])))
  }

  // Java's trim: every character at or below a space.
  static func trim(_ text: String) -> String {
    let scalars = Array(text.unicodeScalars)
    guard let first = scalars.firstIndex(where: { $0.value > 0x20 }),
      let last = scalars.lastIndex(where: { $0.value > 0x20 })
    else {
      return ""
    }
    return String(String.UnicodeScalarView(scalars[first...last]))
  }

  static func digits(_ text: String, _ most: Int, _ hex: Bool) -> Bool {
    let scalars = Array(text.unicodeScalars)
    return !scalars.isEmpty && scalars.count <= most
      && scalars.allSatisfy {
        (0x30...0x39).contains($0.value)
          || (hex && ((0x41...0x46).contains($0.value) || (0x61...0x66).contains($0.value)))
      }
  }
}

// The C calls, by module: the exchange's own methods would shadow them.
enum Sys {
  #if canImport(Glibc)
    static let stream = Int32(SOCK_STREAM.rawValue)
  #else
    static let stream = SOCK_STREAM
  #endif

  static func socket(_ family: Int32, _ type: Int32, _ proto: Int32) -> Int32 {
    #if canImport(Glibc)
      return Glibc.socket(family, type, proto)
    #else
      return Darwin.socket(family, type, proto)
    #endif
  }

  // Non-blocking, no SIGPIPE, and no delay on small writes.
  static func prepare(_ fd: Int32) {
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    var one: Int32 = 1
    let size = socklen_t(MemoryLayout<Int32>.size)
    _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &one, size)
    #if canImport(Darwin)
      _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, size)
    #endif
  }

  static func connect(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>?, _ len: socklen_t) -> Int32 {
    #if canImport(Glibc)
      return Glibc.connect(fd, addr, len)
    #else
      return Darwin.connect(fd, addr, len)
    #endif
  }

  /// The error a non-blocking connect settled with.
  static func pending(_ fd: Int32) -> Int32 {
    var code: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    if 0 > getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &len) {
      return errno
    }
    return code
  }

  static func send(_ fd: Int32, _ data: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Glibc)
      return Glibc.send(fd, data, count, Int32(MSG_NOSIGNAL))
    #else
      return Darwin.send(fd, data, count, 0)
    #endif
  }

  static func recv(_ fd: Int32, _ into: UnsafeMutableRawPointer, _ count: Int) -> Int {
    #if canImport(Glibc)
      return Glibc.recv(fd, into, count, 0)
    #else
      return Darwin.recv(fd, into, count, 0)
    #endif
  }

  static func poll(_ one: inout pollfd, _ ms: Int32) -> Int32 {
    #if canImport(Glibc)
      return Glibc.poll(&one, 1, ms)
    #else
      return Darwin.poll(&one, 1, ms)
    #endif
  }

  static func close(_ fd: Int32) {
    #if canImport(Glibc)
      _ = Glibc.close(fd)
    #else
      _ = Darwin.close(fd)
    #endif
  }
}
