// The descriptor normalizer and canonical serializer (station design 4):
// a generated SDK's embedded config, normalized into descriptor v1 - a
// VIEW over the config, never a second model - plus the one canonical
// byte serialization every port must agree on.
//
// A port of typescript/src/descriptor.ts, which is canonical.

package com.voxgig.station;

import com.voxgig.sekreto.Sekreto;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.TreeMap;

@SuppressWarnings({"unchecked"})
public final class Descriptor {

  private Descriptor() {}

  /** A normalized descriptor plus any legacy warnings. */
  public static final class Normalized {
    public final Map<String, Object> descriptor;
    public final List<String> warnings;

    Normalized(Map<String, Object> descriptor, List<String> warnings) {
      this.descriptor = descriptor;
      this.warnings = warnings;
    }
  }

  /**
   * The ONLY way to build an env-var token in station, mirroring sdkgen's
   * packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
   * `secretname` corpus section pins the round-trip against sekreto's
   * envkey() and sdkgen's envName() - the one place three grammars meet.
   */
  public static String envtoken(Object name) {
    return (null == name ? "" : String.valueOf(name))
        .toUpperCase(Locale.ROOT)
        .replaceAll("[^A-Z0-9]+", "_")
        .replaceAll("^_+|_+$", "");
  }

  /**
   * The default sekreto name for a plugin (design 5.1): envtoken(slug)
   * lowercased, plus '.apikey'. sekreto's envkey() then yields exactly the
   * env var the SDK's README documents: gnarly_pets.apikey ->
   * GNARLY_PETS_APIKEY. A second credential, Basic's password, takes
   * '.secret'.
   */
  public static String secretnameDefault(String slug) {
    return secretnameDefault(slug, 0);
  }

  public static String secretnameDefault(String slug, int index) {
    return envtoken(slug).toLowerCase(Locale.ROOT) + (1 == index ? ".secret" : ".apikey");
  }

  /** A block's `secret` names credentials by position; a string is a list of one. */
  public static String writtenSecret(Object secret, int index) {
    Object name = 0 == index ? secret : null;
    if (secret instanceof List) {
      List<Object> names = (List<Object>) secret;
      name = index < names.size() ? names.get(index) : null;
    }
    return name instanceof String && !((String) name).isEmpty() ? (String) name : null;
  }

  public static final List<String> SECRET_ORDINALS = List.of("first", "second");

  /**
   * A profile's `secret` and the station feature's option are checked alike:
   * one name, or a list of at most two, each a name sekreto accepts.
   */
  public static void checkSecret(Object secret, String where) {
    if (!(secret instanceof List)) {
      if (!Sekreto.validname(secret)) {
        throw new StationError("station_secret_name",
            where + "secret name rejected by sekreto: " + Attach.json(secret));
      }
      return;
    }
    List<Object> names = (List<Object>) secret;
    if (SECRET_ORDINALS.size() < names.size()) {
      throw new StationError("station_config_invalid",
          where + "secret lists " + names.size() + " secret names, but an "
              + "instance has at most two credentials (§5.1)");
    }
    for (int i = 0; i < names.size(); i++) {
      if (!Sekreto.validname(names.get(i))) {
        throw new StationError("station_secret_name",
            where + SECRET_ORDINALS.get(i) + " secret name rejected by sekreto: "
                + Attach.json(names.get(i)));
      }
    }
  }

  /**
   * The station feature's own `secret` option: unset when null or '', its
   * default, and otherwise checked, since the SDK passes any value through.
   */
  public static Object secretOption(String ref, Object option) {
    if (null == option || "".equals(option)) {
      return null;
    }
    checkSecret(option, "instance \"" + ref + "\" feature \"station\" option \"secret\": ");
    return option;
  }

  /** The option replaces the block's whole wherever it is set. */
  public static String secretnameOf(String ref, int index, Object secret, Object option) {
    Object governing = secretOption(ref, option);
    String written = writtenSecret(null == governing ? secret : governing, index);
    return null == written ? secretnameDefault(ref, index) : written;
  }

  // Best-effort slug from a camel name, for SDKs whose embedded config
  // predates main.slug (design 4 legacy sentinels). The hyphen caveat is
  // real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT 'voxgig-solardemo' -
  // callers surface a warning event when this path is taken.
  static String legacySlug(String name) {
    return (null == name ? "" : name).toLowerCase(Locale.ROOT);
  }

