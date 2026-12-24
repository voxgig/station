// station-attach.md §8: a fake proxy that speaks the wire and records what
// it is sent, so each test can read the wire back, and an SDK in miniature
// bound to the station as the generated feature binds it.
// go/attach_test.go is the suite these helpers port.

package com.voxgig.station;

import com.voxgig.sekreto.Json;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;
import java.util.function.IntFunction;
import java.util.function.Supplier;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

@SuppressWarnings("unchecked")
final class AttachKit {

  static final String ATTACH_TOKEN = "token-attach-5f1e2d3c4b5a6978";
  static final String ATTACH_VALUE = "sk_live_attach_1";

  private AttachKit() {}

  // --- the runner ---

  @FunctionalInterface
  interface Body {
    void run() throws Exception;
  }

  static final class Skip extends RuntimeException {
    Skip(String why) {
      super(why);
    }
  }

  /** One suite's cases, each with cleanups that run however it ends. */
  static final class Suite {
    private final String only;
    private final List<Runnable> cleanups = new ArrayList<>();
    private final String home;
    int passed;
    int failed;
    int skipped;

    Suite(String only) {
      this.only = only;
      this.home = System.getProperty("user.home");
    }

    void test(String name, Body body) {
      if (null != only && !name.contains(only)) {
        return;
      }
      try {
        body.run();
        passed++;
        System.out.println("ok   - " + name);
      } catch (Skip skip) {
        skipped++;
        System.out.println("skip - " + name + ": " + skip.getMessage());
      } catch (Throwable err) {
        failed++;
        System.out.println("FAIL - " + name);
        System.out.println(err instanceof AssertionError ? err.getMessage() : String.valueOf(err));
        if (!(err instanceof AssertionError)) {
          err.printStackTrace(System.out);
        }
      } finally {
        for (int at = cleanups.size() - 1; 0 <= at; at--) {
          try {
            cleanups.get(at).run();
          } catch (RuntimeException ignored) {
            // A cleanup that fails leaves the next one to run.
          }
        }
        cleanups.clear();
        System.setProperty("user.home", home);
      }
    }

    void cleanup(Runnable fn) {
      cleanups.add(fn);
    }

    int finish(String what) {
      System.out.println(what + ": " + passed + " passed, " + failed + " failed"
          + (0 < skipped ? ", " + skipped + " skipped" : ""));
      return 0 < failed ? 1 : 0;
    }

    /** A home of the test's own, holding the token when one is given. */
    Path withToken(String token) throws IOException {
      Path home = Files.createTempDirectory("station-attach-");
      cleanup(() -> remove(home.toFile()));
      if (null != token && !token.isEmpty()) {
        writeToken(home, token);
      }
      System.setProperty("user.home", home.toString());
      return home;
    }

    FakeProxy fake(Consumer<FakeProxy> setup) throws IOException {
      FakeProxy fake = new FakeProxy();
      if (null != setup) {
        setup.accept(fake);
      }
      fake.start();
      cleanup(fake::stop);
      return fake;
    }

    Station station(String proxy, String folder, String value, Map<String, Object> sdk) {
      Map<String, Object> profile = map("secrets", map("providers", List.of(
          map("kind", "memory", "values", map("ACME_APIKEY",
              null == value ? ATTACH_VALUE : value)))));
      if (null != sdk) {
        profile.put("sdk", sdk);
      }
      Map<String, Object> opts = map("config", map("station", 1, "profiles",
          map("default", profile)));
      if (null != proxy) {
        opts.put("proxy", proxy);
      }
      if (null != folder) {
        opts.put("folder", folder);
      }
      Station st = new Station(opts);
      cleanup(st::close);
      return st;
    }
  }

  static void remove(File file) {
    File[] inside = file.listFiles();
    if (null != inside) {
      for (File one : inside) {
        remove(one);
      }
    }
    file.delete();
  }

  static void writeToken(Path home, String token) throws IOException {
    Path folder = home.resolve(".voxgig").resolve("station");
    Files.createDirectories(folder);
    Files.write(folder.resolve("token"), (token + "\n").getBytes(StandardCharsets.UTF_8));
  }

  // --- assertions ---

  static void check(boolean cond, String what) {
    if (!cond) {
      throw new AssertionError("check failed: " + what);
    }
  }

