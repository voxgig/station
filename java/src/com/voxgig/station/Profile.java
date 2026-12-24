// station.json loading and profile resolution (station design 3.5): one
// total order, identical in every library, pinned by the `profile` corpus
// section. The overlay deep-merges per plugin, EXCEPT secrets.providers,
// which replaces wholesale - chain order decides which store wins, so a
// positional merge would be actively dangerous (design 5.2, 11).
//
// A port of typescript/src/profile.ts, which is canonical.

package com.voxgig.station;

import com.voxgig.sekreto.Json;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeSet;
import java.util.function.Supplier;

import voxgig.plugin.Plugin;
import voxgig.plugin.PluginException;

@SuppressWarnings({"unchecked"})
public final class Profile {

  private Profile() {}

  /**
   * station.json lookup: cwd upward to the repo root, then
   * ~/.voxgig/station.json (design 3.5). A repo root is where .git lives;
   * with no repo the walk stops at the filesystem root.
   */
  public static String findConfigFile(String from) {
    Path dir = Paths.get(null == from || from.isEmpty()
        ? System.getProperty("user.dir") : from).toAbsolutePath().normalize();

    while (true) {
      Path candidate = dir.resolve("station.json");
      if (Files.exists(candidate)) {
        return candidate.toString();
      }
      boolean atRepoRoot = Files.exists(dir.resolve(".git"));
      Path parent = dir.getParent();
      if (atRepoRoot || null == parent || parent.equals(dir)) {
        break;
      }
      dir = parent;
    }

    Path home = Paths.get(System.getProperty("user.home"), ".voxgig", "station.json");
    return Files.exists(home) ? home.toString() : null;
  }

  /** The parsed station.json, or null when none is found. */
  public static Map<String, Object> loadConfig(String from) {
    String file = findConfigFile(from);
    if (null == file) {
      return null;
    }
    byte[] bytes;
    try {
      bytes = Files.readAllBytes(Paths.get(file));
    } catch (IOException err) {
      throw new RuntimeException("station: cannot read " + file + ": " + err.getMessage(), err);
    }
    // RFC 8259 8.1: the text is UTF-8. A byte order mark stays in the text,
    // where the JSON check refuses it.
    String text;
    try {
      text = StandardCharsets.UTF_8.newDecoder()
          .onMalformedInput(CodingErrorAction.REPORT)
          .onUnmappableCharacter(CodingErrorAction.REPORT)
          .decode(ByteBuffer.wrap(bytes)).toString();
    } catch (CharacterCodingException err) {
      throw new StationError("station_config_invalid", "station.json at " + file + " is not UTF-8");
    }
    return parseConfig(text, file);
  }

  /**
   * Decodes station.json text; a non-null file names it in a refusal. A
   * file that is not JSON is a CONFIG ERROR, not a raw parse error escaping
   * open(). Decoders disagree about an unpaired surrogate escape, which
   * I-JSON forbids, so the text is scanned before it is decoded.
   */
  public static Map<String, Object> parseConfig(String text, String file) {
    String where = "station.json" + (null == file ? "" : " at " + file);
    String literal = unpairedSurrogate(text);
    if (null != literal) {
      throw new StationError("station_config_invalid",
          where + " has an unpaired surrogate escape in " + literal);
    }
    Object parsed;
    try {
      StrictJson.check(text);
      parsed = Json.parse(text);
    } catch (RuntimeException err) {
      throw new StationError("station_config_invalid",
          where + " is not valid JSON: " + err.getMessage());
    }
    if (null != parsed && !(parsed instanceof Map)) {
      Shape.validateConfig(parsed);
    }
    return Descriptor.asmap(parsed);
  }

  // The first closed string literal, quotes included, holding a \\u escape
  // for a surrogate that is not half of an escaped pair.
  static String unpairedSurrogate(String text) {
    int start = -1;
    boolean unpaired = false;
    for (int i = 0; i < text.length(); i++) {
      char c = text.charAt(i);
      if (-1 == start) {
        if ('"' == c) {
          start = i;
          unpaired = false;
        }
      } else if ('"' == c) {
        if (unpaired) {
          return text.substring(start, i + 1);
        }
        start = -1;
      } else if ('\\' == c) {
        int unit = escapedUnit(text, i);
        if (isHighSurrogate(unit) && isLowSurrogate(escapedUnit(text, i + 6))) {
          i += 11;
        } else if (isHighSurrogate(unit) || isLowSurrogate(unit)) {
          unpaired = true;
          i += 5;
        } else {
          i++;
        }
      }
    }
    return null;
  }

