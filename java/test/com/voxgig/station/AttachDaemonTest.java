package com.voxgig.station;

import static com.voxgig.station.AttachKit.attachedOf;
import static com.voxgig.station.AttachKit.bodyText;
import static com.voxgig.station.AttachKit.check;
import static com.voxgig.station.AttachKit.checkeq;
import static com.voxgig.station.AttachKit.httpEvents;
import static com.voxgig.station.AttachKit.map;
import static com.voxgig.station.AttachKit.proxyOf;
import static com.voxgig.station.AttachKit.until;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import com.voxgig.station.AttachKit.Harness;
import com.voxgig.station.AttachKit.Op;
import com.voxgig.station.AttachKit.Skip;
import com.voxgig.station.AttachKit.Suite;

import java.io.BufferedReader;
import java.io.File;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Proxy;
import java.net.ServerSocket;
import java.net.URI;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.function.BiFunction;

/**
 * station-attach.md 8: the library against the real daemon from proxy/,
 * built with `make -C proxy build`. It skips, naming why, when absent.
 * go/attach_daemon_test.go is the suite this one ports.
 */
@SuppressWarnings("unchecked")
public final class AttachDaemonTest {

  static final String DAEMON_VALUE = "sk_live_daemon_7";

  private AttachDaemonTest() {}

  static Path daemonBin() {
    String given = System.getenv("STATION_PROXY_BIN");
    return null != given && !given.isEmpty() ? Paths.get(given)
        : Paths.get("..", "proxy", "voxgig-station").toAbsolutePath().normalize();
  }

  /** The daemon's own API, as a tool that holds its token calls it. */
  static final class Wire {
    final String url;
    final String token;

    Wire(String url, String token) {
      this.url = url;
      this.token = token;
    }

    Map<String, Object> call(String method, String path, Object body) throws Exception {
      HttpURLConnection conn = (HttpURLConnection) URI.create(url + path).toURL()
          .openConnection(Proxy.NO_PROXY);
      conn.setConnectTimeout(10000);
      conn.setReadTimeout(10000);
      conn.setRequestMethod(method);
      conn.setRequestProperty("Authorization", "Bearer " + token);
      conn.setRequestProperty("Station-Protocol", "1");
      if (null != body) {
        conn.setDoOutput(true);
        conn.setRequestProperty("Content-Type", "application/json");
        try (OutputStream out = conn.getOutputStream()) {
          out.write(Attach.json(body).getBytes(StandardCharsets.UTF_8));
        }
      }
      try (InputStream in = 400 <= conn.getResponseCode() ? conn.getErrorStream()
          : conn.getInputStream()) {
        return (Map<String, Object>) Attach.parseJson(
            new String(in.readAllBytes(), StandardCharsets.UTF_8));
      } finally {
        conn.disconnect();
      }
    }
  }

  /**
   * What the API answers: header pairs, then text, and a length to declare in place of the
   * text's, which sends the text and closes short of it.
   */
  static final class Answer {
    final List<String[]> pairs;
    final String text;
    Long declared;

    Answer(String text, String... namevalue) {
      this.pairs = new ArrayList<>();
      for (int i = 0; i + 1 < namevalue.length; i += 2) {
        pairs.add(new String[] {namevalue[i], namevalue[i + 1]});
      }
      this.text = text;
    }

    Answer declaring(long length) {
      this.declared = length;
      return this;
    }
  }

  static void holdsNone(String what, Object value) {
    check(!Attach.json(value).contains(DAEMON_VALUE), what + " holds the value");
  }

  static String readTrimmed(Path file) throws Exception {
    return new String(Files.readAllBytes(file), StandardCharsets.UTF_8).strip();
  }

  static final class Daemon {
    final Suite t;
    final Path bin = daemonBin();

    Daemon(Suite t) {
      this.t = t;
      if (!Files.isRegularFile(bin)) {
        throw new Skip("no daemon at " + bin + " (make -C proxy build)");
      }
    }

    Path home() throws Exception {
      Path home = Files.createTempDirectory("station-daemon-");
      t.cleanup(() -> AttachKit.remove(home.toFile()));
      return home;
    }

