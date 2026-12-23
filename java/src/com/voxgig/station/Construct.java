// What station hands an SDK's constructor (station design 3.6, the
// `construct` corpus section). Nothing is written into an SDK's options
// after this.
//
// A port of typescript/src/construct.ts, which is canonical.

package com.voxgig.station;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.TreeMap;
import java.util.TreeSet;

@SuppressWarnings({"unchecked"})
public final class Construct {

  private Construct() {}

  /** The names any sdkgen SDK has used for a credential option. */
  public static final List<String> CREDENTIAL_OPTIONS =
      List.of("apikey", "token", "username", "password", "secret");

  /** Where the transport wrap puts the placeholder the SDK did not (design 5.3). */
  public static final class Place {
    public final String in;
    public final String name;
    public final String prefix;

    public Place(String in, String name, String prefix) {
      this.in = in;
      this.name = name;
      this.prefix = prefix;
    }

    /** A place as the corpus spells it, or null for none. */
    public static Place of(Object node) {
      if (!(node instanceof Map)) {
        return null;
      }
      Map<String, Object> map = (Map<String, Object>) node;
      return new Place(text(map.get("in")), text(map.get("name")), text(map.get("prefix")));
    }

    public Map<String, Object> toMap() {
      Map<String, Object> out = new LinkedHashMap<>();
      out.put("in", in);
      out.put("name", name);
      out.put("prefix", prefix);
      return out;
    }
  }

  /** What construction makes of a caller's options. */
  public static final class Stripped {
    public final Map<String, Object> options;
    public final Map<String, Object> calleropts;
    // Every credential option taken out, whatever its value.
    public final Map<String, Object> taken;

    Stripped(Map<String, Object> options, Map<String, Object> calleropts,
        Map<String, Object> taken) {
      this.options = options;
      this.calleropts = calleropts;
      this.taken = taken;
    }
  }

  /** What became of the values construction took out. */
  public static final class Classified {
    public final Map<String, String> hoisted;
    public final List<String> dropped;
    public final List<String> kept;

    Classified(Map<String, String> hoisted, List<String> dropped, List<String> kept) {
      this.hoisted = hoisted;
      this.dropped = dropped;
      this.kept = kept;
    }
  }

  /** The options a descriptor's auth names for its credentials, in position order. */
  public static List<String> credentialOptions(Map<String, Object> auth) {
    List<String> out = new ArrayList<>();
    if (null == auth || !Boolean.TRUE.equals(auth.get("active"))) {
      return out;
    }
    Object list = auth.get("credential");
    if (list instanceof List) {
      for (Object one : (List<Object>) list) {
        out.add(String.valueOf(Descriptor.getprop(one, "option")));
      }
    }
    return out;
  }

  /** Auth is switched off where the options' `auth` is null or not active. */
  public static boolean switchedOff(Object opts) {
    if (!(opts instanceof Map)) {
      return false;
    }
    Map<String, Object> map = (Map<String, Object>) opts;
    Object auth = map.get("auth");
    return (map.containsKey("auth") && null == auth)
        || (auth instanceof Map && Boolean.FALSE.equals(((Map<String, Object>) auth).get("active")));
  }

  /**
   * The credential options taken out of `opts`, the options without them,
   * and, for a known API key or bearer token, the placeholder at each.
   * `opts` is not changed.
   */
  public static Stripped strip(Map<String, Object> auth, boolean known, Object opts,
      String placeholder) {
    List<String> ids = credentialOptions(auth);
    boolean signs = null != auth && "hmac".equals(auth.get("kind"));
    List<String> names = new ArrayList<>();
    if (known) {
      TreeSet<String> all = new TreeSet<>(CREDENTIAL_OPTIONS);
      all.addAll(ids);
      for (String name : all) {
        if (!(signs && ids.contains(name))) {
          names.add(name);
        }
      }
    } else {
      names.addAll(CREDENTIAL_OPTIONS);
    }

    Map<String, Object> options = opts instanceof Map
        ? (Map<String, Object>) opts : new LinkedHashMap<>();
    Map<String, Object> taken = new LinkedHashMap<>();
    for (String name : names) {
      Out out = takeOut(options, keys(name));
      if (out.had) {
        options = (Map<String, Object>) out.map;
        taken.put(name, out.value);
      }
    }

    Map<String, Object> calleropts = options;
    List<String> drop = new ArrayList<>(CREDENTIAL_OPTIONS);
    drop.add("key");
    if (known) {
      drop.addAll(ids);
    }
    for (String name : drop) {
      calleropts = (Map<String, Object>) takeOut(calleropts, keys(name)).map;
    }

    String kind = null == auth ? null : text(auth.get("kind"));
    if (known && null != auth && Boolean.TRUE.equals(auth.get("active")) && !switchedOff(opts)
        && ("apikey".equals(kind) || "bearer".equals(kind))) {
      for (String id : ids) {
        options = putIn(options, keys(id), placeholder);
      }
    }

    return new Stripped(options, calleropts, taken);
  }

  public static String rungOf(Map<String, Object> auth, boolean switched, Object resolve) {
    if (null == auth || !Boolean.TRUE.equals(auth.get("active"))
        || "hmac".equals(auth.get("kind")) || switched) {
      return "none";
    }
    return "proxy".equals(resolve) ? "R2" : "R1";
  }