  static void checkeq(Object got, Object want, String what) {
    if (!String.valueOf(got).equals(String.valueOf(want))) {
      throw new AssertionError("check failed: " + what + "\n  got:  " + got + "\n  want: " + want);
    }
  }

  static void until(String what, int ms, BooleanSupplier met) {
    long end = System.nanoTime() + ms * 1_000_000L;
    while (!met.getAsBoolean()) {
      if (System.nanoTime() > end) {
        throw new AssertionError(what + ": not met in " + ms + "ms");
      }
      pause(10);
    }
  }

  static void pause(int ms) {
    try {
      Thread.sleep(ms);
    } catch (InterruptedException err) {
      Thread.currentThread().interrupt();
    }
  }

  static Map<String, Object> map(Object... kv) {
    Map<String, Object> out = new LinkedHashMap<>();
    for (int at = 0; at + 1 < kv.length; at += 2) {
      out.put((String) kv[at], kv[at + 1]);
    }
    return out;
  }

  static String hmacHex(String key, String text) {
    try {
      Mac mac = Mac.getInstance("HmacSHA256");
      mac.init(new SecretKeySpec(key.getBytes(StandardCharsets.UTF_8), "HmacSHA256"));
      StringBuilder out = new StringBuilder();
      for (byte one : mac.doFinal(text.getBytes(StandardCharsets.UTF_8))) {
        out.append(String.format("%02x", one & 0xff));
      }
      return out.toString();
    } catch (Exception err) {
      throw new IllegalStateException(err);
    }
  }

  static String wireFailure(String code, String message) {
    return Json.stringify(map("error", map("code", code, "message", message)));
  }

  // --- the fake proxy ---

  static final class Seen {
    final String method;
    final String path;
    final String query;
    final List<String[]> pairs;
    final String body;

    Seen(String method, String path, String query, List<String[]> pairs, String body) {
      this.method = method;
      this.path = path;
      this.query = query;
      this.pairs = pairs;
      this.body = body;
    }

    String get(String name) {
      List<String> all = values(name);
      return all.isEmpty() ? null : all.get(0);
    }

    List<String> values(String name) {
      List<String> out = new ArrayList<>();
      for (String[] pair : pairs) {
        if (pair[0].equalsIgnoreCase(name)) {
          out.add(pair[1]);
        }
      }
      return out;
    }
  }

  static final class Reply {
    final int status;
    final List<String[]> pairs;
    final byte[] body;

    Reply(int status, List<String[]> pairs, byte[] body) {
      this.status = status;
      this.pairs = pairs;
      this.body = body;
    }
  }

  /** status, then the body, then header names and values in turn. */
  static Reply reply(int status, String body, String... pairs) {
    return reply(status, body.getBytes(StandardCharsets.UTF_8), pairs);
  }

  static Reply reply(int status, byte[] body, String... pairs) {
    List<String[]> list = new ArrayList<>();
    for (int at = 0; at + 1 < pairs.length; at += 2) {
      list.add(new String[] {pairs[at], pairs[at + 1]});
    }
    return new Reply(status, list, body);
  }

  @FunctionalInterface
  interface Forward {
    Reply answer(Map<String, Object> env, Seen req, int n);
  }

  @FunctionalInterface
  interface Delay {
    int ms(String path, String body, int n);
  }

  @FunctionalInterface
  interface Policy {
    Map<String, Object> answer(String instance, double version, int n);
  }

  /**
   * proof is good (the default), none, wrong or latin1. stall names paths
   * answered with headers and a body that never ends; trickle, paths whose
   * body comes a byte at a time, each sooner than a socket timeout; hold,
   * forwards counted from 1 that are never answered; closes, an answer that
   * closes its connection; delay, the milliseconds to wait before answering
   * a request, given its path, its body and its count on that path from 1,
   * a wait a stop cuts short; policy, a long-poll's answer, given its
   * instance, the version it holds from and its count from 1: a version, a
   * status, a cut, or null, which holds it until it is cut. Otherwise a
   * connection stays open until the client ends it, so an open one is one
   * the client still holds.
   */
  static final class FakeProxy {
    String proof = "good";
    IntFunction<Map<String, Object>> binding;
    Forward forward;
    Set<String> stall = new HashSet<>();
    Set<String> trickle = new HashSet<>();
    Set<Integer> hold = new HashSet<>();
    boolean closes;
    Delay delay;
    Policy policy;
    int port;
    String url;