    Process spawn(List<String> args, Path home, boolean output) throws Exception {
      List<String> command = new ArrayList<>();
      command.add(bin.toString());
      command.addAll(args);
      ProcessBuilder pb = new ProcessBuilder(command);
      pb.environment().put("HOME", home.toString());
      pb.redirectInput(ProcessBuilder.Redirect.from(new File("/dev/null")));
      pb.redirectError(ProcessBuilder.Redirect.DISCARD);
      if (!output) {
        pb.redirectOutput(ProcessBuilder.Redirect.DISCARD);
      }
      Process proc = pb.start();
      t.cleanup(() -> {
        proc.destroyForcibly();
        try {
          proc.waitFor(10, TimeUnit.SECONDS);
        } catch (InterruptedException err) {
          Thread.currentThread().interrupt();
        }
      });
      return proc;
    }

    static void writeJson(Path file, Object value) throws Exception {
      Files.write(file, Attach.json(value).getBytes(StandardCharsets.UTF_8));
    }

    /** A daemon whose config declares `sdk`, in front of an API that answers with `answer`. */
    Object[] withDaemon(Map<String, Object> sdk,
        BiFunction<HttpExchange, byte[], Answer> answer) throws Exception {
      Path home = home();
      Path config = home.resolve("station.json");
      writeJson(config, map("station", 1, "profiles", map("default", map("sdk", sdk))));

      HttpServer api = HttpServer.create(
          new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
      api.createContext("/", exchange -> {
        try {
          byte[] raw = exchange.getRequestBody().readAllBytes();
          Answer said = answer.apply(exchange, raw);
          byte[] data = said.text.getBytes(StandardCharsets.UTF_8);
          for (String[] pair : said.pairs) {
            exchange.getResponseHeaders().add(pair[0], pair[1]);
          }
          exchange.sendResponseHeaders(200, null == said.declared ? data.length : said.declared);
          try (OutputStream out = exchange.getResponseBody()) {
            out.write(data);
            out.flush();
          }
        } finally {
          exchange.close();
        }
      });
      api.start();
      t.cleanup(() -> api.stop(0));

      int port;
      try (ServerSocket free = new ServerSocket(0, 0, InetAddress.getLoopbackAddress())) {
        port = free.getLocalPort();
      }
      String addr = "127.0.0.1:" + port;
      spawn(List.of("run", "--listen", addr, "--config", config.toString()), home, false);

      String base = "http://" + addr;
      Path tokenFile = home.resolve(".voxgig").resolve("station").resolve("token");
      until("the daemon", 10000, () -> {
        if (!Files.isRegularFile(tokenFile)) {
          return false;
        }
        try {
          HttpURLConnection conn = (HttpURLConnection) URI.create(base + "/v1/health").toURL()
              .openConnection(Proxy.NO_PROXY);
          conn.setConnectTimeout(1000);
          conn.setReadTimeout(1000);
          try {
            return 200 == conn.getResponseCode();
          } finally {
            conn.disconnect();
          }
        } catch (Exception err) {
          return false;
        }
      });
      Wire wire = new Wire(base, readTrimmed(tokenFile));
      System.setProperty("user.home", home.toString());
      return new Object[] {base, "http://127.0.0.1:" + api.getAddress().getPort(), wire};
    }

    /**
     * The daemon in testkit mode: its clock moves only when told, and the
     * transcript answers for the API, so nothing reaches a network.
     */
    Wire withTestkit(Map<String, Object> config, Map<String, Object> transcript)
        throws Exception {
      Path home = home();
      Path configFile = home.resolve("station.json");
      Path transcriptFile = home.resolve("transcript.json");
      writeJson(configFile, config);
      writeJson(transcriptFile, transcript);
      Process proc = spawn(List.of("testkit", "--config", configFile.toString(),
          "--transcript", transcriptFile.toString(), "--session-ttl", "1h"), home, true);

      BlockingQueue<String> lines = new ArrayBlockingQueue<>(1);
      Thread drain = new Thread(() -> {
        try (BufferedReader out = new BufferedReader(
            new InputStreamReader(proc.getInputStream(), StandardCharsets.UTF_8))) {
          String first = out.readLine();
          lines.offer(null == first ? "" : first);
          while (null != out.readLine()) {
            // Kept drained, so the daemon never blocks on a full pipe.
          }
        } catch (Exception err) {
          lines.offer("");
        }
      });
      drain.setDaemon(true);
      drain.start();
      String line = lines.poll(10, TimeUnit.SECONDS);
      check(null != line && !line.isEmpty(), "testkit printed nothing in 10s");
      Map<String, Object> announced = (Map<String, Object>) Attach.parseJson(line);

      System.setProperty("user.home", home.toString());
      return new Wire((String) announced.get("url"),
          readTrimmed(Paths.get((String) announced.get("tokenFile"))));
    }
  }