  /**
   * What became of the values construction took out, once the instance's
   * auth is known, and which credential options the SDK still holds.
   */
  public static Classified classify(Map<String, Object> auth, Map<String, Object> taken,
      Map<String, Object> options, String placeholder, String rung) {
    List<String> ids = credentialOptions(auth);
    Map<String, String> hoisted = new LinkedHashMap<>();
    List<String> dropped = new ArrayList<>();
    for (Map.Entry<String, Object> one
        : new TreeMap<>(null == taken ? Map.<String, Object>of() : taken).entrySet()) {
      Object value = one.getValue();
      if (!(value instanceof String) || ((String) value).isEmpty() || placeholder.equals(value)) {
        continue;
      }
      if (!"none".equals(rung) && ids.contains(one.getKey())) {
        hoisted.put(one.getKey(), (String) value);
      } else {
        dropped.add(one.getKey());
      }
    }
    TreeSet<String> kept = new TreeSet<>();
    for (String id : ids) {
      Object value = optionValue(options, id);
      if (value instanceof String && !((String) value).isEmpty() && !placeholder.equals(value)) {
        kept.add(id);
      }
    }
    return new Classified(hoisted, dropped, new ArrayList<>(kept));
  }

  /** Where the transport wrap puts the placeholder the SDK did not, or null. */
  public static Place placeOf(Map<String, Object> auth, Map<String, Object> opts, String rung) {
    if ("none".equals(rung) || null == auth) {
      return null;
    }
    Object given = null == opts ? null : opts.get("auth");
    Map<String, Object> own = given instanceof Map ? (Map<String, Object>) given : Map.of();
    Object in = auth.get("in");
    String where = (null == in ? "header" : Descriptor.stringText(in)).toLowerCase(Locale.ROOT);
    String at = "query".equals(where) || "cookie".equals(where) ? where : "header";
    String name = nonempty(own.get("name")) ? (String) own.get("name")
        : nonempty(auth.get("name")) ? (String) auth.get("name") : "Authorization";
    Object prefix = auth.get("prefix");
    return new Place(at, "header".equals(at) ? name.toLowerCase(Locale.ROOT) : name,
        own.get("prefix") instanceof String ? (String) own.get("prefix")
            : null == prefix ? "" : Descriptor.stringText(prefix));
  }

  /** The whole construction step, as the corpus states it. */
  public static Map<String, Object> construct(Map<String, Object> spec, String placeholder) {
    Map<String, Object> auth = spec.get("auth") instanceof Map
        ? (Map<String, Object>) spec.get("auth") : null;
    Object opts = spec.get("opts");
    Stripped stripped = strip(auth, Boolean.TRUE.equals(spec.get("known")), opts, placeholder);
    String rung = rungOf(auth, switchedOff(opts), spec.get("resolve"));
    Classified classified = classify(auth, stripped.taken, stripped.options, placeholder, rung);
    Place place = placeOf(auth, stripped.options, rung);
    Map<String, Object> out = new LinkedHashMap<>();
    out.put("calleropts", stripped.calleropts);
    out.put("dropped", classified.dropped);
    out.put("hoisted", classified.hoisted);
    out.put("kept", classified.kept);
    out.put("options", stripped.options);
    out.put("place", null == place ? Boolean.FALSE : place.toMap());
    out.put("rung", rung);
    return out;
  }

  public static Object optionValue(Map<String, Object> options, String id) {
    Object at = options;
    for (String key : keys(id)) {
      if (!(at instanceof Map) || !((Map<String, Object>) at).containsKey(key)) {
        return null;
      }
      at = ((Map<String, Object>) at).get(key);
    }
    return at;
  }

  private static final class Out {
    final Object map;
    final boolean had;
    final Object value;

    Out(Object map, boolean had, Object value) {
      this.map = map;
      this.had = had;
      this.value = value;
    }
  }

  // A copy of each map on the path; a map the removal empties goes too.
  private static Out takeOut(Object map, List<String> keys) {
    String key = keys.get(0);
    if (!(map instanceof Map) || !((Map<String, Object>) map).containsKey(key)) {
      return new Out(map, false, null);
    }
    Map<String, Object> node = (Map<String, Object>) map;
    if (1 == keys.size()) {
      Map<String, Object> others = new LinkedHashMap<>(node);
      Object value = others.remove(key);
      return new Out(others, true, value);
    }
    Out inner = takeOut(node.get(key), keys.subList(1, keys.size()));
    if (!inner.had) {
      return new Out(map, false, null);
    }
    Map<String, Object> out = new LinkedHashMap<>(node);
    if (inner.map instanceof Map && ((Map<String, Object>) inner.map).isEmpty()) {
      out.remove(key);
    } else {
      out.put(key, inner.map);
    }
    return new Out(out, true, inner.value);
  }

  private static Map<String, Object> putIn(Object map, List<String> keys, Object value) {
    Map<String, Object> base = map instanceof Map ? (Map<String, Object>) map : Map.of();
    Map<String, Object> out = new LinkedHashMap<>(base);
    String key = keys.get(0);
    out.put(key, 1 == keys.size() ? value : putIn(base.get(key), keys.subList(1, keys.size()), value));
    return out;
  }

  private static List<String> keys(String id) {
    return List.of(id.split("\\.", -1));
  }

  private static boolean nonempty(Object val) {
    return val instanceof String && !((String) val).isEmpty();
  }

  private static String text(Object val) {
    return null == val ? null : String.valueOf(val);
  }
}