    private final Object mu = new Object();
    private final List<Seen> seen = new ArrayList<>();
    private final Map<String, Integer> counts = new HashMap<>();
    private final List<String> cut = new ArrayList<>();
    private final Set<Socket> conns = new HashSet<>();
    private final CountDownLatch released = new CountDownLatch(1);
    private final CountDownLatch stopping = new CountDownLatch(1);
    private int sessions;
    private int forwards;
    private int polls;
    private boolean stopped;
    private ServerSocket server;
    private Thread acceptor;

    void start() throws IOException {
      server = new ServerSocket();
      server.setReuseAddress(true);
      server.bind(new InetSocketAddress(InetAddress.getLoopbackAddress(), port));
      port = server.getLocalPort();
      url = "http://127.0.0.1:" + port;
      acceptor = new Thread(this::accept, "fake-proxy-accept");
      acceptor.setDaemon(true);
      acceptor.start();
    }

    void stop() {
      List<Socket> open;
      synchronized (mu) {
        if (stopped) {
          return;
        }
        stopped = true;
        open = new ArrayList<>(conns);
      }
      stopping.countDown();
      released.countDown();
      shut(server);
      for (Socket conn : open) {
        shut(conn);
      }
      // The port listens until the accept thread leaves accept(), and a
      // connection that arrives meanwhile is taken and reset.
      try {
        acceptor.join(5000);
      } catch (InterruptedException err) {
        Thread.currentThread().interrupt();
      }
    }

    /** The held forwards end, unanswered. */
    void release() {
      released.countDown();
    }

    List<Seen> calls(String path) {
      synchronized (mu) {
        List<Seen> out = new ArrayList<>();
        for (Seen one : seen) {
          if (path.equals(one.path)) {
            out.add(one);
          }
        }
        return out;
      }
    }

    List<Seen> all() {
      synchronized (mu) {
        return new ArrayList<>(seen);
      }
    }

    /** The paths of the http events posted to /v1/events, in the order posted. */
    List<String> postedPaths() {
      List<String> out = new ArrayList<>();
      for (Seen call : calls("/v1/events")) {
        for (String line : call.body.split("\n")) {
          Object ev = line.isEmpty() ? null : Json.parse(line);
          if (ev instanceof Map && "http".equals(((Map<String, Object>) ev).get("kind"))) {
            out.add((String) httpOf((Map<String, Object>) ev).get("path"));
          }
        }
      }
      return out;
    }

    boolean wasCut(String path) {
      synchronized (mu) {
        return cut.contains(path);
      }
    }

    List<String> cuts() {
      synchronized (mu) {
        return new ArrayList<>(cut);
      }
    }

    int openConnections() {
      synchronized (mu) {
        return conns.size();
      }
    }

    private void accept() {
      while (true) {
        Socket conn;
        try {
          conn = server.accept();
        } catch (IOException err) {
          return;
        }
        synchronized (mu) {
          if (stopped) {
            shut(conn);
            return;
          }
          conns.add(conn);
        }
        Thread worker = new Thread(() -> serve(conn), "fake-proxy-conn");
        worker.setDaemon(true);
        worker.start();
      }
    }

    private void serve(Socket conn) {
      try {
        InputStream in = new BufferedInputStream(conn.getInputStream());
        Request req = Request.read(in);
        if (null != req && handle(conn, in, req) && !closes) {
          gone(conn, in);
        }
      } catch (IOException err) {
        // The client went away.
      } finally {
        shut(conn);
        synchronized (mu) {
          conns.remove(conn);
        }
      }
    }

    // Until the client hangs up, or stop() does it for them.
    private static void gone(Socket conn, InputStream in) {
      try {
        conn.setSoTimeout(0);
        while (0 <= in.read()) {
          // Drain.
        }
      } catch (IOException err) {
        // Hung up.
      }
    }

