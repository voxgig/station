// RUN: make test
// RUN-SOME: java -cp ... com.voxgig.station.AttachTest <part of a case name>
//
// station-attach.md §8: the library against a fake proxy that speaks the
// wire. go/attach_test.go is the suite this one ports. A case that needs
// VOXGIG_STATION_URL runs in a child JVM, as java cannot set its own
// environment.

package com.voxgig.station;

import static com.voxgig.station.AttachKit.ATTACH_TOKEN;
import static com.voxgig.station.AttachKit.ATTACH_VALUE;
import static com.voxgig.station.AttachKit.always;
import static com.voxgig.station.AttachKit.attachedOf;
import static com.voxgig.station.AttachKit.batchesWith;
import static com.voxgig.station.AttachKit.bodyText;
import static com.voxgig.station.AttachKit.boundAcme;
import static com.voxgig.station.AttachKit.boundNamed;
import static com.voxgig.station.AttachKit.carriesBinding;
import static com.voxgig.station.AttachKit.check;
import static com.voxgig.station.AttachKit.checkeq;
import static com.voxgig.station.AttachKit.envOf;
import static com.voxgig.station.AttachKit.eventsHold;
import static com.voxgig.station.AttachKit.httpEvents;
import static com.voxgig.station.AttachKit.httpOf;
import static com.voxgig.station.AttachKit.map;
import static com.voxgig.station.AttachKit.pause;
import static com.voxgig.station.AttachKit.proxyOf;
import static com.voxgig.station.AttachKit.reply;
import static com.voxgig.station.AttachKit.sessionsOf;
import static com.voxgig.station.AttachKit.sessionsSeen;
import static com.voxgig.station.AttachKit.soloOf;
import static com.voxgig.station.AttachKit.until;
import static com.voxgig.station.AttachKit.warns;
import static com.voxgig.station.AttachKit.warnsOnce;
import static com.voxgig.station.AttachKit.warnsWith;

import com.voxgig.sekreto.Json;
import com.voxgig.station.AttachKit.Direct;
import com.voxgig.station.AttachKit.FakeProxy;
import com.voxgig.station.AttachKit.Harness;
import com.voxgig.station.AttachKit.Op;
import com.voxgig.station.AttachKit.Seen;
import com.voxgig.station.AttachKit.Suite;

import java.io.BufferedReader;
import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CancellationException;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;
import java.util.function.Supplier;

@SuppressWarnings("unchecked")
public final class AttachTest {

  private AttachTest() {}

  static String qp(String text) {
    return URLEncoder.encode(text, StandardCharsets.UTF_8);
  }

  public static void main(String[] args) throws Exception {
    if (2 == args.length && "--child".equals(args[0])) {
      System.exit(child(args[1]));
    }
    if (2 == args.length && "--held".equals(args[0])) {
      held(args[1]);
      return;
    }
    Path home = Files.createTempDirectory("station-attach-home-");
    System.setProperty("user.home", home.toString());
    Suite t = new Suite(0 < args.length ? args[0] : null);
    attach(t);
    wire(t);
    appName(t);
    int code = t.finish("attach");
    AttachKit.remove(home.toFile());
    System.exit(code);
  }

  static void attach(Suite t) {
    t.test("carries the operation as an envelope", () -> {
      Path home = t.withToken(ATTACH_TOKEN);
      Path app = home.resolve("app");
      Files.createDirectories(app);
      Files.writeString(app.resolve("pom.xml"),
          "<project><groupId>g</groupId><artifactId>attach-app</artifactId></project>");
      FakeProxy fake = t.fake(null);
      Station st = t.station(fake.url, app.toString(), null, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);

      Op op = h.op();
      h.begin(op);
      Map<String, Object> res = h.must("http://api.test/notes?q=1", null, op);
      checkeq(res.get("status"), 201, "status");
      checkeq(((Map<String, Object>) res.get("headers")).get("x-rep"), "a, b", "x-rep");
      checkeq(((Map<String, Object>) res.get("headers")).get("content-type"), "application/json",
          "content-type");
      checkeq(bodyText(res), "{\"echo\":\"http://api.test/notes?q=1\"}", "body");
      checkeq(((Supplier<Object>) res.get("json")).get(),
          map("echo", "http://api.test/notes?q=1"), "json");
      checkeq(direct.size(), 0, "nothing goes direct");
      h.done(op, "note", "list");

      Map<String, Object> reg = (Map<String, Object>) Json.parse(
          fake.calls("/v1/register").get(0).body);
      checkeq(reg.get("instance"), "acme", "instance");
      checkeq(((Map<String, Object>) reg.get("process")).get("lang"), "java", "lang");
      checkeq(((Map<String, Object>) reg.get("process")).get("app"), "attach-app", "app");
      checkeq(((Map<String, Object>) reg.get("descriptor")).get("slug"), "acme", "slug");

      Seen fwd = fake.calls("/v1/forward").get(0);
      List<Map<String, Object>> https = httpEvents(st);
      checkeq(https.size(), 1, "one http event");
      checkeq(httpOf(https.get(0)).get("status"), 201, "the event's status");
      checkeq(fwd.get("station-session"), "s1", "session");
      checkeq(fwd.get("station-plugin"), "acme", "plugin");
      check(null != https.get(0).get("corr"), "the event has a corr");
      checkeq(fwd.get("station-corr"), https.get(0).get("corr"), "corr");
      checkeq(fwd.get("station-redact"), "authorization", "redact");
      checkeq(fwd.values("station-grant"), List.of(), "no grant");
      checkeq(envOf(fwd), map("url", "http://api.test/notes?q=1", "method", "GET",
          "headers", map("authorization", "Bearer " + ATTACH_VALUE), "body", ""), "envelope");
      for (Seen call : fake.all()) {
        checkeq(call.values("user-agent"), List.of(),
            "the wire carries no agent of its own: " + call.path);
      }
      check(!eventsHold(st, ATTACH_VALUE), "no event carries the value");

      st.close();
      List<Seen> ended = fake.calls("/v1/session");
      checkeq(ended.size(), 1, "one session ended");
      checkeq(ended.get(0).method, "DELETE", "DELETE");
      checkeq(ended.get(0).get("station-session"), "s1", "the session ended");
      check(!batchesWith(fake, "acme").isEmpty(), "the events reached the proxy");
      for (Seen call : fake.all()) {
        if (!"/v1/forward".equals(call.path)) {
          check(!call.body.contains(ATTACH_VALUE), "only the envelope carries the value, "
              + "and Station-Redact names it: " + call.path);
        }
        check(!call.path.startsWith("/v1/policy/"), "a binding without a version starts no poll");
      }
    });

    t.test("events reach the proxy in a batch while the station is open", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(null);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      Harness h = boundAcme(st, new ArrayList<>());
      checkeq(h.must("http://api.test/x").get("status"), 201, "status");
      until("the batch", 3000, () -> !batchesWith(fake, "acme").isEmpty());
      checkeq(batchesWith(fake, "acme").get(0).get("station-session"), "s1", "the batch's session");
      check(attachedOf(st).getAsBoolean(), "still attached");
    });

    t.test("without a token is solo at once", () -> {
      t.withToken("");
      Station st = t.station(null, null, null, null);
      checkeq(warns(st), List.of("proxy absent (not found); running solo"), "warns");
      checkeq(st.status().get("mode"), "solo", "mode");
      checkeq(proxyOf(st).get("state"), "solo", "state");
    });

    for (String proof : List.of("wrong", "none", "latin1")) {
      t.test("a proxy whose proof is " + proof + " reads as absence", () -> {
        t.withToken(ATTACH_TOKEN);
        FakeProxy fake = t.fake(f -> f.proof = proof);
        Station st = t.station(fake.url, null, null, null);
        until("solo", 3000, soloOf(st));
        checkeq(warnsOnce(st, 1), List.of("proxy absent (proof-of-token failed); running solo"),
            "warns");
        List<Direct> direct = new ArrayList<>();
        Harness h = boundAcme(st, direct);
        checkeq(bodyText(h.must("http://api.test/x")), "direct", "direct");
        checkeq(direct.size(), 1, "one direct");
        checkeq(((Map<String, Object>) direct.get(0).def.get("headers")).get("authorization"),
            "Bearer " + ATTACH_VALUE, "the value goes direct");
        for (Seen call : fake.all()) {
          checkeq(call.path, "/v1/health", "nothing but the probe reaches it");
        }
      });
    }

