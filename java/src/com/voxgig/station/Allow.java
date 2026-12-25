// The allowlist, as station enforces it (station design 16, the `allow`
// corpus section): the keys a generated SDK checks against its own
// `allow.op`.
//
// A port of typescript/src/allow.ts, which is canonical.

package com.voxgig.station;

import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

@SuppressWarnings({"unchecked"})
public final class Allow {

  private Allow() {}

  private static final List<String> RAW = List.of("direct", "graphql");

  /** An operation as the allowlist reads it: no entity for raw access. */
  public static final class OpRef {
    public final String entity;
    public final String name;
    public final String action;

    public OpRef(String entity, String name, String action) {
      this.entity = entity;
      this.name = name;
      this.action = action;
    }

    /** An operation as the corpus spells it, or null. */
    public static OpRef of(Object node) {
      if (!(node instanceof Map)) {
        return null;
      }
      Map<String, Object> map = (Map<String, Object>) node;
      Object name = map.get("name");
      Object entity = map.get("entity");
      Object action = map.get("action");
      return new OpRef(entity instanceof String ? (String) entity : null,
          null == name ? "" : String.valueOf(name),
          action instanceof String ? (String) action : null);
    }
  }

  /** "ok", "station_op_allow" or "station_method_allow". */
  public static String allowCheck(Object policy, OpRef op, String method) {
    if (!(policy instanceof Map)) {
      return "ok";
    }
    Map<String, Object> allow = (Map<String, Object>) policy;
    if (null != op && allow.get("op") instanceof List) {
      Set<String> admitted = entries((List<Object>) allow.get("op"));
      boolean any = false;
      for (String key : opKeys(op)) {
        if (admitted.contains(key.toUpperCase(Locale.ROOT))) {
          any = true;
          break;
        }
      }
      if (!any) {
        return "station_op_allow";
      }
    }
    if (null != method && allow.get("method") instanceof List) {
      if (!entries((List<Object>) allow.get("method")).contains(method.toUpperCase(Locale.ROOT))) {
        return "station_method_allow";
      }
    }
    return "ok";
  }

  /** The keys an operation is admitted by, most specific first. Raw access
   * is admitted by its own name alone. */
  public static List<String> opKeys(OpRef op) {
    List<String> keys = new ArrayList<>();
    if (null == op.entity && null != op.name && RAW.contains(op.name)) {
      keys.add(op.name);
      return keys;
    }
    if (null != op.entity) {
      String base = op.entity + "." + op.name;
      if (null != op.action) {
        keys.add(base + ":" + op.action);
      }
      keys.add(base);
    }
    keys.add(op.name);
    keys.add("*");
    return keys;
  }

  /**
   * The operation an SDK context names, if it names one: its fields as the
   * generated feature reads them. An SDK names no entity as "" or, in older
   * ones, "_", and an action rides the op's input as `$action`.
   */
  public static OpRef opOf(String entity, String name, String input,
      Map<String, Object> reqdata, Map<String, Object> reqmatch) {
    if (!named(name)) {
      return null;
    }
    Object action = Descriptor.getprop("data".equals(input) ? reqdata : reqmatch, "$action");
    return new OpRef(named(entity) ? entity : null, name,
        action instanceof String && !((String) action).isEmpty() ? (String) action : null);
  }

  public static StationError allowRefusal(String code, String plugin, OpRef op, String method) {
    return "station_op_allow".equals(code)
        ? new StationError(code, "operation \"" + opKeys(op).get(0)
            + "\" denied by the allow.op policy of plugin \"" + plugin + "\"")
        : new StationError(code, "method \"" + String.valueOf(method).toUpperCase(Locale.ROOT)
            + "\" denied by the allow.method policy of plugin \"" + plugin + "\"");
  }

  // Null where `op` is no list, which leaves nothing unchecked.
  static StationError unnamedOpRefusal(Object policy, String plugin) {
    if (!(policy instanceof Map) || !(((Map<String, Object>) policy).get("op") instanceof List)) {
      return null;
    }
    return new StationError("station_op_allow", "every operation denied: the allow.op policy of "
        + "plugin \"" + plugin + "\" cannot be checked, since its SDK was generated before "
        + "station 0.6.0 and names no operation; generate the SDK again");
  }

  private static Set<String> entries(List<Object> list) {
    Set<String> out = new LinkedHashSet<>();
    for (Object entry : list) {
      if (entry instanceof String) {
        String key = ((String) entry).trim().toUpperCase(Locale.ROOT);
        if (!key.isEmpty()) {
          out.add(key);
        }
      }
    }
    return out;
  }

  private static boolean named(String val) {
    return null != val && !val.isEmpty() && !"_".equals(val);
  }
}
