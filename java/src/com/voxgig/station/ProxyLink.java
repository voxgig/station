// The link to the local proxy, a port of ProxyLink in
// typescript/src/attach.ts. One lock stands in for the canonical's single
// thread; a warning waits for its release, as the event it emits comes back
// to queueEvent through the buffer's tap. Each call has a connection of its
// own, so its deadline holds the one socket the answer is read from.

package com.voxgig.station;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Proxy;
import java.net.Socket;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.net.UnknownHostException;
import java.nio.charset.Charset;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.CancellationException;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionException;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.locks.ReentrantLock;
import java.util.function.Consumer;
import java.util.function.Supplier;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import javax.net.ssl.SSLParameters;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.SSLSocketFactory;

@SuppressWarnings("unchecked")
final class ProxyLink {

  // The timer only closes a socket, reads a signal, or hands work to the pool.
  private static final ExecutorService POOL = Executors.newCachedThreadPool(daemon("station-link"));
  private static final ScheduledThreadPoolExecutor TIMER = timer();
  private static final SecureRandom RANDOM = new SecureRandom();

  private static final Pattern STATUS_LINE = Pattern.compile("HTTP/\\d\\.\\d (\\d{3})(?: .*)?");
  private static final Pattern DIGITS = Pattern.compile("[0-9]{1,18}");
  private static final Pattern HEXITS = Pattern.compile("[0-9a-fA-F]{1,15}");

  // Node's codes, by the text the platform gives a socket error.
  private static final String[][] ERRNO = {
    {"Connection refused", "ECONNREFUSED"},
    {"Connection reset", "ECONNRESET"},
    {"No route to host", "EHOSTUNREACH"},
    {"Network is unreachable", "ENETUNREACH"},
    {"Cannot assign requested address", "EADDRNOTAVAIL"},
    {"Broken pipe", "EPIPE"},
    {"Connection timed out", "ETIMEDOUT"},
  };

  private static final List<String> UNDELIVERED =
      List.of("ECONNREFUSED", "ENOTFOUND", "EHOSTUNREACH", "ENETUNREACH", "EADDRNOTAVAIL");

  static final class Binding {
    final String state;
    final String resolve;
    final double ttlSeconds;
    final double grantTtlSeconds;
    final String grant;
    final Object carries;
    // What the long-poll holds from; an approval or a revocation moves it.
    final Double version;

    Binding(Object raw) {
      Map<String, Object> fields = raw instanceof Map ? (Map<String, Object>) raw : Map.of();
      state = fields.get("state") instanceof String ? (String) fields.get("state") : "";
      resolve = fields.get("resolve") instanceof String ? (String) fields.get("resolve") : "library";
      ttlSeconds = seconds(fields.get("ttlSeconds"));
      grantTtlSeconds = seconds(fields.get("grantTtlSeconds"));
      grant = fields.get("grant") instanceof String ? (String) fields.get("grant") : null;
      carries = fields.get("carries");
      version = fields.get("version") instanceof Number
          ? ((Number) fields.get("version")).doubleValue() : null;
    }

    private static double seconds(Object raw) {
      return raw instanceof Number ? ((Number) raw).doubleValue() : 0;
    }
  }

  // A create() clone runs under its own ref; instance is the declared one the
  // proxy's config names (design 6.1).
  static final class Session {
    final String id;
    final String ref;
    final String instance;
    final Binding binding;
    final long at;
    final long seq;
    CompletableFuture<Void> poll;

    Session(String id, String ref, String instance, Binding binding, long at, long seq) {
      this.id = id;
      this.ref = ref;
      this.instance = instance;
      this.binding = binding;
      this.at = at;
      this.seq = seq;
    }

    void unfollow() {
      if (null != poll) {
        poll.complete(null);
        poll = null;
      }
    }
  }

  private static final class Known {
    final Map<String, Object> descriptor;
    final String instance;

    Known(Map<String, Object> descriptor, String instance) {
      this.descriptor = descriptor;
      this.instance = instance;
    }
  }

  /**
   * What a forward came to, by kind: response, refused, lost, aborted by the
   * caller's signal, or failed reading a relayed body.
   */
  static final class Forwarded {
    final String kind;
    final Map<String, Object> response;
    final int status;
    final String refused;
    final String message;
    final boolean delivered;
    final IOException err;

    private Forwarded(String kind, Map<String, Object> response, int status, String refused,
        String message, boolean delivered, IOException err) {
      this.kind = kind;
      this.response = response;
      this.status = status;
      this.refused = refused;
      this.message = message;
      this.delivered = delivered;
      this.err = err;
    }

    static Forwarded response(int status, Map<String, Object> response) {
      return new Forwarded("response", response, status, null, null, false, null);
    }

    static Forwarded refused(String code, String message) {
      return new Forwarded("refused", null, 0, code, message, false, null);
    }

    static Forwarded lost(boolean delivered, String message) {
      return new Forwarded("lost", null, 0, null, message, delivered, null);
    }

    static Forwarded aborted() {
      return new Forwarded("aborted", null, 0, null, null, false, null);
    }

    static Forwarded failed(IOException err) {
      return new Forwarded("failed", null, 0, null, null, false, err);
    }

    Attach.Outcome outcome() {
      return "lost".equals(kind) ? Attach.Outcome.lost(delivered) : Attach.Outcome.refused(refused);
    }
  }

  static final class Reply {
    final int status;
    final List<String> pairs;
    final byte[] body;

    Reply(int status, List<String> pairs, byte[] body) {
      this.status = status;
      this.pairs = pairs;
      this.body = body;
    }
  }

  private final ReentrantLock lock = new ReentrantLock();
  private final List<String> warns = new ArrayList<>();
  private final Consumer<String> warn;
  private final String app;
  private final String mode;

  private String state = "probing";
  private String cause = "";
  private String url = "";
  private Attach.Base base;
  private String token;
  private CompletableFuture<Boolean> probing;
  private boolean everAttached;
  private long nextProbe = System.nanoTime();
  private int backoff = Attach.BACKOFF_MIN;

  private final Map<String, Known> known = new HashMap<>();
  private Map<String, Session> sessions = new HashMap<>();
  private Map<String, CompletableFuture<Session>> registering = new HashMap<>();
  private long seq;

  private final ArrayDeque<String[]> queue = new ArrayDeque<>();
  private long drops;
  private CompletableFuture<Void> flushing;
  private boolean closing;
  private Timer flushTimer;
  private Beat beat;

  private static final class Timer {
    ScheduledFuture<?> future;

    void cancel() {
      if (null != future) {
        future.cancel(false);
      }
    }
  }