  // The environment cannot be set in-process: the library's value comes
  // from its config instead of ACME_APIKEY.
  static Map<String, Object> libraryConfig(Map<String, Object> sdk) {
    Map<String, Object> profile = map("secrets", map("providers", List.of(
        map("kind", "memory", "values", map("ACME_APIKEY", DAEMON_VALUE)))));
    if (null != sdk) {
      profile.put("sdk", sdk);
    }
    return map("station", 1, "profiles", map("default", profile));
  }

  static Station daemonStation(Suite t, String proxy, Map<String, Object> config) {
    Station st = new Station(map("proxy", proxy, "config", config));
    t.cleanup(st::close);
    until("attached", 5000, attachedOf(st));
    return st;
  }

  static Harness boundToDaemon(Station st) {
    return new Harness(st, "acme", (fullurl, fetchdef) -> {
      throw new AssertionError("nothing may go direct: " + fullurl);
    });
  }

  static List<Object> sessionIds(Wire wire) throws Exception {
    List<Object> out = new ArrayList<>();
    Object sessions = wire.call("GET", "/v1/status", null).get("sessions");
    if (sessions instanceof List) {
      for (Object one : (List<Object>) sessions) {
        out.add(((Map<String, Object>) one).get("session"));
      }
    }
    return out;
  }

  static List<Object> sessionsNow(Wire wire) {
    try {
      return sessionIds(wire);
    } catch (Exception err) {
      throw new AssertionError("the daemon's status: " + err);
    }
  }

  static String states(Station st) {
    List<String> out = new ArrayList<>();
    for (Object row : (List<Object>) proxyOf(st).get("sessions")) {
      out.add(String.valueOf(((Map<String, Object>) row).get("state")));
    }
    return String.join(",", out);
  }