  private static int escapedUnit(String text, int at) {
    if (at + 6 > text.length() || '\\' != text.charAt(at) || 'u' != text.charAt(at + 1)) {
      return -1;
    }
    int unit = 0;
    for (int k = at + 2; k < at + 6; k++) {
      int digit = hexDigit(text.charAt(k));
      if (-1 == digit) {
        return -1;
      }
      unit = unit * 16 + digit;
    }
    return unit;
  }

  // Character.digit would also take a non-ASCII digit.
  private static int hexDigit(char c) {
    if ('0' <= c && c <= '9') {
      return c - '0';
    }
    if ('a' <= c && c <= 'f') {
      return c - 'a' + 10;
    }
    if ('A' <= c && c <= 'F') {
      return c - 'A' + 10;
    }
    return -1;
  }

  private static boolean isHighSurrogate(int unit) {
    return 0xD800 <= unit && unit <= 0xDBFF;
  }

  private static boolean isLowSurrogate(int unit) {
    return 0xDC00 <= unit && unit <= 0xDFFF;
  }

  /**
   * Which side of the repo review boundary the discovered station.json came
   * from (design 6.3): 'none' when no file was found, 'user' when the file
   * found is ~/.voxgig/station.json, else 'repo'.
   *
   * <p>`package` and `export` are honoured only from REPO-SCOPED config,
   * because a user-level file is outside the repo's review boundary and a
   * `package` key arriving from it names code to import. Everything else in
   * a user-level config still applies - this narrows one key rather than
   * distrusting the file.
   */
  public static String configScope(String from) {
    String file = findConfigFile(from);
    if (null == file) {
      return "none";
    }
    Path home = Paths.get(System.getProperty("user.home"), ".voxgig", "station.json");
    return home.toString().equals(file) ? "user" : "repo";
  }

  /**
   * Profile selection: the open() option, else VOXGIG_STATION_PROFILE,
   * else 'default' (design 3.5 - open() opts win over env vars, which win
   * over station.json).
   */
  public static String selectProfile(String optProfile) {
    if (null != optProfile && !optProfile.isEmpty()) {
      return optProfile;
    }
    String env = System.getenv("VOXGIG_STATION_PROFILE");
    if (null != env && !env.isEmpty()) {
      return env;
    }
    return "default";
  }

  /**
   * Merge the base profile ('default') with the selected overlay:
   * deep-merge per plugin, EXCEPT secrets.providers which replaces
   * wholesale. Returns { name, providers, plugin }; a configured secret
   * name sekreto would reject fails here (station_secret_name), at
   * profile load rather than first request (design 14).
   */
  /** The api half of a ref is the substring before the first `$`, and an
   * untagged ref IS an api slug (design 3.4).
   *
   * LEXICAL, and that is the point: under the old free-form identity
   * which api an instance used was itself a merged value, so a port that
   * got the phasing wrong silently picked another api's defaults. */
  public static String refapi(String ref) {
    int at = ref.indexOf('$');
    return -1 == at ? ref : ref.substring(0, at);
  }

  // A block merges shallow, one key at a time (design 3.3), and plugin
  // merges maps deeply unless the shape says otherwise. So every map-valued
  // block key replaces, and StationTest holds this list to the grammar.
  public static final Map<String, Object> BLOCK_SHAPE = Map.of(
      "options", Map.of("$MERGE", "replace"),
      "policy", Map.of("$MERGE", "replace"),
      "agent", Map.of("$MERGE", "replace"),
      "feature", Map.of("$MERGE", "replace"));

  // Each block goes to plugin as its options. A value that is no map is no
  // block, and contributes nothing.
  private static Map<String, Object> blocks(Object src) {
    if (!(src instanceof Map)) {
      return null;
    }
    Map<String, Object> out = new LinkedHashMap<>();
    for (Map.Entry<String, Object> e : ((Map<String, Object>) src).entrySet()) {
      if (e.getValue() instanceof Map) {
        Map<String, Object> entry = new LinkedHashMap<>();
        entry.put("options", e.getValue());
        out.put(e.getKey(), entry);
      }
    }
    return out;
  }

  // Plugin's document for one profile: `api` blocks are definition defaults,
  // `sdk` blocks instances, and the selected profile the overlay.
  private static Map<String, Object> ladderdoc(Map<String, Object> base,
      Map<String, Object> overlay, String pname, boolean instances) {
    Map<String, Object> over = new LinkedHashMap<>();
    over.put("default", blocks(overlay.get("api")));
    over.put("instance", instances ? blocks(overlay.get("sdk")) : null);
    Map<String, Object> profile = new LinkedHashMap<>();
    profile.put(pname, over);

    Map<String, Object> doc = new LinkedHashMap<>();
    doc.put("default", blocks(base.get("api")));
    doc.put("instance", instances ? blocks(base.get("sdk")) : null);
    doc.put("profile", profile);
    return doc;
  }