  ProxyLink(String proxy, Consumer<String> warn, String app) {
    this.warn = warn;
    this.app = null == app ? "" : app;
    this.mode = "require".equals(proxy) ? "require" : "auto";
    lock.lock();
    try {
      token = Attach.readToken();
      Attach.Opening open = Attach.opening(proxy, System.getenv("VOXGIG_STATION_URL"), null != token);
      if (!"off".equals(open.link)) {
        url = open.url;
      }
      base = Attach.httpBase(url);
      if ("off".equals(open.link)) {
        state = "closed";
      } else if ("solo".equals(open.link)) {
        soloLocked(open.cause);
      } else {
        probeLocked();
      }
    } finally {
      unlock();
    }
  }

  private void unlock() {
    List<String> due = null;
    if (1 == lock.getHoldCount() && !warns.isEmpty()) {
      due = new ArrayList<>(warns);
      warns.clear();
    }
    lock.unlock();
    if (null != due) {
      for (String one : due) {
        warn.accept(one);
      }
    }
  }

  String url() {
    return url;
  }

  /** The state route() reads; a probe that outlived its wait counts as failed once settled. */
  String linkState(boolean settled) {
    lock.lock();
    try {
      if ("closed".equals(state) || (settled && "probing".equals(state))) {
        return "solo";
      }
      return state;
    } finally {
      unlock();
    }
  }

  boolean isAttached() {
    lock.lock();
    try {
      return "attached".equals(state);
    } finally {
      unlock();
    }
  }

  String currentCause() {
    lock.lock();
    try {
      return cause;
    } finally {
      unlock();
    }
  }

  /** Attached within the wait? A probe that already failed answers at once. */
  boolean attached(int wait) {
    CompletableFuture<Boolean> pending;
    lock.lock();
    try {
      maybeReprobeLocked();
      if ("attached".equals(state)) {
        return true;
      }
      pending = probing;
    } finally {
      unlock();
    }
    return null != pending && Boolean.TRUE.equals(within(pending, wait, false));
  }

  void bind(String ref, Map<String, Object> descriptor, String instance) {
    lock.lock();
    try {
      known.put(ref, new Known(descriptor, null == instance ? ref : instance));
      if ("attached".equals(state)) {
        sessionStartLocked(ref);
      }
    } finally {
      unlock();
    }
  }

  /** A lost proxy is probed again, with backoff, without making anyone wait. */
  void poke() {
    lock.lock();
    try {
      maybeReprobeLocked();
    } finally {
      unlock();
    }
  }

  Session session(String ref, int wait) {
    CompletableFuture<Session> pending;
    lock.lock();
    try {
      Session have = sessions.get(ref);
      if (null != have) {
        return have;
      }
      pending = sessionStartLocked(ref);
    } finally {
      unlock();
    }
    return within(pending, wait, null);
  }

  /** A fresh session and grant (station-attach.md §3: a grant renews only by re-registering). */
  Session renew(String ref) {
    Session old;
    lock.lock();
    try {
      old = sessions.remove(ref);
      if (null != old) {
        old.unfollow();
      }
    } finally {
      unlock();
    }
    if (null != old) {
      spawn(() -> end(old.id));
    }
    return session(ref, Attach.ATTACH_WAIT);
  }

  boolean ageing(Session s) {
    double ttl = s.binding.grantTtlSeconds;
    return 0 < ttl && System.nanoTime() - s.at > (long) (ttl * 1e9 * 2 / 3);
  }

  /** Lost after attaching (design 14): solo now, and probe again with backoff. */
  void lose(String why) {
    lock.lock();
    try {
      loseLocked(why);
    } finally {
      unlock();
    }
  }

  void queueEvent(Map<String, Object> event, String ref) {
    lock.lock();
    try {
      if ("closed".equals(state)
          || ("solo".equals(state) && !Attach.reprobes(mode, everAttached))) {
        return;
      }
      queue.addLast(new String[] {Attach.json(event), ref});
      while (queue.size() > Attach.QUEUE_MAX) {
        queue.removeFirst();
        drops++;
      }
      scheduleFlushLocked();
    } finally {
      unlock();
    }
  }

  Map<String, Object> status() {
    lock.lock();
    try {
      Map<String, Object> out = new LinkedHashMap<>();
      out.put("url", url);
      out.put("state", state);
      if (!cause.isEmpty()) {
        out.put("cause", cause);
      }
      List<Map<String, Object>> rows = new ArrayList<>();
      for (Session s : sessions.values()) {
        Map<String, Object> row = new LinkedHashMap<>();
        row.put("instance", s.ref);
        row.put("state", s.binding.state);
        row.put("resolve", s.binding.resolve);
        rows.add(row);
      }
      rows.sort((a, b) -> ((String) a.get("instance")).compareTo((String) b.get("instance")));
      out.put("sessions", rows);
      Map<String, Object> events = new LinkedHashMap<>();
      events.put("queued", queue.size());
      events.put("dropped", drops);
      out.put("events", events);
      return out;
    } finally {
      unlock();
    }
  }

  void close() {
    String was;
    lock.lock();
    try {
      if ("closed".equals(state)) {
        return;
      }
      was = state;
      closing = true;
      stopTimersLocked();
      for (Session s : sessions.values()) {
        s.unfollow();
      }
    } finally {
      unlock();
    }

    if ("attached".equals(was)) {
      CompletableFuture<Void> done = new CompletableFuture<>();
      spawn(() -> {
        try {
          flush();
          List<CompletableFuture<Session>> inFlight;
          lock.lock();
          try {
            inFlight = new ArrayList<>(registering.values());
          } finally {
            unlock();
          }
          eachSession(this::end);
          // A registration still in flight ends its own session.
          for (CompletableFuture<Session> one : inFlight) {
            settled(one);
          }
        } finally {
          done.complete(null);
        }
      });
      within(done, Attach.CLOSE_WAIT, null);
    }

    lock.lock();
    try {
      state = "closed";
      sessions = new HashMap<>();
    } finally {
      unlock();
    }
  }