  public static void main(String[] args) {
    Suite t = new Suite(0 < args.length ? args[0] : "");

    t.test("forwards, captures without the credential, and ends the session", () -> {
      Daemon d = new Daemon(t);
      // The API echoes the credential back: design 15's capture case.
      Object[] up = d.withDaemon(map("acme", map("capture", "full")), (req, raw) -> new Answer(
          "you sent " + String.valueOf(req.getRequestHeaders().getFirst("Authorization")),
          "Content-Type", "text/plain", "X-Rep", "a", "X-Rep", "b"));
      Wire wire = (Wire) up[2];
      Station st = daemonStation(t, (String) up[0], libraryConfig(null));
      Harness h = boundToDaemon(st);

      Op op = h.op();
      h.begin(op);
      Map<String, Object> res = h.must(up[1] + "/echo", null, op);
      checkeq(res.get("status"), 200, "status");
      checkeq(((Map<String, Object>) res.get("headers")).get("x-rep"), "a, b", "repeated");
      checkeq(bodyText(res), "you sent Bearer " + DAEMON_VALUE, "the API got the real value");

      List<Object> captures =
          (List<Object>) wire.call("GET", "/v1/traffic?plugin=acme", null).get("captures");
      checkeq(captures.size(), 1, "captures");
      Map<String, Object> capture = (Map<String, Object>) captures.get(0);
      Object corr = httpEvents(st).get(0).get("corr");
      check(corr instanceof String && !((String) corr).isEmpty(), "corr");
      checkeq(capture.get("corr"), corr, "the capture's corr");
      checkeq(capture.get("status"), 200, "the capture's status");
      checkeq(capture.get("depth"), "full", "Station-Redact let the daemon keep the bodies");
      holdsNone("the capture", capture);

      check(Attach.json(wire.call("GET", "/v1/status", null)).contains("acme"),
          "the session is live in the daemon's status");
      st.close();
      check(!Attach.json(wire.call("GET", "/v1/status", null).get("sessions")).contains("acme"),
          "close ended the session");
    });

    t.test("places a credential in the query and carries bytes, capturing neither", () -> {
      Daemon d = new Daemon(t);
      List<byte[]> got = new ArrayList<>();
      Object[] up = d.withDaemon(map("acme", map("capture", "full")), (req, raw) -> {
        synchronized (got) {
          got.add(raw);
        }
        return new Answer("you sent " + req.getRequestURI(), "Content-Type", "text/plain");
      });
      Wire wire = (Wire) up[2];
      Station st = daemonStation(t, (String) up[0], libraryConfig(null));
      Harness h = boundToDaemon(st);

      String target = up[1] + "/up?key="
          + URLEncoder.encode((String) h.options.get("apikey"), StandardCharsets.UTF_8);
      byte[] sent = {0, (byte) 0xff, (byte) 0xfe, 1};
      Map<String, Object> res = h.must(target, map("method", "PUT", "body", sent,
          "headers", map("content-type", "application/octet-stream")), null);
      checkeq(res.get("status"), 200, "status");
      checkeq(bodyText(res), "you sent /up?key=" + DAEMON_VALUE,
          "the API got the value in its query");
      synchronized (got) {
        checkeq(got.size(), 1, "one request");
        check(Arrays.equals(sent, got.get(0)), "and the bytes as the SDK sent them");
      }

      Map<String, Object> capture = (Map<String, Object>) ((List<Object>) wire.call("GET",
          "/v1/traffic?plugin=acme", null).get("captures")).get(0);
      checkeq(capture.get("reqUrl"), target, "the capture keeps the placeholder");
      checkeq(capture.get("reqBinary"), true, "reqBinary");
      checkeq(capture.get("reqBodyBytes"), 4, "reqBodyBytes");
      checkeq(capture.get("replayable"), false, "replayable");
      check(!capture.containsKey("reqBody"), "bytes are recorded by their size alone");
      checkeq(capture.get("resBody"), "you sent /up?key=[redacted]", "resBody");
      holdsNone("the capture", capture);
    });

    t.test("fails the read of a body the API cuts short, and stays attached", () -> {
      Daemon d = new Daemon(t);
      Object[] up = d.withDaemon(map("acme", map()), (req, raw) -> {
        String path = req.getRequestURI().getPath();
        if ("/short".equals(path)) {
          return new Answer("{\"partial\":\"seven").declaring(100);
        }
        return "/gzip".equals(path)
            ? new Answer("this is not gzip", "Content-Encoding", "gzip") : new Answer("whole");
      });
      Wire wire = (Wire) up[2];
      Station st = daemonStation(t, (String) up[0], libraryConfig(null));
      Harness h = boundToDaemon(st);

      for (String path : List.of("/short", "/gzip")) {
        Object res = null;
        RuntimeException failed = null;
        try {
          res = h.send(up[1] + path, null, null);
        } catch (RuntimeException err) {
          failed = err;
        }
        check(null != failed, "the read of " + path + " through the proxy fails too, not " + res);
      }
      check(attachedOf(st).getAsBoolean(), "a body that failed is not a lost proxy");
      checkeq(bodyText(h.must(up[1] + "/whole")), "whole", "the next call reads whole");
      int failures = 0;
      for (Object one : (List<Object>) wire.call("GET", "/v1/traffic?plugin=acme", null)
          .get("captures")) {
        if (String.valueOf(((Map<String, Object>) one).get("reason"))
            .contains("upstream body failed")) {
          failures++;
        }
      }
      checkeq(failures, 2, "the daemon recorded both failures");
    });

    t.test("renews a grant the testkit clock expires and sends once more", () -> {
      Daemon d = new Daemon(t);
      List<Object> exchanges = new ArrayList<>();
      for (String name : List.of("first", "second")) {
        exchanges.add(map("name", name,
            "request", map("method", "GET", "url", "https://api.acme.test/item",
                "headers", map("authorization", "Bearer " + DAEMON_VALUE)),
            "response", map("headers", map("content-type", "text/plain"), "body", name)));
      }
      Wire wire = d.withTestkit(map("station", 1, "profiles", map("default", map(
          "secrets", map("providers", List.of(
              map("kind", "memory", "values", map("ACME_APIKEY", DAEMON_VALUE)))),
          "sdk", map("acme", map("resolve", "proxy", "capture", "full",
              "policy", map("hosts", List.of("api.acme.test"))))))),
          map("transcript", 1, "exchanges", exchanges));

      wire.call("POST", "/v1/approve/acme", null);
      Station st = daemonStation(t, wire.url, map("station", 1, "profiles", map("default",
          map("sdk", map("acme", map("resolve", "proxy"))))));
      Harness h = boundToDaemon(st);
      check(!String.valueOf(h.options.get("apikey")).contains(DAEMON_VALUE),
          "the application never holds the value");

      checkeq(bodyText(h.must("https://api.acme.test/item")), "first", "first");
      List<Object> before = sessionIds(wire);

      Object clock = wire.call("POST", "/v1/testkit/clock", map("advance", "16m")).get("clock");
      checkeq(clock, "2026-01-01T00:16:00Z", "clock");
      checkeq(bodyText(h.must("https://api.acme.test/item")), "second",
          "the daemon refused the expired grant, and the library renewed it and sent once more");

      boolean renewed = false;
      for (Object one : sessionIds(wire)) {
        renewed = renewed || !before.contains(one);
      }
      check(renewed, "renewal registered a new session");
      Map<String, Object> kit = wire.call("GET", "/v1/testkit", null);
      List<Object> used = new ArrayList<>();
      for (Object one : (List<Object>) kit.get("exchanges")) {
        used.add(((Map<String, Object>) one).get("used"));
      }
      checkeq(used, List.of(true, true), "every exchange used");
      checkeq(kit.get("unmatched"), 0,
          "every request the daemon sent was one the transcript expected");
      Map<String, Object> traffic = wire.call("GET", "/v1/traffic?plugin=acme", null);
      checkeq(((List<Object>) traffic.get("captures")).size(), 2, "captures");
      holdsNone("the traffic", traffic);
    });

    t.test("an approval and a revocation reach a running station through its policy poll", () -> {
      Daemon d = new Daemon(t);
      Wire wire = d.withTestkit(map("station", 1, "profiles", map("default", map(
          "secrets", map("providers", List.of(
              map("kind", "memory", "values", map("ACME_APIKEY", DAEMON_VALUE)))),
          "sdk", map("acme", map("resolve", "proxy", "capture", "full",
              "policy", map("hosts", List.of("api.acme.test"))))))),
          map("transcript", 1, "exchanges", List.of(map("name", "item",
              "request", map("method", "GET", "url", "https://api.acme.test/item",
                  "headers", map("authorization", "Bearer " + DAEMON_VALUE)),
              "response", map("headers", map("content-type", "text/plain"), "body", "item")))));
      Station st = daemonStation(t, wire.url, map("station", 1, "profiles", map("default",
          map("sdk", map("acme", map("resolve", "proxy"))))));
      Harness h = boundToDaemon(st);
      until("pending", 5000, () -> "pending".equals(states(st)));
      List<Object> pending = sessionIds(wire);

      wire.call("POST", "/v1/approve/acme", null);
      until("approved", 5000, () -> "approved".equals(states(st)));
      until("the session the pending policy bound is ended", 5000,
          () -> 1 == sessionsNow(wire).size());
      List<Object> approved = sessionIds(wire);
      check(!pending.contains(approved.get(0)),
          "the approval registered the instance again, before any call");

      checkeq(bodyText(h.must("https://api.acme.test/item")), "item", "item");
      checkeq(sessionIds(wire), approved, "the call went with the grant that registration brought");

      wire.call("DELETE", "/v1/grants/acme", null);
      until("registered again", 5000, () -> {
        List<Object> now = sessionsNow(wire);
        return 1 == now.size() && !approved.contains(now.get(0));
      });
      checkeq(states(st), "approved",
          "a revocation ends the grant, and the instance registers again under its approval");
    });

    System.exit(t.finish("attach daemon"));
  }
}