    // Whether the answer went whole.
    private boolean handle(Socket conn, InputStream in, Request req) throws IOException {
      Seen call = new Seen(req.method, req.path, req.query, req.pairs,
          new String(req.body, StandardCharsets.UTF_8));
      int count;
      synchronized (mu) {
        seen.add(call);
        count = counts.merge(req.path, 1, Integer::sum);
      }
      int ms = null == delay ? 0 : delay.ms(req.path, call.body, count);
      if (0 < ms && cutShort(ms)) {
        return false;
      }
      OutputStream out = conn.getOutputStream();

      if ("/v1/health".equals(req.path)) {
        String nonce = queryValue(req.query, "nonce");
        List<String[]> extra = new ArrayList<>();
        if ("latin1".equals(proof)) {
          // What a server writing UTF-8 into a header sends.
          extra.add(new String[] {"Station-Proof", new String(
              "é".repeat(64).getBytes(StandardCharsets.UTF_8), StandardCharsets.ISO_8859_1)});
        } else if ("wrong".equals(proof)) {
          extra.add(new String[] {"Station-Proof", hmacHex("not-the-token", nonce)});
        } else if (!"none".equals(proof)) {
          extra.add(new String[] {"Station-Proof", hmacHex(ATTACH_TOKEN, nonce)});
        }
        return answer(conn, in, out, req.path, 200, map("ok", true, "protocol", 1), extra);
      }
      if (!("Bearer " + ATTACH_TOKEN).equals(call.get("authorization"))
          || !"1".equals(call.get("station-protocol"))) {
        return send(conn, in, out, req.path, 401, jsonPairs(),
            wireFailure("station_token_allow", "no").getBytes(StandardCharsets.UTF_8));
      }
      if (req.path.startsWith("/v1/policy/")) {
        return polled(conn, in, out, req);
      }

      switch (req.path) {
        case "/v1/register": {
          int n;
          synchronized (mu) {
            n = ++sessions;
          }
          Map<String, Object> bound = null == binding
              ? map("state", "approved", "resolve", "library", "ttlSeconds", 300)
              : binding.apply(n);
          return answer(conn, in, out, req.path, 200, map("session", "s" + n, "binding", bound),
              new ArrayList<>());
        }
        case "/v1/events": {
          int lines = 0;
          for (String line : call.body.split("\n")) {
            lines += line.isEmpty() ? 0 : 1;
          }
          return answer(conn, in, out, req.path, 200, map("accepted", lines), new ArrayList<>());
        }
        case "/v1/session":
          return answer(conn, in, out, req.path, 200, map("ok", true, "removed", true),
              new ArrayList<>());
        case "/v1/forward":
          return forwarded(conn, in, out, req, call);
        default:
          return send(conn, in, out, req.path, 404, jsonPairs(),
              wireFailure("station_no_route", req.path).getBytes(StandardCharsets.UTF_8));
      }
    }

    // Whether a stop cut the wait short.
    private boolean cutShort(int ms) {
      try {
        return stopping.await(ms, TimeUnit.MILLISECONDS);
      } catch (InterruptedException err) {
        Thread.currentThread().interrupt();
        return true;
      }
    }

    private boolean forwarded(Socket conn, InputStream in, OutputStream out, Request req,
        Seen call) throws IOException {
      int n;
      synchronized (mu) {
        n = ++forwards;
      }
      if (hold.contains(n)) {
        try {
          released.await(30, TimeUnit.SECONDS);
        } catch (InterruptedException err) {
          Thread.currentThread().interrupt();
        }
        shut(conn);
        return false;
      }
      Object parsed = Json.parse(call.body);
      Map<String, Object> env = parsed instanceof Map ? (Map<String, Object>) parsed : map();
      Reply given = null == forward
          ? reply(200, Json.stringify(map("echo", env.get("url"))),
              "Station-Status", "201", "Station-Up-Content-Type", "application/json",
              "Station-Up-X-Rep", "a", "Station-Up-X-Rep", "b")
          : forward.answer(env, call, n);
      return send(conn, in, out, req.path, given.status, given.pairs, given.body);
    }