  /** One operation through POST /v1/forward (station-attach.md §4 and §5). */
  Forwarded forward(Session s, String corr, Map<String, Object> env, String grant,
      List<String> redact, String credential, Future<?> signal, boolean streams) {
    if (signalled(signal)) {
      return Forwarded.aborted();
    }
    Map<String, String> headers =
        Attach.forwardHeaders(s.id, s.instance, corr, grant, redact, credential);
    Exchange ex;
    try {
      ex = startExchange("POST", "/v1/forward", headers,
          Attach.json(env).getBytes(StandardCharsets.UTF_8), Attach.FORWARD_TIMEOUT, signal);
    } catch (IOException err) {
      return unanswered(err, signal);
    }

    if (null == Attach.rawHeader(ex.pairs, "station-status")) {
      byte[] text;
      try {
        text = ex.readWhole();
      } catch (IOException err) {
        return unanswered(err, signal);
      }
      Attach.Answer answer = Attach.answerOf(ex.pairs, text);
      if ("lost".equals(answer.kind)) {
        return Forwarded.lost(true,
            "proxy answered " + ex.status + " without an upstream status");
      }
      return Forwarded.refused(answer.code, answer.message);
    }

    // A relayed body may outlast the deadline; the caller's signal still holds.
    ex.deadline.relayed();
    Attach.Answer answer = Attach.answerOf(ex.pairs, null);
    if ("refused".equals(answer.kind)) {
      ex.close();
      return Forwarded.refused(answer.code, answer.message);
    }
    Map<String, Object> upheaders = headerMap(answer.headers);
    // As the SDK's own fetcher: a raw success is a stream, anything else is read whole.
    boolean asStream = streams && answer.status < 300;
    if (answer.empty) {
      ex.close();
      return Forwarded.response(answer.status, asStream
          ? unread(answer.status, upheaders, InputStream.nullInputStream())
          : fetched(answer.status, upheaders, new byte[0]));
    }
    if (asStream) {
      return Forwarded.response(answer.status, unread(answer.status, upheaders, new Relayed(ex)));
    }
    byte[] text;
    try {
      text = ex.readWhole();
    } catch (IOException err) {
      return signalled(signal) || err instanceof Aborted ? Forwarded.aborted() : Forwarded.failed(err);
    }
    return Forwarded.response(answer.status, fetched(answer.status, upheaders, text));
  }

  // --- the state machine ---

  private void loseLocked(String why) {
    if (!"attached".equals(state)) {
      return;
    }
    for (Session s : sessions.values()) {
      s.unfollow();
    }
    sessions = new HashMap<>();
    registering = new HashMap<>();
    soloLocked(why);
  }

  private CompletableFuture<Session> sessionStartLocked(String ref) {
    CompletableFuture<Session> have = registering.get(ref);
    if (null != have) {
      return have;
    }
    CompletableFuture<Session> pending = new CompletableFuture<>();
    registering.put(ref, pending);
    spawn(() -> {
      Session s = null;
      try {
        s = register(ref, pending);
      } finally {
        lock.lock();
        try {
          settledLocked(ref, pending);
        } finally {
          unlock();
        }
        pending.complete(s);
      }
    });
    return pending;
  }

  private void settledLocked(String ref, CompletableFuture<Session> registration) {
    if (registering.get(ref) == registration) {
      registering.remove(ref);
    }
  }

  private void soloLocked(String why) {
    state = "solo";
    cause = why;
    stopTimersLocked();
    if (Attach.reprobes(mode, everAttached)) {
      nextProbe = System.nanoTime() + backoff * 1_000_000L;
      backoff = Attach.nextBackoff(backoff);
    }
    warns.add(why);
  }

  private void maybeReprobeLocked() {
    if (!"solo".equals(state) || null == base) {
      return;
    }
    if (!Attach.reprobes(mode, everAttached) || System.nanoTime() - nextProbe < 0) {
      return;
    }
    // A proxy started since the last probe may have written the token, or a new one.
    token = Attach.readToken();
    if (null == token) {
      failedLocked("not found");
      return;
    }
    state = "probing";
    probeLocked();
  }

  // Nothing the far end sends may break the probe: nobody waits on it under auto.
  private void probeLocked() {
    CompletableFuture<Boolean> pending = new CompletableFuture<>();
    probing = pending;
    String held = token;
    spawn(() -> {
      boolean ok = false;
      try {
        ok = probeOnce(held);
      } catch (RuntimeException err) {
        lock.lock();
        try {
          ok = failedLocked("not found: " + describe(err));
        } finally {
          unlock();
        }
      } finally {
        pending.complete(ok);
      }
    });
  }

  private boolean probeOnce(String held) {
    byte[] random = new byte[32];
    RANDOM.nextBytes(random);
    String nonce = Attach.hex(random);
    Attach.ProbeCall ask = Attach.probeRequest(held, nonce);
    Reply reply;
    try {
      reply = call(ask.method, ask.path, ask.headers, null, Attach.PROBE_TIMEOUT);
    } catch (IOException err) {
      String none = Attach.verdict(held, nonce, null).cause;
      lock.lock();
      try {
        return failedLocked(undelivered(err) ? none : none + ": " + describe(err));
      } finally {
        unlock();
      }
    }
    Attach.Verdict answer = Attach.verdict(held, nonce, new Attach.Health(reply.status,
        Attach.rawHeader(reply.pairs, "station-proof"),
        new String(reply.body, StandardCharsets.UTF_8)));

    lock.lock();
    try {
      if ("solo".equals(answer.link)) {
        return failedLocked(answer.cause);
      }
      if ("closed".equals(state) || closing) {
        return false;
      }
      state = "attached";
      cause = "";
      everAttached = true;
      backoff = Attach.BACKOFF_MIN;
      List<String> refs = new ArrayList<>(known.keySet());
      Collections.sort(refs);
      for (String ref : refs) {
        sessionStartLocked(ref);
      }
      startBeatLocked();
      scheduleFlushLocked();
      return true;
    } finally {
      unlock();
    }
  }

  private boolean failedLocked(String why) {
    if (!"closed".equals(state)) {
      soloLocked(why);
    }
    return false;
  }

