package com.voxgig.station;

import static com.voxgig.station.AttachKit.check;
import static com.voxgig.station.AttachKit.checkeq;
import static com.voxgig.station.AttachKit.httpEvents;
import static com.voxgig.station.AttachKit.httpOf;
import static com.voxgig.station.AttachKit.map;
import static com.voxgig.station.AttachKit.pause;

import com.voxgig.station.AttachKit.Harness;
import com.voxgig.station.AttachKit.Op;
import com.voxgig.station.AttachKit.Suite;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedList;
import java.util.List;
import java.util.Map;
import java.util.function.IntFunction;

/**
 * typescript/test/event.test.ts's 'http-event bytes', against the bodies a
 * java SDK's fetcher returns: text it has read in full, or a stream it has
 * not. go/bytes_test.go is the suite this one ports.
 */
@SuppressWarnings("unchecked")
public final class BytesTest {

  private BytesTest() {}

  /** Each part its own read; a whole read takes what is left. */
  static final class Chunks extends InputStream {
    final LinkedList<byte[]> parts = new LinkedList<>();
    boolean closed;

    Chunks(String... parts) {
      for (String part : parts) {
        this.parts.add(part.getBytes(StandardCharsets.UTF_8));
      }
    }

    @Override
    public int read() {
      byte[] one = new byte[1];
      return 0 > read(one, 0, 1) ? -1 : one[0] & 0xff;
    }

    @Override
    public int read(byte[] into, int off, int len) {
      if (0 == len) {
        return 0;
      }
      if (parts.isEmpty()) {
        return -1;
      }
      byte[] head = parts.removeFirst();
      int got = Math.min(len, head.length);
      System.arraycopy(head, 0, into, off, got);
      if (got < head.length) {
        byte[] rest = new byte[head.length - got];
        System.arraycopy(head, got, rest, 0, rest.length);
        parts.addFirst(rest);
      }
      return got;
    }

    @Override
    public void close() {
      closed = true;
    }
  }

  static Station.Transport answering(IntFunction<Map<String, Object>> answer) {
    int[] seen = {0};
    return (fullurl, fetchdef) -> answer.apply(++seen[0]);
  }

  /** n x's then 10n y's, each part its own read. */
  static Map<String, Object> numbered(int n, List<Chunks> made) {
    Chunks body = new Chunks("x".repeat(n), "y".repeat(10 * n));
    made.add(body);
    return map("status", 500 + n, "headers", map(), "body", body);
  }

  static Station.Transport numbering(List<Chunks> made) {
    return answering(n -> numbered(n, made));
  }

  static byte[] readAll(InputStream body) throws IOException {
    ByteArrayOutputStream out = new ByteArrayOutputStream();
    byte[] buf = new byte[64];
    for (int got = body.read(buf, 0, 64); 0 <= got; got = body.read(buf, 0, 64)) {
      out.write(buf, 0, got);
    }
    return out.toByteArray();
  }

  static int readOnce(InputStream body) throws IOException {
    return body.read(new byte[64], 0, 64);
  }

  static List<String> sizes(Station st) {
    List<String> out = new ArrayList<>();
    for (Map<String, Object> event : httpEvents(st)) {
      Map<String, Object> http = httpOf(event);
      out.add(http.get("status") + ":" + http.get("bytes"));
    }
    return out;
  }

  static Station offStation(Suite t) {
    Station st = new Station(map("proxy", "off", "config", map("station", 1, "profiles",
        map("default", map("secrets", map("providers", List.of(
            map("kind", "memory", "values", map("VAULT_APIKEY", "v")))))))));
    t.cleanup(st::close);
    return st;
  }

  static InputStream bodyOf(Harness h, Op op) {
    Map<String, Object> res = (Map<String, Object>) h.fetch("https://h/x", map("method", "GET"), op);
    Object body = res.get("body");
    check(body instanceof InputStream, String.valueOf(body));
    return (InputStream) body;
  }

