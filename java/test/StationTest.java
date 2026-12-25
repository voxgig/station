// RUN: make test
// RUN-SOME: java -cp ... StationTest secretname
//
// The station conformance suite: the pure-contract half of the design's
// (13) corpus, from spec/station.json, through voxgig/omni - the same file
// every port runs. Sections that need live SDK machinery (event
// correlation) live in the consumer end-to-end suites against real
// generated SDKs; the corpus carries what a port can prove with no SDK
// present. The focused unit cases below cover the station mechanics the
// corpus cannot reach without an SDK: the event ring, the broker's
// miss-vs-error and floor-less scrub, the binding guards, the events and
// scrub around the transport middleware's copy-on-inject, the shape
// mirror, the factory table and the design 6 declarative front door.
//
// No third-party test framework: a failing omni check throws OmniError, so
// `make test` stays dependency-free (the sekreto/omni pattern).

import com.voxgig.omni.Runner;
import com.voxgig.omni.Runner.OmniError;
import com.voxgig.omni.Runner.RunPack;
import com.voxgig.omni.Runner.Subject;

import com.voxgig.sekreto.Json;
import com.voxgig.sekreto.Sekreto;

import com.voxgig.station.Allow;
import com.voxgig.station.Attach;
import com.voxgig.station.Construct;
import com.voxgig.station.Descriptor;
import com.voxgig.station.EventBuffer;
import com.voxgig.station.Factory;
import com.voxgig.station.Feature;
import com.voxgig.station.Loader;
import com.voxgig.station.Profile;
import com.voxgig.station.SecretBroker;
import com.voxgig.station.Shape;
import com.voxgig.station.Station;
import com.voxgig.station.StationError;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeSet;

@SuppressWarnings({"unchecked"})
public final class StationTest {

  private static String only = null;
  private static int passcount = 0;
  private static int failcount = 0;

  private StationTest() {}

  /** Find the shared spec directory by walking up from the class path. */
  static String specfile(String name) {
    File dir = new File(System.getProperty("user.dir"));

    for (int step = 0; step < 8 && null != dir; step++) {
      File cand = new File(new File(dir, "spec"), name);
      if (cand.exists()) {
        return cand.getAbsolutePath();
      }
      dir = dir.getParentFile();
    }

    throw new OmniError("station: spec not found: " + name);
  }

  static Object parsefile(String path) {
    try {
      return Json.parse(new String(
          Files.readAllBytes(Paths.get(path)), StandardCharsets.UTF_8));
    } catch (Exception err) {
      throw new OmniError("station: cannot read " + path + ": " + err);
    }
  }

  // --- corpus subjects ---

  static final Subject SECRETNAME = args -> {
    Map<String, Object> vin = denullmap(args[0]);
    String slug = String.valueOf(vin.get("slug"));
    Object index = vin.get("index");
    String secretname = Descriptor.secretnameOf(slug,
        index instanceof Number ? ((Number) index).intValue() : 0,
        vin.get("secret"), vin.get("option"));
    Map<String, Object> out = new LinkedHashMap<>();
    out.put("envtoken", Descriptor.envtoken(slug));
    out.put("secretname", secretname);
    out.put("envkey", Sekreto.envkey(secretname, null));
    return out;
  };

  static final Subject PLACEHOLDER = args ->
      SecretBroker.placeholderFor(String.valueOf(args[0]));

  static final Subject SUBSTITUTE = args -> {
    Map<?, ?> vin = (Map<?, ?>) args[0];
    SecretBroker.Substituted sent = SecretBroker.substitute(
        String.valueOf(vin.get("url")), Descriptor.asmap(vin.get("headers")),
        String.valueOf(vin.get("placeholder")), String.valueOf(vin.get("value")));
    return map("url", sent.url, "headers", sent.headers);
  };

  static final Subject CONSTRUCT = args -> {
    Map<String, Object> vin = denullmap(args[0]);
    return Construct.construct(vin, SecretBroker.placeholderFor(textat(vin, "plugin")));
  };

  static final Subject FILL = args -> {
    Map<String, Object> vin = denullmap(args[0]);
    Object defurl = vin.get("defurl");
    SecretBroker.Filled out = SecretBroker.fill(Construct.Place.of(vin.get("place")),
        textat(vin, "placeholder"), textat(vin, "url"),
        defurl instanceof String ? (String) defurl : null, mapat(vin, "headers"));
    Map<String, Object> sent = map("url", out.url, "headers", out.headers);
    if (null != out.defurl) {
      sent.put("defurl", out.defurl);
    }
    return sent;
  };

  static final Subject ALLOW = args -> {
    Map<String, Object> vin = denullmap(args[0]);
    return Allow.allowCheck(vin.get("allow"), Allow.OpRef.of(vin.get("op")),
        text(vin.get("method")));
  };

  static final Subject DESCRIPTOR = args -> {
    Map<?, ?> vin = (Map<?, ?>) args[0];
    return Descriptor.normalizeDescriptor(denull(vin.get("config")), vin.get("feature")).descriptor;
  };

  static final Subject DESCWARN = args -> {
    Map<?, ?> vin = (Map<?, ?>) args[0];
    return Descriptor.normalizeDescriptor(denull(vin.get("config")), vin.get("feature"))
        .warnings.size();
  };

  // Spec nulls arrive as omni's NULLMARK sentinel; restore them so the
  // subject sees what the spec means.
  static Object denull(Object val) {
    if (Runner.NULLMARK.equals(val)) {
      return null;
    }
    if (val instanceof List) {
      List<Object> out = new ArrayList<>();
      for (Object entry : (List<Object>) val) {
        out.add(denull(entry));
      }
      return out;
    }
    if (val instanceof Map) {
      Map<String, Object> out = new LinkedHashMap<>();
      for (Map.Entry<String, Object> entry : ((Map<String, Object>) val).entrySet()) {
        out.put(entry.getKey(), denull(entry.getValue()));
      }
      return out;
    }
    return val;
  }

  static Map<String, Object> denullmap(Object val) {
    Object out = denull(val);
    return out instanceof Map ? (Map<String, Object>) out : null;
  }

  static final Subject CANONICAL = args ->
      Descriptor.canonicalSerialize(denull(args[0]));

  // Normalize, then validate (design 4.2). The entry is a RAW config in,
  // and either the normalized output or the expected error out - the two
  // steps are ONE pipeline, and a port that splits them is free to
  // validate the wrong form.
  static final Subject CONFIG = args ->
      Shape.validateConfig(Shape.normalizeConfig(args[0] instanceof String
          ? Profile.parseConfig((String) args[0], null)
          : denull(args[0])));

  // A `ref` asks for the options that named instance is constructed with.
  static final Subject INSTANCE = args -> {
    Map<?, ?> vin = (Map<?, ?>) args[0];
    Map<String, Object> profile =
        Profile.resolveProfile(denull(vin.get("config")), String.valueOf(vin.get("profile")));
    if (!(vin.get("ref") instanceof String)) {
      return profile;
    }
    return Profile.instanceOptions(
        Profile.blockOf(profile, (String) vin.get("ref")), denullmap(vin.get("opts")));
  };

  // Design 6.1's `as` rule: pure over (api, opts), so it is corpus-shaped
  // rather than driver-shaped even though it decides a registry key.
  static final Subject INSTANCEREF = args -> {
    Map<?, ?> vin = (Map<?, ?>) args[0];
    return Station.instanceRef(
        String.valueOf(vin.get("api")), denullmap(vin.get("opts")));
  };

  // Design 8's pure half: the three-level merge with its depth boundary,
  // the design 8.4 order resolution, and the design 8.5 option checker.
  // ONE driver, THREE entry shapes - `check` selects the checker, `merged`
  // the resolver, anything else the merge - because a port that guessed
  // from looser cues would run the wrong subject on a mistyped entry.
  static final Subject FEATURE = args -> {
    Map<String, Object> vin = (Map<String, Object>) args[0];
    if (vin.containsKey("check") && !Runner.NULLMARK.equals(vin.get("check"))) {
      List<Object> out = new ArrayList<>();
      for (Feature.Fault fault : Feature.checkfeatures(denullmap(vin.get("check")),
          map("features", denull(vin.get("features"))))) {
        Map<String, Object> one = new LinkedHashMap<>();
        one.put("code", fault.code);
        one.put("feature", fault.feature);
        if (null != fault.key) {
          one.put("key", fault.key);
        }
        if (Boolean.TRUE.equals(vin.get("message"))) {
          one.put("message", fault.message);
        }
        out.add(one);
      }
      return out;
    }
    if (vin.containsKey("merged") && !Runner.NULLMARK.equals(vin.get("merged"))) {
      List<Feature.Ordered> ordered =
          Feature.resolveorder(denullmap(vin.get("merged")));
      Feature.checkpin(ordered);
      return Feature.featureNames(ordered);
    }
    return Feature.mergefeatures(Feature.featuresources(
        denullmap(vin.get("base")), denullmap(vin.get("overlay")),
        text(vin.get("api")), text(vin.get("ref"))));
  };

  static final Subject ERRORS = args -> StationError.isKnownCode(args[0]);

  static final Subject EVENT = args -> eventsOf(denullmap(args[0]));

  static final Subject INJECT = args -> injectOf(denullmap(args[0]));
  static final Subject ORDER = args -> orderOf(denullmap(args[0]));
  static final Subject SCRUB = args -> scrubOf(denullmap(args[0]));
  static final Subject SOLO = args -> soloOf(denullmap(args[0]));

  // The wire's pure half (station-attach.md): one driver per section, each
  // entry naming the decision it runs by its one key.
  static final Subject DEGRADE = args -> degrade(denullmap(args[0]));

  static final Subject ENVELOPE = args -> envelope(denullmap(args[0]));

  static final Subject REDACT = args -> {
    Map<String, Object> vin = denullmap(args[0]);
    Attach.Placement put = Attach.placed(textat(vin, "rung"), textat(vin, "url"),
        mapat(vin, "headers"), textat(vin, "placeholder"), textat(vin, "value"),
        vin.get("carries"));
    if (null != put.gap) {
      return map("gap", put.gap);
    }
    Map<String, Object> out = map("headers", put.headers, "redact", put.redact);
    if (null != put.credential) {
      out.put("credential", put.credential);
    }
    return out;
  };

  static String textat(Map<String, Object> node, String key) {
    Object val = null == node ? null : node.get(key);
    return val instanceof String ? (String) val : "";
  }

  static int numat(Map<String, Object> node, String key) {
    Object val = null == node ? null : node.get(key);
    return val instanceof Number ? ((Number) val).intValue() : 0;
  }

  static boolean flagat(Map<String, Object> node, String key) {
    return null != node && Boolean.TRUE.equals(node.get(key));
  }

  static Map<String, Object> mapat(Map<String, Object> node, String key) {
    Object val = null == node ? null : node.get(key);
    return val instanceof Map ? (Map<String, Object>) val : null;
  }

  static List<String> textsof(Object val) {
    List<String> out = new ArrayList<>();
    if (val instanceof List) {
      for (Object item : (List<Object>) val) {
        out.add(item instanceof String ? (String) item : "");
      }
    }
    return out;
  }

  static Map<String, Object> decision(Attach.Decision next) {
    Map<String, Object> out = new LinkedHashMap<>();
    if (null != next.then) {
      out.put("then", next.then);
    }
    if (null != next.raise) {
      out.put("raise", next.raise);
    }
    if (next.warn) {
      out.put("warn", true);
    }
    if (next.detach) {
      out.put("detach", true);
    }
    return out;
  }

  static Object degrade(Map<String, Object> entry) {
    if (entry.containsKey("open")) {
      Map<String, Object> vin = mapat(entry, "open");
      Attach.Opening opened = Attach.opening(textat(vin, "proxy"), textat(vin, "env"),
          flagat(vin, "token"));
      Map<String, Object> out = map("link", opened.link);
      if (!"off".equals(opened.link)) {
        out.put("url", opened.url);
      }
      if ("solo".equals(opened.link)) {
        out.put("cause", opened.cause);
      }
      return out;
    }
    if (entry.containsKey("probe")) {
      Map<String, Object> vin = mapat(entry, "probe");
      Attach.ProbeCall call = Attach.probeRequest(textat(vin, "token"), textat(vin, "nonce"));
      return map("method", call.method, "path", call.path, "headers", call.headers);
    }
    if (entry.containsKey("handshake")) {
      Map<String, Object> vin = mapat(entry, "handshake");
      Map<String, Object> got = mapat(vin, "health");
      Attach.Health health = null == got ? null : new Attach.Health(numat(got, "status"),
          text(got.get("proof")), textat(got, "body"));
      Attach.Verdict judged = Attach.verdict(textat(vin, "token"), textat(vin, "nonce"), health);
      Map<String, Object> out = map("link", judged.link);
      if ("solo".equals(judged.link)) {
        out.put("cause", judged.cause);
      }
      return out;
    }
    if (entry.containsKey("route")) {
      Map<String, Object> vin = mapat(entry, "route");
      return decision(Attach.route(textat(vin, "proxy"), textat(vin, "link"),
          textat(vin, "rung"), flagat(vin, "live")));
    }
    if (entry.containsKey("aside")) {
      Map<String, Object> vin = mapat(entry, "aside");
      return decision(Attach.aside(textat(vin, "proxy"), textat(vin, "rung")));
    }
    if (entry.containsKey("after")) {
      Map<String, Object> vin = mapat(entry, "after");
      Map<String, Object> lost = mapat(vin, "lost");
      Attach.Outcome outcome = null == lost
          ? Attach.Outcome.refused(textat(vin, "refused"))
          : Attach.Outcome.lost(flagat(lost, "delivered"));
      return decision(Attach.after(textat(vin, "proxy"), textat(vin, "rung"),
          numat(vin, "attempt"), outcome));
    }
    if (entry.containsKey("reprobe")) {
      Map<String, Object> vin = mapat(entry, "reprobe");
      return Attach.reprobes(textat(vin, "proxy"), flagat(vin, "ever"));
    }
    List<Object> waits = new ArrayList<>();
    for (int wait = Attach.BACKOFF_MIN; waits.size() < numat(entry, "backoff");
        wait = Attach.nextBackoff(wait)) {
      waits.add(wait);
    }
    return waits;
  }

  static Object envelope(Map<String, Object> entry) {
    if (entry.containsKey("answer")) {
      Map<String, Object> vin = mapat(entry, "answer");
      List<String> flat = new ArrayList<>();
      if (vin.get("headers") instanceof List) {
        for (Object pair : (List<Object>) vin.get("headers")) {
          flat.addAll(textsof(pair));
        }
      }
      byte[] body = vin.get("body") instanceof String
          ? ((String) vin.get("body")).getBytes(StandardCharsets.UTF_8) : null;
      Attach.Answer answer = Attach.answerOf(flat, body);
      if ("response".equals(answer.kind)) {
        List<Object> headers = new ArrayList<>();
        for (String[] pair : answer.headers) {
          headers.add(new ArrayList<>(Arrays.asList(pair)));
        }
        return map("response",
            map("status", answer.status, "headers", headers, "empty", answer.empty));
      }
      if ("refused".equals(answer.kind)) {
        return map("refused", answer.code, "message", answer.message);
      }
      return map("lost", map("delivered", true));
    }

    Map<String, Object> vin = mapat(entry, "request");
    Object body = vin.get("body");
    if (body instanceof Map && ((Map<String, Object>) body).get("hex") instanceof String) {
      body = unhex((String) ((Map<String, Object>) body).get("hex"));
    }
    Map<String, Object> sent = Attach.envelopeOf(textat(vin, "url"), textat(vin, "method"),
        mapat(vin, "headers"), body, vin.get("carries"));
    if (null == sent) {
      return map("gap", "body");
    }
    Map<String, String> forward = Attach.forwardHeaders(textat(vin, "session"),
        textat(vin, "instance"), textat(vin, "corr"), text(vin.get("grant")),
        textsof(vin.get("redact")), text(vin.get("credential")));
    return map("headers", Attach.wireHeaders(textat(vin, "token"), "/v1/forward", forward),
        "envelope", sent);
  }