    t.test("require fails each operation naming the cause", () -> {
      Path home = t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(null);
      fake.stop();
      spawn(home, fake.url, "require fails each operation naming the cause");
    });

    t.test("require waits for the probe then sends through the proxy", () -> {
      Path home = t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(null);
      spawn(home, fake.url, "require waits for the probe then sends through the proxy");
      checkeq(fake.calls("/v1/forward").size(), 1, "one forward");
    });

    t.test("require reads the token file again before each reprobe", () -> {
      Path home = t.withToken("");
      FakeProxy fake = t.fake(null);
      spawn(home, fake.url, "require reads the token file again before each reprobe");
      checkeq(fake.calls("/v1/forward").size(), 1, "one forward");
    });

    t.test("r2 never resolves in process", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = always(map("state", "approved",
          "resolve", "proxy", "ttlSeconds", 300, "grant", "g1", "grantTtlSeconds", 900)));
      Station st = t.station(fake.url, null, null, viaProxy());
      Harness h = boundAcme(st, new ArrayList<>());
      checkeq(h.must("http://api.test/x").get("status"), 201, "status");
      Seen fwd = fake.calls("/v1/forward").get(0);
      checkeq(fwd.get("station-grant"), "g1", "grant");
      checkeq(fwd.values("station-redact"), List.of(), "no redact");
      checkeq(((Map<String, Object>) envOf(fwd).get("headers")).get("authorization"),
          "Bearer [station:acme]", "the placeholder travels");
      checkeq(st.plugins().get(0).get("rung"), "R2", "rung");
    });

    t.test("r2 without a proxy fails closed", () -> {
      t.withToken("");
      Station st = t.station(null, null, null, viaProxy());
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      StationError err = h.code("http://api.test/x");
      checkeq(err.code, "station_no_proxy", "code");
      check(err.getMessage().contains("resolve: proxy"), err.getMessage());
      checkeq(direct.size(), 0, "never falls back to the chain");
    });

    t.test("r2 pending approval fails closed naming the approval", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = always(map("state", "pending",
          "resolve", "library", "ttlSeconds", 300)));
      Station st = t.station(fake.url, null, null, viaProxy());
      Harness h = boundAcme(st, new ArrayList<>());
      StationError err = h.code("http://api.test/x");
      checkeq(err.code, "station_no_proxy", "code");
      check(err.getMessage().contains("voxgig-station approve acme"), err.getMessage());
      checkeq(fake.calls("/v1/forward").size(), 0, "nothing is forwarded");
    });

    t.test("the proxy's refusals map onto the catalog", () -> {
      t.withToken(ATTACH_TOKEN);
      Map<String, AttachKit.Reply> answers = Map.of(
          "host", reply(403, AttachKit.wireFailure("station_host_allow", "egress denied")),
          "invalid", reply(400, AttachKit.wireFailure("station_forward_invalid", "bad envelope")),
          "upstream", reply(502, AttachKit.wireFailure("station_upstream",
              "upstream request failed: refused")));
      String[] next = {"host"};
      FakeProxy fake = t.fake(f -> f.forward = (env, req, n) -> answers.get(next[0]));
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      Harness h = boundAcme(st, new ArrayList<>());

      StationError host = h.code("http://api.test/x");
      checkeq(host.code, "station_host_allow", "host code");
      checkeq(host.getMessage(), "station_host_allow: egress denied", "host message");

      next[0] = "invalid";
      checkeq(h.code("http://api.test/x").code, "station_protocol", "invalid code");

      next[0] = "upstream";
      try {
        h.send("http://api.test/x", null, null);
        throw new AssertionError("an upstream failure raises");
      } catch (StationError err) {
        throw new AssertionError("an upstream failure is no station error: " + err);
      } catch (RuntimeException err) {
        check(err.getMessage().contains("upstream request failed"), err.getMessage());
      }
      checkeq(st.status().get("mode"), "attached", "a refusal is not a lost proxy");
    });

    t.test("an expired grant re-registers once", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> {
        f.binding = always(map("state", "approved", "resolve", "proxy", "ttlSeconds", 300,
            "grant", "g", "grantTtlSeconds", 900, "version", 1));
        f.forward = (env, req, n) -> 1 == n
            ? reply(403, AttachKit.wireFailure("station_grant_expired", "expired"))
            : reply(200, "ok", "Station-Status", "200");
      });
      Station st = t.station(fake.url, null, null, viaProxy());
      Harness h = boundAcme(st, new ArrayList<>());
      until("a poll", 3000, () -> 1 == fake.calls("/v1/policy/acme").size());
      checkeq(bodyText(h.must("http://api.test/x")), "ok", "body");
      checkeq(sessionsSeen(fake.calls("/v1/forward")), List.of("s1", "s2"), "sessions");
      until("the old session is ended", 3000, ended(fake, "s1"));
      until("and its poll, while the new one holds", 3000,
          () -> 2 == fake.calls("/v1/policy/acme").size() && 1 == fake.cuts().size());
      checkeq(fake.cuts(), List.of("/v1/policy/acme"), "the old session's poll is cut");
    });

    t.test("a lost proxy degrades r1 to direct", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.closes = true);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      until("a session", 3000, sessionsOf(st));
      fake.stop();

      checkeq(bodyText(h.must("http://api.test/x")), "direct", "direct");
      checkeq(direct.size(), 1, "one direct");
      checkeq(st.status().get("mode"), "solo", "mode");
      boolean named = false;
      for (String warn : warns(st)) {
        named = named || warn.startsWith("proxy absent (lost: ECONNREFUSED)");
      }
      check(named, String.valueOf(warns(st)));
    });

    t.test("a credential in the url goes directly with one warning", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(null);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      String fullurl = "http://api.test/x?key=" + qp((String) h.options.get("apikey"));
      h.must(fullurl);
      h.must(fullurl);
      checkeq(direct.size(), 2, "both direct");
      checkeq(fake.calls("/v1/forward").size(), 0, "the proxy never sees it");
      checkeq(warnsWith(st, "goes in the URL"), 1, String.valueOf(warns(st)));
    });

    t.test("an r2 placeholder in the url fails closed", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = always(map("state", "approved",
          "resolve", "proxy", "ttlSeconds", 300, "grant", "g1", "grantTtlSeconds", 900)));
      Station st = t.station(fake.url, null, null, viaProxy());
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      StationError err = h.code("http://api.test/x?key=" + qp((String) h.options.get("apikey")));
      checkeq(err.code, "station_no_proxy", "code");
      check(err.getMessage().contains("goes in the URL"), err.getMessage());
      checkeq(direct.size(), 0, "none direct");
      checkeq(fake.calls("/v1/forward").size(), 0, "nothing is sent");
    });

    t.test("a credential in the url rides as station-credential", () -> {
      t.withToken(ATTACH_TOKEN);
      String value = "sk live/1&é";
      FakeProxy fake = t.fake(f -> f.binding = always(carriesBinding()));
      Station st = t.station(fake.url, null, value, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      String fullurl = "http://api.test/x?key=" + qp((String) h.options.get("apikey")) + "&q=1";
      checkeq(h.must(fullurl).get("status"), 201, "status");
      checkeq(direct.size(), 0, "none direct");
      Seen fwd = fake.calls("/v1/forward").get(0);
      checkeq(fwd.get("station-credential"), "sk%20live%2F1%26%C3%A9", "credential");
      checkeq(fwd.get("station-redact"), "authorization", "redact");
      Map<String, Object> env = envOf(fwd);
      checkeq(env.get("url"), fullurl, "the url keeps the placeholder");
      checkeq(((Map<String, Object>) env.get("headers")).get("authorization"),
          "Bearer " + value, "the header carries the value");
      checkeq(warnsWith(st, "goes in the URL"), 0, "no warning");
      check(!eventsHold(st, "sk%20live"), "no event carries the value");
    });

    t.test("an r2 placeholder in the url goes to a proxy that carries url", () -> {
      t.withToken(ATTACH_TOKEN);
      Map<String, Object> binding = carriesBinding();
      binding.put("resolve", "proxy");
      binding.put("grant", "g1");
      binding.put("grantTtlSeconds", 900);
      FakeProxy fake = t.fake(f -> f.binding = always(binding));
      Station st = t.station(fake.url, null, null, viaProxy());
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      String fullurl = "http://api.test/x?key=" + qp((String) h.options.get("apikey"));
      checkeq(h.must(fullurl).get("status"), 201, "status");
      checkeq(direct.size(), 0, "none direct");
      Seen fwd = fake.calls("/v1/forward").get(0);
      checkeq(fwd.get("station-grant"), "g1", "grant");
      checkeq(fwd.values("station-credential"), List.of(), "the library holds no value to send");
      checkeq(envOf(fwd).get("url"), fullurl, "url");
    });

    t.test("bytes go as base64 to a proxy that carries body", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = always(carriesBinding()));
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);

      int before = fake.calls("/v1/forward").size();
      checkeq(h.must("http://api.test/up", map("method", "PUT",
          "body", new byte[] {0, 1, (byte) 0xfe, (byte) 0xff},
          "headers", map("content-type", "application/octet-stream")), null).get("status"),
          201, "status");
      Map<String, Object> raw = envOf(fake.calls("/v1/forward").get(before));
      checkeq(raw.get("body"), map("base64", "AAH+/w=="), "base64");
      checkeq(((Map<String, Object>) raw.get("headers")).get("content-type"),
          "application/octet-stream", "content-type");

      before = fake.calls("/v1/forward").size();
      h.must("http://api.test/up", map("method", "PUT",
          "body", "{\"a\":1}".getBytes(StandardCharsets.UTF_8)), null);
      checkeq(envOf(fake.calls("/v1/forward").get(before)).get("body"), "{\"a\":1}",
          "bytes that are UTF-8 stay text");
      checkeq(direct.size(), 0, "nothing goes direct");
    });

    t.test("bytes go directly past a proxy that does not carry body", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(null);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      byte[] body = {(byte) 0xff, (byte) 0xfe};
      h.must("http://api.test/up", map("method", "PUT", "body", body), null);
      h.must("http://api.test/up", map("method", "PUT", "body", body), null);
      checkeq(direct.size(), 2, "both direct");
      checkeq(fake.calls("/v1/forward").size(), 0, "the proxy never sees it");
      check(body == direct.get(0).def.get("body"), "the SDK's body goes as it was");
      checkeq(warnsWith(st, "is not text"), 1, String.valueOf(warns(st)));
    });

    t.test("a stream is carried by no proxy", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = always(carriesBinding()));
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      ByteArrayInputStream body = new ByteArrayInputStream(new byte[] {1});
      h.must("http://api.test/up", map("method", "PUT", "body", body), null);
      checkeq(direct.size(), 1, "direct");
      checkeq(fake.calls("/v1/forward").size(), 0, "not forwarded");
      checkeq(body.available(), 1, "the stream goes unread");
      checkeq(warnsWith(st, "neither text nor bytes"), 1, String.valueOf(warns(st)));
    });

    t.test("what a forward carries follows the renewed binding", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> {
        f.binding = n -> 1 == n ? carriesBinding()
            : map("state", "approved", "resolve", "library", "ttlSeconds", 300);
        f.forward = (env, req, n) -> reply(404,
            AttachKit.wireFailure("station_no_session", "gone"));
      });
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      until("a session", 3000, sessionsOf(st));
      Map<String, Object> res = h.must("http://api.test/x?key="
          + qp((String) h.options.get("apikey")));
      checkeq(bodyText(res), "direct", "direct");
      checkeq(fake.calls("/v1/forward").size(), 1, "the renewed proxy does not carry url, "
          + "so the second attempt never reaches it");
      List<String> urls = new ArrayList<>();
      for (Direct one : direct) {
        urls.add(one.url);
      }
      checkeq(urls, List.of("http://api.test/x?key=" + ATTACH_VALUE), "direct urls");
      checkeq(warnsWith(st, "goes in the URL"), 1, String.valueOf(warns(st)));
    });

    t.test("a status with no body gets an empty one", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.forward = (env, req, n) ->
          reply(200, "", "Station-Status", "204"));
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      Harness h = boundAcme(st, new ArrayList<>());
      Map<String, Object> res = h.must("http://api.test/x", map("method", "DELETE"), null);
      checkeq(res.get("status"), 204, "status");
      checkeq(res.get("body"), "", "read whole, as the fetcher reads an answer that is not raw");
      checkeq(((Supplier<Object>) res.get("json")).get(), null, "no json");
    });

    t.test("a raw success with no body reaches the sdk as its fetcher gives one", () -> {
      Raw r = raw(t, f -> f.forward = (env, req, n) -> reply(200, "", "Station-Status",
          ((String) env.get("url")).substring(((String) env.get("url")).lastIndexOf('/') + 1)));
      for (int status : new int[] {204, 205}) {
        Map<String, Object> res = r.h.must("http://api.test/raw/" + status, null, r.op);
        checkeq(res.get("status"), status, "status");
        check(!res.containsKey("json"), status + ": no json");
        check(res.get("body") instanceof InputStream, status + ": a stream, as the fetcher "
            + "leaves a raw success under 300");
        checkeq(bodyText(res), "", status + ": empty");
      }
      Map<String, Object> res = r.h.must("http://api.test/raw/304", null, r.op);
      checkeq(res.get("status"), 304, "status");
      checkeq(res.get("body"), "", "304: read whole, as the fetcher reads it");
      checkeq(((Supplier<Object>) res.get("json")).get(), null, "304: no json");
      List<List<Object>> seen = new ArrayList<>();
      for (Map<String, Object> event : httpEvents(r.st)) {
        seen.add(List.of(httpOf(event).get("status"), httpOf(event).get("bytes")));
      }
      checkeq(seen, List.of(List.of(204, 0), List.of(205, 0), List.of(304, 0)), "events");
      checkeq(r.direct.size(), 0, "none direct");
    });

    t.test("a raw answer reaches the sdk as a stream it reads in parts", () -> {
      Raw r = raw(t, null);
      Map<String, Object> res = r.h.must("http://api.test/x", null, r.op);
      checkeq(res.get("status"), 201, "status");
      check(!res.containsKey("json"), "no json");
      check(1 <= r.fake.openConnections(), "the relayed answer holds its connection");
      InputStream body = (InputStream) res.get("body");
      byte[] four = body.readNBytes(4);
      checkeq(new String(four, StandardCharsets.UTF_8), "{\"ec", "first part");
      checkeq(httpEvents(r.st), List.of(), "counted as the SDK reads it");
      StringBuilder out = new StringBuilder(new String(four, StandardCharsets.UTF_8));
      byte[] five = new byte[5];
      for (int got = body.read(five); 0 <= got; got = body.read(five)) {
        out.append(new String(five, 0, got, StandardCharsets.UTF_8));
      }
      checkeq(out, "{\"echo\":\"http://api.test/x\"}", "whole");
      checkeq(sizes(r.st), List.of(out.length()), "bytes");
      checkeq(body.read(), -1, "the end stays the end");
      until("the relayed connection closed", 3000, () -> 0 == r.fake.openConnections());
      r.h.done(r.op, "note", "load");
      checkeq(httpEvents(r.st).size(), 1, "one event");
      checkeq(r.direct.size(), 0, "none direct");
    });

    t.test("a whole read of a raw answer ends its connection", () -> {
      Raw r = raw(t, null);
      Map<String, Object> res = r.h.must("http://api.test/y", null, r.op);
      byte[] data = ((InputStream) res.get("body")).readAllBytes();
      checkeq(new String(data, StandardCharsets.UTF_8), "{\"echo\":\"http://api.test/y\"}",
          "whole");
      checkeq(sizes(r.st), List.of(data.length), "bytes");
      until("the relayed connection closed", 3000, () -> 0 == r.fake.openConnections());
      checkeq(r.direct.size(), 0, "none direct");
    });

    t.test("a raw answer is counted however the sdk reads it", () -> {
      String lines = "one\ntwo\nthree\nfour\nfive\n";
      Raw r = raw(t, f -> f.forward = (env, req, n) ->
          reply(200, lines, "Station-Status", "200"));
      InputStream body = (InputStream) r.h.must("http://api.test/x", null, r.op).get("body");
      StringBuilder got = new StringBuilder();
      got.append((char) body.read());
      byte[] into = new byte[4];
      int n = body.read(into, 1, 3);
      got.append(new String(into, 1, n, StandardCharsets.UTF_8));
      got.append(new String(body.readNBytes(3), StandardCharsets.UTF_8));
      checkeq(httpEvents(r.st), List.of(), "not before the end");
      BufferedReader reader = new BufferedReader(new InputStreamReader(body,
          StandardCharsets.UTF_8));
      for (String line = reader.readLine(); null != line; line = reader.readLine()) {
        got.append(line).append('\n');
      }
      checkeq(got, lines, "the text");
      checkeq(sizes(r.st), List.of(lines.length()), "bytes");
      until("the relayed connection closed", 3000, () -> 0 == r.fake.openConnections());
      checkeq(r.direct.size(), 0, "none direct");
    });

    t.test("a raw answer that ends its connection ends it when closed part-read", () -> {
      Raw r = raw(t, f -> {
        f.stall.add("/v1/forward");
        f.closes = true;
      });
      InputStream body = (InputStream) r.h.must("http://api.test/x", null, r.op).get("body");
      checkeq(new String(body.readNBytes(4), StandardCharsets.UTF_8), "{\"ec", "first part");
      body.close();
      until("the relayed connection cut", 3000, () -> r.fake.wasCut("/v1/forward"));
      checkeq(sizes(r.st), List.of(4), "bytes");
    });

    t.test("closing a raw answer ends a read waiting on it", () -> {
      Raw r = raw(t, f -> f.stall.add("/v1/forward"));
      InputStream body = (InputStream) r.h.must("http://api.test/x", null, r.op).get("body");
      checkeq(new String(body.readNBytes(4), StandardCharsets.UTF_8), "{\"ec", "first part");
      Thread reader = new Thread(() -> {
        try {
          body.read(new byte[10]);
        } catch (IOException ended) {
          // Closed under it.
        }
      });
      reader.setDaemon(true);
      reader.start();
      pause(200);
      Thread closer = new Thread(() -> {
        try {
          body.close();
        } catch (IOException ignored) {
          // Closed.
        }
      });
      closer.setDaemon(true);
      closer.start();
      closer.join(3000);
      reader.join(3000);
      check(!closer.isAlive(), "the close returns");
      check(!reader.isAlive(), "the read ends");
      until("the relayed connection cut", 3000, () -> r.fake.wasCut("/v1/forward"));
    });

    t.test("warm never resolves an r2 secret in process", () -> {
      t.withToken("");
      Station st = t.station(null, null, null, map(
          "acme", map("resolve", "proxy"), "acme$later", map("resolve", "proxy")));
      boundAcme(st, new ArrayList<>());
      checkeq(st.warm(List.of("acme", "acme$later")),
          map("warmed", List.of(), "missed", List.of("acme", "acme$later")),
          "the memory store holds ACME_APIKEY, so a local resolution would have warmed it");
    });

    t.test("warm reports an r2 instance warm once the proxy holds a grant", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = n -> map("state", "approved",
          "resolve", "proxy", "ttlSeconds", 300, "grant", "g" + n, "grantTtlSeconds", 900));
      Station st = t.station(fake.url, null, null, viaProxy());
      boundAcme(st, new ArrayList<>());
      checkeq(st.warm(List.of("acme")), map("warmed", List.of("acme"), "missed", List.of()),
          "warm");
      checkeq(fake.calls("/v1/forward").size(), 0, "nothing is sent");
    });

    t.test("warm reports an r2 instance missed while its approval is pending", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = always(map("state", "pending",
          "resolve", "library", "ttlSeconds", 300)));
      Station st = t.station(fake.url, null, null, viaProxy());
      boundAcme(st, new ArrayList<>());
      checkeq(st.warm(List.of("acme")), map("warmed", List.of(), "missed", List.of("acme")),
          "a session without a grant is not warm");
      check(!fake.calls("/v1/register").isEmpty(), "it registered");
    });

    t.test("an auto station reattaches once the proxy is back", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.closes = true);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      until("a session", 3000, sessionsOf(st));
      fake.stop();
      h.must("http://api.test/x");
      checkeq(st.status().get("mode"), "solo", "solo");

      FakeProxy back = t.fake(f -> f.port = fake.port);
      pause(1100);
      h.must("http://api.test/x");
      until("attached again", 3000, attachedOf(st));
      until("a session again", 3000, sessionsOf(st));
      checkeq(h.must("http://api.test/x").get("status"), 201, "through the proxy");
      checkeq(direct.size(), 2, "only the operations before reattaching go direct");
      check(0 < back.calls("/v1/forward").size(), "the proxy that came back forwards");
    });

    t.test("a failed reprobe waits out the next backoff", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.closes = true);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      Harness h = boundAcme(st, new ArrayList<>());
      until("a session", 3000, sessionsOf(st));
      fake.stop();
      h.must("http://api.test/x");
      checkeq(st.status().get("mode"), "solo", "solo");

      FakeProxy back = t.fake(f -> {
        f.proof = "wrong";
        f.port = fake.port;
      });
      pause(1100);
      h.must("http://api.test/x");
      until("one failed reprobe", 3000, () -> 1 == back.calls("/v1/health").size()
          && "solo".equals(proxyOf(st).get("state")));
      for (int at = 0; at < 5; at++) {
        h.must("http://api.test/x");
      }
      pause(100);
      checkeq(back.calls("/v1/health").size(), 1, "the next probe waits for the doubled backoff");
    });

    t.test("heartbeats keep an idle session inside a short ttl", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = always(map("state", "approved",
          "resolve", "library", "ttlSeconds", 0.3)));
      Station st = t.station(fake.url, null, null, null);
      boundAcme(st, new ArrayList<>());
      until("a session", 3000, sessionsOf(st));
      until("two heartbeats", 2000, () -> {
        int beats = 0;
        for (Seen call : fake.calls("/v1/events")) {
          beats += call.body.isEmpty() && "s1".equals(call.get("station-session")) ? 1 : 0;
        }
        return 2 <= beats;
      });
    });

    t.test("a create clone registers as the declared instance", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = always(map("state", "approved",
          "resolve", "proxy", "ttlSeconds", 300, "grant", "g1", "grantTtlSeconds", 900)));
      Factory.resetFactories();
      t.cleanup(Factory::resetFactories);
      Station.provide("acme", new Factory(AcmeSDK::new, AttachKit.sdkConfig("acme")));
      Station st = t.station(fake.url, null, null, map("acme$prod", map("resolve", "proxy")));
      AcmeSDK client = (AcmeSDK) st.create("acme$prod");
      Map<String, Object> res = (Map<String, Object>) client.fetch("http://api.test/x");
      checkeq(res.get("status"), 201, "status");
      Map<String, Object> reg = (Map<String, Object>) Json.parse(
          fake.calls("/v1/register").get(0).body);
      checkeq(reg.get("instance"), "acme$prod", "registered as the declared instance");
      checkeq(fake.calls("/v1/forward").get(0).get("station-plugin"), "acme$prod",
          "forwarded as the declared instance");
      List<Object> names = new ArrayList<>();
      for (Map<String, Object> plugin : st.plugins()) {
        names.add(plugin.get("name"));
      }
      checkeq(names, List.of("acme$1"), "the clone runs under its own tag");
      checkeq(client.direct.size(), 0, "none direct");
    });

    t.test("a probe that stalls after its headers fails at its deadline", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.stall.add("/v1/health"));
      Station st = t.station(fake.url, null, null, null);
      until("solo", 3000, soloOf(st));
      checkeq(warnsOnce(st, 1), List.of("proxy absent (not found: timed out); running solo"),
          "warns");
      until("the probe cut", 3000, () -> fake.wasCut("/v1/health"));
    });

    t.test("a lookup that stalls ends at its deadline", () -> {
      ProxyLink.Lookup stalls = host -> {
        pause(3000);
        throw new java.net.UnknownHostException(host);
      };
      ProxyLink.Lookup finds = host -> new InetAddress[] {
        InetAddress.getByAddress(host, new byte[] {127, 0, 0, 1}),
        InetAddress.getByAddress(host, new byte[] {127, 0, 0, 2}),
      };
      ProxyLink.Lookup refuses = host -> {
        throw new AssertionError("an address needs no lookup");
      };
      ProxyLink.Deadline deadline = new ProxyLink.Deadline(300, null);
      t.cleanup(deadline::stop);
      long started = System.nanoTime();
      try {
        ProxyLink.resolve("proxy.example", deadline, stalls);
        check(false, "the lookup ended");
      } catch (ProxyLink.TimedOut err) {
        check(1500 > (System.nanoTime() - started) / 1_000_000L, "at the deadline, not the lookup");
      }
      ProxyLink.Deadline more = new ProxyLink.Deadline(300, null);
      t.cleanup(more::stop);
      InetAddress[] found = ProxyLink.resolve("proxy.example", more, finds);
      checkeq(found.length, 2, "every address");
      checkeq(found[1].getHostAddress(), "127.0.0.2", "found");
      checkeq(ProxyLink.resolve("127.0.0.1", more, refuses)[0].getHostAddress(), "127.0.0.1", "v4");
      checkeq(ProxyLink.resolve("::1", more, refuses)[0].getHostAddress(), "0:0:0:0:0:0:0:1", "v6");

      java.util.concurrent.CompletableFuture<Void> signal = new java.util.concurrent.CompletableFuture<>();
      ProxyLink.Deadline signalled = new ProxyLink.Deadline(5000, signal);
      t.cleanup(signalled::stop);
      new Thread(() -> {
        pause(200);
        signal.complete(null);
      }).start();
      long asked = System.nanoTime();
      try {
        ProxyLink.resolve("proxy.example", signalled, stalls);
        check(false, "the lookup ended");
      } catch (ProxyLink.Aborted err) {
        check(1500 > (System.nanoTime() - asked) / 1_000_000L, "at the signal, not the lookup");
      }
    });

    t.test("a probe whose lookup stalls fails at its deadline", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> { });
      ProxyLink.Lookup system = ProxyLink.lookup;
      ProxyLink.lookup = host -> {
        pause(3000);
        return new InetAddress[] {InetAddress.getByAddress(host, new byte[] {127, 0, 0, 1})};
      };
      t.cleanup(() -> ProxyLink.lookup = system);
      Station st = t.station("http://proxy.example:" + fake.port, null, null, null);
      until("solo", 2500, soloOf(st));
      checkeq(warnsOnce(st, 1), List.of("proxy absent (not found: timed out); running solo"),
          "warns");
      checkeq(fake.calls("/v1/health").size(), 0, "the probe ended before the lookup");
    });

    t.test("a name's addresses are tried in turn until one answers", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> { });
      ProxyLink.Lookup system = ProxyLink.lookup;
      // The fake listens on 127.0.0.1 alone, so neither address before it answers.
      ProxyLink.lookup = host -> new InetAddress[] {
        InetAddress.getByName("::1"),
        InetAddress.getByAddress(host, new byte[] {127, 0, 0, 2}),
        InetAddress.getByAddress(host, new byte[] {127, 0, 0, 1}),
      };
      t.cleanup(() -> ProxyLink.lookup = system);
      Station st = t.station("http://proxy.example:" + fake.port, null, null, null);
      until("attached", 3000, attachedOf(st));
      Harness h = boundAcme(st, new ArrayList<>());
      h.must("http://api.test/x");
      checkeq(fake.calls("/v1/forward").size(), 1, "forwarded");
    });

    t.test("a probe answered on a closing connection fails at its deadline", () -> {
      // A byte comes sooner than the socket's own timeout, so only the
      // deadline ends the read.
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> {
        f.trickle.add("/v1/health");
        f.closes = true;
      });
      Station st = t.station(fake.url, null, null, null);
      until("solo", 3000, soloOf(st));
      checkeq(warnsOnce(st, 1), List.of("proxy absent (not found: timed out); running solo"),
          "warns");
      until("the probe cut", 3000, () -> fake.wasCut("/v1/health"));
    });

    t.test("a registration that stalls detaches at its deadline", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.stall.add("/v1/register"));
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      boundAcme(st, new ArrayList<>());
      until("solo", 7000, soloOf(st));
      until("the warning", 3000,
          () -> warns(st).contains("proxy absent (lost: timed out); running solo"));
      until("the registration cut", 3000, () -> fake.wasCut("/v1/register"));
    });

    t.test("a caller's cancellation leaves the link attached", () -> {
      // A forward the signal outlived is no lost proxy.
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.hold.add(1));
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      until("a session", 3000, sessionsOf(st));

      CompletableFuture<Void> signal = new CompletableFuture<>();
      List<Object> done = Collections.synchronizedList(new ArrayList<>());
      Thread sender = new Thread(() -> {
        try {
          done.add(h.send("http://api.test/x", map("signal", signal), null));
        } catch (RuntimeException err) {
          done.add(err);
        }
      });
      sender.start();
      until("the forward", 3000, () -> 0 < fake.calls("/v1/forward").size());
      signal.complete(null);
      fake.release();
      sender.join(10000);
      checkeq(done.size(), 1, "the send ended");
      check(done.get(0) instanceof RuntimeException && !(done.get(0) instanceof StationError),
          "a cancellation raises as the SDK's own does: " + done.get(0));
      RuntimeException err = (RuntimeException) done.get(0);
      checkeq(err.getMessage(), "fetch: request aborted", "message");
      check(err.getCause() instanceof CancellationException, "the cause is a cancellation");
      checkeq(st.status().get("mode"), "attached", "attached");
      checkeq(((List<Object>) proxyOf(st).get("sessions")).size(), 1, "the session stays");
      checkeq(h.must("http://api.test/x").get("status"), 201, "the next goes through");
      checkeq(direct.size(), 0, "nothing goes around the proxy");
      for (String warn : warns(st)) {
        check(!warn.startsWith("proxy absent"), warn);
      }
    });

    t.test("a text body travels as the sdk sends it", () -> {
      // The SDK's own send names no content type it was not given.
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(null);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      Harness h = boundAcme(st, new ArrayList<>());
      h.must("http://api.test/form", map("method", "POST", "body", "a=1"), null);
      Map<String, Object> env = envOf(fake.calls("/v1/forward").get(0));
      checkeq(env.get("body"), "a=1", "body");
      check(!((Map<String, Object>) env.get("headers")).containsKey("content-type"),
          "no content type");
    });

    t.test("an approval given after registering takes effect at the next operation", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = n -> 1 == n
          ? map("state", "pending", "resolve", "library", "ttlSeconds", 300)
          : map("state", "approved", "resolve", "proxy", "ttlSeconds", 300,
              "grant", "g2", "grantTtlSeconds", 900));
      Station st = t.station(fake.url, null, null, viaProxy());
      Harness h = boundAcme(st, new ArrayList<>());
      until("a session", 3000, sessionsOf(st));
      checkeq(h.must("http://api.test/x").get("status"), 201, "status");
      checkeq(fake.calls("/v1/forward").get(0).get("station-grant"), "g2", "the new grant");
    });

    t.test("a session polls its policy from the binding's version and registers again once it "
        + "moves", () -> {
      t.withToken(ATTACH_TOKEN);
      LinkedBlockingQueue<List<Object>> polled = new LinkedBlockingQueue<>();
      CompletableFuture<Boolean> approved = new CompletableFuture<>();
      FakeProxy fake = t.fake(f -> {
        f.binding = n -> map("state", 1 == n ? "pending" : "approved", "resolve", "library",
            "ttlSeconds", 300, "version", n);
        f.policy = (instance, version, n) -> {
          polled.add(List.of(instance, version));
          return 1 == n && null != ProxyLink.within(approved, 5000, null)
              ? map("version", 2) : null;
        };
      });
      Station st = t.station(fake.url, null, null, null);
      boundAcme(st, new ArrayList<>());
      until("a poll", 3000, () -> 1 == polled.size());
      checkeq(states(st), List.of("pending"), "pending");
      approved.complete(true);
      until("a poll from the version that moved", 3000, () -> 2 == polled.size());
      checkeq(new ArrayList<>(polled), List.of(List.of("acme", 1.0), List.of("acme", 2.0)),
          "the polls");
      checkeq(states(st), List.of("approved"), "approved");
      until("the session the old policy bound is ended", 3000, ended(fake, "s1"));
      checkeq(fake.cuts(), List.of(), "nothing cut");
      long started = System.nanoTime();
      st.close();
      check(System.nanoTime() - started < 1_000_000_000L, "close waits on no poll");
      until("close ended the held poll", 1000, () -> 1 == fake.cuts().size());
      checkeq(fake.cuts(), List.of("/v1/policy/acme"), "the held poll is cut");
    });

    t.test("a poll answered at the same version is held again and one that fails waits for "
        + "the heartbeat", () -> {
      for (String how : List.of("refused", "cut short")) {
        t.withToken(ATTACH_TOKEN);
        Map<String, Object> failed = "refused".equals(how) ? map("status", 500) : map("cut", true);
        LinkedBlockingQueue<Double> polled = new LinkedBlockingQueue<>();
        FakeProxy fake = t.fake(f -> {
          f.binding = always(map("state", "approved", "resolve", "library", "ttlSeconds", 300,
              "version", 4));
          f.policy = (instance, version, n) -> {
            polled.add(version);
            if (3 > n) {
              return map("version", version);
            }
            return 3 == n ? failed : null;
          };
        });
        Station st = t.station(fake.url, null, null, null);
        boundAcme(st, new ArrayList<>());
        until("three polls, " + how, 3000, () -> 3 == polled.size());
        pause(400);
        checkeq(new ArrayList<>(polled), List.of(4.0, 4.0, 4.0),
            "nothing polls again before the heartbeat, " + how);
        checkeq(fake.calls("/v1/register").size(), 1,
            "an unmoved version registers nothing, " + how);
        checkeq(st.status().get("mode"), "attached", "a failed poll is not a lost proxy, " + how);
        st.close();
      }
    });

    t.test("the heartbeat starts a refused poll again", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> {
        f.binding = always(map("state", "approved", "resolve", "library", "ttlSeconds", 0.6,
            "version", 1));
        f.policy = (instance, version, n) -> map("status", 500);
      });
      Station st = t.station(fake.url, null, null, null);
      boundAcme(st, new ArrayList<>());
      until("three polls", 2000, () -> 3 <= fake.calls("/v1/policy/acme").size());
    });

    t.test("losing the proxy ends the held poll", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> {
        f.binding = always(map("state", "approved", "resolve", "library", "ttlSeconds", 300,
            "version", 1));
        f.forward = (env, req, n) -> reply(401, AttachKit.wireFailure("station_token_allow", "no"));
      });
      Station st = t.station(fake.url, null, null, null);
      Harness h = boundAcme(st, new ArrayList<>());
      until("a poll", 3000, () -> 1 == fake.calls("/v1/policy/acme").size());
      h.must("http://api.test/x");
      checkeq(st.status().get("mode"), "solo", "mode");
      until("the poll is cut", 1000, () -> 1 == fake.cuts().size());
      checkeq(fake.cuts(), List.of("/v1/policy/acme"), "the poll is cut");
    });

    t.test("a held poll keeps no program open", () -> {
      Path home = t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.binding = always(map("state", "approved",
          "resolve", "library", "ttlSeconds", 300, "version", 1)));
      String java = System.getProperty("java.home") + File.separator + "bin" + File.separator
          + "java";
      ProcessBuilder pb = new ProcessBuilder(java, "-cp", System.getProperty("java.class.path"),
          "-Duser.home=" + home, AttachTest.class.getName(), "--held", fake.url);
      pb.redirectErrorStream(true);
      pb.redirectOutput(ProcessBuilder.Redirect.DISCARD);
      Process child = pb.start();
      try {
        until("a poll", 10000, () -> 1 == fake.calls("/v1/policy/acme").size());
        child.getOutputStream().close();
        check(child.waitFor(5, TimeUnit.SECONDS), "the program ended with its poll held");
        checkeq(child.exitValue(), 0, "its exit");
      } finally {
        child.destroyForcibly();
        child.waitFor();
      }
    });

    t.test("status names the proxy and its sessions, and close ends them", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(null);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      boundAcme(st, new ArrayList<>());
      until("a session", 3000, sessionsOf(st));
      Map<String, Object> proxy = proxyOf(st);
      checkeq(proxy.get("url"), fake.url, "url");
      checkeq(proxy.get("state"), "attached", "state");
      checkeq(proxy.get("sessions"), List.of(map("instance", "acme", "state", "approved",
          "resolve", "library")), "sessions");
      st.close();
      checkeq(proxyOf(st).get("state"), "closed", "closed");
      checkeq(fake.calls("/v1/session").size(), 1, "the session ended");
    });

    t.test("close sends the events queued behind a batch in flight", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.delay = (path, body, n) ->
          "/v1/events".equals(path) && body.contains("/one") ? 400 : 0);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      Harness h = boundAcme(st, new ArrayList<>());
      until("a session", 3000, sessionsOf(st));
      h.must("http://api.test/one");
      until("the first batch", 3000, () -> fake.postedPaths().contains("/one"));
      h.must("http://api.test/two");
      st.close();
      checkeq(fake.postedPaths(), List.of("/one", "/two"), "posted");
    });

    t.test("a session that registers while the link closes is ended", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.delay = (path, body, n) ->
          "/v1/register".equals(path) && 2 == n ? 200 : 0);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      boundAcme(st, new ArrayList<>());
      until("a session", 3000, sessionsOf(st));
      boundNamed(st, "beta", new ArrayList<>());
      until("the second registration", 3000, () -> 2 == fake.calls("/v1/register").size());
      st.close();
      List<String> ended = new ArrayList<>();
      for (Seen call : fake.calls("/v1/session")) {
        ended.add(call.method + " " + call.get("station-session"));
      }
      Collections.sort(ended);
      checkeq(ended, List.of("DELETE s1", "DELETE s2"), "both sessions ended");
    });

    t.test("a registration that settles while the link closes posts its events, then ends", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.delay = (path, body, n) ->
          "/v1/register".equals(path) && 2 == n ? 300 : 0);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      boundAcme(st, new ArrayList<>());
      until("a session", 3000, sessionsOf(st));
      boundNamed(st, "beta", new ArrayList<>());
      until("the second registration", 3000, () -> 2 == fake.calls("/v1/register").size());
      long started = System.nanoTime();
      st.close();
      long took = (System.nanoTime() - started) / 1_000_000;
      check(took < 1000, "close took " + took + "ms");
      List<Seen> seen = fake.all();
      int posted = -1;
      int ended = -1;
      for (int i = 0; i < seen.size(); i++) {
        if (!"s2".equals(seen.get(i).get("station-session"))) {
          continue;
        }
        if ("/v1/events".equals(seen.get(i).path) && -1 == posted) {
          posted = i;
        }
        if ("/v1/session".equals(seen.get(i).path) && -1 == ended) {
          ended = i;
        }
      }
      check(-1 < posted && posted < ended, "posted at " + posted + ", ended at " + ended);
      List<String> got = new ArrayList<>();
      for (String line : seen.get(posted).body.split("\n")) {
        if (!line.isEmpty()) {
          Map<String, Object> ev = (Map<String, Object>) Json.parse(line);
          got.add(ev.get("kind") + " " + ev.get("plugin"));
        }
      }
      checkeq(got, List.of("construct beta"), "posted under s2");
    });

    t.test("an event queued while the link closes starts no flush", () -> {
      t.withToken(ATTACH_TOKEN);
      FakeProxy fake = t.fake(f -> f.delay = (path, body, n) ->
          "/v1/session".equals(path) ? 600 : 0);
      Station st = t.station(fake.url, null, null, null);
      until("attached", 3000, attachedOf(st));
      Harness h = boundAcme(st, new ArrayList<>());
      until("a session", 3000, sessionsOf(st));
      Thread closing = new Thread(st::close);
      closing.start();
      until("the close's end of the session", 3000, () -> !fake.calls("/v1/session").isEmpty());
      h.must("http://api.test/late");
      closing.join();
      check(!fake.postedPaths().contains("/late"), "no flush carries /late");
    });
  }

  static Map<String, Object> viaProxy() {
    return map("acme", map("resolve", "proxy"));
  }

  static List<Object> sizes(Station st) {
    List<Object> out = new ArrayList<>();
    for (Map<String, Object> event : httpEvents(st)) {
      out.add(httpOf(event).get("bytes"));
    }
    return out;
  }

  static final class Raw {
    FakeProxy fake;
    Station st;
    Harness h;
    List<Direct> direct;
    Op op;
  }

  static Raw raw(Suite t, java.util.function.Consumer<FakeProxy> setup) throws IOException {
    Raw r = new Raw();
    t.withToken(ATTACH_TOKEN);
    r.fake = t.fake(setup);
    r.st = t.station(r.fake.url, null, null, null);
    until("attached", 3000, attachedOf(r.st));
    r.direct = new ArrayList<>();
    r.h = boundAcme(r.st, r.direct);
    r.op = r.h.op();
    r.op.raw = true;
    r.h.begin(r.op);
    return r;
  }

  static List<Object> states(Station st) {
    List<Object> out = new ArrayList<>();
    for (Object row : (List<Object>) proxyOf(st).get("sessions")) {
      out.add(((Map<String, Object>) row).get("state"));
    }
    return out;
  }

  static BooleanSupplier ended(FakeProxy fake, String sid) {
    return () -> {
      for (Seen call : fake.calls("/v1/session")) {
        if ("DELETE".equals(call.method) && sid.equals(call.get("station-session"))) {
          return true;
        }
      }
      return false;
    };
  }

  // Bound, and kept alive by its stdin alone until the test lets it go.
  static void held(String url) throws IOException {
    Station st = new Suite(null).station(url, null, null, null);
    boundAcme(st, new ArrayList<>());
    System.in.readAllBytes();
  }

  // --- the cases that need VOXGIG_STATION_URL, run in a child JVM ---

  static void spawn(Path home, String url, String name) throws Exception {
    String java = System.getProperty("java.home") + File.separator + "bin" + File.separator
        + "java";
    ProcessBuilder pb = new ProcessBuilder(java, "-cp", System.getProperty("java.class.path"),
        "-Duser.home=" + home, AttachTest.class.getName(), "--child", name);
    pb.environment().put("VOXGIG_STATION_URL", url);
    pb.redirectErrorStream(true);
    Process child = pb.start();
    byte[] out = child.getInputStream().readAllBytes();
    if (!child.waitFor(60, TimeUnit.SECONDS)) {
      child.destroyForcibly();
      throw new AssertionError("child " + name + " did not end");
    }
    if (0 != child.exitValue()) {
      throw new AssertionError("child " + name + ":\n" + new String(out, StandardCharsets.UTF_8));
    }
  }

  static int child(String name) {
    Suite t = new Suite(name);
    t.test("require fails each operation naming the cause", () -> {
      Station st = t.station("require", null, null, null);
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      StationError err = h.code("http://api.test/x");
      checkeq(err.code, "station_no_proxy", "code");
      check(err.getMessage().contains("(not found)"), err.getMessage());
      checkeq(direct.size(), 0, "no request leaves the process unproxied");
    });
    t.test("require waits for the probe then sends through the proxy", () -> {
      Station st = t.station("require", null, null, null);
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      checkeq(h.must("http://api.test/x").get("status"), 201, "status");
      checkeq(direct.size(), 0, "none direct");
    });
    t.test("require reads the token file again before each reprobe", () -> {
      Station st = t.station("require", null, null, null);
      List<Direct> direct = new ArrayList<>();
      Harness h = boundAcme(st, direct);
      checkeq(h.code("http://api.test/x").code, "station_no_proxy", "code");
      AttachKit.writeToken(Path.of(System.getProperty("user.home")), ATTACH_TOKEN);
      pause(1100);
      checkeq(h.must("http://api.test/x").get("status"), 201, "status");
      checkeq(direct.size(), 0, "none direct");
    });
    return 1 == t.passed && 0 == t.failed ? 0 : 1;
  }

  /** A generated java SDK in miniature: it binds as the station feature does. */
  public static final class AcmeSDK {
    final List<String> direct = Collections.synchronizedList(new ArrayList<>());
    final Map<String, Object> options;
    private final Station st;
    private final String name;

    public AcmeSDK(Map<String, Object> options) {
      this.options = options;
      Map<String, Object> fopts = map();
      Object feature = options.get("feature");
      if (feature instanceof List) {
        for (Object entry : (List<Object>) feature) {
          if (entry instanceof Map && "station".equals(((Map<String, Object>) entry).get("name"))) {
            fopts = (Map<String, Object>) entry;
          }
        }
      }
      this.st = Station.from(fopts);
      Map<String, Object> binding = st.featureBinding(this, List.of("station"), null,
          AttachKit.sdkConfig("acme"), options, fopts);
      this.name = (String) binding.get("plugin");
    }

    Object fetch(String fullurl) {
      return st.transport(name, fullurl, map("method", "GET",
          "headers", map("authorization", "Bearer " + options.get("apikey"))), true, null,
          (url, def) -> {
            direct.add(url);
            return map("status", 200, "headers", map(), "body", "direct");
          });
    }
  }

  // --- the wire's framing, against a server written by hand ---

  @FunctionalInterface
  interface Script {
    void answer(InputStream in, OutputStream out) throws IOException;
  }

  static String once(Suite t, Script script) throws IOException {
    ServerSocket server = new ServerSocket(0, 1, InetAddress.getLoopbackAddress());
    t.cleanup(() -> AttachKit.shut(server));
    Thread worker = new Thread(() -> {
      try (Socket conn = server.accept()) {
        InputStream in = conn.getInputStream();
        AttachKit.Request.read(in);
        script.answer(in, conn.getOutputStream());
      } catch (IOException ignored) {
        // The client went away.
      }
    });
    worker.setDaemon(true);
    worker.start();
    return "http://127.0.0.1:" + server.getLocalPort();
  }

  static ProxyLink.Exchange exchange(String url, String method) throws IOException {
    return ProxyLink.Exchange.start(Attach.httpBase(url), method, "/v1/x", Map.of(), null,
        2000, null);
  }

  static void writes(OutputStream out, String text) throws IOException {
    out.write(text.getBytes(StandardCharsets.ISO_8859_1));
    out.flush();
  }

  static void wire(Suite t) {
    t.test("wire: a body framed by its length", () -> {
      String url = once(t, (in, out) -> writes(out,
          "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-A: 1\r\nX-A: 2\r\n\r\nhelloEXTRA"));
      ProxyLink.Exchange ex = exchange(url, "GET");
      checkeq(ex.status, 200, "status");
      checkeq(new String(ex.readWhole(), StandardCharsets.UTF_8), "hello", "the length, no more");
      checkeq(String.join("|", ex.pairs), "Content-Length|5|X-A|1|X-A|2",
          "every header as sent, repeats kept");
      checkeq(ProxyLink.headerMap(pairsOf(ex.pairs)).get("X-A"), "1, 2", "repeats joined");
    });

    t.test("wire: a coding other than chunked is framed by the connection's end", () -> {
      String url = once(t, (in, out) -> writes(out,
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\nto the end"));
      checkeq(new String(exchange(url, "GET").readWhole(), StandardCharsets.UTF_8),
          "to the end", "body");
    });

    t.test("wire: a chunked body", () -> {
      String url = once(t, (in, out) -> writes(out, "HTTP/1.1 200 OK\r\n"
          + "Transfer-Encoding: chunked\r\n\r\n3;x=y\r\nabc\r\n2\r\nde\r\n0\r\nT: 1\r\n\r\n"));
      checkeq(new String(exchange(url, "GET").readWhole(), StandardCharsets.UTF_8), "abcde",
          "chunks joined, extensions and trailers left out");
    });

    t.test("wire: a body framed by the connection's end", () -> {
      String url = once(t, (in, out) -> writes(out, "HTTP/1.1 200 OK\r\n\r\nto the end"));
      checkeq(new String(exchange(url, "GET").readWhole(), StandardCharsets.UTF_8),
          "to the end", "body");
    });

    for (String[] each : new String[][] {{"HEAD", "200"}, {"GET", "204"}, {"GET", "304"}}) {
      t.test("wire: " + each[0] + " " + each[1] + " has no body", () -> {
        String url = once(t, (in, out) -> {
          writes(out, "HTTP/1.1 " + each[1] + " X\r\nContent-Length: 9\r\n\r\n");
          AttachKit.pause(3000);
        });
        long started = System.nanoTime();
        checkeq(exchange(url, each[0]).readWhole().length, 0, "empty");
        check(1000 > (System.nanoTime() - started) / 1_000_000L,
            "no wait for a body that never comes");
      });
    }

    for (String[] each : new String[][] {
        {"a status line that is not HTTP", "SMTP ready\r\n\r\n"},
        {"a length that is not a number", "HTTP/1.1 200 OK\r\nContent-Length: 1x\r\n\r\nx"},
        {"two lengths that disagree",
            "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nxx"},
        {"two lengths that agree",
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\ncontent-length: 2\r\n\r\nxx"},
        {"a length beside a transfer coding",
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n"
                + "2\r\nxx\r\n0\r\n\r\n"},
        {"a chunk size that is not hex",
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n"}}) {
      t.test("wire: " + each[0] + " fails", () -> {
        String url = once(t, (in, out) -> writes(out, each[1]));
        try {
          exchange(url, "GET").readWhole();
          throw new AssertionError("read " + each[0]);
        } catch (IOException err) {
          // Refused.
        }
      });
    }

    t.test("wire: a body cut short fails rather than ending", () -> {
      String url = once(t, (in, out) -> writes(out,
          "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nshort"));
      try {
        exchange(url, "GET").readWhole();
        throw new AssertionError("a short body read whole");
      } catch (IOException err) {
        // Cut short.
      }
    });

    t.test("wire: a base without a host is no base", () -> {
      check(null == Attach.httpBase("http://:8299"), "empty host");
      check(null == Attach.httpBase("http://user@:8299"), "empty host after userinfo");
      check(null == Attach.httpBase("http://h:99999"), "port out of range");
      check(null == Attach.httpBase("ftp://h"), "not http");
      checkeq(Attach.httpBase("https://h").port, 443, "https default port");
      checkeq(Attach.httpBase("http://[::1]:9/p/").host, "[::1]", "an IPv6 host");
      checkeq(Attach.httpBase("http://[::1]:9/p/").path, "/p", "the path without its slash");
    });

    t.test("wire: the token file is read at each call, and only UTF-8", () -> {
      Path home = t.withToken("");
      check(null == Attach.readToken(), "no file");
      AttachKit.writeToken(home, "  tok  ");
      checkeq(Attach.readToken(), "tok", "trimmed");
      Files.write(Attach.tokenPath(), new byte[] {(byte) 0xff, 't'});
      check(null == Attach.readToken(), "not UTF-8");
      Files.writeString(Attach.tokenPath(), "\n");
      check(null == Attach.readToken(), "blank");
    });

    t.test("wire: json is written as JSON.stringify writes it", () -> {
      checkeq(Attach.json(map("a", 1, "b", 1.5, "c", 2.0, "d", List.of(true, "x\u2028"),
          "e", null, "f", Double.NaN)),
          "{\"a\":1,\"b\":1.5,\"c\":2,\"d\":[true,\"x\u2028\"],\"e\":null,\"f\":null}", "json");
      checkeq(Attach.json("\"\\\n\u0001"), "\"\\\"\\\\\\n\\u0001\"", "escapes");
    });

    // Each text is node's String() of the number.
    t.test("wire: a header's number and a version are String's text of it", () -> {
      Object[][] strings = {
        {Double.POSITIVE_INFINITY, "Infinity"},
        {Double.NEGATIVE_INFINITY, "-Infinity"},
        {Double.NaN, "NaN"},
        {Long.MAX_VALUE, "9223372036854776000"},
        {0.1 + 0.2, "0.30000000000000004"},
        {1234567.5, "1234567.5"},
        {1e21, "1e+21"},
        {100.0, "100"},
        {Double.MIN_VALUE, "5e-324"},
        {0x1p-25, "2.9802322387695312e-8"},

        {java.math.BigInteger.TEN.pow(400).negate(), "-Infinity"},
      };
      for (Object[] one : strings) {
        checkeq(Attach.stringText(one[0]), one[1], "header " + one[1]);
        checkeq(Attach.numberText((Number) one[0]), one[1], "version " + one[1]);
      }
      checkeq(Attach.envelopeHeaders(map("x-n", 1e21, "x-list", List.of(Long.MAX_VALUE, 0.5))),
          map("x-n", "1e+21", "x-list", List.of("9223372036854776000", "0.5")),
          "an envelope's headers");
    });

    t.test("wire: strict json refuses what JSON.parse refuses", () -> {
      for (String bad : List.of("{\"a\":1,}", "[1,]", "01", "{'a':1}", "\"\\x\"", "1 2",
          "NaN", "\"\u0001\"")) {
        check(null == Attach.parseJson(bad), "refused: " + bad);
      }
      checkeq(Attach.parseJson("{\"a\":[1,2.5,\"\\u00e9\"],\"b\":null}"),
          map("a", List.of(1, 2.5, "é"), "b", null), "parsed");
    });
  }

  static List<String[]> pairsOf(List<String> flat) {
    List<String[]> out = new ArrayList<>();
    for (int at = 0; at + 1 < flat.size(); at += 2) {
      out.add(new String[] {flat.get(at), flat.get(at + 1)});
    }
    return out;
  }

  // --- appName: the pom.xml the canonical's package.json stands for ---

  static void appName(Suite t) {
    t.test("app name", () -> {
      Path top = Files.createTempDirectory("station-app-");
      t.cleanup(() -> AttachKit.remove(top.toFile()));
      for (String folder : List.of("repo/.git", "repo/a/b/c", "bare/.git", "bare/src",
          "repo/inner", "repo/plain", "repo/broken")) {
        Files.createDirectories(top.resolve(folder));
      }
      Files.writeString(top.resolve("repo/pom.xml"),
          "<project><modelVersion>4.0.0</modelVersion><artifactId>outer</artifactId></project>");
      Files.writeString(top.resolve("repo/a/pom.xml"),
          "<project><!-- <artifactId>commented</artifactId> --></project>");
      Files.writeString(top.resolve("repo/a/b/pom.xml"),
          "<project><parent><artifactId>a-parent</artifactId></parent></project>");
      Files.writeString(top.resolve("repo/inner/pom.xml"),
          "<?xml version=\"1.0\"?>\n<project xmlns=\"http://maven.apache.org/POM/4.0.0\">"
              + "<parent><artifactId>p</artifactId></parent>"
              + "<artifactId> inner </artifactId></project>");
      Files.writeString(top.resolve("repo/broken/pom.xml"), "<project><artifactId>x</project>");
      Files.writeString(top.resolve("pom.xml"),
          "<project><artifactId>beyond-the-repository</artifactId></project>");
      Files.writeString(top.resolve("repo/plain/pom.xml"),
          "<!DOCTYPE project [<!ENTITY e \"entity\">]><project><artifactId>&e;</artifactId>"
              + "</project>");

      for (String[] each : new String[][] {
          {"repo/inner", "/srv/app.jar", "inner"},
          {"repo/a/b/c", "/srv/app.jar", "outer"},
          {"repo/broken", "/srv/app.jar", "outer"},
          {"repo/plain", "/srv/app.jar", "outer"},
          {"bare/src", "/srv/app.jar", "app.jar"},
          {"bare/src", "com.acme.Main", "com.acme.Main"},
          {"bare/src", "", ""}}) {
        checkeq(Attach.appName(top.resolve(each[0]).toString(), each[1]), each[2],
            each[0] + " " + each[1]);
      }
    });
  }
}