  public static void main(String[] args) {
    Suite t = new Suite(0 < args.length ? args[0] : "");

    t.test("bytes of a body with no length are counted as the sdk reads it", () -> {
      Station st = offStation(t);
      Harness h = new Harness(st, "vault", answering(n -> map("status", 200, "headers", map(),
          "body", new Chunks("{\"a\":", "\"café\"", "}"))));
      InputStream body = bodyOf(h, null);
      checkeq(sizes(st), List.of(), "not before the body ends");
      pause(200);
      checkeq(new String(readAll(body), StandardCharsets.UTF_8), "{\"a\":\"café\"}", "body");
      checkeq(sizes(st), List.of("200:13"), "twelve characters, one of them two bytes");
      long took = ((Number) httpOf(httpEvents(st).get(0)).get("durationMs")).longValue();
      check(150 > took, "timed to the headers, not the body: " + took + "ms");
    });

    t.test("bytes of a declared content-length are reported at once", () -> {
      Station st = offStation(t);
      Harness h = new Harness(st, "vault", answering(n -> map("status", 201,
          "headers", map("content-length", "7"), "body", new Chunks("{\"a\":1}"))));
      bodyOf(h, null);
      checkeq(sizes(st), List.of("201:7"), "the body unread");
    });

    t.test("bytes of text read in full are its length and the mock's are none", () -> {
      Station st = offStation(t);
      Harness h = new Harness(st, "vault", answering(n -> 1 == n
          ? map("status", 200, "headers", map(), "body", "café")
          : map("status", 200, "body", "not-used".getBytes(StandardCharsets.UTF_8))));
      for (int i = 0; i < 2; i++) {
        h.fetch("https://h/x", map("method", "GET"), null);
      }
      checkeq(sizes(st), List.of("200:5", "200:0"),
          "bytes, not characters; and the mock's body is no response's");
    });

    t.test("bytes are counted however the sdk reads the body", () -> {
      Station st = offStation(t);
      byte[] text = "one\ntwo\nthree\nfour\nfive\n".getBytes(StandardCharsets.UTF_8);
      Harness h = new Harness(st, "vault", answering(n -> map("status", 200, "headers", map(),
          "body", new java.io.ByteArrayInputStream(text))));
      InputStream body = bodyOf(h, null);
      ByteArrayOutputStream got = new ByteArrayOutputStream();
      got.write(body.read());
      byte[] into = new byte[6];
      got.write(into, 1, body.read(into, 1, 4));
      got.write(body.readNBytes(3));
      checkeq(sizes(st), List.of(), "not before the end");
      body.transferTo(got);
      checkeq(new String(got.toByteArray(), StandardCharsets.UTF_8),
          new String(text, StandardCharsets.UTF_8), "body");
      checkeq(sizes(st), List.of("200:" + text.length), "every read counted");
    });

    t.test("a body a try-with-resources block leaves is counted at its close", () -> {
      Station st = offStation(t);
      List<Chunks> made = new ArrayList<>();
      Harness h = new Harness(st, "vault", numbering(made));
      try (InputStream body = bodyOf(h, null)) {
        readOnce(body);
      }
      checkeq(sizes(st), List.of("501:1"), "at the close");
      check(made.get(0).closed, "the close reaches the body");
    });

    t.test("a whole read ends the body and an empty one does not", () -> {
      Station st = offStation(t);
      Harness h = new Harness(st, "vault", numbering(new ArrayList<>()));
      InputStream body = bodyOf(h, null);
      checkeq(body.read(new byte[0], 0, 0), 0, "a read of nothing");
      checkeq(sizes(st), List.of(), "a read of nothing ends nothing");
      checkeq(new String(body.readAllBytes(), StandardCharsets.UTF_8), "x" + "y".repeat(10),
          "whole");
      checkeq(sizes(st), List.of("501:11"), "at the whole read");
    });

    t.test("bytes of a body left unread are reported at the next request or the end", () -> {
      Station st = offStation(t);
      Harness h = new Harness(st, "vault", numbering(new ArrayList<>()));
      Op op = h.op();
      h.begin(op);
      bodyOf(h, op);
      checkeq(sizes(st), List.of(), "unread");
      InputStream second = bodyOf(h, op);
      checkeq(sizes(st), List.of("501:0"), "the next request ends the first");
      readAll(second);
      readOnce(bodyOf(h, op));
      checkeq(sizes(st), List.of("501:0", "502:22"), "the second at its end");
      h.done(op, "note", "load");
      checkeq(sizes(st), List.of("501:0", "502:22", "503:3"),
          "what was read, nothing ahead of it");
      List<Map<String, Object>> events = st.events();
      checkeq(List.of(events.get(events.size() - 2).get("kind"),
          events.get(events.size() - 1).get("kind")), List.of("http", "op"),
          "the response's event goes before its operation's");
    });

    t.test("bytes of a body closed part-read are what was read", () -> {
      Station st = offStation(t);
      List<Chunks> made = new ArrayList<>();
      Harness h = new Harness(st, "vault", numbering(made));
      Op op = h.op();
      h.begin(op);
      InputStream body = bodyOf(h, op);
      readOnce(body);
      body.close();
      checkeq(sizes(st), List.of("501:1"), "at the close");
      check(made.get(0).closed, "the close reaches the body");
      h.done(op, "note", "load");
      checkeq(sizes(st), List.of("501:1"), "once");
    });

    t.test("close reports every body still unread, inside an operation or outside", () -> {
      Station st = offStation(t);
      Harness h = new Harness(st, "vault", numbering(new ArrayList<>()));
      Op op = h.op();
      h.begin(op);
      InputStream first = bodyOf(h, null);
      InputStream second = bodyOf(h, null);
      readOnce(first);
      checkeq(sizes(st), List.of(), "outside an operation, the next request ends nothing");
      readAll(second);
      bodyOf(h, op);
      checkeq(sizes(st), List.of("502:22"), "the second at its end");
      st.close();
      List<String> want = List.of("502:22", "501:1", "503:0");
      checkeq(sizes(st), want, "what was read by then");
      readAll(first);
      h.done(op, "note", "load");
      checkeq(sizes(st), want, "each once");
    });

    System.exit(t.finish("bytes"));
  }
}