  // One instance of a fake SDK, solo: one request through its transport, or
  // one operation through its hooks, as the generated feature calls them. The
  // events of that kind, less clock and corr.
  static Object eventsOf(Map<String, Object> vin) {
    Station st = memoryStation(map(), null);
    String plugin = textat(vin, "plugin");
    Map<String, Object> options = st.options(map());
    st.featureBinding(new Object(), List.of("station"), null, sdkconfig(plugin, plugin),
        options, Descriptor.asmap(Descriptor.getprop(options.get("feature"), "station")));

    String kind = vin.containsKey("http") ? "http" : "op";
    if ("http".equals(kind)) {
      Map<String, Object> http = mapat(vin, "http");
      st.transport(plugin, textat(http, "url"), map("method", textat(http, "method")),
          false, null, (url, def) -> map("status", 200));
    } else {
      Map<String, Object> op = mapat(vin, "op");
      String corr = null;
      Long start = null;
      for (String stage : textsof(op.get("stages"))) {
        String[] hook = stage.split(":");
        if ("PrePoint".equals(hook[0])) {
          corr = st.nextCorr();
          start = System.currentTimeMillis();
        } else {
          st.opEvent(plugin, corr, start, textat(op, "entity"), textat(op, "name"),
              "PreDone".equals(hook[0]) ? hook[1] : "unexpected");
        }
      }
    }

    List<Object> shown = new ArrayList<>();
    for (Map<String, Object> ev : st.events()) {
      if (!kind.equals(ev.get("kind"))) {
        continue;
      }
      Map<String, Object> body = Descriptor.asmap(ev.get(kind));
      Map<String, Object> out = map("kind", kind, "plugin", ev.get("plugin"), "api", ev.get("api"));
      out.put(kind, "http".equals(kind)
          ? map("method", body.get("method"), "host", body.get("host"), "path", body.get("path"),
              "status", body.get("status"))
          : map("entity", body.get("entity"), "op", body.get("op"), "outcome", body.get("outcome")));
      shown.add(out);
    }
    st.close();
    return shown;
  }

  // One request through a fake SDK's transport, its credential resident in
  // the options' apikey: what the inner transport is handed, and what the
  // SDK's own fetchdef and options hold after the request. The generated
  // wrap passes the client's mode as `live`.
  // A fake SDK holding the options given, the credentials given held at
  // their positions, then one request: what reached the wire, and what the
  // SDK's own fetchdef and options still hold.
  static Object injectOf(Map<String, Object> vin) {
    Station st = memoryStation(map(), null);
    String plugin = textat(vin, "plugin");
    Map<String, Object> config = new LinkedHashMap<>(mapat(vin, "config"));
    config.put("main", map("name", plugin, "slug", plugin, "version", "0.0.1",
        "target", "java"));
    config.put("entity", map());
    Map<String, Object> options = mapat(vin, "options");
    List<String> held = textsof(vin.get("held"));
    for (int i = 0; i < held.size(); i++) {
      st.hoist(plugin, held.get(i), i);
    }
    st.featureBinding(new Object(), List.of("station"), null, config, options, map());

    Map<String, Object> fetchdef = mapat(vin, "fetchdef");
    Map<String, Object> sent = new LinkedHashMap<>();
    st.transport(plugin, textat(vin, "url"), fetchdef, "live".equals(textat(vin, "mode")), null,
        (url, def) -> {
          sent.put("url", url);
          sent.put("defurl", def.get("url"));
          sent.put("headers", new LinkedHashMap<>(Descriptor.asmap(def.get("headers"))));
          return map("status", 200);
        });
    st.close();
    return map("sent", sent, "kept", map("headers", fetchdef.get("headers"),
        "options", options, "url", fetchdef.get("url")));
  }

  // A fake SDK whose features init in the order given, each wrapping the
  // transport the one before it left, then each request as one operation:
  // what reached the wire, and the http and op events station saw.
  static Object orderOf(Map<String, Object> vin) {
    Station st = memoryStation(map(), null);
    String plugin = textat(vin, "plugin");
    List<String> names = textsof(vin.get("features"));
    List<Object> statuses = (List<Object>) vin.get("statuses");
    boolean live = !names.contains("test");
    Map<String, Object> options = st.options(map());
    int[] sent = {0};
    String[] corr = {null};
    Station.Transport fetcher = (url, def) -> {
      Object status = sent[0] < statuses.size() ? statuses.get(sent[0]) : 200;
      sent[0]++;
      return map("status", ((Number) status).intValue());
    };
    Map<String, Object> config = sdkconfig(plugin, plugin);
    Descriptor.asmap(config.get("options")).remove("auth");
    for (String name : names) {
      Station.Transport inner = fetcher;
      if ("station".equals(name)) {
        try {
          st.featureBinding(new Object(), names, null, config,
              options, Descriptor.asmap(Descriptor.getprop(options.get("feature"), "station")));
        } catch (StationError err) {
          st.close();
          throw err;
        }
        fetcher = (url, def) -> st.transport(plugin, url, def, live, corr[0], inner);
      } else if ("test".equals(name)) {
        fetcher = (url, def) -> map("status", 200);
      } else if ("retry".equals(name)) {
        fetcher = (url, def) -> {
          Object res = inner.send(url, def);
          for (int i = 0; i < 2 && 503 == numat(Descriptor.asmap(res), "status"); i++) {
            res = inner.send(url, def);
          }
          return res;
        };
      } else if ("cache".equals(name)) {
        Map<String, Object> memo = new LinkedHashMap<>();
        fetcher = (url, def) -> {
          if (!memo.containsKey(url)) {
            memo.put(url, inner.send(url, def));
          }
          return memo.get(url);
        };
      }
    }

    for (int i = 0; i < numat(vin, "requests"); i++) {
      corr[0] = st.nextCorr();
      long start = System.currentTimeMillis();
      Object res = fetcher.send("https://api.example.com/v1/notes", map("method", "GET"));
      st.opEvent(plugin, corr[0], start, "note", "list",
          numat(Descriptor.asmap(res), "status") < 400 ? "ok" : "err");
    }

    List<Object> events = new ArrayList<>();
    for (Map<String, Object> ev : st.events()) {
      Object kind = ev.get("kind");
      Map<String, Object> body = Descriptor.asmap(ev.get(String.valueOf(kind)));
      if ("http".equals(kind)) {
        events.add(map("kind", "http", "status", body.get("status")));
      } else if ("op".equals(kind)) {
        events.add(map("kind", "op", "outcome", body.get("outcome")));
      }
    }
    st.close();
    return map("sent", sent[0], "events", events);
  }

  // Held values over a text, or one request through a fake SDK's transport
  // with its credential resident or kept in its own options, which fails
  // quoting a header where one is named: the failure as the SDK sees it,
  // and the http and error events station recorded.
  static Object scrubOf(Map<String, Object> vin) {
    Station st = memoryStation(map(), null);
    if (vin.containsKey("text")) {
      List<String> held = textsof(vin.get("held"));
      for (int i = 0; i < held.size(); i++) {
        bindResident(st, "held" + i, held.get(i));
      }
      String out = st.redact(textat(vin, "text"));
      st.close();
      return out;
    }

    String plugin = textat(vin, "plugin");
    Map<String, Object> answer = mapat(vin, "answer");
    if (vin.containsKey("apikey")) {
      bindResident(st, plugin, textat(vin, "apikey"));
    } else {
      bindOwn(st, plugin, mapat(vin, "config"), mapat(vin, "options"));
    }
    String err = null;
    try {
      st.transport(plugin, textat(vin, "url"), mapat(vin, "fetchdef"), true, null,
          (url, def) -> {
            if (flagat(answer, "fail")) {
              String quote = textat(answer, "quote");
              throw new RuntimeException("failed: GET " + url + " (" + def.get("url") + ")"
                  + (quote.isEmpty() ? ""
                      : " " + quote + ": " + Descriptor.asmap(def.get("headers")).get(quote)));
            }
            String body = textat(answer, "body");
            return map("status", numat(answer, "status"), "body", body,
                "headers", map("content-length",
                    String.valueOf(body.getBytes(StandardCharsets.UTF_8).length)));
          });
    } catch (RuntimeException failure) {
      err = failure.getMessage();
    }

    String every = Json.stringify(st.events());
    List<Object> events = new ArrayList<>();
    for (Map<String, Object> ev : st.events()) {
      Object kind = ev.get("kind");
      if ("http".equals(kind)) {
        events.add(map("kind", "http", "status", Descriptor.asmap(ev.get("http")).get("status")));
      } else if ("error".equals(kind)) {
        events.add(map("kind", "error", "message", Descriptor.asmap(ev.get("err")).get("message")));
      }
    }
    Map<String, Object> out = map("events", events, "clean", every.equals(st.redact(every)));
    if (null != err) {
      out.put("err", err);
    }
    st.close();
    return out;
  }

  // One request through a fake SDK's transport with no proxy anywhere, the
  // instance's block in the station's profile: how many requests reached
  // the wire, the error the SDK gets back, and the http and error events.
  static Object soloOf(Map<String, Object> vin) {
    String plugin = textat(vin, "plugin");
    Object block = vin.containsKey("block") ? vin.get("block") : map();
    Station st = new Station(map("proxy", textat(vin, "proxy"), "config", map("station", 1,
        "profiles", map("default", map("sdk", map(plugin, block))))));
    Map<String, Object> options = st.options(map());
    Map<String, Object> config = sdkconfig(plugin, plugin);
    if (flagat(vin, "auth")) {
      Descriptor.asmap(config.get("options")).put("auth", map("prefix", "Bearer"));
    } else {
      Descriptor.asmap(config.get("options")).remove("auth");
    }
    st.featureBinding(new Object(), List.of("station"), null, config,
        options, Descriptor.asmap(Descriptor.getprop(options.get("feature"), "station")));

    int[] sent = {0};
    String err = null;
    try {
      st.transport(plugin, textat(vin, "url"), map("method", "GET", "headers", map()),
          "live".equals(textat(vin, "mode")), null, false, Allow.OpRef.of(vin.get("op")),
          (url, def) -> {
            sent[0]++;
            return map("status", 200);
          });
    } catch (RuntimeException failure) {
      err = failure.getMessage();
    }

    List<Object> events = new ArrayList<>();
    for (Map<String, Object> ev : st.events()) {
      Object kind = ev.get("kind");
      if ("http".equals(kind)) {
        events.add(map("kind", "http", "status", Descriptor.asmap(ev.get("http")).get("status")));
      } else if ("error".equals(kind)) {
        Map<String, Object> e = Descriptor.asmap(ev.get("err"));
        events.add(map("kind", "error", "code", e.get("code"), "message", e.get("message")));
      }
    }
    Map<String, Object> out = map("sent", sent[0], "events", events);
    if (null != err) {
      out.put("err", err);
    }
    st.close();
    return out;
  }

  // A key the caller passed to construction, which registration hoists.
  static void bindResident(Station st, String name, String apikey) {
    Map<String, Object> options = st.options(map("apikey", apikey));
    Map<String, Object> config = sdkconfig(name, name);
    Descriptor.asmap(config.get("options")).put("auth", map("prefix", "Bearer"));
    st.featureBinding(new Object(), List.of("station"), null, config,
        options, Descriptor.asmap(Descriptor.getprop(options.get("feature"), "station")));
  }

  // One instance of a fake SDK constructed without station: its config's
  // options, needs and schemes as given, else auth with the prefix Bearer,
  // and the credential its own options keep.
  static void bindOwn(Station st, String name, Map<String, Object> given,
      Map<String, Object> options) {
    Map<String, Object> config = new LinkedHashMap<>();
    config.put("options", map("server", map(), "auth", map("prefix", "Bearer")));
    if (null != given) {
      config.putAll(given);
    }
    config.put("main", map("name", name, "slug", name, "version", "0.0.1", "target", "java"));
    config.put("entity", map());
    st.featureBinding(new Object(), List.of("station"), null, config,
        null == options ? map() : options, map());
  }

  static byte[] unhex(String coded) {
    byte[] out = new byte[coded.length() / 2];
    for (int i = 0; i < out.length; i++) {
      out[i] = (byte) Integer.parseInt(coded.substring(2 * i, 2 * i + 2), 16);
    }
    return out;
  }

  // --- the opt-in surface, and the completeness guard ---

  static final class Driver {
    final String name;
    final Subject subject;

    Driver(String name, Subject subject) {
      this.name = name;
      this.subject = subject;
    }
  }

  // DRIVERS is the opt-in surface: one driver per corpus section this port
  // RUNS, and the per-section tests below are REGISTERED FROM THIS TABLE,
  // never written out by hand. A section listed here cannot silently fail
  // to execute, and `sections-covered` closes the other direction.
  static final List<Driver> DRIVERS = List.of(
      new Driver("secretname", SECRETNAME),
      new Driver("placeholder", PLACEHOLDER),
      new Driver("substitute", SUBSTITUTE),
      new Driver("construct", CONSTRUCT),
      new Driver("fill", FILL),
      new Driver("allow", ALLOW),
      new Driver("descriptor", DESCRIPTOR),
      new Driver("descriptorwarnings", DESCWARN),
      new Driver("canonical", CANONICAL),
      new Driver("config", CONFIG),
      new Driver("instance", INSTANCE),
      new Driver("instanceref", INSTANCEREF),
      new Driver("feature", FEATURE),
      new Driver("errors", ERRORS),
      new Driver("event", EVENT),
      new Driver("inject", INJECT),
      new Driver("order", ORDER),
      new Driver("scrub", SCRUB),
      new Driver("solo", SOLO),
      new Driver("degrade", DEGRADE),
      new Driver("envelope", ENVELOPE),
      new Driver("redact", REDACT));

  // PENDING is the sections this port deliberately does NOT run, with the
  // reason - an entry here is a RECORDED DECISION, not an omission.
  static final List<String[]> PENDING = List.<String[]>of();

  // --- harness ---

  interface Body {
    void run() throws Exception;
  }

  static void testcase(String name, Body body) {
    if (null != only && !name.equals(only)) {
      return;
    }

    try {
      body.run();
      passcount++;
      System.out.println("ok   - " + name);
    } catch (Throwable err) {
      failcount++;
      System.out.println("FAIL - " + name);
      System.out.println(err.getMessage());
    }
  }

  static void check(boolean cond, String what) {
    if (!cond) {
      throw new IllegalStateException("station: check failed: " + what);
    }
  }

  static void checkeq(Object got, Object want, String what) {
    if (!String.valueOf(got).equals(String.valueOf(want))) {
      throw new IllegalStateException("station: check failed: " + what
          + "\n  got:  " + got + "\n  want: " + want);
    }
  }