  private Session register(String ref, CompletableFuture<Session> registration) {
    boolean now;
    CompletableFuture<Boolean> pending;
    lock.lock();
    try {
      now = "attached".equals(state);
      pending = probing;
    } finally {
      unlock();
    }
    if (!now && (null == pending || !Boolean.TRUE.equals(pending.join()))) {
      return null;
    }
    Known one;
    lock.lock();
    try {
      one = known.get(ref);
    } finally {
      unlock();
    }
    if (null == one) {
      return null;
    }

    Map<String, Object> process = new LinkedHashMap<>();
    process.put("pid", ProcessHandle.current().pid());
    process.put("lang", "java");
    process.put("app", app);
    Map<String, Object> payload = new LinkedHashMap<>();
    payload.put("descriptor", one.descriptor);
    payload.put("process", process);
    payload.put("instance", one.instance);
    Reply reply;
    try {
      reply = call("POST", "/v1/register", Map.of("content-type", "application/json"),
          Attach.json(payload).getBytes(StandardCharsets.UTF_8), Attach.CALL_TIMEOUT);
    } catch (IOException err) {
      lose("lost: " + describe(err));
      return null;
    }

    String text = new String(reply.body, StandardCharsets.UTF_8);
    Object parsed = Attach.parseJson(text);
    Object id = Descriptor.getprop(parsed, "session");
    Session s = null;
    List<String> own = List.of();
    lock.lock();
    try {
      if (200 != reply.status || !(id instanceof String)) {
        String[] failure = Attach.wireError(text);
        loseLocked("register refused: "
            + (null == failure ? "status " + reply.status : failure[0]));
        return null;
      }
      if ("attached".equals(state) && !closing) {
        s = new Session((String) id, ref, one.instance,
            new Binding(Descriptor.getprop(parsed, "binding")), System.nanoTime(), ++seq);
        sessions.put(ref, s);
        // Settled with the session it publishes, so a renewal from here on registers afresh.
        settledLocked(ref, registration);
        startBeatLocked();
        scheduleFlushLocked();
        followLocked(s);
      } else if ("attached".equals(state)) {
        own = takeOwnLocked(ref);
      }
    } finally {
      unlock();
    }
    if (null == s) {
      if (!own.isEmpty()) {
        post((String) id, own);
      }
      end((String) id);
    }
    return s;
  }

  // Held open while the session lives: a version that moves registers the
  // instance again, and a poll that fails waits for the next heartbeat.
  private void followLocked(Session s) {
    Double version = s.binding.version;
    if (closing || !"attached".equals(state) || null != s.poll || null == version
        || sessions.get(s.ref) != s) {
      return;
    }
    CompletableFuture<Void> poll = new CompletableFuture<>();
    s.poll = poll;
    String path = "/v1/policy/" + escaped(s.instance) + "?version=" + Attach.numberText(version);
    spawn(() -> {
      Object answered = null;
      try {
        Exchange ex = startExchange("GET", path, Map.of(), null, Attach.POLL_TIMEOUT, poll);
        byte[] text = ex.readWhole();
        if (200 == ex.status) {
          answered = Descriptor.getprop(
              Attach.parseJson(new String(text, StandardCharsets.UTF_8)), "version");
        }
      } catch (IOException | RuntimeException err) {
        // Followed again at the next heartbeat.
      }
      boolean moved = false;
      lock.lock();
      try {
        if (s.poll == poll) {
          s.poll = null;
        }
        if (answered instanceof Number && !closing && sessions.get(s.ref) == s) {
          moved = ((Number) answered).doubleValue() != version;
          if (!moved) {
            followLocked(s);
          }
        }
      } finally {
        unlock();
      }
      if (moved) {
        renew(s.ref);
      }
    });
  }

  private static String escaped(String text) {
    StringBuilder out = new StringBuilder();
    for (byte one : text.getBytes(StandardCharsets.UTF_8)) {
      int c = one & 0xff;
      if (('A' <= c && c <= 'Z') || ('a' <= c && c <= 'z') || ('0' <= c && c <= '9')
          || 0 <= "-_.~".indexOf(c)) {
        out.append((char) c);
      } else {
        out.append('%').append(Character.toUpperCase(Character.forDigit(c >> 4, 16)))
            .append(Character.toUpperCase(Character.forDigit(c & 15, 16)));
      }
    }
    return out.toString();
  }

  // The events that waited for this instance's session, which a close ends at once.
  private List<String> takeOwnLocked(String ref) {
    List<String> own = new ArrayList<>();
    List<String[]> keep = new ArrayList<>();
    for (String[] item : queue) {
      if (ref.equals(item[1])) {
        own.add(item[0]);
      } else {
        keep.add(item);
      }
    }
    queue.clear();
    queue.addAll(keep);
    return own;
  }

  private void end(String id) {
    try {
      call("DELETE", "/v1/session", Map.of("station-session", id), null, Attach.CLOSE_WAIT);
    } catch (IOException err) {
      // The session lapses at the proxy by its TTL.
    }
  }

  // --- the event queue ---

  private void scheduleFlushLocked() {
    if (closing || null != flushTimer || !"attached".equals(state) || queue.isEmpty()) {
      return;
    }
    Timer timer = new Timer();
    flushTimer = timer;
    timer.future = TIMER.schedule(() -> spawn(() -> flushDue(timer)),
        Attach.FLUSH_DELAY, TimeUnit.MILLISECONDS);
  }

  private void flushDue(Timer timer) {
    lock.lock();
    try {
      if (flushTimer != timer) {
        return;
      }
      flushTimer = null;
    } finally {
      unlock();
    }
    flush();
  }

  // What was queued behind a batch in flight goes once that batch settles.
  private void flush() {
    CompletableFuture<Void> mine = new CompletableFuture<>();
    CompletableFuture<Void> current;
    do {
      lock.lock();
      try {
        current = flushing;
        if (null == current) {
          flushing = mine;
        }
      } finally {
        unlock();
      }
      if (null != current) {
        settled(current);
      }
    } while (null != current);
    try {
      sendQueued();
    } finally {
      lock.lock();
      try {
        flushing = null;
      } finally {
        unlock();
      }
      mine.complete(null);
    }
  }

  // An event goes with its instance's session; one whose instance has none
  // yet waits for it, and one with no instance goes with the oldest.
  private void sendQueued() {
    Map<String, List<String>> batches = new LinkedHashMap<>();
    lock.lock();
    try {
      if (!"attached".equals(state) || sessions.isEmpty()) {
        return;
      }
      Session first = null;
      for (Session s : sessions.values()) {
        if (null == first || s.seq < first.seq) {
          first = s;
        }
      }
      List<String[]> keep = new ArrayList<>();
      for (String[] item : queue) {
        String ref = item[1];
        Session s = first;
        if (null != ref && !ref.isEmpty()) {
          Session have = sessions.get(ref);
          if (null != have) {
            s = have;
          } else if (known.containsKey(ref)) {
            s = null;
          }
        }
        if (null == s) {
          keep.add(item);
          continue;
        }
        batches.computeIfAbsent(s.id, k -> new ArrayList<>()).add(item[0]);
      }
      queue.clear();
      queue.addAll(keep);
    } finally {
      unlock();
    }
    List<Runnable> posts = new ArrayList<>();
    for (Map.Entry<String, List<String>> batch : batches.entrySet()) {
      posts.add(() -> post(batch.getKey(), batch.getValue()));
    }
    parallel(posts);
  }