  /**
   * Normalize a generated SDK's embedded config into descriptor v1
   * (design 4). The config is the one every SDK carries (Config.main /
   * .feature / .options / .entity); the descriptor is a VIEW over it.
   * Returns the descriptor plus any legacy warnings.
   */
  public static Normalized normalizeDescriptor(Object config, Object activeFeatures) {
    List<String> warnings = new ArrayList<>();
    Map<String, Object> main = asmap(getprop(config, "main"));
    Map<String, Object> options = asmap(getprop(config, "options"));

    String name = textOrNone(main.get("name"));
    String slug = textOf(main.get("slug"), "");
    if (slug.isEmpty()) {
      slug = legacySlug(name);
      warnings.add("descriptor: legacy config has no main.slug; derived \"" + slug
          + "\" from the camel name - hyphens in the original name are lost");
    }

    String version = textOf(main.get("version"), "0.0.0");
    String target = textOf(main.get("target"), "unknown");

    List<Object> server = new ArrayList<>();
    Object variable = getprop(options.get("server"), "variable");
    Map<String, Object> svr = variable instanceof Map ? asmap(variable) : asmap(options.get("server"));
    for (String key : new TreeMap<>(svr).keySet()) {
      Map<String, Object> entry = new LinkedHashMap<>();
      entry.put("name", key);
      entry.put("value", Attach.stringText(svr.get(key)));
      server.add(entry);
    }

    Map<String, Object> auth = authOf(config, slug);

    Map<String, Object> entities = new LinkedHashMap<>();
    Map<String, Object> entdefs = asmap(getprop(config, "entity"));
    for (String ename : new TreeMap<>(entdefs).keySet()) {
      Map<String, Object> e = asmap(entdefs.get(ename));

      Map<String, Object> fields = new LinkedHashMap<>();
      Object fdefs = e.get("fields");
      if (fdefs instanceof List) {
        for (Object f : (List<Object>) fdefs) {
          Object fname = getprop(f, "name");
          if (null != f && null != fname) {
            String kind = textor(getprop(f, "kind"), null);
            Map<String, Object> field = new LinkedHashMap<>();
            field.put("kind", null == kind ? kindOf(getprop(f, "type")) : kind);
            if (Boolean.TRUE.equals(getprop(f, "req"))) {
              field.put("req", true);
            }
            fields.put(Attach.stringText(fname), field);
          }
        }
      }

      Map<String, Object> ops = new LinkedHashMap<>();
      Map<String, Object> opdefs = asmap(e.get("op"));
      for (String opname : new TreeMap<>(opdefs).keySet()) {
        Map<String, Object> op = asmap(opdefs.get(opname));
        List<Object> points = new ArrayList<>();
        Object pdefs = op.get("points");
        if (pdefs instanceof List) {
          for (Object p : (List<Object>) pdefs) {
            if (null == p) {
              continue;
            }
            Map<String, Object> point = new LinkedHashMap<>();
            point.put("method", textOrNone(getprop(p, "method")));
            String orig = textOrNone(getprop(p, "orig"));
            point.put("path", orig.isEmpty() ? textOrNone(getprop(p, "path")) : orig);

            List<Object> params = new ArrayList<>();
            Object parts = getprop(p, "parts");
            if (parts instanceof List) {
              for (Object part : (List<Object>) parts) {
                String param = paramOf(part);
                if (null != param) {
                  params.add(param);
                }
              }
            }
            point.put("params", params);

            Object select = getprop(p, "select");
            if (null != select) {
              point.put("select", select);
            }
            points.add(point);
          }
        }
        Map<String, Object> opout = new LinkedHashMap<>();
        opout.put("points", points);
        ops.put(opname, opout);
      }

      Map<String, Object> entout = new LinkedHashMap<>();
      entout.put("fields", fields);
      entout.put("ops", ops);
      entities.put(ename, entout);
    }

    // Design 8.5: the features list gains `options` and `transport`, because
    // it was throwing away what the SDK already embeds.
    // `config.feature[name].options` is the feature's own declared key set
    // WITH TYPED DEFAULTS, which is the schema design 8.5 validates
    // against, and `transport` is the role design 8.4 orders by.
    //
    // Both are already inside the SDK; the descriptor stops discarding
    // them. ADDITIVE, so descriptor v1 consumers are unaffected and the
    // `descriptor` corpus section still passes unchanged.
    //
    // `transport` is CARRIED rather than inferred: the obvious signal, an
    // empty `hook: {}`, is wrong for station, which both wraps AND
    // dispatches hooks. Until sdkgen emits it, the design 8.4 role checks
    // degrade to nothing rather than guessing.
    List<Object> features = new ArrayList<>();
    Map<String, Object> fdefs = asmap(getprop(config, "feature"));
    Map<String, Object> factive = asmap(activeFeatures);
    for (String fname : new TreeMap<>(fdefs).keySet()) {
      Map<String, Object> fdef = asmap(fdefs.get(fname));
      Map<String, Object> feature = new LinkedHashMap<>();
      feature.put("name", fname);
      feature.put("active", Boolean.TRUE.equals(getprop(factive.get(fname), "active")));
      if (fdef.get("options") instanceof Map) {
        feature.put("options", fdef.get("options"));
      }
      if (fdef.get("optspec") instanceof Map) {
        feature.put("optspec", fdef.get("optspec"));
      }
      if (fdef.get("strict") instanceof Boolean) {
        feature.put("strict", fdef.get("strict"));
      }
      String transport = textOf(fdef.get("transport"), "");
      if (!transport.isEmpty()) {
        feature.put("transport", transport);
      }
      features.add(feature);
    }

    Map<String, Object> descriptor = new LinkedHashMap<>();
    descriptor.put("station", 1);
    descriptor.put("name", name);
    descriptor.put("slug", slug);
    descriptor.put("envtoken", envtoken(slug));
    descriptor.put("version", version);
    descriptor.put("target", target);
    descriptor.put("base", textOrNone(options.get("base")));
    descriptor.put("server", server);
    descriptor.put("auth", auth);
    descriptor.put("entities", entities);
    descriptor.put("features", features);

    return new Normalized(descriptor, warnings);
  }