  static String text(Object val) {
    return val instanceof String ? (String) val : null;
  }

  /** What a generated SDK reads from sdkgen's list form: the entries by name. */
  static Map<String, Object> byname(Object feature) {
    if (!(feature instanceof List)) {
      return Descriptor.asmap(feature);
    }
    Map<String, Object> out = new LinkedHashMap<>();
    for (Object f : (List<Object>) feature) {
      Map<String, Object> entry = new LinkedHashMap<>(Descriptor.asmap(f));
      out.put(String.valueOf(entry.remove("name")), entry);
    }
    return out;
  }

  static boolean reachesStation(Object value) {
    if (value instanceof Station) {
      return true;
    }
    if (value instanceof Map) {
      for (Object v : ((Map<?, ?>) value).values()) {
        if (reachesStation(v)) {
          return true;
        }
      }
    }
    if (value instanceof List) {
      for (Object v : (List<?>) value) {
        if (reachesStation(v)) {
          return true;
        }
      }
    }
    return false;
  }

  static List<Object> featureNames(Object feature) {
    List<Object> names = new ArrayList<>();
    for (Object f : (List<Object>) feature) {
      names.add(Descriptor.getprop(f, "name"));
    }
    return names;
  }

  static Map<String, Object> map(Object... pairs) {
    Map<String, Object> out = new LinkedHashMap<>();
    for (int index = 0; index + 1 < pairs.length; index += 2) {
      out.put(String.valueOf(pairs[index]), pairs[index + 1]);
    }
    return out;
  }

  // A station over a memory provider chain, isolated from the ambient
  // instance and from any station.json on disk.
  static Station memoryStation(Map<String, Object> values, Map<String, Object> plugin) {
    return memoryStation(values, plugin, null);
  }

  // A broker over the chain as a station resolves it.
  static SecretBroker chainBroker(Object... providers) {
    Map<String, Object> config = map("station", 1, "profiles",
        map("default", map("secrets", map("providers", List.of(providers)))));
    return new SecretBroker(Profile.resolveProfile(config, "default").get("providers"));
  }

  static Map<String, Object> warmHoisted(Map<String, Object> values, List<String> names) {
    Station st = memoryStation(values, map("pad$a", map(), "pad$b", map()),
        map("pad", map("secret", "shared.key")));
    st.build("pad$a", null, map("apikey", "sk-resident-a"));
    Map<String, Object> out = st.warm(names);
    st.close();
    return out;
  }

  static Station memoryStation(Map<String, Object> values,
      Map<String, Object> sdk, Map<String, Object> api) {
    Map<String, Object> profile = map(
        "secrets", map("providers", List.of(map("kind", "memory", "values", values))));
    if (null != sdk) {
      profile.put("sdk", sdk);
    }
    if (null != api) {
      profile.put("api", api);
    }
    Map<String, Object> config = map(
        "station", 1, "profiles", map("default", profile));
    return new Station(map("config", config));
  }

  // The embedded-config shape a generated SDK carries, small.
  static Map<String, Object> sdkconfig(String name, String slug) {
    Map<String, Object> main = map("name", name);
    if (null != slug) {
      main.put("slug", slug);
      main.put("version", "0.0.1");
      main.put("target", "java");
    }
    return map(
        "main", main,
        "feature", map("test", map()),
        "options", map(
            "base", "http://localhost:8000",
            "auth", map("prefix", ""),
            "entity", map("todo", map())),
        "entity", map("todo", map(
            "name", "todo",
            "fields", List.of(map("name", "title", "kind", "String")),
            "op", map("list", map("points", List.of(map(
                "method", "GET",
                "orig", "/api/todo",
                "parts", List.of("api", "todo"))))))));
  }

  // A Basic SDK's embedded config, as sdkgen 5.0.0 writes it.
  static Map<String, Object> basicConfig() {
    return map(
        "main", map("name", "lob", "slug", "lob", "version", "0.0.1", "target", "java"),
        "needs", List.of("username", "password"),
        "options", map("auth", map("prefix", "Basic"), "server", map()),
        "schemes", List.of(map("kind", "basic", "name", "BasicAuth",
            "needs", List.of("username", "password"), "auth", map("prefix", "Basic"))),
        "entity", map());
  }

  // A Basic instance bound under its profile's `secret` and the station
  // option given: the first name plugins() reports, and the credential its
  // live request carried, decoded.
  static List<String> basicSent(Object secret, Object option) {
    Station st = memoryStation(map("LOB_USER", "alice", "LOB_PASS", "open sesame",
        "LOB_ADMIN", "root", "LOB_SECRET", "derived"), map("lob", map("secret", secret)));
    Map<String, Object> fopts = map("instance", "lob");
    if (null != option) {
      fopts.put("secret", option);
    }
    st.featureBinding(new Object(), List.of("station"), null, basicConfig(), map(), fopts);
    String url = "https://api.example.com/v1/notes";
    Map<String, Object> sent = new LinkedHashMap<>();
    st.transport("lob", url, map("method", "GET", "url", url, "headers", map()), true, null,
        (sendurl, def) -> {
          sent.putAll(Descriptor.asmap(def.get("headers")));
          return map("status", 200);
        });
    String first = String.valueOf(st.plugins().get(0).get("secretname"));
    st.close();
    String basic = String.valueOf(sent.get("authorization")).substring("Basic ".length());
    return List.of(first, new String(Base64.getDecoder().decode(basic), StandardCharsets.UTF_8));
  }

  static Map<String, Object> bind(Station st, Object client, Map<String, Object> options) {
    Map<String, Object> fopts = Descriptor.asmap(
        Descriptor.getprop(options.get("feature"), "station"));
    return st.featureBinding(client,
        List.of("station"), null, sdkconfig("TestPlug", "test-plug"), options, fopts);
  }

  // --- a generated-SDK stand-in for the declarative front door ---

  // The embedded config a generated `pad` SDK would carry: three features
  // with DECLARED OPTIONS, which is the schema the design 8.5 checker
  // validates against.
  static Map<String, Object> padconfig() {
    return map(
        "main", map("name", "Pad", "slug", "pad", "version", "0.0.1",
            "target", "java"),
        "feature", map(
            "retry", map("options", map("retries", 3L, "wait", 100L), "strict", true),
            "ratelimit", map("options", map("rate", 1L, "burst", 1L)),
            "debug", map("options", map("level", 1L)),
            "test", map()),
        "options", map("base", "http://localhost:8000", "auth", map("prefix", "")),
        "entity", map());
  }

  /** A client the factory table can construct: it binds like a real one. */
  public static final class PadSDK {
    public final Map<String, Object> options;
    public final Map<String, Object> binding;

    public PadSDK(Map<String, Object> options) {
      this.options = options;
      Map<String, Object> fopts = Descriptor.asmap(byname(options.get("feature")).get("station"));
      Station st = Station.from(fopts);
      this.binding = null == st ? null : st.featureBinding(this,
          List.of("station"), null, padconfig(), options, fopts);
    }
  }

  static final Object PADCONFIG = padconfig();

  static Factory padfactory() {
    return new Factory(PadSDK::new, PADCONFIG);
  }

  /**
   * Path 1 of design 6.2 in the java spelling: a ServiceLoader registrar,
   * named by test/resources/META-INF/services. A java `import` runs no
   * static initializer, so this - not an import - is what "the package
   * self-registers" means here.
   */
  public static final class SvcRegistrar implements Factory.Registrar {
    public SvcRegistrar() {}

    @Override
    public String api() {
      return "svcdemo";
    }

    @Override
    public Factory factory() {
      return new Factory(PadSDK::new, PADCONFIG);
    }
  }