    private boolean polled(Socket conn, InputStream in, OutputStream out, Request req)
        throws IOException {
      String instance = URLDecoder.decode(req.path.substring("/v1/policy/".length()),
          StandardCharsets.UTF_8);
      double version;
      try {
        version = Double.parseDouble(queryValue(req.query, "version"));
      } catch (NumberFormatException err) {
        version = Double.NaN;
      }
      int n;
      synchronized (mu) {
        n = ++polls;
      }
      Map<String, Object> got = null == policy ? null : policy.answer(instance, version, n);
      if (null == got) {
        gone(conn, in);
        synchronized (mu) {
          cut.add(req.path);
        }
        return false;
      }
      if (Boolean.TRUE.equals(got.get("cut"))) {
        shut(conn);
        return false;
      }
      if (got.containsKey("status")) {
        return send(conn, in, out, req.path, (Integer) got.get("status"), jsonPairs(),
            wireFailure("station_no_route", "no").getBytes(StandardCharsets.UTF_8));
      }
      return answer(conn, in, out, req.path, 200,
          map("ref", instance, "version", got.get("version"), "state", "approved"),
          new ArrayList<>());
    }

    private List<String[]> jsonPairs() {
      List<String[]> pairs = new ArrayList<>();
      pairs.add(new String[] {"Content-Type", "application/json"});
      return pairs;
    }

    private boolean answer(Socket conn, InputStream in, OutputStream out, String path,
        int status, Object value, List<String[]> extra) throws IOException {
      List<String[]> pairs = jsonPairs();
      pairs.addAll(extra);
      return send(conn, in, out, path, status, pairs,
          Json.stringify(value).getBytes(StandardCharsets.UTF_8));
    }

    private boolean send(Socket conn, InputStream in, OutputStream out, String path,
        int status, List<String[]> pairs, byte[] data) throws IOException {
      StringBuilder head = new StringBuilder();
      head.append("HTTP/1.1 ").append(status).append(' ').append(reason(status)).append("\r\n");
      for (String[] pair : pairs) {
        head.append(pair[0]).append(": ").append(pair[1]).append("\r\n");
      }
      head.append("Content-Length: ").append(data.length).append("\r\n");
      if (closes) {
        head.append("Connection: close\r\n");
      }
      head.append("\r\n");
      out.write(head.toString().getBytes(StandardCharsets.ISO_8859_1));
      if (stall.contains(path)) {
        out.write(data, 0, Math.min(4, data.length));
        out.flush();
        gone(conn, in);
      } else if (trickle.contains(path)) {
        if (dribbled(conn, in, out, data)) {
          return true;
        }
      } else {
        out.write(data);
        out.flush();
        return true;
      }
      synchronized (mu) {
        cut.add(path);
      }
      return false;
    }

    // Whether every byte went before the client hung up.
    private static boolean dribbled(Socket conn, InputStream in, OutputStream out, byte[] data) {
      try {
        conn.setSoTimeout(300);
        for (byte one : data) {
          out.write(one);
          out.flush();
          try {
            if (0 > in.read()) {
              return false;
            }
          } catch (SocketTimeoutException quiet) {
            // Still there.
          }
        }
        return true;
      } catch (IOException err) {
        return false;
      }
    }

    private static String reason(int status) {
      switch (status) {
        case 200:
          return "OK";
        case 401:
          return "Unauthorized";
        case 403:
          return "Forbidden";
        case 404:
          return "Not Found";
        default:
          return "Status";
      }
    }
  }

  static void shut(java.io.Closeable sock) {
    if (null != sock) {
      try {
        sock.close();
      } catch (IOException err) {
        // Already closed.
      }
    }
  }

  static String queryValue(String query, String name) {
    if (null == query) {
      return "";
    }
    for (String part : query.split("&")) {
      int eq = part.indexOf('=');
      String key = 0 > eq ? part : part.substring(0, eq);
      if (name.equals(URLDecoder.decode(key, StandardCharsets.UTF_8))) {
        return 0 > eq ? "" : URLDecoder.decode(part.substring(eq + 1), StandardCharsets.UTF_8);
      }
    }
    return "";
  }

  /** One request as it came: the head, then a body of its declared length. */
  static final class Request {
    final String method;
    final String path;
    final String query;
    final List<String[]> pairs;
    final byte[] body;

    private Request(String method, String path, String query, List<String[]> pairs, byte[] body) {
      this.method = method;
      this.path = path;
      this.query = query;
      this.pairs = pairs;
      this.body = body;
    }