  private void post(String id, List<String> lines) {
    String body = lines.isEmpty() ? "" : String.join("\n", lines) + "\n";
    Map<String, String> headers = new LinkedHashMap<>();
    headers.put("station-session", id);
    headers.put("content-type", "application/x-ndjson");
    Reply reply;
    try {
      reply = call("POST", "/v1/events", headers,
          body.getBytes(StandardCharsets.UTF_8), Attach.CALL_TIMEOUT);
    } catch (IOException err) {
      lock.lock();
      try {
        drops += lines.size();
      } finally {
        unlock();
      }
      return;
    }
    lock.lock();
    try {
      if (404 == reply.status) {
        for (Map.Entry<String, Session> one : new ArrayList<>(sessions.entrySet())) {
          if (one.getValue().id.equals(id)) {
            sessions.remove(one.getKey());
            one.getValue().unfollow();
            sessionStartLocked(one.getKey());
          }
        }
      }
      if (200 != reply.status) {
        drops += lines.size();
      }
    } finally {
      unlock();
    }
  }

  // Every third of the shortest session TTL, so none lapses while idle.
  private void startBeatLocked() {
    if (!"attached".equals(state)) {
      return;
    }
    double every = 60000.0;
    for (Session s : sessions.values()) {
      if (0 < s.binding.ttlSeconds) {
        every = Math.min(every, s.binding.ttlSeconds * 1000 / 3);
      }
    }
    long interval = (long) Math.max(every, 1);
    if (null != beat) {
      if (interval >= beat.every) {
        return;
      }
      beat.stop();
    }
    beat = new Beat(interval);
    beat.next();
  }

  private final class Beat {
    final long every;
    private boolean stopped;
    private ScheduledFuture<?> pending;

    Beat(long every) {
      this.every = every;
    }

    synchronized void next() {
      if (!stopped) {
        pending = TIMER.schedule(() -> spawn(this::run), every, TimeUnit.MILLISECONDS);
      }
    }

    synchronized void stop() {
      stopped = true;
      if (null != pending) {
        pending.cancel(false);
      }
    }

    private synchronized boolean live() {
      return !stopped;
    }

    private void run() {
      if (!live()) {
        return;
      }
      lock.lock();
      try {
        for (Session s : sessions.values()) {
          followLocked(s);
        }
      } finally {
        unlock();
      }
      flush();
      eachSession(id -> post(id, List.of()));
      next();
    }
  }

  private void stopTimersLocked() {
    if (null != flushTimer) {
      flushTimer.cancel();
      flushTimer = null;
    }
    if (null != beat) {
      beat.stop();
      beat = null;
    }
  }

  private void eachSession(Consumer<String> fn) {
    List<Runnable> calls = new ArrayList<>();
    lock.lock();
    try {
      for (Session s : sessions.values()) {
        String id = s.id;
        calls.add(() -> fn.accept(id));
      }
    } finally {
      unlock();
    }
    parallel(calls);
  }

  // --- the wire ---

  /** One call to the proxy, read whole within the timeout. */
  private Reply call(String method, String path, Map<String, String> headers, byte[] body,
      int timeout) throws IOException {
    Exchange ex = startExchange(method, path, headers, body, timeout, null);
    byte[] text = ex.readWhole();
    return new Reply(ex.status, ex.pairs, text);
  }

  private Exchange startExchange(String method, String path, Map<String, String> headers,
      byte[] body, int timeout, Future<?> signal) throws IOException {
    Attach.Base at;
    String held;
    lock.lock();
    try {
      at = base;
      held = token;
    } finally {
      unlock();
    }
    if (null == at) {
      throw new IOException("no proxy URL");
    }
    return Exchange.start(at, method, path,
        Attach.wireHeaders(null == held ? "" : held, path, headers), body, timeout, signal);
  }

  private static Forwarded unanswered(IOException err, Future<?> signal) {
    if (signalled(signal) || err instanceof Aborted) {
      return Forwarded.aborted();
    }
    return Forwarded.lost(!undelivered(err), describe(err));
  }

  static boolean signalled(Future<?> signal) {
    return null != signal && signal.isDone();
  }

  // Refused before a byte left the process, so a direct send cannot repeat it.
  static boolean undelivered(Throwable err) {
    return UNDELIVERED.contains(describe(err));
  }

  /** Node's code for a socket error where there is one, as the canonical gives. */
  static String describe(Throwable err) {
    if (err instanceof TimedOut || err instanceof SocketTimeoutException) {
      return "timed out";
    }
    if (err instanceof HungUp) {
      return "ECONNRESET";
    }
    if (err instanceof UnknownHostException) {
      return "ENOTFOUND";
    }
    String message = err.getMessage();
    if (err instanceof SocketException && null != message) {
      for (String[] known : ERRNO) {
        if (message.contains(known[0])) {
          return known[1];
        }
      }
    }
    return null == message || message.isEmpty() ? err.getClass().getSimpleName() : message;
  }

  static Map<String, Object> headerMap(List<String[]> pairs) {
    Map<String, Object> out = new LinkedHashMap<>();
    for (String[] pair : pairs) {
      Object have = out.get(pair[0]);
      out.put(pair[0], null == have ? pair[1] : have + ", " + pair[1]);
    }
    return out;
  }

  /** A raw success as the SDK's own fetcher leaves one: a stream, with no json. */
  static Map<String, Object> unread(int status, Map<String, Object> headers, InputStream body) {
    Map<String, Object> out = new LinkedHashMap<>();
    out.put("status", status);
    out.put("statusText", statusText(status));
    out.put("headers", headers);
    out.put("body", body);
    return out;
  }

  /** The answer as the SDK's own fetcher shapes one it read whole. */
  static Map<String, Object> fetched(int status, Map<String, Object> headers, byte[] body) {
    Object type = headers.get("content-type");
    String text = new String(body, charsetOf(null == type ? "" : String.valueOf(type)));
    Object parsed = null;
    boolean unreadable = false;
    if (!text.isBlank()) {
      try {
        parsed = StrictJson.parse(text);
      } catch (IllegalArgumentException err) {
        unreadable = true;
      }
    }
    Object json = parsed;
    Map<String, Object> out = new LinkedHashMap<>();
    out.put("status", status);
    out.put("statusText", statusText(status));
    out.put("headers", headers);
    out.put("json", (Supplier<Object>) () -> json);
    out.put("body", text);
    out.put("unreadable", unreadable);
    return out;
  }