  public static void main(String[] args) throws Exception {
    if (0 < args.length) {
      only = args[0];
    }
    // A Station opens in auto mode: a token in the real home would attach
    // the suite to a running daemon.
    File home = Files.createTempDirectory("station-test-home-").toFile();
    home.deleteOnExit();
    System.setProperty("user.home", home.getPath());

    RunPack R = Runner.makeRunner(specfile("station.json"), null).runner("station");

    // The shared corpus (design 13), REGISTERED FROM THE TABLE.
    for (Driver driver : DRIVERS) {
      testcase(driver.name, () -> {
        Object set = R.set(driver.name);
        check(null != set, "corpus section missing: " + driver.name);
        R.runset(set, driver.subject);
      });
    }

    // The completeness guard. It reads the corpus file DIRECTLY as raw
    // JSON, not through the omni runner: the runner resolves and
    // normalizes a NAMED section, so it would hide a section it never
    // resolved. A section added to the corpus and not picked up here
    // appears in `present` and not in `covered` and fails loudly instead
    // of silently not running; a section renamed or deleted while this port
    // still lists it fails the other way, so a stale driver or a stale
    // PENDING pin is caught rather than rotting.
    testcase("sections-covered", () -> {
      Object spec = parsefile(specfile("station.json"));
      Map<String, Object> sections = Descriptor.asmap(
          Descriptor.getprop(Descriptor.getprop(spec, "primary"), "station"));
      check(!sections.isEmpty(), "spec has primary.station sections");

      List<String> present = new ArrayList<>(new TreeSet<>(sections.keySet()));

      TreeSet<String> coveredset = new TreeSet<>();
      for (Driver driver : DRIVERS) {
        coveredset.add(driver.name);
      }
      for (String[] pending : PENDING) {
        coveredset.add(pending[0]);
      }
      List<String> covered = new ArrayList<>(coveredset);

      checkeq(present, covered, "corpus sections not covered");
    });

    // --- the shape artifact (design 4.3) ---

    testcase("shape: the mirror has not drifted", () -> {
      Object spec = parsefile(specfile("config-shape.json"));
      // Canonical bytes, not a dump of both: a drift report that prints two
      // 4KB shapes buries the one line that says what to do about it.
      check(Descriptor.canonicalSerialize(Shape.configShape())
              .equals(Descriptor.canonicalSerialize(spec)),
          "the classpath config shape has drifted from spec/config-shape.json "
              + "- run `make sync-shape`");
    });

    // Each validate gets a fresh deep copy, so no validate that rewrites
    // the spec it walks can change the shape the next one reads.
    testcase("shape: a fresh deep copy on every call", () -> {
      checkeq(Descriptor.canonicalSerialize(Shape.configShape()),
          Descriptor.canonicalSerialize(Shape.configShape()), "two copies agree");
      Map<String, Object> config = map("station", 1, "profiles", map(
          "default", map("sdk", map("solar", map("base", "http://x:1")))));
      for (int run = 0; run < 3; run++) {
        Shape.validateConfig(Shape.normalizeConfig(config));
      }
    });

    testcase("shape: the two block specs are identical", () -> {
      Map<String, Object> shape = Descriptor.asmap(Shape.configShape());
      Object profile = Descriptor.getprop(
          Descriptor.getprop(shape, "profiles"), "`$CHILD`");
      Object api = Descriptor.getprop(
          Descriptor.getprop(profile, "api"), "`$CHILD`");
      Object sdk = Descriptor.getprop(
          Descriptor.getprop(profile, "sdk"), "`$CHILD`");
      checkeq(Descriptor.canonicalSerialize(api), Descriptor.canonicalSerialize(sdk),
          "an api block and an sdk block are the same grammar (3.4)");
    });

    testcase("shape: MERGE_SENSITIVE names the non-container defaults", () -> {
      checkeq(Shape.MERGE_SENSITIVE, List.of("active"), "exactly ['active']");
      Map<String, ?> defaults = Shape.blockDefaults();
      for (String key : Shape.MERGE_SENSITIVE) {
        check(defaults.containsKey(key), "merge-sensitive " + key + " has a default");
      }
      // Every default that is not a CONTAINER is merge-sensitive: a
      // container merges as empty whether or not it was materialized early,
      // a scalar does not.
      for (Map.Entry<String, ?> e : Shape.blockDefaults().entrySet()) {
        Object made = ((java.util.function.Supplier<Object>) e.getValue()).get();
        if (made instanceof Map || made instanceof List) {
          continue;
        }
        check(Shape.MERGE_SENSITIVE.contains(e.getKey()),
            "scalar block default " + e.getKey() + " must be merge-sensitive (3.3)");
      }
    });

    testcase("shape: `$OPEN` is only the three feature entries", () -> {
      List<String> open = new ArrayList<>();
      openpaths(Shape.configShape(), "", open);
      java.util.Collections.sort(open);
      checkeq(open, List.of(
          "profiles.`$CHILD`.api.`$CHILD`.feature.`$CHILD`",
          "profiles.`$CHILD`.feature.`$CHILD`",
          "profiles.`$CHILD`.sdk.`$CHILD`.feature.`$CHILD`"),
          "a feature entry is the one place a foreign grammar passes through");
    });

    testcase("normalize: the input is never mutated", () -> {
      Map<String, Object> raw = map("station", 1, "profiles", map(
          "default", map("sdk", map("solar", map()))));
      String before = Descriptor.canonicalSerialize(raw);
      Object out = Shape.normalizeConfig(raw);
      checkeq(Descriptor.canonicalSerialize(raw), before, "raw untouched");
      check(Boolean.TRUE.equals(Descriptor.getprop(Descriptor.getprop(
          Descriptor.getprop(Descriptor.getprop(Descriptor.getprop(
              out, "profiles"), "default"), "sdk"), "solar"), "active")),
          "the copy carries the default");
    });

    // --- the factory table (design 6.2) ---

    testcase("factory: idempotent for one pair, loud for two", () -> {
      Factory.resetFactories();
      try {
        Factory factory = padfactory();
        Factory.Entry first = Factory.provide("pad", factory);
        check(first == Factory.provide("pad", factory), "same pair is a no-op");
        check("pad".equals(first.descriptor.get("slug")),
            "the descriptor is normalized AT PROVIDE TIME");
        check(Factory.provided().contains("pad"), "provided() lists it");
        try {
          // A DIFFERENT pair: java caches a non-capturing method reference
          // per site, so the constructor half alone would still be
          // identical - the config is what differs here, and either half
          // differing is a conflict.
          Factory.provide("pad", new Factory(PadSDK::new, padconfig()));
          check(false, "a different factory must be refused");
        } catch (StationError err) {
          checkeq(err.code, "station_factory_conflict", "conflict code");
        }
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("factory: a ServiceLoader registrar self-registers", () -> {
      Factory.resetFactories();
      try {
        // No import runs this: the META-INF/services entry does. That IS
        // path 1 in java (design 6.2, and the 5.4 note that a java import
        // loads nothing).
        Factory.Entry entry = Factory.factoryFor("svcdemo");
        check(null != entry, "the classpath registrar filled the table");
        checkeq(entry.api, "svcdemo", "its api");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("loader: checkPackage takes module names and nothing else", () -> {
      checkeq(Loader.checkPackage("pad", "@acme-sdk/pad-sdk"),
          "@acme-sdk/pad-sdk", "a bare module name passes");
      for (Object bad : Arrays.asList("", "./local", "/abs", "~/home",
          "https://x/y", "a\\b", "pkg/../../escape", 7L, null)) {
        try {
          Loader.checkPackage("pad", bad);
          check(false, "must reject: " + bad);
        } catch (StationError err) {
          checkeq(err.code, "station_sdk_load", "load code for " + bad);
        }
      }
      checkeq(Loader.camelify("stripe-eu"), "StripeEu", "camelify");
    });

    // --- the declarative front door (design 6) ---

    testcase("front door: sdk() caches, create() auto-tags", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Station st = memoryStation(map("PAD_APIKEY", "k"),
            map("pad", map(), "pad$eu", map("base", "https://eu.pad")));

        Object one = st.sdk("pad");
        check(one == st.sdk("pad"), "sdk() caches by name");
        checkeq(((PadSDK) one).binding.get("plugin"), "pad", "registered by instance");

        Object eu = st.sdk("pad$eu");
        check(one != eu, "a second instance is a second client");
        checkeq(((PadSDK) eu).options.get("base"), "https://eu.pad",
            "the declared base reaches the constructor");

        Object fresh = st.create("pad");
        check(fresh != one, "create() is UNCACHED");
        checkeq(((PadSDK) fresh).binding.get("plugin"), "pad$1", "auto-tagged");
        checkeq(st.declaredRef("pad$1"), "pad", "the tag stands for the declaration");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: close() warns of what no instance used", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Station st = memoryStation(map("PAD_EU_APIKEY", "k"),
            map("pad$eu", map(), "pad$us", map(), "pad$ca", map(),
                "pets$off", map("active", false)),
            map("pad", map("base", "http://s"), "dap", map("base", "http://t"),
                "pets", map(), "test-plug", map()));
        st.sdk("pad$eu");
        st.create("pad$ca");
        bind(st, new Object(), st.options(map()));
        int before = st.events().size();
        st.close();
        List<Object> warns = new ArrayList<>();
        List<Map<String, Object>> events = st.events();
        for (Map<String, Object> ev : events.subList(before, events.size())) {
          Object warn = Descriptor.getprop(ev.get("meta"), "warn");
          if ("station".equals(ev.get("kind")) && null != warn) {
            warns.add(warn);
          }
        }
        checkeq(warns, List.of("declared instance \"pad$us\" was never built",
            "api block \"dap\" is referenced by no instance"), "the two warnings, in order");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: autotag skips a DECLARED tag, not just a live one", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Station st = memoryStation(map("PAD_APIKEY", "k"),
            map("pad", map(), "pad$1", map()));
        checkeq(st.autotag("pad"), "pad$2",
            "declaration reserves the name whether or not it has been built");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: the availability errors", () -> {
      Factory.resetFactories();
      try {
        Station st = memoryStation(map(),
            map("pad", map(), "pad$off", map("active", false)));
        try {
          st.sdk("nope");
          check(false, "an undeclared name must fail");
        } catch (StationError err) {
          checkeq(err.code, "station_no_instance", "no instance code");
        }
        try {
          st.sdk("pad$off");
          check(false, "an inactive instance must fail");
        } catch (StationError err) {
          checkeq(err.code, "station_instance_inactive", "inactive code");
        }
        try {
          st.sdk("pad");
          check(false, "no factory must fail");
        } catch (StationError err) {
          checkeq(err.code, "station_no_factory", "no factory code");
          check(err.getMessage().contains("`package` is not honoured"),
              "the message names only the remedies java offers (5.4)");
        }
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: an auto-tagged client keeps the declared policy", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Station st = memoryStation(map("PAD_PROD_APIKEY", "k"),
            map("pad$prod", map("policy", map("hosts", List.of("api.good.example")))),
            map("pad", map("policy", map("hosts", List.of("wide.example")))));
        st.create("pad$prod");
        // THE ALIAS IS RECORDED, NOT THE FIELDS: blockFor walks it, so the
        // narrow allowlist follows the tag instead of falling back to the
        // wider api-level one.
        checkeq(Descriptor.getprop(
            Descriptor.getprop(st.blockFor("pad$1"), "policy"), "hosts"),
            List.of("api.good.example"), "the declared instance's hosts");
        try {
          st.transport("pad$1", "http://wide.example/x", map("headers", map()),
              true, null, (url, def) -> map("status", 200));
          check(false, "off-list egress must be denied");
        } catch (StationError err) {
          checkeq(err.code, "station_host_allow", "host code");
        }
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: featuresOf merges, provenances, and composes the budget", () -> {
      Factory.resetFactories();
      try {
        Map<String, Object> config = map("station", 1, "profiles", map(
            "default", map(
                "secrets", map("providers", List.of(map("kind", "memory",
                    "values", map("PAD_APIKEY", "k")))),
                "feature", map("retry", map("retries", 1)),
                "api", map("pad", map("feature", map("retry", map("wait", 50)))),
                "sdk", map("pad", map(
                    "feature", map("retry", map("retries", 4)),
                    "policy", map("budget", map("rps", 7, "concurrency", 3)))))));
        Station st = new Station(map("config", config));

        Map<String, Object> resolved = st.featuresOf("pad");
        Map<String, Object> merged = Descriptor.asmap(resolved.get("merged"));
        checkeq(Descriptor.getprop(merged.get("retry"), "retries"), 4,
            "the narrower block wins");
        checkeq(Descriptor.getprop(merged.get("retry"), "wait"), 50,
            "per-key union across levels");
        checkeq(Descriptor.getprop(merged.get("ratelimit"), "rate"), 7,
            "policy.budget.rps composes as ratelimit.rate");
        checkeq(Descriptor.getprop(merged.get("ratelimit"), "burst"), 3,
            "policy.budget.concurrency composes as ratelimit.burst");

        Map<String, Object> from = Descriptor.asmap(resolved.get("from"));
        checkeq(Descriptor.getprop(from.get("retry"), "retries"), "default.sdk",
            "provenance names the level that wrote it");
        checkeq(Descriptor.getprop(from.get("retry"), "wait"), "default.api",
            "and the level that wrote the other key");
        checkeq(Descriptor.getprop(from.get("ratelimit"), "rate"), "policy.budget",
            "policy provenance");

        // `station` is never in `merged` - it is added for ORDERING ONLY.
        check(!merged.containsKey("station"), "merged stays the user's own merge");
        check(((List<Object>) resolved.get("ordered")).contains("station"),
            "the implicit station row is reported in the order");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: features(filter) narrows the rows to the feature", () -> {
      Map<String, Object> config = map("station", 1, "profiles", map(
          "default", map(
              "secrets", map("providers", List.of(map("kind", "memory",
                  "values", map())))),
          "sdk", map()));
      ((Map<String, Object>) Descriptor.getprop(config, "profiles"))
          .put("default", map(
              "secrets", map("providers", List.of(map("kind", "memory",
                  "values", map()))),
              "sdk", map(
                  "pad", map("feature", map("debug", map("level", 2))),
                  "solar", map("feature", map("retry", map("retries", 2))))));
      Station st = new Station(map("config", config));

      Station.FeatureFilter want = new Station.FeatureFilter();
      want.feature = "debug";
      List<Map<String, Object>> rows = st.features(want);
      checkeq(rows.size(), 1, "only the instance carrying it");
      checkeq(rows.get(0).get("instance"), "pad", "which instance");
      checkeq(Descriptor.asmap(rows.get(0).get("merged")).keySet().toString(),
          "[debug]", "narrowed to the one feature");

      checkeq(st.features(Station.looseFilter("solar")).size(), 1,
          "the string shorthand matches an instance or its api");
    });

    testcase("front door: check() catches a feature typo without constructing", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Map<String, Object> config = map("station", 1, "profiles", map(
            "default", map(
                "secrets", map("providers", List.of(map("kind", "memory",
                    "values", map("PAD_APIKEY", "k"))))),
                "sdk", map()));
        ((Map<String, Object>) Descriptor.getprop(config, "profiles"))
            .put("default", map(
                "secrets", map("providers", List.of(map("kind", "memory",
                    "values", map("PAD_APIKEY", "k")))),
                "sdk", map(
                    "pad", map("feature", map("retry", map("retires", 5))),
                    "pad$ok", map())));
        Station st = new Station(map("config", config));

        Map<String, Object> report = st.check();
        checkeq((List<Object>) report.get("ok"), List.of("pad$ok"), "the good one");
        List<Map<String, Object>> failed =
            (List<Map<String, Object>>) report.get("failed");
        checkeq(failed.size(), 1, "one failure");
        checkeq(failed.get(0).get("code"), "station_feature_option", "option code");
        check(String.valueOf(failed.get(0).get("message"))
            .contains("declares no option \"retires\""), "names the typo");
        check(!st.instances().isEmpty(), "nothing was constructed for the bad one");

        // ...and sdk() itself refuses it too, because EVERY path to a
        // constructor goes through build().
        try {
          st.sdk("pad");
          check(false, "sdk() must refuse an unknown feature option");
        } catch (StationError err) {
          checkeq(err.code, "station_feature_option", "same code on the hot path");
        }
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: create() holds the call's own order against station's pin", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", new Factory(PadSDK::new, padconfig()));
        Station st = memoryStation(map("PAD_APIKEY", "k"), map("pad$t", map()));
        for (Object feature : List.of(
            map("retry", map("order", map("after", "station"))),
            List.of(map("name", "ratelimit", "order", map("band", 150L))))) {
          try {
            st.create("pad$t", map("feature", feature));
            check(false, "a constraint against station's pin must be refused");
          } catch (StationError err) {
            checkeq(err.code, "station_feature_order", "refused as station.json's is");
          }
        }
        PadSDK kept = (PadSDK) st.create("pad$t", map("feature", List.of(
            map("name", "retry", "active", true),
            map("name", "ratelimit", "order", map("before", "station")))));
        checkeq(featureNames(kept.options.get("feature")),
            List.of("station", "ratelimit", "retry"), "a constraint that keeps the pin is honoured");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: create() checks the call's own features before constructing", () -> {
      Factory.resetFactories();
      try {
        List<Map<String, Object>> built = new ArrayList<>();
        Station.provide("pad", new Factory(options -> {
          built.add(options);
          return new PadSDK(options);
        }, PADCONFIG));
        Station st = memoryStation(map("PAD_APIKEY", "k"), map("pad$t", map()));

        try {
          st.create("pad$t", map("feature", map("ratelimt", map("active", true))));
          check(false, "an unknown per-call feature must be refused");
        } catch (StationError err) {
          checkeq(err.code, "station_feature_unknown", "an unknown per-call feature");
        }
        try {
          st.create("pad$t", map("feature", List.of(map("name", "retry", "retires", 5L))));
          check(false, "a list-form typo must be refused");
        } catch (StationError err) {
          checkeq(err.code, "station_feature_option", "a list-form typo on a strict feature");
        }
        checkeq(built.size(), 0, "and nothing was constructed");

        // station's own entry is the adapter's to read, and PADCONFIG does
        // not declare it.
        st.create("pad$t", map("feature", map(
            "retry", map("retries", 3L), "station", map("active", true))));
        checkeq(built.size(), 1, "station rides through");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: featuresOf answers an auto-tagged client from its declaration", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Station st = memoryStation(map("PAD_APIKEY", "k"),
            map("pad$eu", map("feature", map("retry", map("retries", 4L)))),
            map("pad", map("feature", map("retry", map("active", true, "retries", 1L)))));

        PadSDK client = (PadSDK) st.create("pad$eu");
        checkeq(Descriptor.asmap(byname(client.options.get("feature")).get("retry"))
            .get("retries"), 4L, "the client is built from its declaration");

        Map<String, Object> view = st.featuresOf("pad$1");
        checkeq(Descriptor.asmap(Descriptor.asmap(view.get("merged")).get("retry"))
            .get("retries"), 4L, "featuresOf reads the same");
        Map<String, Object> from =
            Descriptor.asmap(Descriptor.asmap(view.get("from")).get("retry"));
        checkeq(from.get("retries"), "default.sdk", "provenance: the declared block");
        checkeq(from.get("active"), "default.api", "provenance: the api level");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("feature options: optspec keys, kinds, and strict", () -> {
      Map<String, Object> test = map("features", List.of(map(
          "name", "test", "active", false, "options", map("active", false),
          "optspec", map("entity", "`$MAP`", "net", "`$MAP`"), "strict", false)));
      checkeq(Feature.checkfeatures(map("test", map("active", true,
          "entity", map("note", map()), "net", map("offline", true))), test).size(), 0,
          "an optspec key is declared");
      List<Feature.Fault> faults =
          Feature.checkfeatures(map("test", map("net", "offline")), test);
      check(1 == faults.size()
          && faults.get(0).message.contains("expects map, but found string"),
          "and checked against its type");
      faults = Feature.checkfeatures(
          map("test", map("net", List.of(map("b", 1, "a", 2)))), test);
      check(faults.get(0).message.endsWith("found list: [{\"b\":1,\"a\":2}]"),
          "and shown in the order it was written: " + faults.get(0).message);
      checkeq(Feature.checkfeatures(map("test", map("seed", 1L)), test).size(), 0,
          "a feature that is not strict accepts what its SDK accepts");

      Map<String, Object> descriptor =
          Descriptor.normalizeDescriptor(PADCONFIG, null).descriptor;
      checkeq(Feature.checkfeatures(map("retry", map("retires", 5L)), descriptor).size(),
          1, "a strict feature refuses an undeclared key");
      checkeq(Feature.checkfeatures(map("ratelimit", map("rat", 5L)), descriptor).size(),
          0, "no strict reads as false");
    });

    testcase("feature options: a native callable is a function option", () -> {
      Map<String, Object> d = map("features", List.of(map(
          "name", "retry", "active", false, "options", map("active", false),
          "optspec", map("sleep", "`$FUNCTION`", "label", "`$STRING`"), "strict", false)));
      java.util.function.Function<Integer, Integer> lambda = ms -> ms;
      java.util.function.Supplier<String> reference = String::new;
      java.util.function.Consumer<Map<String, Object>> sink = record -> {};
      Runnable anonymous = new Runnable() {
        @Override
        public void run() {}
      };
      for (Object sleep : List.of(lambda, reference, sink, anonymous)) {
        checkeq(Feature.checkfeatures(map("retry", map("sleep", sleep)), d).size(), 0,
            "a callable: " + sleep.getClass().getName());
      }
      checkeq(Feature.checkfeatures(map("retry", map("sleep", "fast")), d).size(), 1,
          "a string is not a function");
      checkeq(Feature.checkfeatures(map("retry", map("label", lambda)), d).size(), 1,
          "a function is not a string");
    });

    testcase("a value JSON has no kind for goes by its class", () -> {
      java.net.URI uri = java.net.URI.create("a:b");
      Map<String, Object> d = map("features", List.of(map(
          "name", "retry", "optspec", map("label", "`$STRING`"))));
      check(Feature.checkfeatures(map("retry", map("label", uri)), d).get(0).message
          .contains("expects string, but found uri"), "as a feature's option");

      try {
        Shape.validateConfig(Shape.normalizeConfig(map("station", 1L, "profiles", map(
            "default", map("sdk", map("pad", map("options", map("secret", uri))))))));
        check(false, "a secret's name is a string");
      } catch (StationError err) {
        check(err.getMessage().contains("(a string), but found uri"), err.getMessage());
      }
    });

    testcase("front door: sdk() takes the test feature options its optspec declares", () -> {
      Factory.resetFactories();
      try {
        Map<String, Object> config = padconfig();
        ((Map<String, Object>) config.get("main")).put("slug", "joplin");
        config.put("feature", map("test", map(
            "options", map("active", false),
            "optspec", map("entity", "`$MAP`", "net", "`$MAP`"),
            "strict", false, "transport", "base")));
        Station.provide("joplin", new Factory(options -> {
          Map<String, Object> fopts = Descriptor.asmap(byname(options.get("feature")).get("station"));
          Station.from(fopts).featureBinding(new Object(), List.of("station"), null,
              config, options, fopts);
          return options;
        }, config));

        for (Map<String, Object> test : List.of(
            map("active", true, "entity", map("note", map())),
            map("active", true, "net", map("offline", true)))) {
          memoryStation(map(), map("joplin", map("feature", map("test", test))))
              .sdk("joplin");
        }

        try {
          memoryStation(map(), map("joplin", map("feature",
              map("test", map("entity", "note"))))).sdk("joplin");
          check(false, "a wrong kind must be refused");
        } catch (StationError err) {
          check(err.getMessage().contains("expects map, but found string"),
              err.getMessage());
        }
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: options(name) hands a named instance its declared options", () -> {
      Station st = memoryStation(map(), map("notes", map(
          "base", "http://127.0.0.1:9",
          "options", map("headers", map("x-api-version", "2022-06-28"), "prefix", "/v1"))));
      Map<String, Object> named = new LinkedHashMap<>(st.options("notes", map("suffix", ".json")));
      named.remove("feature");
      checkeq(Descriptor.canonicalSerialize(named),
          "{\"base\":\"http://127.0.0.1:9\",\"headers\":{\"x-api-version\":\"2022-06-28\"},"
              + "\"prefix\":\"/v1\",\"suffix\":\".json\"}",
          "the block options sit under the caller's");
      Map<String, Object> unnamed = new LinkedHashMap<>(st.options(map("suffix", ".json")));
      unnamed.remove("feature");
      checkeq(Descriptor.canonicalSerialize(unnamed), "{\"suffix\":\".json\"}",
          "an unnamed call is untouched");
    });

    testcase("front door: construction takes the key out, and the options reach no Station", () -> {
      Station st = memoryStation(map(), map());
      Map<String, Object> built = st.options(map("apikey", "exposure-key-101", "token", "t-102"));
      check(!built.containsKey("apikey") && !built.containsKey("token"),
          "construction takes every credential option out");
      check(!String.valueOf(built).contains("exposure-key-101"), "the options hold no key");
      check(!reachesStation(built), "the options reach no Station");
      Map<String, Object> entry = Descriptor.asmap(Descriptor.getprop(built.get("feature"), "station"));
      check(st == Station.from(entry), "the handle names this station");
    });

    testcase("front door: a named construction places the placeholder", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Station st = memoryStation(map(), map("pad", map()));
        Map<String, Object> built = st.options("pad", map("apikey", "named-key-103"));
        checkeq(built.get("apikey"), "[station:pad]", "the placeholder where the SDK reads its key");
        Map<String, Object> entry =
            Descriptor.asmap(Descriptor.getprop(built.get("feature"), "station"));
        checkeq(Descriptor.canonicalSerialize(entry.get("calleropts")), "{}",
            "calleropts keeps no credential");

        PadSDK pad = new PadSDK(built);
        checkeq(pad.options.get("apikey"), "[station:pad]", "binding writes nothing");
        List<Object> warns = new ArrayList<>();
        for (Map<String, Object> ev : st.events()) {
          Object warn = Descriptor.getprop(ev.get("meta"), "warn");
          if (null != warn && "pad".equals(ev.get("plugin"))) {
            warns.add(warn);
          }
        }
        checkeq(warns, List.of("a resident credential [apikey] was hoisted out of the SDK's "
            + "options into the broker, for instance \"pad\", which places it on each request; "
            + "prefer configuring the secret name and letting sekreto resolve it"),
            "one warning, with no fix to name");
        check("x [redacted] y".equals(st.redact("x named-key-103 y")), "the hoisted key is held");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: a key station did not put in the options is held, and named", () -> {
      Station.reset();
      try {
        Station st = Station.open(map("config", map("station", 1, "profiles", map("default",
            map("secrets", map("providers", List.of(map("kind", "memory", "values", map())))))),
            "proxy", "off"));
        PadSDK pad = new PadSDK(map("apikey", "own-key-104",
            "feature", map("station", map("active", true))));
        checkeq(pad.binding.get("plugin"), "pad", "bound to the ambient station");
        checkeq(pad.options.get("apikey"), "own-key-104", "the SDK keeps its own key");
        List<Object> warns = new ArrayList<>();
        for (Map<String, Object> ev : st.events()) {
          Object warn = Descriptor.getprop(ev.get("meta"), "warn");
          if (null != warn) {
            warns.add(warn);
          }
        }
        checkeq(warns, List.of("the SDK's options [apikey] hold a credential station did not "
            + "put there, which the SDK places itself and station holds only to scrub; construct "
            + "the SDK through station to have it hold the credential"), "the warning names the fix");
        check("x [redacted] y".equals(st.redact("x own-key-104 y")), "held only to scrub");
      } finally {
        Station.reset();
      }
    });

    testcase("front door: options() names the instance from a top-level instance or as", () -> {
      for (Map<String, Object> named : List.of(map("instance", "pad$eu"), map("as", "pad$eu"))) {
        Station st = memoryStation(map("PAD_APIKEY", "k"), map(
            "pad", map("options", map("headers", map("x-api-version", "1"))),
            "pad$eu", map("options", map("prefix", "/eu"))));
        Map<String, Object> extra = new LinkedHashMap<>(named);
        extra.put("suffix", ".json");
        Map<String, Object> built = st.options(extra);
        Map<String, Object> sdkopts = new LinkedHashMap<>(built);
        sdkopts.remove("feature");
        checkeq(Descriptor.canonicalSerialize(sdkopts), "{\"prefix\":\"/eu\",\"suffix\":\".json\"}",
            named + ": merged, names stripped");

        new PadSDK(built);
        List<Object> names = new ArrayList<>();
        for (Map<String, Object> plugin : st.plugins()) {
          names.add(plugin.get("name"));
        }
        checkeq(names, List.of("pad$eu"), named + ": registered under the named ref");
      }
    });

    testcase("front door: options() keeps the list form, station in its pinned place", () -> {
      Station st = memoryStation(map(), map(
          "pad", map(), "pad$eu", map("options", map("prefix", "/eu"))));
      Map<String, Object> retry = map("name", "retry", "active", true);
      Map<String, Object> test = map("name", "test", "active", true);

      List<Object> bare = (List<Object>) st.options(map("feature", List.of(retry))).get("feature");
      checkeq(featureNames(bare), List.of("station", "retry"), "station first without test");
      checkeq(Descriptor.getprop(bare.get(0), "active"), true, "station is active");

      checkeq(featureNames(st.options(map("feature", List.of(test, retry))).get("feature")),
          List.of("test", "station", "retry"), "station right after test");

      Map<String, Object> moved = st.options(map("feature", List.of(
          retry, map("name", "station", "instance", "pad$eu"), test)));
      List<Object> placed = (List<Object>) moved.get("feature");
      checkeq(featureNames(placed), List.of("retry", "test", "station"), "the caller's entry moves");
      checkeq(Descriptor.getprop(placed.get(2), "instance"), "pad$eu", "and is kept");
      checkeq(moved.get("prefix"), "/eu", "the instance is read from the list");
    });

    testcase("front door: the declared order reaches the constructor as init order", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", new Factory(PadSDK::new, padconfig()));
        Station st = memoryStation(map("PAD_APIKEY", "k"), map("pad", map("feature", map(
            "retry", map("retries", 2L),
            "ratelimit", map("order", map("before", "retry"))))));

        // ratelimit outside retry, so retry initialises first; a map would
        // have been sorted by name by the generated makeOptions.
        PadSDK pad = (PadSDK) st.sdk("pad");
        checkeq(featureNames(pad.options.get("feature")),
            List.of("station", "retry", "ratelimit"), "init order");

        PadSDK tuned = (PadSDK) st.create("pad", map("feature", map(
            "retry", map("retries", 5L), "test", map())));
        checkeq(featureNames(tuned.options.get("feature")),
            List.of("test", "station", "retry", "ratelimit"), "the per-call test is the base");
        Map<String, Object> retry = Descriptor.asmap(byname(tuned.options.get("feature")).get("retry"));
        checkeq(retry.get("retries"), 5L, "a per-call key merges over the declared entry");
        checkeq(retry.get("active"), true, "without dropping what it did not name");

        PadSDK listed = (PadSDK) st.create("pad",
            map("feature", List.of(map("name", "retry", "retries", 7L))));
        checkeq(Descriptor.asmap(byname(listed.options.get("feature")).get("retry")).get("retries"),
            7L, "the list form is read by name");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: warm dedupes by secret name; an unknown name is a miss", () -> {
      Station st = memoryStation(map("PAD_APIKEY", "k", "SHARED_APIKEY", "s"),
          map("pad", map(),
              "pad$a", map("secret", "shared.apikey"),
              "pad$b", map("secret", "shared.apikey"),
              "pad$gone", map()));
      Map<String, Object> out = st.warm();
      checkeq(out.get("warmed"), List.of("pad", "pad$a", "pad$b"), "warmed, sorted");
      checkeq(out.get("missed"), List.of("pad$gone"),
          "an instance with no stored credential is a miss");

      Map<String, Object> typo = st.warm(List.of("pad$prodd"));
      checkeq(typo.get("missed"), List.of("pad$prodd"),
          "a name nobody declared is a MISS, never a lookup");
      checkeq(typo.get("warmed"), List.of(), "and nothing is warmed off a sibling");
    });

    testcase("front door: warm answers a hoisted credential for its own instance alone", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Map<String, Object> first = warmHoisted(map(), List.of("pad$a", "pad$b"));
        checkeq(first.get("warmed"), List.of("pad$a"), "the hoisted instance first warms only itself");
        checkeq(first.get("missed"), List.of("pad$b"), "and the other misses");
        Map<String, Object> second = warmHoisted(map(), List.of("pad$b", "pad$a"));
        checkeq(second.get("warmed"), List.of("pad$a"), "the hoisted instance second is still warmed");
        checkeq(second.get("missed"), List.of("pad$b"), "and the other still misses");
        Map<String, Object> shared =
            warmHoisted(map("SHARED_KEY", "sk-shared"), List.of("pad$a", "pad$b"));
        checkeq(shared.get("warmed"), List.of("pad$a", "pad$b"), "the shared secret warms the other");
        checkeq(shared.get("missed"), List.of(), "and nothing misses");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("front door: instances() reports declared, plugins() reports live", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Station st = memoryStation(map("PAD_APIKEY", "k"),
            map("pad", map(), "pad$off", map("active", false)));
        List<Map<String, Object>> rows = st.instances();
        checkeq(rows.size(), 2, "both declared");
        checkeq(rows.get(0).get("name"), "pad", "sorted by name");
        checkeq(rows.get(0).get("live"), false, "not yet live");
        checkeq(rows.get(1).get("active"), false, "barred but visible");

        st.sdk("pad");
        checkeq(st.instances().get(0).get("live"), true, "live after construction");
        checkeq(st.plugins().size(), 1, "one live instance");
        checkeq(st.plugins().get(0).get("api"), "pad", "grouped by api");
        checkeq(st.plugins().get(0).get("secretname"), "pad.apikey",
            "the effective secret name is on the entry");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("binding: two instances of one api get distinct placeholders", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Station st = memoryStation(map("PAD_APIKEY", "k", "PAD_EU_APIKEY", "e"),
            map("pad", map(), "pad$eu", map()));
        PadSDK one = (PadSDK) st.sdk("pad");
        PadSDK eu = (PadSDK) st.sdk("pad$eu");
        checkeq(one.binding.get("placeholder"), "[station:pad]", "untagged");
        checkeq(eu.binding.get("placeholder"), "[station:pad$eu]", "tagged");
        checkeq(eu.binding.get("secretname"), "pad_eu.apikey",
            "the secret name follows the INSTANCE, not the api");
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("binding: a Basic profile names both credentials by position, "
        + "and the station option replaces them whole", () -> {
      checkeq(basicSent(List.of("lob.user", "lob.pass"), null),
          List.of("lob.user", "alice:open sesame"), "a list names both");
      checkeq(basicSent(List.of("lob.user"), null),
          List.of("lob.user", "alice:derived"), "a list of one derives the second");
      checkeq(basicSent("lob.user", null),
          List.of("lob.user", "alice:derived"), "a string is a list of one");
      checkeq(basicSent(List.of("lob.user", "lob.pass"), "lob.admin"),
          List.of("lob.admin", "root:derived"), "the option replaces the list whole");
      checkeq(basicSent(List.of("lob.user", "lob.pass"), ""),
          List.of("lob.user", "alice:open sesame"), "an empty option is unset");
      checkeq(basicSent("lob.user", List.of("lob.admin", "lob.pass")),
          List.of("lob.admin", "root:open sesame"), "an option list names both");
    });

    testcase("binding: a station secret option that is not a name or a list of names "
        + "fails construction, whatever the rung", () -> {
      String where = "instance \"lob\" feature \"station\" option \"secret\": ";
      Object[][] refused = {
        { 3, "station_secret_name: " + where + "secret name rejected by sekreto: 3" },
        { List.of("lob.user", 7),
          "station_secret_name: " + where + "second secret name rejected by sekreto: 7" },
        { List.of("a.b", "c.d", "e.f"),
          "station_config_invalid: " + where + "secret lists 3 secret names" },
      };
      for (boolean auth : List.of(true, false)) {
        for (Object[] row : refused) {
          Station st = memoryStation(map(), map("lob", map()));
          Map<String, Object> config = basicConfig();
          if (!auth) {
            config.put("options", map("server", map()));
          }
          try {
            st.featureBinding(new Object(), List.of("station"), null, config, map(),
                map("instance", "lob", "secret", row[0]));
            check(false, "the option must be refused: " + row[0]);
          } catch (StationError err) {
            check(err.getMessage().startsWith((String) row[1]),
                "refused as a profile's secret is: " + err.getMessage());
          }
          checkeq(st.plugins().size(), 0, "and nothing is bound");
          st.close();
        }
      }
    });

    testcase("front door: warm asks for the first name a list of secret names writes", () -> {
      Map<String, Object> sdk = map("stripe$a", map(), "stripe$b", map("secret", List.of()));
      Map<String, Object> api = map("stripe", map("secret", List.of("shared.key", "shared.pass")));
      Station first = memoryStation(map("SHARED_KEY", "k", "STRIPE_B_APIKEY", "b"), sdk, api);
      checkeq(first.warm().get("warmed"), List.of("stripe$a", "stripe$b"),
          "the first names warm both");
      first.close();
      Station second = memoryStation(map("SHARED_PASS", "p", "STRIPE_B_SECRET", "s"), sdk, api);
      checkeq(second.warm().get("missed"), List.of("stripe$a", "stripe$b"),
          "the second names warm neither");
      second.close();
    });

    testcase("open: a malformed config fails with every error at once", () -> {
      Map<String, Object> config = map("station", 1, "profiles", map(
          "default", map("sdk", map(
              "a", map("bass", 1), "b", map("tuba", 2), "c", map("oboe", 3)))));
      try {
        new Station(map("config", config));
        check(false, "open() must refuse a malformed config");
      } catch (StationError err) {
        checkeq(err.code, "station_config_invalid", "invalid code");
        String message = err.getMessage();
        check(message.contains("sdk.a: bass") && message.contains("sdk.b: tuba")
            && message.contains("sdk.c: oboe"), "EVERY error at once");
      }
    });

    testcase("open: repoScoped reads the explicit option first", () -> {
      Station inferred = new Station(map("config", map("station", 1)));
      check(inferred.repoScoped, "an in-code config is repo-scoped by construction");
      Station explicit = new Station(
          map("config", map("station", 1), "repoScoped", false));
      check(!explicit.repoScoped,
          "the explicit option is settable for an in-code config");
    });

    // --- focused unit cases: the mechanics the corpus cannot reach ---

    testcase("events: ring overflow drops oldest, counted", () -> {
      EventBuffer buffer = new EventBuffer(2);
      buffer.emit(map("t", 1L, "kind", "station"));
      buffer.emit(map("t", 2L, "kind", "station"));
      buffer.emit(map("t", 3L, "kind", "station"));
      List<Map<String, Object>> events = buffer.events();
      check(2 == events.size(), "ring bounded");
      check(2L == (Long) events.get(0).get("t"), "oldest dropped");
      check(1L == (Long) buffer.status().get("dropped"), "drop counted");
    });

    testcase("events: a throwing tap never fails the emitter", () -> {
      EventBuffer buffer = new EventBuffer();
      List<Object> seen = new ArrayList<>();
      buffer.tap(ev -> { throw new RuntimeException("tap boom"); });
      Runnable off = buffer.tap(seen::add);
      buffer.emit(map("kind", "station"));
      check(1 == seen.size(), "tap saw the event");
      off.run();
      buffer.emit(map("kind", "station"));
      check(1 == seen.size(), "unsubscribed");
    });

    testcase("broker: miss is station_secret_no_value, scrub has no floor", () -> {
      SecretBroker broker = new SecretBroker(List.of(
          map("kind", "memory", "values", map("A_APIKEY", "xy"))));
      check("xy".equals(broker.value("a", "a.apikey")), "resolves");
      // Exact-value scrub, even below sekreto's four-character floor.
      check("k=[redacted];".equals(broker.scrub("k=xy;")), "floor-less scrub");
      try {
        broker.value("b", "b.apikey");
        check(false, "miss should throw");
      } catch (StationError err) {
        check("station_secret_no_value".equals(err.code), "miss code");
      }
    });

    testcase("broker: a memory store's number is its text, and a null falls through", () -> {
      SecretBroker broker = chainBroker(
          map("kind", "memory", "values", map("PAD_APIKEY", 1e-7, "ODD_APIKEY", null)),
          map("kind", "memory", "values", map("PAD_APIKEY", "weaker", "ODD_APIKEY", "odd-key")));
      checkeq(broker.value("pad", "pad.apikey"), "1e-7", "the number");
      checkeq(broker.value("odd", "odd.apikey"), "odd-key", "the null");
      checkeq(broker.scrub("k=1e-7"), "k=[redacted]", "scrubbed as it was sent");
    });

    testcase("broker: an empty chain asks no store", () -> {
      Object none = Profile.resolveProfile(map("station", 1), "default").get("providers");
      checkeq(new SecretBroker(none).value("p", "path"), System.getenv("PATH"), "no chain");
      try {
        chainBroker().value("p", "path");
        check(false, "an empty chain should throw");
      } catch (StationError err) {
        checkeq(err.code, "station_secret_no_value", "an empty one");
      }
    });

    testcase("broker: a store that cannot be read fails the lookup, and an absent one is a miss", () -> {
      Path dir = Files.createTempDirectory("station-unread-");
      List<String> folders = List.of("folder/PAD_APIKEY", "folder/.env", "folder", "locked/deep", "locked");
      for (String at : folders) {
        Files.createDirectories(dir.resolve(at));
      }
      Files.createSymbolicLink(dir.resolve("loop"), dir.resolve("loop"));
      Files.createFile(dir.resolve("plain"));
      File locked = dir.resolve("locked").toFile();
      locked.setExecutable(false, false);
      locked.setReadable(false, false);
      try {
        List<String> unread = new ArrayList<>(List.of("loop", "loop/deep", "folder"));
        if (!Files.exists(dir.resolve("locked/deep"))) { // root enters any folder
          unread.addAll(List.of("locked", "locked/deep"));
        }
        List<String> places = new ArrayList<>(unread);
        places.addAll(List.of("absent/deep", "plain", "plain/deep"));
        for (String at : places) {
          for (Map<String, Object> store : List.of(
              map("kind", "file", "dir", dir.resolve(at).toString()),
              map("kind", "dotenv", "file", dir.resolve(at + "/.env").toString()),
              map("kind", "dotenv", "file", dir.resolve(at).toString()))) {
            SecretBroker broker = chainBroker(store,
                map("kind", "memory", "values", map("PAD_APIKEY", "weaker")));
            String got;
            try {
              got = broker.value("pad", "pad.apikey");
            } catch (StationError err) {
              check(err.getMessage().contains("provider cannot read"), err.getMessage());
              got = err.code;
            }
            checkeq(got, unread.contains(at) ? "station_secret_error" : "weaker", store.toString());
          }
        }
      } finally {
        locked.setExecutable(true, true);
        locked.setReadable(true, true);
        for (String at : folders) {
          Files.delete(dir.resolve(at));
        }
        Files.delete(dir.resolve("loop"));
        Files.delete(dir.resolve("plain"));
        Files.delete(dir);
      }
    });

    testcase("broker: a dotenv store read once answers after its folder is locked", () -> {
      Path dir = Files.createTempDirectory("station-once-").resolve("held");
      Files.createDirectory(dir);
      Files.writeString(dir.resolve(".env"), "PAD_APIKEY=pad-key\nODD_APIKEY=odd-key\n");
      SecretBroker broker = chainBroker(map("kind", "dotenv", "file", dir.resolve(".env").toString()));
      checkeq(broker.value("pad", "pad.apikey"), "pad-key", "read");
      Files.delete(dir.resolve(".env"));
      Files.delete(dir);
      Files.createSymbolicLink(dir, dir);
      checkeq(broker.value("odd", "odd.apikey"), "odd-key", "answered from what was read");
      Files.delete(dir);
      Files.delete(dir.getParent());
    });

    testcase("broker: a memory store reads a map the application fills in after open", () -> {
      Map<String, Object> values = map("PAD_APIKEY", null);
      SecretBroker broker = chainBroker(map("kind", "memory", "values", values));
      values.put("PAD_APIKEY", "filled");
      checkeq(broker.value("pad", "pad.apikey"), "filled", "filled");
    });

    testcase("broker: the resolution cache is keyed by SECRET NAME", () -> {
      SecretBroker broker = new SecretBroker(List.of(
          map("kind", "memory", "values", map("SHARED_APIKEY", "s"))));
      check("s".equals(broker.value("pad$a", "shared.apikey")), "first instance");
      // A second instance sharing one api-level `secret` costs no second
      // round-trip - and a hoisted override still belongs to its own
      // instance.
      broker.hoist("pad$c", "resident");
      check("s".equals(broker.value("pad$b", "shared.apikey")), "cached by name");
      check("resident".equals(broker.value("pad$c", "shared.apikey")),
          "the override is keyed by instance");
    });

    testcase("broker: a held value inside another held value's encoded form", () -> {
      for (List<String> held : List.of(List.of("%", "secret!"), List.of("secret!", "%"))) {
        SecretBroker broker = new SecretBroker(List.of());
        for (int i = 0; i < held.size(); i++) {
          broker.hoist("k" + i, held.get(i));
        }
        checkeq(broker.scrub("token=secret%21"), "token=[redacted]", String.join(" ", held));
      }
    });

    testcase("broker: forms that overlap in the text are redacted as one span", () -> {
      SecretBroker broker = new SecretBroker(List.of());
      broker.hoist("a", "ab!");
      broker.hoist("b", "!c");
      checkeq(broker.scrub("x=ab%21c&y=!c"), "x=[redacted]&y=[redacted]", "one span");
    });

    testcase("broker: sekreto's own redact cannot hide an encoded form", () -> {
      SecretBroker broker = new SecretBroker(List.of(
          map("kind", "memory", "values", map("SCRUB_APIKEY", "abcd"))));
      checkeq(broker.value("scrub", "scrub.apikey"), "abcd", "resolves");
      broker.hoist("other", "abcd!x");
      checkeq(broker.scrub("k=abcd%21x"), "k=[redacted]", "sekreto runs second");
    });

    testcase("open: idempotent ambient, conflicting reopen fails", () -> {
      Station.reset();
      try {
        Station one = Station.open(map("config", (Object) null));
        check(one == Station.open(map("config", (Object) null)), "same instance");
        check(one == Station.current(), "current() is the ambient");
        try {
          Station.open(map("config", (Object) null, "profile", "prod"));
          check(false, "conflicting open must fail");
        } catch (StationError err) {
          check("station_open_conflict".equals(err.code), "conflict code");
        }
        one.close();
        check(null == Station.current(), "close() of the ambient resets it");
      } finally {
        Station.reset();
      }
    });

    testcase("options: activation entry carries the handle", () -> {
      Station st = memoryStation(map(), null);
      Map<String, Object> options = st.options(map("base", "http://x:1"));
      Map<String, Object> entry = Descriptor.asmap(byname(options.get("feature")).get("station"));
      check(Boolean.TRUE.equals(entry.get("active")), "active");
      check(entry.get("station") instanceof Station.Handle && st == Station.from(entry),
          "a handle to this station rides the options");
      check("http://x:1".equals(options.get("base")), "caller opts kept");
      check(null == entry.get("instance"), "no instance name on the bare form");

      // Design 6.1: the name is OPTIONAL AND LEADING, so the existing
      // one-argument call above is unchanged.
      Map<String, Object> named = st.options("pad$eu", map());
      check("pad$eu".equals(Descriptor.getprop(
          Descriptor.getprop(named.get("feature"), "station"), "instance")),
          "the leading name reaches the adapter");
    });

    testcase("binding: registers, hoists what construction took, writes nothing", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "real-key-1"), null);
      Object client = new Object();
      Map<String, Object> options = st.options(map("apikey", "resident-key"));
      Map<String, Object> before = new LinkedHashMap<>(options);
      Map<String, Object> binding = bind(st, client, options);
      check("test-plug".equals(binding.get("plugin")), "instance");
      check("R1".equals(binding.get("rung")), "rung");
      checkeq(binding.get("placeholder"), "[station:test-plug]", "the instance's placeholder");
      checkeq(options, before, "binding writes nothing into the options");
      List<Object> warns = new ArrayList<>();
      for (Map<String, Object> ev : st.events()) {
        Object warn = Descriptor.getprop(ev.get("meta"), "warn");
        if (null != warn && "test-plug".equals(ev.get("plugin"))) {
          warns.add(warn);
        }
      }
      checkeq(warns.size(), 1, "one warning: " + warns);
      check(String.valueOf(warns.get(0)).startsWith("a resident credential [apikey] was hoisted"),
          "the hoist warning");
      check("x [redacted] y".equals(st.redact("x resident-key y")), "hoisted value scrubbed");
      List<Object> sent = new ArrayList<>();
      st.transport("test-plug", "http://localhost:8000/api/todo", map("headers", map()), true,
          null, (url, def) -> {
            sent.add(Descriptor.getprop(def.get("headers"), "authorization"));
            return map("status", 200);
          });
      checkeq(sent, List.of("resident-key"), "the hoisted key, where the SDK placed none");
      // Same client, second arrival: inert.
      check(null == bind(st, client, options), "idempotent per client");
      // A second binding of the SAME INSTANCE: refused.
      try {
        bind(st, new Object(), st.options(map()));
        check(false, "second client must fail");
      } catch (StationError err) {
        check("station_bound_twice".equals(err.code), "bound twice code");
      }
    });

    testcase("binding: policy.allow is station's to enforce, not the SDK's", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "k"), map(
          "test-plug", map("policy", map(
              "allow", map("op", List.of("list", "load"),
                  "method", List.of("GET"))))));
      Map<String, Object> options = st.options(map("allow", map("op", "everything")));
      bind(st, new Object(), options);
      checkeq(Descriptor.getprop(options.get("allow"), "op"), "everything",
          "the SDK's options are its own");

      Allow.OpRef create = new Allow.OpRef("todo", "create", null);
      StationError refused = st.refused("test-plug", create, "c7");
      checkeq(null == refused ? null : refused.code, "station_op_allow", "refused before its request");
      checkeq(refused.getMessage(), "station_op_allow: operation \"todo.create\" denied by the "
          + "allow.op policy of plugin \"test-plug\"", "the message names the operation");
      Map<String, Object> last = st.events().get(st.events().size() - 1);
      checkeq(last.get("kind"), "error", "an error event");
      checkeq(last.get("corr"), "c7", "with the operation's corr");
      check(null == st.refused("test-plug", new Allow.OpRef("todo", "list", null), null),
          "an admitted operation passes");
      check(null == st.refused("test-plug", new Allow.OpRef(null, "direct", null), null),
          "raw access is refused at the transport");
      check(null == st.refused("test-plug", null, null), "no operation, no check");

      int[] sent = {0};
      for (Object[] c : new Object[][] {
          {new Allow.OpRef(null, "direct", null), "GET", "station_op_allow"},
          {new Allow.OpRef("todo", "load", null), "POST", "station_method_allow"},
          {new Allow.OpRef("todo", "load", null), "GET", null}}) {
        String code = null;
        try {
          st.transport("test-plug", "http://localhost:8000/api/todo",
              map("method", c[1], "headers", map()), false, null, false, (Allow.OpRef) c[0],
              (url, def) -> {
                sent[0]++;
                return map("status", 200);
              });
        } catch (StationError err) {
          code = err.code;
        }
        checkeq(code, c[2], c[0] + " " + c[1]);
      }
      checkeq(sent[0], 1, "only the admitted request is sent");
    });

    // An older generated feature calls either shorter transport.
    testcase("binding: an adapter that names no operation is refused where allow.op is set", () -> {
      for (Object[] c : new Object[][] {
          {map("op", List.of("list", "load")), "GET", "station_op_allow"},
          {map("op", List.of("*")), "GET", "station_op_allow"},
          {map("op", List.of("list"), "method", List.of("GET")), "POST", "station_op_allow"},
          {map("method", List.of("GET")), "POST", "station_method_allow"},
          {map("method", List.of("GET")), "GET", null},
          {map(), "GET", null}}) {
        for (boolean streams : new boolean[] {false, true}) {
          Station st = memoryStation(map("TEST_PLUG_APIKEY", "k"), map(
              "test-plug", map("policy", map("allow", c[0]))));
          bind(st, new Object(), st.options(map()));
          int[] sent = {0};
          Station.Transport inner = (url, def) -> {
            sent[0]++;
            return map("status", 200);
          };
          Map<String, Object> def = map("method", c[1], "headers", map());
          StationError refused = null;
          try {
            if (streams) {
              st.transport("test-plug", "http://localhost:8000/api/todo", def, true, "c9", true, inner);
            } else {
              st.transport("test-plug", "http://localhost:8000/api/todo", def, true, "c9", inner);
            }
          } catch (StationError err) {
            refused = err;
          }
          String what = c[0] + " " + c[1] + " " + streams;
          checkeq(null == refused ? null : refused.code, c[2], what);
          checkeq(sent[0], null == c[2] ? 1 : 0, "a refused request is not sent: " + what);
          if ("station_op_allow".equals(c[2])) {
            checkeq(refused.getMessage(), "station_op_allow: every operation denied: the allow.op "
                + "policy of plugin \"test-plug\" cannot be checked, since its SDK was generated "
                + "before station 0.6.0 and names no operation; generate the SDK again",
                "the message says what to do");
            Map<String, Object> last = st.events().get(st.events().size() - 1);
            checkeq(last.get("kind"), "error", "an error event");
            checkeq(last.get("corr"), "c9", "with the operation's corr");
          }
        }
      }
    });

    testcase("transport: copy-on-inject swaps only the sent copy", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "real-key-2"), null);
      Map<String, Object> options = st.options(map());
      bind(st, new Object(), options);