  // sdkgen writes `auth.name` and `auth.in` only where they differ from a
  // header named Authorization, and its newer configs `in` on the scheme alone.
  static Map<String, Object> authOf(Object config, String slug) {
    Object opts = getprop(getprop(config, "options"), "auth");
    boolean active = null != opts && !Boolean.FALSE.equals(getprop(opts, "active"));
    Map<String, Object> auth = new LinkedHashMap<>();
    auth.put("active", active);
    auth.put("prefix", textOrNone(getprop(opts, "prefix")));
    auth.put("secretname", secretnameDefault(slug));
    auth.put("credential", new ArrayList<>());
    if (!active) {
      return auth;
    }

    Map<String, Object> primary = primaryScheme(config);
    String name = textor(getprop(opts, "name"), null);
    if (null != name) {
      auth.put("name", name);
    }
    Object where = null != textor(getprop(opts, "in"), null)
        ? getprop(opts, "in") : getprop(getprop(primary, "auth"), "in");
    if (null != textor(where, null)) {
      auth.put("in", where);
    }

    String kind = credentialKind(getprop(primary, "kind"), opts, where);
    auth.put("kind", kind);

    Object needs = getprop(config, "needs");
    List<String> options = new ArrayList<>();
    if (needs instanceof List && !((List<Object>) needs).isEmpty()) {
      for (Object need : ((List<Object>) needs).subList(0, Math.min(2, ((List<Object>) needs).size()))) {
        options.add(Attach.stringText(need));
      }
    } else {
      options.add("apikey");
      if ("basic".equals(kind)) {
        options.add("secret");
      }
    }
    List<Object> credential = new ArrayList<>();
    for (int i = 0; i < options.size(); i++) {
      Map<String, Object> one = new LinkedHashMap<>();
      one.put("option", options.get(i));
      one.put("secretname", secretnameDefault(slug, i));
      credential.add(one);
    }
    auth.put("credential", credential);
    return auth;
  }

  // The scheme whose `needs` are the config's, else the first.
  static Map<String, Object> primaryScheme(Object config) {
    Object schemes = getprop(config, "schemes");
    if (!(schemes instanceof List)) {
      return null;
    }
    Object needs = getprop(config, "needs");
    String wanted = null == needs ? null : canonicalSerialize(needs);
    Map<String, Object> first = null;
    for (Object scheme : (List<Object>) schemes) {
      if (!(scheme instanceof Map)) {
        continue;
      }
      if (null == first) {
        first = (Map<String, Object>) scheme;
      }
      Object own = getprop(scheme, "needs");
      if (own instanceof List && canonicalSerialize(own).equals(wanted)) {
        return (Map<String, Object>) scheme;
      }
    }
    return first;
  }

  private static final List<String> KINDS = List.of("apikey", "bearer", "basic", "hmac");

  static String credentialKind(Object declared, Object opts, Object where) {
    if (declared instanceof String && KINDS.contains(declared)) {
      return (String) declared;
    }
    if (Boolean.TRUE.equals(getprop(opts, "basic"))) {
      return "basic";
    }
    if ("bearer".equals(orEmpty(getprop(opts, "prefix")).toLowerCase(Locale.ROOT))
        && (null == where || "header".equals(where))) {
      return "bearer";
    }
    return "apikey";
  }