  static Charset charsetOf(String contentType) {
    for (String part : contentType.split(";")) {
      String[] kv = part.trim().split("=", 2);
      if (2 == kv.length && "charset".equalsIgnoreCase(kv[0].trim())) {
        try {
          return Charset.forName(kv[1].trim().replace("\"", ""));
        } catch (RuntimeException err) {
          return StandardCharsets.UTF_8;
        }
      }
    }
    return StandardCharsets.UTF_8;
  }

  // The SDK's own table, so an answer reads alike whichever way it came.
  static String statusText(int status) {
    switch (status) {
      case 200: return "OK";
      case 201: return "Created";
      case 202: return "Accepted";
      case 204: return "No Content";
      case 301: return "Moved Permanently";
      case 302: return "Found";
      case 304: return "Not Modified";
      case 400: return "Bad Request";
      case 401: return "Unauthorized";
      case 403: return "Forbidden";
      case 404: return "Not Found";
      case 405: return "Method Not Allowed";
      case 408: return "Request Timeout";
      case 409: return "Conflict";
      case 422: return "Unprocessable Entity";
      case 425: return "Too Early";
      case 429: return "Too Many Requests";
      case 500: return "Internal Server Error";
      case 502: return "Bad Gateway";
      case 503: return "Service Unavailable";
      case 504: return "Gateway Timeout";
      default: return "";
    }
  }

  // --- threads ---

  private static ThreadFactory daemon(String name) {
    AtomicInteger count = new AtomicInteger();
    return run -> {
      Thread thread = new Thread(run, name + "-" + count.incrementAndGet());
      thread.setDaemon(true);
      return thread;
    };
  }

  private static ScheduledThreadPoolExecutor timer() {
    ScheduledThreadPoolExecutor timer =
        new ScheduledThreadPoolExecutor(1, daemon("station-link-timer"));
    timer.setRemoveOnCancelPolicy(true);
    return timer;
  }

  private static void spawn(Runnable work) {
    POOL.execute(() -> {
      try {
        work.run();
      } catch (RuntimeException err) {
        // Each spawned task settles what waits on it in a finally.
      }
    });
  }

  private static void parallel(List<Runnable> calls) {
    if (calls.isEmpty()) {
      return;
    }
    if (1 == calls.size()) {
      calls.get(0).run();
      return;
    }
    List<CompletableFuture<Void>> all = new ArrayList<>();
    for (Runnable call : calls) {
      all.add(CompletableFuture.runAsync(call, POOL));
    }
    for (CompletableFuture<Void> one : all) {
      settled(one);
    }
  }

  private static void settled(CompletableFuture<?> pending) {
    try {
      pending.join();
    } catch (CompletionException | CancellationException err) {
      // Settled is all that is asked.
    }
  }

  static <T> T within(CompletableFuture<T> pending, int wait, T otherwise) {
    try {
      return pending.get(Math.max(0, wait), TimeUnit.MILLISECONDS);
    } catch (TimeoutException | ExecutionException | CancellationException err) {
      return otherwise;
    } catch (InterruptedException err) {
      Thread.currentThread().interrupt();
      return otherwise;
    }
  }

  // --- one exchange ---

  /** How a name is looked up: the system's resolver, but in tests. */
  interface Lookup {
    InetAddress[] of(String host) throws IOException;
  }

  static volatile Lookup lookup = InetAddress::getAllByName;

  private static final Pattern IPV4 = Pattern.compile("\\d{1,3}(\\.\\d{1,3}){3}");

  // The system resolver takes no deadline, so a name is looked up on a
  // thread of its own, waited for only as long as the time left.
  static InetAddress[] resolve(String host, Deadline deadline, Lookup by) throws IOException {
    if (0 <= host.indexOf(':') || IPV4.matcher(host).matches()) {
      return new InetAddress[] {InetAddress.getByName(host)};
    }
    CompletableFuture<InetAddress[]> found = new CompletableFuture<>();
    POOL.execute(() -> {
      try {
        found.complete(by.of(host));
      } catch (Throwable err) {
        found.completeExceptionally(err);
      }
    });
    while (true) {
      if (deadline.fired()) {
        throw new TimedOut();
      }
      if (deadline.aborted()) {
        throw new Aborted();
      }
      try {
        return found.get(Math.max(1, Math.min(deadline.left(), Deadline.POLL)), TimeUnit.MILLISECONDS);
      } catch (TimeoutException err) {
        // Not yet: the deadline and the signal are read again.
      } catch (ExecutionException err) {
        Throwable cause = err.getCause();
        throw cause instanceof IOException ? (IOException) cause : new IOException(cause);
      } catch (InterruptedException err) {
        Thread.currentThread().interrupt();
        throw new java.io.InterruptedIOException("interrupted");
      }
    }
  }

  /** The deadline passed before the answer was whole. */
  static final class TimedOut extends IOException {
    private static final long serialVersionUID = 1L;

    TimedOut() {
      super("timed out");
    }
  }

  /** The answer ended before its framing said it would. */
  static final class CutShort extends IOException {
    private static final long serialVersionUID = 1L;

    CutShort() {
      super("answer cut short");
    }
  }

  /** The connection closed before any answer, as Node's "socket hang up". */
  static final class HungUp extends IOException {
    private static final long serialVersionUID = 1L;

    HungUp() {
      super("socket hang up");
    }
  }

  /** The caller's signal ended the exchange. */
  static final class Aborted extends IOException {
    private static final long serialVersionUID = 1L;

    Aborted() {
      super("request aborted");
    }
  }

  static final class Broken extends IOException {
    private static final long serialVersionUID = 1L;

    Broken(String message) {
      super(message);
    }
  }

  @FunctionalInterface
  private interface Wire<T> {
    T run() throws IOException;
  }

  // Closing the held socket is what ends a read already blocked on it.
  static final class Deadline {
    static final int POLL = 20;

    private final long at;
    private final Future<?> signal;
    private Socket held;
    private boolean fired;
    private boolean aborted;
    private boolean stopped;
    private ScheduledFuture<?> timer;
    private ScheduledFuture<?> poll;

    Deadline(int timeout, Future<?> signal) {
      this.at = System.nanoTime() + timeout * 1_000_000L;
      this.signal = signal;
      synchronized (this) {
        timer = TIMER.schedule(this::fire, timeout, TimeUnit.MILLISECONDS);
        if (null != signal) {
          poll = TIMER.scheduleAtFixedRate(this::check, POLL, POLL, TimeUnit.MILLISECONDS);
        }
      }
    }

    long left() {
      return (at - System.nanoTime()) / 1_000_000L;
    }

    synchronized boolean fired() {
      return fired;
    }

    synchronized boolean aborted() {
      return aborted;
    }