  private static Map<String, Object> ladder(String ref, String pname,
      Map<String, Object> doc) {
    Map<String, Object> input = new LinkedHashMap<>();
    input.put("ref", ref);
    input.put("shape", BLOCK_SHAPE);
    input.put("profile", pname);
    input.put("doc", doc);
    try {
      return Plugin.resolveOptions(input);
    } catch (PluginException err) {
      throw new StationError("station_instance_api", err.getMessage());
    }
  }

  @SafeVarargs
  private static List<String> mergedKeys(Map<String, Object>... maps) {
    TreeSet<String> keys = new TreeSet<>();
    for (Map<String, Object> m : maps) {
      if (null != m) {
        keys.addAll(m.keySet());
      }
    }
    return new ArrayList<>(keys);
  }

  /** Merge the base profile ('default') with the selected overlay, on
   * plugin's option ladder.
   *
   * Design 3.3's total order for the two block levels, lowest first:
   *
   *   base.api[api] + base.sdk[ref] + overlay.api[api] + overlay.sdk[ref]
   *
   * PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE FLAT
   * LEFT-TO-RIGHT MERGE. It must not be reorganized into "collapse each
   * namespace, then put instance over api" - that lets every instance
   * value beat every api value, so a production `api.stripe.policy` would
   * fail to override a default profile's `sdk.stripe$test.policy`,
   * silently keeping the wider allowlist in production.
   *
   * `secrets.providers` replaces wholesale, never merges (3.5, 5.2). */
  public static Map<String, Object> resolveProfile(Object config, String profileName) {
    Map<String, Object> profiles = Descriptor.asmap(Descriptor.getprop(config, "profiles"));
    Map<String, Object> base = Descriptor.asmap(profiles.get("default"));
    Map<String, Object> overlay = "default".equals(profileName)
        ? new LinkedHashMap<>() : Descriptor.asmap(profiles.get(profileName));

    Object providers = Descriptor.getprop(overlay.get("secrets"), "providers");
    if (null == providers) {
      providers = Descriptor.getprop(base.get("secrets"), "providers");
    }
    if (null == providers) {
      Map<String, Object> env = new LinkedHashMap<>();
      env.put("kind", "env");
      providers = List.of(env);
    }
    if (providers instanceof List) {
      List<Object> chain = new ArrayList<>();
      for (Object provider : (List<?>) providers) {
        chain.add(textValues(provider));
      }
      providers = chain;
    }

    // Plugin raises its own error on a key outside the ref grammar, and a
    // profile resolved without validation must still refuse it as station.
    List<String> faults = Shape.checkKeys(config);
    if (!faults.isEmpty()) {
      throw new StationError("station_instance_api", String.join("; ", faults));
    }

    Map<String, Object> baseApi = Descriptor.asmap(base.get("api"));
    Map<String, Object> overApi = Descriptor.asmap(overlay.get("api"));
    Map<String, Object> baseSdk = Descriptor.asmap(base.get("sdk"));
    Map<String, Object> overSdk = Descriptor.asmap(overlay.get("sdk"));

    String pname = "default".equals(profileName) ? "" : profileName;

    // The api-level defaults in effect for this profile. A REPORT, not
    // an input to the instance merge below.
    Map<String, Object> api = new LinkedHashMap<>();
    Map<String, Object> apidoc = ladderdoc(base, overlay, pname, false);
    for (String slug : mergedKeys(baseApi, overApi)) {
      api.put(slug, ladder(slug, pname, apidoc));
    }

    // An api block declares no instance of its own (3.1), so the ref set
    // comes from the two `sdk` maps alone.
    Map<String, Object> sdk = new LinkedHashMap<>();
    Map<String, Object> sdkdoc = ladderdoc(base, overlay, pname, true);
    for (String ref : mergedKeys(baseSdk, overSdk)) {
      Map<String, Object> merged = ladder(ref, pname, sdkdoc);

      // Defaults are applied ONCE, to the fully merged instance. Had the
      // overlay block carried a synthesized `active` into the merge, a
      // one-key environment override would silently re-enable an
      // integration the base declared inactive.
      // Shape.blockDefaults() is ONE TABLE WITH TWO CALLERS AT DIFFERENT
      // MOMENTS: validateConfig applies it BEFORE the merge, to every
      // block, because a block with no present keys is an open map; this
      // applies it AFTER, to the merged instance, because an absent key
      // must stay absent through the merge. Shape.MERGE_SENSITIVE names
      // `active` explicitly so this can be asserted rather than inferred.
      for (Map.Entry<String, Supplier<Object>> d
          : Shape.blockDefaults().entrySet()) {
        if (!merged.containsKey(d.getKey())) {
          merged.put(d.getKey(), d.getValue().get());
        }
      }

      sdk.put(ref, merged);
    }

    checksecrets(sdk, profileName);

    Map<String, Object> out = new LinkedHashMap<>();
    out.put("name", profileName);
    out.put("providers", providers);
    out.put("api", api);
    out.put("sdk", sdk);
    return out;
  }