  // String(value || '').
  static String orEmpty(Object value) {
    if (null == value || Boolean.FALSE.equals(value) || "".equals(value)
        || (value instanceof Number && (0 == ((Number) value).doubleValue()
            || Double.isNaN(((Number) value).doubleValue())))) {
      return "";
    }
    return Attach.stringText(value);
  }

  /**
   * Canonical serialization (design 4): UTF-8, object keys sorted
   * bytewise, no insignificant whitespace, minimal JSON escaping. The
   * proxy dedupes registrations by a hash of this, so every language must
   * produce identical bytes - the `canonical-serialize` corpus section
   * carries the adversarial cases.
   */
  public static String canonicalSerialize(Object value) {
    StringBuilder out = new StringBuilder();
    serialize(value, out);
    return out.toString();
  }

  private static void serialize(Object value, StringBuilder out) {
    if (null == value) {
      out.append("null");
      return;
    }
    if (value instanceof Boolean) {
      out.append(value);
      return;
    }
    if (value instanceof Number) {
      out.append(numstr((Number) value));
      return;
    }
    if (value instanceof String) {
      Attach.quote((String) value, out);
      return;
    }
    if (value instanceof List) {
      out.append('[');
      List<Object> list = (List<Object>) value;
      for (int index = 0; index < list.size(); index++) {
        if (0 < index) {
          out.append(',');
        }
        serialize(list.get(index), out);
      }
      out.append(']');
      return;
    }
    if (value instanceof Map) {
      Map<String, Object> map = (Map<String, Object>) value;
      List<String> keys = new ArrayList<>(map.keySet());
      // Bytewise sort: compare UTF-8 byte sequences, not UTF-16 code units.
      keys.sort(Descriptor::compareUtf8);
      out.append('{');
      boolean first = true;
      for (String key : keys) {
        if (!first) {
          out.append(',');
        }
        first = false;
        Attach.quote(key, out);
        out.append(':');
        serialize(map.get(key), out);
      }
      out.append('}');
      return;
    }
    out.append("null");
  }

  static String numstr(Number value) {
    return Double.isFinite(value.doubleValue()) ? Attach.numberText(value) : "null";
  }

  private static String textOf(Object value, String alt) {
    return null == value ? alt : Attach.stringText(value);
  }

  // The text of a field for which 0 and false are none.
  private static String textOrNone(Object value) {
    boolean none = null == value || Boolean.FALSE.equals(value)
        || value instanceof Number && 0 == ((Number) value).doubleValue();
    return none ? "" : Attach.stringText(value);
  }

  // The order of the UTF-8 bytes is the order of the code points. Node
  // writes a surrogate with no partner as U+FFFD there.
  static int compareUtf8(String a, String b) {
    return Arrays.compare(codepoints(a), codepoints(b));
  }

  private static int[] codepoints(String text) {
    return text.codePoints()
        .map(code -> 0xD800 <= code && code <= 0xDFFF ? 0xFFFD : code).toArray();
  }

  // A path parameter is written `:name`, or `{name}` as sdkgen writes it.
  static String paramOf(Object part) {
    if (!(part instanceof String)) {
      return null;
    }
    String text = (String) part;
    if (text.startsWith(":")) {
      return text.substring(1);
    }
    if (text.startsWith("{") && text.endsWith("}")) {
      return text.substring(1, text.length() - 1);
    }
    return null;
  }

  // A type is a backticked struct sentinel, or a `$ONE` list of them.
  static String kindOf(Object type) {
    if (type instanceof String) {
      String text = (String) type;
      return text.startsWith("`$") && text.endsWith("`")
          ? text.substring(2, text.length() - 1) : text;
    }
    if (type instanceof List) {
      List<Object> list = (List<Object>) type;
      if (2 == list.size() && "`$ONE`".equals(list.get(0)) && list.get(1) instanceof List) {
        List<String> kinds = new ArrayList<>();
        for (Object member : (List<Object>) list.get(1)) {
          kinds.add(kindOf(member));
        }
        return String.join("|", kinds);
      }
    }
    return "";
  }

  // --- small shared helpers (map-shaped data, sekreto style) ---

  public static Map<String, Object> asmap(Object val) {
    if (val instanceof Map) {
      return (Map<String, Object>) val;
    }
    return new LinkedHashMap<>();
  }

  public static Object getprop(Object val, String key) {
    if (val instanceof Map) {
      return ((Map<String, Object>) val).get(key);
    }
    return null;
  }

  static String textor(Object val, String alt) {
    if (val instanceof String && !((String) val).isEmpty()) {
      return (String) val;
    }
    return alt;
  }
}