    void hold(Socket sock) throws IOException {
      boolean late;
      boolean timedout;
      synchronized (this) {
        held = sock;
        late = fired || aborted;
        timedout = fired;
      }
      if (late) {
        shut(sock);
        throw timedout ? new TimedOut() : new Aborted();
      }
    }

    synchronized void relayed() {
      if (null != timer) {
        timer.cancel(false);
      }
    }

    synchronized void stop() {
      stopped = true;
      if (null != timer) {
        timer.cancel(false);
      }
      if (null != poll) {
        poll.cancel(false);
      }
    }

    private void fire() {
      Socket sock;
      synchronized (this) {
        if (stopped) {
          return;
        }
        fired = true;
        sock = held;
      }
      shut(sock);
    }

    private void check() {
      if (!signal.isDone()) {
        return;
      }
      Socket sock;
      synchronized (this) {
        if (stopped || aborted) {
          return;
        }
        aborted = true;
        sock = held;
        poll.cancel(false);
      }
      shut(sock);
    }

    static void shut(Socket sock) {
      if (null != sock) {
        try {
          sock.close();
        } catch (IOException err) {
          // Already closed.
        }
      }
    }
  }

  /** One call: its own connection, the request, and the answer's framing. */
  static final class Exchange {
    static final int HEAD_MAX = 65536;
    static final int READ = 16384;
    private static final byte[] CRLF = {'\r', '\n'};
    private static final byte[] BLANK = {'\r', '\n', '\r', '\n'};

    final Deadline deadline;
    private final int idle;
    private Socket tcp;
    private Socket sock;
    private InputStream in;
    private byte[] buf = new byte[READ];
    private int head;
    private int tail;
    private boolean heard;
    private String framing = "close";
    private long left;
    private volatile boolean done;
    int status;
    List<String> pairs = new ArrayList<>();

    private Exchange(int timeout, Future<?> signal) {
      this.deadline = new Deadline(timeout, signal);
      this.idle = timeout;
    }

    static Exchange start(Attach.Base base, String method, String path,
        Map<String, String> headers, byte[] body, int timeout, Future<?> signal)
        throws IOException {
      Exchange ex = new Exchange(timeout, signal);
      ex.guard(() -> {
        ex.send(base, method, path, headers, body);
        ex.readHead(method);
        return null;
      });
      return ex;
    }

    // A failure closes the connection; one after the deadline fired is a timeout.
    private <T> T guard(Wire<T> work) throws IOException {
      try {
        return work.run();
      } catch (IOException | RuntimeException err) {
        close();
        if (deadline.fired() || err instanceof SocketTimeoutException) {
          throw new TimedOut();
        }
        if (deadline.aborted()) {
          throw new Aborted();
        }
        throw err instanceof IOException ? (IOException) err : new IOException(err.getMessage(), err);
      }
    }

    /** The next bytes of the body, or null at its end. */
    byte[] pull(int max) throws IOException {
      return guard(() -> {
        if (done) {
          return null;
        }
        byte[] data;
        if ("length".equals(framing)) {
          data = some((int) Math.min(max, left));
          left -= data.length;
        } else if ("chunked".equals(framing)) {
          data = chunk(max);
        } else {
          data = 0 == buffered() && !fill() ? null : take(Math.min(max, buffered()));
        }
        if (null == data || ("length".equals(framing) && 0 == left)) {
          close();
        }
        if (null == data && deadline.fired()) {
          throw new TimedOut();
        }
        if (null == data && deadline.aborted()) {
          throw new Aborted();
        }
        return data;
      });
    }

    byte[] readWhole() throws IOException {
      ByteArrayOutputStream out = new ByteArrayOutputStream();
      try {
        for (byte[] data = pull(READ); null != data; data = pull(READ)) {
          out.write(data);
        }
        return out.toByteArray();
      } finally {
        close();
      }
    }

    // From another thread: ends a read waiting on the socket.
    void cut() {
      Deadline.shut(tcp);
    }

    void close() {
      done = true;
      deadline.stop();
      Deadline.shut(tcp);
      Deadline.shut(sock);
    }

    // The proxy is reached directly, whatever the environment's proxy settings.
    private void send(Attach.Base base, String method, String path,
        Map<String, String> headers, byte[] body) throws IOException {
      if (0 >= deadline.left()) {
        throw new TimedOut();
      }
      connect(resolve(bare(base.host), deadline, lookup), base.port);
      tcp.setSoTimeout(Math.max(1, idle));
      tcp.setTcpNoDelay(true);
      sock = base.secure ? secure(base) : tcp;
      OutputStream out = sock.getOutputStream();
      out.write(request(base, method, path, headers, body));
      out.flush();
      in = sock.getInputStream();
    }

    private void connect(InetAddress[] addrs, int port) throws IOException {
      IOException last = new UnknownHostException("no address");
      for (InetAddress addr : addrs) {
        tcp = new Socket(Proxy.NO_PROXY);
        deadline.hold(tcp);
        try {
          tcp.connect(new InetSocketAddress(addr, port), (int) Math.max(1, deadline.left()));
          return;
        } catch (IOException err) {
          Deadline.shut(tcp);
          if (deadline.fired() || deadline.aborted() || 0 >= deadline.left()) {
            throw err;
          }
          last = err;
        }
      }
      throw last;
    }

    private Socket secure(Attach.Base base) throws IOException {
      SSLSocketFactory factory = (SSLSocketFactory) SSLSocketFactory.getDefault();
      SSLSocket ssl = (SSLSocket) factory.createSocket(tcp, bare(base.host), base.port, true);
      SSLParameters params = ssl.getSSLParameters();
      params.setEndpointIdentificationAlgorithm("HTTPS");
      ssl.setSSLParameters(params);
      ssl.startHandshake();
      return ssl;
    }

    private static String bare(String host) {
      return host.startsWith("[") && host.endsWith("]") ? host.substring(1, host.length() - 1) : host;
    }

    private static byte[] request(Attach.Base base, String method, String path,
        Map<String, String> headers, byte[] body) {
      StringBuilder text = new StringBuilder();
      text.append(method).append(' ').append(base.path).append(path).append(" HTTP/1.1\r\n");
      text.append("host: ").append(field(base.authority)).append("\r\n");
      for (Map.Entry<String, String> header : headers.entrySet()) {
        text.append(field(header.getKey())).append(": ").append(field(header.getValue()))
            .append("\r\n");
      }
      if (null != body) {
        text.append("content-length: ").append(body.length).append("\r\n");
      }
      text.append("connection: close\r\n\r\n");
      byte[] lead = text.toString().getBytes(StandardCharsets.UTF_8);
      if (null == body) {
        return lead;
      }
      byte[] out = new byte[lead.length + body.length];
      System.arraycopy(lead, 0, out, 0, lead.length);
      System.arraycopy(body, 0, out, lead.length, body.length);
      return out;
    }