    static Request read(InputStream in) throws IOException {
      ByteArrayOutputStream head = new ByteArrayOutputStream();
      int matched = 0;
      while (4 > matched) {
        int one = in.read();
        if (0 > one) {
          return null;
        }
        head.write(one);
        matched = ('\r' == one && (0 == matched || 2 == matched))
            || ('\n' == one && (1 == matched || 3 == matched)) ? matched + 1
            : '\r' == one ? 1 : 0;
      }
      String[] lines = head.toString(StandardCharsets.ISO_8859_1).split("\r\n");
      String[] first = lines[0].split(" ");
      String target = 1 < first.length ? first[1] : "/";
      int mark = target.indexOf('?');
      List<String[]> pairs = new ArrayList<>();
      long length = 0;
      for (int at = 1; at < lines.length; at++) {
        int colon = lines[at].indexOf(':');
        if (0 < colon) {
          String name = lines[at].substring(0, colon).trim();
          String value = lines[at].substring(colon + 1).trim();
          pairs.add(new String[] {name, value});
          if ("content-length".equalsIgnoreCase(name)) {
            length = Long.parseLong(value);
          }
        }
      }
      byte[] body = in.readNBytes((int) length);
      return new Request(first[0], 0 > mark ? target : target.substring(0, mark),
          0 > mark ? null : target.substring(mark + 1), pairs, body);
    }
  }

  // --- the library side ---

  static Map<String, Object> sdkConfig(String slug) {
    return map(
        "main", map("name", slug.substring(0, 1).toUpperCase(Locale.ROOT) + slug.substring(1),
            "slug", slug, "version", "0.0.1", "target", "java"),
        "feature", map(),
        "options", map("base", "http://api.test", "auth", map("prefix", "Bearer"),
            "entity", map()),
        "entity", map());
  }

  /** What the generated feature keeps on an operation's context. */
  static final class Op {
    String corr;
    Long start;
    boolean raw;
  }

  /**
   * One SDK bound to the station as the generated feature binds it, sending
   * as the SDK's pipeline does: the placeholder in its auth header, where
   * construction through station planted it (design 3.6).
   */
  static final class Harness {
    final Station st;
    final String name;
    final Map<String, Object> options = map();
    final Station.Transport base;

    Harness(Station st, String slug, Station.Transport base) {
      this.st = st;
      this.base = base;
      options.put("apikey", SecretBroker.placeholderFor(slug));
      Map<String, Object> binding = st.featureBinding(this, List.of("station"), null,
          sdkConfig(slug), options, map("active", true));
      this.name = (String) binding.get("plugin");
    }

    Op op() {
      return new Op();
    }

    void begin(Op op) {
      op.corr = st.nextCorr();
      op.start = System.currentTimeMillis();
    }

    void done(Op op, String entity, String opname) {
      st.opEvent(name, op.corr, op.start, entity, opname, "ok");
    }

    Object fetch(String fullurl, Map<String, Object> fetchdef, Op op) {
      return st.transport(name, fullurl, fetchdef, true, null == op ? null : op.corr,
          null != op && op.raw, base);
    }

    Object send(String fullurl, Map<String, Object> extra, Op op) {
      Map<String, Object> headers = map("authorization", "Bearer " + options.get("apikey"));
      Map<String, Object> fetchdef = map("method", "GET");
      if (null != extra) {
        for (Map.Entry<String, Object> one : extra.entrySet()) {
          if ("headers".equals(one.getKey())) {
            headers.putAll((Map<String, Object>) one.getValue());
          } else {
            fetchdef.put(one.getKey(), one.getValue());
          }
        }
      }
      fetchdef.put("headers", headers);
      return fetch(fullurl, fetchdef, op);
    }

    Map<String, Object> must(String fullurl) {
      return must(fullurl, null, null);
    }

    Map<String, Object> must(String fullurl, Map<String, Object> extra, Op op) {
      try {
        return (Map<String, Object>) send(fullurl, extra, op);
      } catch (RuntimeException err) {
        throw new AssertionError("send " + fullurl + ": " + err, err);
      }
    }

    StationError code(String fullurl) {
      return code(fullurl, null);
    }

    StationError code(String fullurl, Map<String, Object> extra) {
      try {
        send(fullurl, extra, null);
      } catch (StationError err) {
        return err;
      } catch (RuntimeException err) {
        throw new AssertionError("send " + fullurl + ": expected a station error, got " + err, err);
      }
      throw new AssertionError("send " + fullurl + ": expected a station error, got none");
    }
  }

  /** What went around the proxy, as the SDK's own transport saw it. */
  static final class Direct {
    final String url;
    final Map<String, Object> def;