  // sekreto's memory store hands a value on as the config holds it, and a
  // credential is text. A null is no value, and stays one.
  private static Object textValues(Object provider) {
    Object held = Descriptor.getprop(provider, "values");
    if (!(held instanceof Map) || ((Map<?, ?>) held).values().stream()
        .allMatch(value -> null == value || value instanceof String)) {
      return provider;
    }
    Map<String, Object> texts = new LinkedHashMap<>();
    Descriptor.asmap(held).forEach((name, value) ->
        texts.put(name, null == value ? null : Attach.stringText(value)));
    Map<String, Object> out = new LinkedHashMap<>(Descriptor.asmap(provider));
    out.put("values", texts);
    return out;
  }

  /** A configured secret name sekreto would reject is caught at profile
   * load, not first request (14 station_secret_name) - and then the
   * DERIVED names are checked for uniqueness, because envtoken is lossy:
   * it collapses any run of non-alphanumerics to `_`, so `stripe$test`
   * and an untagged instance of a `stripe-test` api both derive
   * `stripe_test.apikey` and would silently share one credential.
   *
   * Two instances that EXPLICITLY name one secret are not a collision -
   * that is the shared-key case the api-level `secret` exists for. */
  private static void checksecrets(Map<String, Object> sdk, String profileName) {
    List<String> refs = new ArrayList<>(new TreeSet<>(sdk.keySet()));

    for (String ref : refs) {
      Object secret = Descriptor.getprop(sdk.get(ref), "secret");
      if (null != secret) {
        Descriptor.checkSecret(secret,
            "profile \"" + profileName + "\" sdk \"" + ref + "\": ");
      }
    }

    // Every first name before any second, so a collision of first names
    // reads the same whatever the second names hold.
    Map<String, Credential> seen = new LinkedHashMap<>();
    for (int index = 0; index < Descriptor.SECRET_ORDINALS.size(); index++) {
      for (String ref : refs) {
        String written =
            Descriptor.writtenSecret(Descriptor.getprop(sdk.get(ref), "secret"), index);
        boolean derived = null == written;
        String name = derived ? Descriptor.secretnameDefault(ref, index) : written;

        Credential prior = seen.get(name);
        if (null != prior && (derived || prior.derived)) {
          throw new StationError("station_secret_collision", prior.ref.equals(ref)
              ? "profile \"" + profileName + "\": instance \"" + ref + "\" resolves "
                  + "both its credentials to secret name \"" + name + "\", so they "
                  + "would be one value; name the second explicitly too, as a list (§5.1)"
              : "profile \"" + profileName + "\": instances " + prior.label()
                  + " and " + new Credential(ref, index, derived).label()
                  + " both resolve to secret name \"" + name + "\", so they would "
                  + "share one credential; name it explicitly on each, or at the "
                  + "api level to share it deliberately (§5.1)");
        }
        if (null == prior) {
          seen.put(name, new Credential(ref, index, derived));
        }
      }
    }
  }

  private static final class Credential {
    final String ref;
    final int index;
    final boolean derived;

    Credential(String ref, int index, boolean derived) {
      this.ref = ref;
      this.index = index;
      this.derived = derived;
    }

    String label() {
      return "\"" + ref + "\"" + (0 == index ? "" : " (second credential)");
    }
  }

  /** The block that governs an instance: its own, else its api's. */
  public static Map<String, Object> blockOf(Map<String, Object> profile, String ref) {
    Object own = Descriptor.getprop(profile.get("sdk"), ref);
    if (own instanceof Map) {
      return (Map<String, Object>) own;
    }
    return Descriptor.asmap(Descriptor.getprop(profile.get("api"), refapi(ref)));
  }

  /**
   * Design 3.5 for a named instance: the block's `options`, then its
   * `base` (steps 3-6), under the caller's options (step 9), per top-level
   * key.
   */
  public static Map<String, Object> instanceOptions(Map<String, Object> block,
      Map<String, Object> opts) {
    Map<String, Object> out = new LinkedHashMap<>();
    out.putAll(Descriptor.asmap(Descriptor.getprop(block, "options")));
    if (null != Descriptor.getprop(block, "base")) {
      out.put("base", Descriptor.getprop(block, "base"));
    }
    if (null != opts) {
      out.putAll(opts);
    }
    return out;
  }
}