    private static String field(String text) {
      String value = Objects.toString(text, "");
      if (0 <= value.indexOf('\r') || 0 <= value.indexOf('\n') || 0 <= value.indexOf('\0')) {
        throw new IllegalArgumentException("a header holds a line break");
      }
      return value;
    }

    private void readHead(String method) throws IOException {
      while (true) {
        int at = find(BLANK);
        if (0 > at) {
          if (HEAD_MAX < buffered()) {
            throw new Broken("answer head too long");
          }
          if (!fill()) {
            throw heard ? new CutShort() : new HungUp();
          }
          continue;
        }
        parse(take(at + BLANK.length));
        if (!(100 <= status && status <= 199)) {
          break;
        }
      }
      frame(method);
    }

    // Header bytes read as Latin-1, as the JDK's own client reads them.
    private void parse(byte[] lines) throws IOException {
      String[] rows = new String(lines, StandardCharsets.ISO_8859_1).split("\r\n");
      Matcher first = STATUS_LINE.matcher(rows[0]);
      if (!first.matches()) {
        throw new Broken("not an HTTP answer");
      }
      status = Integer.parseInt(first.group(1));
      pairs = new ArrayList<>();
      for (int i = 1; i < rows.length; i++) {
        if (rows[i].isEmpty()) {
          continue;
        }
        int colon = rows[i].indexOf(':');
        if (0 >= colon || rows[i].substring(0, colon).trim().isEmpty()) {
          throw new Broken("a malformed header");
        }
        pairs.add(rows[i].substring(0, colon).trim());
        pairs.add(rows[i].substring(colon + 1).trim());
      }
    }

    // Refused as Node's parser refuses them: the canonical reads no other framing.
    private void frame(String method) throws IOException {
      String coding = Attach.rawHeader(pairs, "transfer-encoding");
      String length = null;
      for (int i = 0; i + 1 < pairs.size(); i += 2) {
        if ("content-length".equals(pairs.get(i).toLowerCase(Locale.ROOT))) {
          if (null != length) {
            throw new Broken("a repeated content-length");
          }
          length = pairs.get(i + 1);
        }
      }
      if (null != coding && null != length) {
        throw new Broken("a content-length beside a transfer-encoding");
      }
      if ("HEAD".equals(method) || 204 == status || 304 == status) {
        close();
      } else if (null != coding) {
        if ("chunked".equals(lastCoding(coding))) {
          framing = "chunked";
          left = -1;
        }
      } else if (null != length) {
        if (!DIGITS.matcher(length).matches()) {
          throw new Broken("a malformed content-length");
        }
        framing = "length";
        left = Long.parseLong(length);
        if (0 == left) {
          close();
        }
      }
    }

    private static String lastCoding(String coding) {
      String[] parts = coding.split(",");
      return parts[parts.length - 1].trim().toLowerCase(Locale.ROOT);
    }

    private byte[] chunk(int max) throws IOException {
      if (0 >= left) {
        if (0 == left) {
          line();
        }
        String size = line().split(";", 2)[0].trim();
        if (!HEXITS.matcher(size).matches()) {
          throw new Broken("a malformed chunk size");
        }
        left = Long.parseLong(size, 16);
        if (0 == left) {
          while (!line().isEmpty()) {
            // Trailers are not carried.
          }
          return null;
        }
      }
      byte[] data = some((int) Math.min(max, left));
      left -= data.length;
      return data;
    }

    private String line() throws IOException {
      while (true) {
        int at = find(CRLF);
        if (0 <= at) {
          byte[] row = take(at + CRLF.length);
          return new String(row, 0, at, StandardCharsets.ISO_8859_1);
        }
        if (HEAD_MAX < buffered()) {
          throw new Broken("answer line too long");
        }
        if (!fill()) {
          throw new CutShort();
        }
      }
    }

    private byte[] some(int max) throws IOException {
      if (0 == buffered() && !fill()) {
        throw new CutShort();
      }
      return take(Math.min(max, buffered()));
    }

    private int buffered() {
      return tail - head;
    }

    private int find(byte[] pattern) {
      for (int i = head; i + pattern.length <= tail; i++) {
        int k = 0;
        while (k < pattern.length && buf[i + k] == pattern[k]) {
          k++;
        }
        if (k == pattern.length) {
          return i - head;
        }
      }
      return -1;
    }

    private byte[] take(int count) {
      byte[] out = new byte[count];
      System.arraycopy(buf, head, out, 0, count);
      head += count;
      if (head == tail) {
        head = 0;
        tail = 0;
      }
      return out;
    }

    private boolean fill() throws IOException {
      if (buf.length - tail < READ) {
        int have = buffered();
        byte[] grown = buf.length - have < READ ? new byte[have + READ * 2] : buf;
        System.arraycopy(buf, head, grown, 0, have);
        buf = grown;
        head = 0;
        tail = have;
      }
      int got = in.read(buf, tail, READ);
      if (0 > got) {
        return false;
      }
      tail += got;
      heard = true;
      return true;
    }
  }

  /** A relayed body the SDK reads as it goes; closing it ends the exchange. */
  static final class Relayed extends InputStream {
    private final Exchange ex;
    private volatile boolean closed;
    private byte[] piece;
    private int at;

    Relayed(Exchange ex) {
      this.ex = ex;
    }

    @Override
    public int read() throws IOException {
      byte[] one = new byte[1];
      int got = read(one, 0, 1);
      return 0 > got ? -1 : one[0] & 0xff;
    }

    @Override
    public synchronized int read(byte[] into, int off, int len) throws IOException {
      Objects.checkFromIndexSize(off, len, into.length);
      if (closed) {
        throw new IOException("Stream closed");
      }
      if (0 == len) {
        return 0;
      }
      if (null == piece || at == piece.length) {
        try {
          piece = ex.pull(Exchange.READ);
        } catch (IOException err) {
          if (closed) {
            throw new IOException("Stream closed");
          }
          throw err;
        }
        at = 0;
        if (null == piece) {
          return -1;
        }
      }
      int count = Math.min(len, piece.length - at);
      System.arraycopy(piece, at, into, off, count);
      at += count;
      return count;
    }

    // Not synchronized: a read waiting on the socket ends first.
    @Override
    public void close() {
      closed = true;
      ex.cut();
      ex.close();
    }
  }
}