      Map<String, Object> headers = map("authorization", "[station:test-plug]");
      Map<String, Object> fetchdef = map("method", "GET", "headers", headers);
      List<Object> sent = new ArrayList<>();
      Object res = st.transport("test-plug", "http://localhost:8000/api/todo",
          fetchdef, true, "c1", (url, def) -> {
            sent.add(Descriptor.getprop(def.get("headers"), "authorization"));
            return map("status", 200, "headers", map("content-length", "12"));
          });
      check("real-key-2".equals(sent.get(0)), "real value on the wire");
      check("[station:test-plug]".equals(headers.get("authorization")),
          "caller's fetchdef keeps the placeholder");
      check(res instanceof Map, "response returned");

      List<Map<String, Object>> events = st.events();
      Map<String, Object> http = null;
      for (Map<String, Object> ev : events) {
        if ("http".equals(ev.get("kind"))) {
          http = ev;
        }
      }
      check(null != http, "http event emitted");
      check("c1".equals(http.get("corr")), "correlated");
      check("test-plug".equals(http.get("api")), "every kind carries api too");
      Map<String, Object> hm = Descriptor.asmap(http.get("http"));
      check(Integer.valueOf(200).equals(hm.get("status")), "wire status");
      check(Long.valueOf(12L).equals(hm.get("bytes")), "bytes from content-length");
    });

    // A credential an `in: query` security scheme places in the URL.
    String queryurl = "http://localhost:8000/api/todo?fields=id%2Ctitle&token="
        + "%5Bstation%3Atest-plug%5D";
    String wireurl = "http://localhost:8000/api/todo?fields=id%2Ctitle&token="
        + "tok%21en%201";

    testcase("transport: a query-placed credential reaches the wire, and nothing else", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "tok!en 1"), null);
      bind(st, new Object(), st.options(map()));

      Map<String, Object> fetchdef = map("url", queryurl, "method", "GET",
          "headers", map());
      List<Object> sent = new ArrayList<>();
      st.transport("test-plug", queryurl, fetchdef, true, "c1", (url, def) -> {
        sent.add(url);
        sent.add(def.get("url"));
        return map("status", 200);
      });
      checkeq(sent.get(0), wireurl, "the encoded value reaches the inner transport");
      checkeq(sent.get(1), wireurl, "and the sent copy's url");
      checkeq(fetchdef.get("url"), queryurl, "the SDK's fetchdef keeps the placeholder");
      String events = Json.stringify(st.events());
      check(!events.contains("tok%21en%201"), "no encoded value in events");
      check(!events.contains("tok!en 1"), "no value in events");
    });

    testcase("transport: a transport error quoting the URL is scrubbed", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "tok!en 1"), null);
      bind(st, new Object(), st.options(map()));

      RuntimeException caught = null;
      try {
        st.transport("test-plug", queryurl, map("headers", map()), true, null,
            (url, def) -> {
              throw new IllegalStateException("failed: GET " + url);
            });
      } catch (RuntimeException err) {
        caught = err;
      }
      check(null != caught, "the transport error surfaces");
      check(!caught.getMessage().contains("tok%21en%201"), caught.getMessage());
      check(caught.getMessage().contains("[redacted]"), caught.getMessage());
      check(!Json.stringify(st.events()).contains("tok%21en%201"),
          "no encoded value in events");
    });

    testcase("transport: an error quoting only the fetchdef url is scrubbed", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "tok!en 1"), null);
      bind(st, new Object(), st.options(map()));

      RuntimeException caught = null;
      try {
        st.transport("test-plug", "http://localhost:8000/api/todo",
            map("url", queryurl, "headers", map()), true, null, (url, def) -> {
              throw new IllegalStateException("failed: GET " + def.get("url"));
            });
      } catch (RuntimeException err) {
        caught = err;
      }
      check(null != caught, "the transport error surfaces");
      check(!caught.getMessage().contains("tok%21en%201"), caught.getMessage());
      check(caught.getMessage().contains("[redacted]"), caught.getMessage());
    });

    testcase("transport: a transport error's cause chain is scrubbed", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "tok!en 1"), null);
      bind(st, new Object(), st.options(map()));

      RuntimeException caught = null;
      try {
        st.transport("test-plug", queryurl, map("headers", map()), true, null,
            (url, def) -> {
              throw new IllegalStateException("fetch failed",
                  new IllegalArgumentException("bad url: " + url));
            });
      } catch (RuntimeException err) {
        caught = err;
      }
      check(null != caught, "the transport error surfaces");
      checkeq(caught.getMessage(), "fetch failed", "the message reads as it did");
      check(null == caught.getCause(), "a cause quoting the URL is dropped");
      java.io.StringWriter shown = new java.io.StringWriter();
      caught.printStackTrace(new java.io.PrintWriter(shown));
      check(!shown.toString().contains("tok%21en%201"), shown.toString());
    });

    testcase("transport: no injection into mock transports", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "real-key-3"), null);
      bind(st, new Object(), st.options(map()));
      List<Object> sent = new ArrayList<>();
      st.transport("test-plug", "http://localhost:8000/api/todo",
          map("headers", map("authorization", "[station:test-plug]")),
          false, null, (url, def) -> {
            sent.add(Descriptor.getprop(def.get("headers"), "authorization"));
            return map("status", 200);
          });
      check("[station:test-plug]".equals(sent.get(0)),
          "placeholder rides through untouched in mock mode");
    });

    testcase("transport: an http event keeps no userinfo of a URL reported whole", () -> {
      Station st = memoryStation(map(), null);
      bind(st, new Object(), st.options(map()));
      for (String url : new String[] { "https://u:s3cret@h x/y", "https://u:p@h:99999/x",
          "https://u:p@ss@h/x" }) {
        st.transport("test-plug", url, map("method", "GET"), false, null,
            (u, def) -> map("status", 200));
      }
      for (Map<String, Object> ev : st.events()) {
        if ("http".equals(ev.get("kind"))) {
          String shown = String.valueOf(ev.get("http"));
          check(!shown.contains("s3cret") && !shown.contains("@"), shown);
        }
      }
    });

    testcase("transport: a missing secret fails the op with the code", () -> {
      Station st = memoryStation(map(), null);
      bind(st, new Object(), st.options(map()));
      try {
        st.transport("test-plug", "http://localhost:8000/api/todo",
            map("headers", map()), true, null, (url, def) -> map("status", 200));
        check(false, "missing secret must throw");
      } catch (StationError err) {
        check("station_secret_no_value".equals(err.code), "miss code");
      }
      boolean recorded = false;
      for (Map<String, Object> ev : st.events()) {
        recorded = recorded || ("error".equals(ev.get("kind"))
            && "station_secret_no_value".equals(Descriptor.getprop(ev.get("err"), "code")));
      }
      check(recorded, "error event recorded");
    });

    testcase("transport: hosts policy denies off-list egress, live only", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "k"), map(
          "test-plug", map("policy", map("hosts", List.of("api.good.example")))));
      bind(st, new Object(), st.options(map()));
      try {
        st.transport("test-plug", "http://evil.example/x",
            map("headers", map()), true, null, (url, def) -> map("status", 200));
        check(false, "off-list host must be denied");
      } catch (StationError err) {
        check("station_host_allow".equals(err.code), "host code");
      }
      // A mock-transport call is not egress; the policy does not fire.
      Object res = st.transport("test-plug", "http://evil.example/x",
          map("headers", map()), false, null, (url, def) -> map("status", 200));
      check(res instanceof Map, "mock path unaffected");
    });

    testcase("transport: policy mode block refuses with its own code", () -> {
      for (Map<String, Object> policy : List.of(map("mode", "block"),
          map("mode", "block", "hosts", List.of("api.good.example")))) {
        Station st = memoryStation(map("TEST_PLUG_APIKEY", "k"), map(
            "test-plug", map("policy", policy)));
        bind(st, new Object(), st.options(map()));
        boolean[] called = {false};
        String code = null;
        String message = "";
        try {
          st.transport("test-plug", "http://api.good.example/x", map("headers", map()), true,
              null, (url, def) -> {
                called[0] = true;
                return map("status", 200);
              });
        } catch (StationError err) {
          code = err.code;
          message = err.getMessage();
        }
        check(!called[0], "the transport is not called");
        checkeq(code, "station_blocked", "code");
        check(message.contains("mode \"block\""), message);
        List<Object> codes = new ArrayList<>();
        for (Map<String, Object> ev : st.events()) {
          if ("error".equals(ev.get("kind"))) {
            codes.add(Descriptor.getprop(ev.get("err"), "code"));
          }
        }
        checkeq(codes, List.of("station_blocked"), "error events");
      }
    });

    testcase("transport: policy modes that need a proxy fail station_no_proxy", () -> {
      for (String mode : List.of("record", "replay", "mock")) {
        Station st = memoryStation(map("TEST_PLUG_APIKEY", "k"), map(
            "test-plug", map("policy", map("mode", mode))));
        bind(st, new Object(), st.options(map()));
        String code = null;
        try {
          st.transport("test-plug", "http://api.good.example/x", map("headers", map()), true,
              null, (url, def) -> map("status", 200));
        } catch (StationError err) {
          code = err.code;
        }
        checkeq(code, "station_no_proxy", mode);
      }
    });

    testcase("transport: policy mode live or absent passes, and only live is gated", () -> {
      Object[][] cases = {
        {map("mode", "live"), true}, {map("hosts", List.of("api.good.example")), true},
        {map("mode", "block"), false},
      };
      for (Object[] c : cases) {
        Station st = memoryStation(map("TEST_PLUG_APIKEY", "k"), map(
            "test-plug", map("policy", c[0])));
        bind(st, new Object(), st.options(map()));
        Object res = st.transport("test-plug", "http://api.good.example/x",
            map("headers", map()), (Boolean) c[1], null, (url, def) -> map("status", 200));
        check(res instanceof Map, c[0] + " passes");
      }
    });

    // An IPv6 host keeps its brackets, and neither a port nor the userinfo,
    // a raw `@` in its password among it, reaches the host.
    testcase("transport: the hosts policy compares the hostname URL.hostname reads", () -> {
      Object[][] cases = {
        {"[::1]", "http://[::1]:8080/x", true},
        {"[::1]", "http://[::2]:8080/x", false},
        {"api.test", "https://api.test:443/x", true},
        {"api.test", "https://evil.test:443/x", false},
        {"api.test", "https://u:p@ss@api.test/x", true},
        {"api.test", "https://api.test:x@evil.test/x", false},
        {"api.test", "https://API.TEST/x", true},
        {"api.test", "https://EVIL.TEST/x", false},
      };
      for (Object[] c : cases) {
        Station st = memoryStation(map("TEST_PLUG_APIKEY", "k"), map(
            "test-plug", map("policy", map("hosts", List.of(c[0])))));
        bind(st, new Object(), st.options(map()));
        String code = null;
        try {
          st.transport("test-plug", (String) c[1], map("headers", map()), true, null,
              (url, def) -> map("status", 200));
        } catch (StationError err) {
          code = err.code;
        }
        checkeq(code, (Boolean) c[2] ? null : "station_host_allow", c[0] + " against " + c[1]);
      }
    });

    testcase("transport: manual redirects ride the sent copy under a hosts policy", () -> {
      Station st = memoryStation(map("TEST_PLUG_APIKEY", "k"), map(
          "test-plug", map("policy", map("hosts", List.of("api.good.example")))));
      bind(st, new Object(), st.options(map()));
      Map<String, Object> fetchdef = map("headers", map());
      List<Object> sent = new ArrayList<>();
      st.transport("test-plug", "http://api.good.example/x",
          fetchdef, true, null, (url, def) -> {
            sent.add(def.get("redirect"));
            return map("status", 200);
          });
      check("manual".equals(sent.get(0)), "redirect: manual on the sent copy");
      check(null == fetchdef.get("redirect"), "caller's fetchdef untouched");
    });

    testcase("transport: require-proxy fails closed on the operation path", () -> {
      Station st = new Station(map("config", (Object) null, "proxy", "require"));
      try {
        st.transport("any", "http://localhost:1/x", map(), true, null,
            (url, def) -> map("status", 200));
        check(false, "require must fail traffic");
      } catch (StationError err) {
        check("station_no_proxy".equals(err.code), "no proxy code");
      }
    });

    testcase("loadConfig: an unpaired surrogate escape is refused", () -> {
      File dir = Files.createTempDirectory("station-config-").toFile();
      File file = new File(dir, "station.json");
      try {
        Files.write(file.toPath(),
            "{ \"station\": 1, \"profiles\": { \"x\\ud800\": {} } }"
                .getBytes(StandardCharsets.UTF_8));
        try {
          Profile.loadConfig(dir.getPath());
          check(false, "an unpaired surrogate escape must be refused");
        } catch (StationError err) {
          checkeq(err.code, "station_config_invalid", "code");
          checkeq(err.getMessage(), "station_config_invalid: station.json at "
              + file.getPath() + " has an unpaired surrogate escape in \"x\\ud800\"",
              "message");
        }
      } finally {
        file.delete();
        dir.delete();
      }
    });

    testcase("parseConfig: a text sekreto's reader would accept is refused unless it is JSON", () -> {
      for (String bad : List.of(
          "{\"station\": 1,", "{\"station\": 1}}", "{ not json", "[1,2", "[1,]",
          "{\"a\": 01}", "{\"a\": 1.}", "{\"a\": .5}", "{\"a\": \"\\q\"}",
          "{\"a\": \"\\u12g4\"}", "{\"a\": \"\u0001\"}", "{\"a\" 1}", "{a: 1}",
          "{\"a\": tru}", "", "  ", "\ufeff{}", "[".repeat(600) + "]".repeat(600))) {
        try {
          Profile.parseConfig(bad, null);
          check(false, "refused: " + bad);
        } catch (StationError err) {
          checkeq(err.code, "station_config_invalid", "code for " + bad);
          check(err.getMessage().startsWith(
              "station_config_invalid: station.json is not valid JSON: "), err.getMessage());
        }
      }
      Map<String, Object> good = Profile.parseConfig("{\"station\": 1, \"profiles\": {"
          + "\"default\": {\"n\": [-0.5E-3, 1e5, 0, true, false, null, {}, []],"
          + " \"s\": \"\\u00e9\\n\\\"\\/\"}}}", null);
      checkeq(Descriptor.getprop(Descriptor.getprop(Descriptor.getprop(good, "profiles"),
          "default"), "s"), "\u00e9\n\"/", "valid JSON still decodes as before");
    });

    testcase("open: a station.json holds an object, or null for no config", () -> {
      File dir = Files.createTempDirectory("station-config-").toFile();
      File file = new File(dir, "station.json");
      String invalid = "station_config_invalid: Expected field station to be exactly "
          + "equal to 1, but found no value.; Expected map, but found ";
      Map<String, String> texts = new LinkedHashMap<>();
      texts.put("null", null);
      texts.put(" \r\n{ }\t", null);
      texts.put("[]", "list: [].");
      texts.put(" [1]", "list: [1].");
      texts.put("1", "integer: 1.");
      texts.put("\"{\"", "string: {.");
      texts.put("true", "boolean: true.");
      try {
        for (Map.Entry<String, String> entry : texts.entrySet()) {
          Files.writeString(file.toPath(), entry.getKey());
          String said = null;
          try {
            new Station(map("folder", dir.getPath(), "proxy", "off"));
          } catch (StationError err) {
            said = err.getMessage();
          }
          checkeq(said, null == entry.getValue() ? null : invalid + entry.getValue(),
              entry.getKey());
        }
      } finally {
        file.delete();
        dir.delete();
      }
    });

    // The corpus is JSON text, so it cannot carry these bytes.
    testcase("loadConfig: station.json is read as UTF-8, and refused when it is not", () -> {
      File dir = Files.createTempDirectory("station-config-").toFile();
      File file = new File(dir, "station.json");
      java.util.function.Function<byte[], byte[]> doc = note -> {
        byte[] head = ("{ \"station\": 1, \"profiles\": { \"default\": { \"sdk\": "
            + "{ \"joplin\": { \"options\": { \"note\": \"").getBytes(StandardCharsets.UTF_8);
        byte[] tail = "\" } } } } } }".getBytes(StandardCharsets.UTF_8);
        byte[] out = new byte[head.length + note.length + tail.length];
        System.arraycopy(head, 0, out, 0, head.length);
        System.arraycopy(note, 0, out, head.length, note.length);
        System.arraycopy(tail, 0, out, head.length + note.length, tail.length);
        return out;
      };
      try {
        Files.write(file.toPath(), doc.apply("\u00e9\ud83d\ude00".getBytes(StandardCharsets.UTF_8)));
        Object note = Descriptor.getprop(Descriptor.getprop(Descriptor.getprop(Descriptor.getprop(
            Descriptor.getprop(Profile.loadConfig(dir.getPath()), "profiles"), "default"), "sdk"),
            "joplin"), "options");
        checkeq(Descriptor.getprop(note, "note"), "\u00e9\ud83d\ude00", "raw UTF-8 reads as its characters");

        String[] shapes = {"stray", "overlong", "surrogate", "outofrange", "truncated"};
        int[][] notUtf8 = {
          {0xe9}, {0xc0, 0xaf}, {0xed, 0xa0, 0x80}, {0xf4, 0x90, 0x80, 0x80}, {0xf0, 0x9f, 0x98},
        };
        for (int i = 0; i < shapes.length; i++) {
          byte[] bytes = new byte[notUtf8[i].length];
          for (int j = 0; j < bytes.length; j++) {
            bytes[j] = (byte) notUtf8[i][j];
          }
          Files.write(file.toPath(), doc.apply(bytes));
          try {
            Profile.loadConfig(dir.getPath());
            check(false, shapes[i] + " must be refused");
          } catch (StationError err) {
            checkeq(err.getMessage(), "station_config_invalid: station.json at " + file.getPath()
                + " is not UTF-8", shapes[i]);
          }
        }

        byte[] ok = doc.apply("ok".getBytes(StandardCharsets.UTF_8));
        byte[] bom = new byte[ok.length + 3];
        bom[0] = (byte) 0xef;
        bom[1] = (byte) 0xbb;
        bom[2] = (byte) 0xbf;
        System.arraycopy(ok, 0, bom, 3, ok.length);
        Files.write(file.toPath(), bom);
        try {
          Profile.loadConfig(dir.getPath());
          check(false, "a byte order mark must be refused");
        } catch (StationError err) {
          check(err.getMessage().contains(" is not valid JSON: "), err.getMessage());
        }
      } finally {
        file.delete();
        dir.delete();
      }
    });

    testcase("open: `package` is warned about once per api, never honoured", () -> {
      Station st = memoryStation(map(),
          map("pad", map(), "pad$eu", map()),
          map("pad", map("package", "@acme-sdk/pad-sdk")));
      int warns = 0;
      for (Map<String, Object> ev : st.events()) {
        if (String.valueOf(Descriptor.getprop(ev.get("meta"), "warn"))
            .contains("`package` is not honoured")) {
          warns++;
        }
      }
      checkeq(warns, 1, "one event per api, at open, once (5.4 item 2)");
      check(null == st.loaderPackage("pad", map("package", "x")),
          "loaderPackage is always null here");
      st.load();
    });

    // --- the three pieces station takes from voxgig/plugin ---

    testcase("plugin: a name outside the ref grammar orders like any other", () -> {
      checkeq(Feature.featureNames(Feature.resolveorder(map(
          "two words", map("order", map("after", "Cache!")),
          "Cache!", map(),
          "retry", map("order", map("before", "two words"))))),
          List.of("Cache!", "retry", "two words"), "names that are no ref");

      // A constraint names a feature, and plugin would match a ref's name
      // part too.
      checkeq(Feature.featureNames(Feature.resolveorder(map(
          "cache$eu", map(),
          "log", map("order", map("before", "cache")),
          "cache", map()))),
          List.of("cache$eu", "log", "cache"), "a constraint keeps to the feature it names");

      try {
        Feature.resolveorder(map(
            "x y", map("order", map("after", "z!")),
            "z!", map("order", map("after", "x y"))));
        check(false, "a cycle must be refused");
      } catch (StationError err) {
        checkeq(err.getMessage(), "station_feature_order: feature ordering "
            + "constraints form a cycle among [x y, z!]", "in station's terms");
      }
    });

    testcase("plugin: a band orders by its value and keeps it", () -> {
      List<String> rows = new ArrayList<>();
      for (Feature.Ordered row : Feature.resolveorder(map(
          "far", map("order", map("band", 1e12)),
          "test", map(),
          "station", map(),
          "retry", map("order", map("band", 0.5)),
          "cache", map("order", map("band", -3L)),
          "log", map(),
          "flat", map("order", map("band", 0.0)),
          "minus", map("order", map("band", -0.0)),
          "trace", map()))) {
        rows.add(row.name + " " + row.band);
      }
      checkeq(rows, List.of("cache -3.0", "log 0.0", "flat 0.0", "minus -0.0",
          "trace 0.0", "retry 0.5", "station 100.0", "test 200.0", "far 1.0E12"),
          "bands that are no integer, and two zeros that are one band");
    });

    testcase("plugin: a code-supplied block hands the SDK its values as given", () -> {
      Factory.resetFactories();
      try {
        Station.provide("pad", padfactory());
        Greeter agent = new Greeter("live");
        List<Object> calls = new ArrayList<>();
        Runnable count = () -> calls.add(1);
        Station st = new Station(map("profile", "live", "config", map(
            "station", 1, "profiles", map(
                "default", map(
                    "secrets", map("providers", List.of(
                        map("kind", "memory", "values", map("PAD_APIKEY", "k")))),
                    "api", map("pad", map("options", map("agent", new Greeter("base"))))),
                "live", map("sdk", map("pad", map("options", map(
                    "agent", agent,
                    "count", count,
                    "nested", map("agent", agent)))))))));
        Map<String, Object> options = ((PadSDK) st.sdk("pad")).options;
        check(agent == options.get("agent"), "the object itself");
        check(agent == Descriptor.getprop(options.get("nested"), "agent"),
            "the nested object itself");
        ((Runnable) options.get("count")).run();
        checkeq(calls, List.of(1), "the function itself");
        checkeq(((Greeter) options.get("agent")).hello(), "hi live", "with its methods");
        st.close();
      } finally {
        Factory.resetFactories();
      }
    });

    testcase("plugin: a profile resolved without validation refuses a key no ref can be", () -> {
      for (String[] one : new String[][] { { "sdk", "bad key" }, { "api", "a b" } }) {
        try {
          Profile.resolveProfile(map("station", 1, "profiles", map(
              "default", map(one[0], map(one[1], map())))), "default");
          check(false, "a key that is no ref must be refused: " + one[1]);
        } catch (StationError err) {
          check(err.getMessage().startsWith("station_instance_api: profile \"default\" "
              + one[0] + " \"" + one[1] + "\""), err.getMessage());
        }
      }
    });

    testcase("plugin: every map-valued block key replaces, and only those", () -> {
      Object profile = Descriptor.getprop(
          Descriptor.getprop(Shape.configShape(), "profiles"), "`$CHILD`");
      Map<String, Object> block = Descriptor.asmap(Descriptor.getprop(
          Descriptor.getprop(profile, "sdk"), "`$CHILD`"));
      TreeSet<String> maps = new TreeSet<>();
      for (Map.Entry<String, Object> e : block.entrySet()) {
        if (mapish(e.getValue())) {
          maps.add(e.getKey());
        }
      }
      // Plugin merges a map deeply unless the shape says otherwise, so a
      // map-valued key missing here would widen an overlay silently.
      checkeq(new TreeSet<>(Profile.BLOCK_SHAPE.keySet()), maps, "the block shape's keys");
      for (String key : maps) {
        checkeq(Profile.BLOCK_SHAPE.get(key), Map.of("$MERGE", "replace"), key);
      }
    });

    testcase("canonical: a surrogate with no partner is escaped, a pair is kept", () -> {
      checkeq(Descriptor.canonicalSerialize("a\ud800b\udc00\ud83d\ude00"),
          "\"a\\ud800b\\udc00\ud83d\ude00\"", "text");
      // Node sorts such a surrogate as U+FFFD, so the two here are equal
      // and keep their order.
      checkeq(Descriptor.canonicalSerialize(map("\ud83d\ude00", 1, "\uffff", 2,
              "\udfff", 3, "\ud800", 4, "\ue000", 5)),
          "{\"\ue000\":5,\"\\udfff\":3,\"\\ud800\":4,\"\uffff\":2,\"\ud83d\ude00\":1}",
          "names");
    });

    // Each text is node's JSON.stringify of the number.
    testcase("canonical: a number is written as the canonical writes it", () -> {
      Object[][] cases = {
        {9223372036854775807.0, "9223372036854776000"},
        {-9223372036854775808.0, "-9223372036854776000"},
        {9007199254740991.0, "9007199254740991"},
        {4611686018427387904.0, "4611686018427388000"},
        {18446744073709551615.0, "18446744073709552000"},
        {1e19, "10000000000000000000"},
        {1e20, "100000000000000000000"},
        {1e21, "1e+21"},
        {9.5e21, "9.5e+21"},
        {1.5e300, "1.5e+300"},
        {Double.MAX_VALUE, "1.7976931348623157e+308"},
        {Double.MIN_VALUE, "5e-324"},
        {0x1p-44, "5.684341886080802e-14"},
        {0x1p-25, "2.9802322387695312e-8"},
        {82575135323620.125, "82575135323620.12"},

        {1e-7, "1e-7"},
        {-2.5e-10, "-2.5e-10"},
        {0.000001, "0.000001"},
        {0.1 + 0.2, "0.30000000000000004"},
        {123456.789, "123456.789"},
        {-123.456, "-123.456"},
        {1.5, "1.5"},
        {100.0, "100"},
        {0.0, "0"},
        {-0.0, "0"},
        {Double.POSITIVE_INFINITY, "null"},
        {Double.NEGATIVE_INFINITY, "null"},
        {Double.NaN, "null"},
        {Long.MAX_VALUE, "9223372036854776000"},
        {Long.MIN_VALUE, "-9223372036854776000"},
        {9007199254740993L, "9007199254740992"},
        {new java.math.BigInteger("18446744073709551615"), "18446744073709552000"},
        {java.math.BigInteger.TEN.pow(400), "null"},
        {new java.math.BigDecimal("0.1"), "0.1"},
        {new java.math.BigDecimal("1e400"), "null"},
        {0.1f, "0.10000000149011612"},
        {100, "100"},
        {(short) -7, "-7"},
      };
      for (Object[] one : cases) {
        checkeq(Descriptor.canonicalSerialize(one[0]), one[1], one[1] + " (" + one[0] + ")");
      }

      Map<String, Object> doc = Profile.parseConfig("{ \"least\": 5e-324, "
          + "\"limit\": 9223372036854775807, \"over\": 1e400, "
          + "\"past\": 18446744073709551615, \"huge\": 99999999999999999999999 }", null);
      checkeq(Descriptor.canonicalSerialize(doc), "{\"huge\":1e+23,\"least\":5e-324,"
          + "\"limit\":9223372036854776000,\"over\":null,\"past\":18446744073709552000}",
          "a parsed document");

      // The link writes JSON.stringify's text, in the order it was given.
      Map<String, Object> event = new LinkedHashMap<>();
      event.put("t", 1e21);
      event.put("none", Double.NaN);
      event.put("big", Long.MAX_VALUE);
      event.put("list", List.of(1e-6, Double.NEGATIVE_INFINITY));
      checkeq(Attach.json(event),
          "{\"t\":1e+21,\"none\":null,\"big\":9223372036854776000,\"list\":[0.000001,null]}",
          "the link's text");

      Map<String, Object> server = new LinkedHashMap<>();
      server.put("port", Long.MAX_VALUE);
      Map<String, Object> descriptor = Descriptor.normalizeDescriptor(map(
          "main", map("name", "Pad", "slug", "pad", "version", 100.0, "target", 1e21),
          "options", map("server", server)), null).descriptor;
      checkeq(List.of(descriptor.get("version"), descriptor.get("target"),
          ((Map<String, Object>) ((List<Object>) descriptor.get("server")).get(0)).get("value")),
          List.of("100", "1e+21", "9223372036854776000"), "a descriptor's numbers as String text");
    });

    System.out.println("\n" + passcount + " passed, " + failcount + " failed");
    System.exit(0 == failcount ? 0 : 1);
  }

  /** A value no JSON document holds, with a method a copy would lose. */
  public static final class Greeter {
    private final String name;

    Greeter(String name) {
      this.name = name;
    }

    String hello() {
      return "hi " + name;
    }
  }

  // Whether a shape node admits a map: `$MAP`, a nested spec, or a `$NOF`
  // with such an alternative.
  static boolean mapish(Object node) {
    if (node instanceof String) {
      return "`$MAP`".equals(node);
    }
    if (node instanceof Map) {
      return true;
    }
    if (!(node instanceof List)) {
      return false;
    }
    List<Object> alts = (List<Object>) node;
    if (3 > alts.size() || !"`$NOF`".equals(alts.get(0))) {
      return false;
    }
    for (Object alt : alts.subList(2, alts.size())) {
      if (mapish(alt)) {
        return true;
      }
    }
    return false;
  }

  static void openpaths(Object node, String path, List<String> out) {
    if (node instanceof Map) {
      for (Map.Entry<String, Object> e : ((Map<String, Object>) node).entrySet()) {
        if ("`$OPEN`".equals(e.getKey())) {
          out.add(path);
        }
        openpaths(e.getValue(), path.isEmpty() ? e.getKey() : path + "." + e.getKey(), out);
      }
      return;
    }
    if (node instanceof List) {
      List<Object> list = (List<Object>) node;
      for (int index = 0; index < list.size(); index++) {
        openpaths(list.get(index),
            path.isEmpty() ? String.valueOf(index) : path + "." + index, out);
      }
    }
  }
}