    Direct(String url, Map<String, Object> def) {
      this.url = url;
      this.def = def;
    }
  }

  /** acme bound to the station; what goes around the proxy answers "direct". */
  static Harness boundAcme(Station st, List<Direct> direct) {
    return boundNamed(st, "acme", direct);
  }

  static Harness boundNamed(Station st, String slug, List<Direct> direct) {
    return new Harness(st, slug, (fullurl, fetchdef) -> {
      synchronized (direct) {
        direct.add(new Direct(fullurl, fetchdef));
      }
      return map("status", 200, "statusText", "OK", "headers", map(),
          "json", (Supplier<Object>) () -> null, "body", "direct");
    });
  }

  static String bodyText(Map<String, Object> res) {
    Object body = res.get("body");
    if (body instanceof String) {
      return (String) body;
    }
    if (!(body instanceof InputStream)) {
      throw new AssertionError("body: " + (null == body ? "null" : body.getClass().getName()));
    }
    try (InputStream in = (InputStream) body) {
      return new String(in.readAllBytes(), StandardCharsets.UTF_8);
    } catch (IOException err) {
      throw new AssertionError("body: " + err, err);
    }
  }

  static List<String> warns(Station st) {
    List<String> out = new ArrayList<>();
    for (Map<String, Object> event : st.events()) {
      Object meta = event.get("meta");
      Object warn = meta instanceof Map ? ((Map<String, Object>) meta).get("warn") : null;
      if ("station".equals(event.get("kind")) && warn instanceof String) {
        out.add((String) warn);
      }
    }
    return out;
  }

  // The link hands a warning over after releasing its lock, so its state can be seen first.
  static List<String> warnsOnce(Station st, int count) {
    until("the warning", 3000, () -> warns(st).size() >= count);
    return warns(st);
  }

  static int warnsWith(Station st, String part) {
    int count = 0;
    for (String warn : warns(st)) {
      count += warn.contains(part) ? 1 : 0;
    }
    return count;
  }

  static List<Map<String, Object>> httpEvents(Station st) {
    List<Map<String, Object>> out = new ArrayList<>();
    for (Map<String, Object> event : st.events()) {
      if ("http".equals(event.get("kind"))) {
        out.add(event);
      }
    }
    return out;
  }

  static Map<String, Object> httpOf(Map<String, Object> event) {
    return (Map<String, Object>) event.get("http");
  }

  static Map<String, Object> envOf(Seen call) {
    return (Map<String, Object>) Json.parse(call.body);
  }

  static boolean eventsHold(Station st, String text) {
    return Json.stringify(st.events()).contains(text);
  }

  static Map<String, Object> carriesBinding() {
    return map("state", "approved", "resolve", "library", "ttlSeconds", 300,
        "carries", List.of("body", "url"));
  }

  static IntFunction<Map<String, Object>> always(Map<String, Object> binding) {
    return n -> binding;
  }

  static Map<String, Object> proxyOf(Station st) {
    return (Map<String, Object>) st.status().get("proxy");
  }

  static BooleanSupplier attachedOf(Station st) {
    return () -> "attached".equals(st.status().get("mode"));
  }

  static BooleanSupplier soloOf(Station st) {
    return () -> "solo".equals(proxyOf(st).get("state"));
  }

  static BooleanSupplier sessionsOf(Station st) {
    return () -> !((List<Object>) proxyOf(st).get("sessions")).isEmpty();
  }

  static List<String> sessionsSeen(List<Seen> calls) {
    List<String> out = new ArrayList<>();
    for (Seen call : calls) {
      out.add(call.get("station-session"));
    }
    return Collections.unmodifiableList(out);
  }

  static List<Seen> batchesWith(FakeProxy fake, String plugin) {
    List<Seen> out = new ArrayList<>();
    for (Seen call : fake.calls("/v1/events")) {
      boolean holds = false;
      for (String line : call.body.split("\n")) {
        Object ev = line.isEmpty() ? null : Json.parse(line);
        holds = holds || (ev instanceof Map && "http".equals(((Map<String, Object>) ev).get("kind"))
            && plugin.equals(((Map<String, Object>) ev).get("plugin")));
      }
      if (holds) {
        out.add(call);
      }
    }
    return out;
  }
}
