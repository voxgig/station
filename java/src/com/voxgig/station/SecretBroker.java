// The secret broker (station design 5): sekreto resolves, station places.
// The broker holds resolved values privately - they never enter options,
// events, or captures; the SDK sees only the placeholder.
//
// A port of typescript/src/secrets.ts, which is canonical.

package com.voxgig.station;

import com.voxgig.sekreto.Builtins;
import com.voxgig.sekreto.Provider;
import com.voxgig.sekreto.Sekreto;
import com.voxgig.sekreto.Sekreto.SekretoError;
import com.voxgig.sekreto.Support;
import com.voxgig.sekreto.plugins.Plugins;

import java.io.IOException;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.ArrayList;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.function.Function;

import voxgig.plugin.Definition;

public class SecretBroker {

  private static final String UNRESERVED =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~";
  private static final char[] HEX = "0123456789ABCDEF".toCharArray();

  /** What substitute() hands the wire: the URL and a copy of the headers. */
  public static final class Substituted {
    public final String url;
    public final Map<String, Object> headers;

    Substituted(String url, Map<String, Object> headers) {
      this.url = url;
      this.headers = headers;
    }
  }

  /** What fill() hands the wire: the URL, the fetchdef's own url, and a copy of the headers. */
  public static final class Filled {
    public final String url;
    public final String defurl;
    public final Map<String, Object> headers;

    Filled(String url, String defurl, Map<String, Object> headers) {
      this.url = url;
      this.defurl = defurl;
      this.headers = headers;
    }
  }

  private final Sekreto sekreto;

  // Resident credentials construction took out, by instance and position
  // (design 3.6).
  private final Map<String, Map<Integer, String>> overrides = new LinkedHashMap<>();
  private final Map<String, String> cache = new LinkedHashMap<>();

  // Every value this broker ever held, for the exact-value scrub.
  private final List<String> held = new ArrayList<>();

  /**
   * Design 7.2: keyed by INSTANCE. Two live instances of one api MUST have
   * distinct placeholders or the injection seam cannot tell which
   * credential a header wants. For an untagged instance this is the api
   * slug, so the single-instance case is unchanged to the byte.
   */
  public static String placeholderFor(String name) {
    return "[station:" + name + "]";
  }

  /** A Basic credential's one value: the Base64 of the first, a colon and the second. */
  public static String basicComposite(String first, String second) {
    return Base64.getEncoder().encodeToString(
        (first + ":" + second).getBytes(StandardCharsets.UTF_8));
  }

  /** Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX. */
  public static String encodeQueryValue(String value) {
    StringBuilder out = new StringBuilder();
    for (byte raw : value.getBytes(StandardCharsets.UTF_8)) {
      int b = raw & 0xFF;
      if (b < 0x80 && 0 <= UNRESERVED.indexOf(b)) {
        out.append((char) b);
      } else {
        out.append('%').append(HEX[b >> 4]).append(HEX[b & 0xF]);
      }
    }
    return out.toString();
  }

  private static int hexdigit(char c) {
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

  private static int matchAt(String text, int at, int end, String placeholder) {
    int i = at;
    for (int k = 0; k < placeholder.length(); k++) {
      char ch = placeholder.charAt(k);
      if (i < end && text.charAt(i) == ch) {
        i++;
        continue;
      }
      if (i + 3 <= end && '%' == text.charAt(i)) {
        int hi = hexdigit(text.charAt(i + 1));
        int lo = hexdigit(text.charAt(i + 2));
        if (0 <= hi && 0 <= lo && hi * 16 + lo == ch) {
          i += 3;
          continue;
        }
      }
      return -1;
    }
    return i - at;
  }

  /**
   * The placeholder becomes the value in header values and in the URL
   * query, where an SDK percent-encodes it (any hex case) and the value is
   * encoded in turn. The path and fragment are never touched; the headers
   * are a copy.
   */
  public static Substituted substitute(String url, Map<String, Object> headers,
      String placeholder, String value) {
    Map<String, Object> out = null == headers
        ? new LinkedHashMap<>() : new LinkedHashMap<>(headers);
    if (placeholder.isEmpty()) {
      return new Substituted(url, out);
    }

    for (Map.Entry<String, Object> header : out.entrySet()) {
      Object v = header.getValue();
      if (v instanceof String && ((String) v).contains(placeholder)) {
        header.setValue(((String) v).replace(placeholder, value));
      }
    }

    int q = url.indexOf('?');
    int hash = url.indexOf('#');
    if (-1 == q || (-1 != hash && hash < q)) {
      return new Substituted(url, out);
    }
    int end = -1 == hash ? url.length() : hash;
    String encoded = encodeQueryValue(value);
    StringBuilder query = new StringBuilder();
    for (int i = q + 1; i < end;) {
      int n = matchAt(url, i, end, placeholder);
      if (0 < n) {
        query.append(encoded);
        i += n;
      } else {
        query.append(url.charAt(i));
        i++;
      }
    }
    return new Substituted(
        url.substring(0, q + 1) + query + url.substring(end), out);
  }

  /** Whether the placeholder is where substitute() would find it. */
  public static boolean holds(String url, Map<String, Object> headers, String placeholder) {
    if (placeholder.isEmpty()) {
      return false;
    }
    if (null != headers) {
      for (Object v : headers.values()) {
        if (v instanceof String && ((String) v).contains(placeholder)) {
          return true;
        }
      }
    }
    int q = url.indexOf('?');
    int hash = url.indexOf('#');
    if (-1 == q || (-1 != hash && hash < q)) {
      return false;
    }
    int end = -1 == hash ? url.length() : hash;
    for (int i = q + 1; i < end; i++) {
      if (0 < matchAt(url, i, end, placeholder)) {
        return true;
      }
    }
    return false;
  }

  /**
   * The placeholder where the SDK placed no credential, by the proxy's
   * rules (`fillCredential`): a request that holds one keeps what it holds.
   * The headers are a copy; `defurl` is null where the fetchdef has none.
   */
  public static Filled fill(Construct.Place place, String placeholder, String url,
      String defurl, Map<String, Object> headers) {
    Map<String, Object> out = null == headers
        ? new LinkedHashMap<>() : new LinkedHashMap<>(headers);
    if (null == place || holds(url, out, placeholder)
        || (null != defurl && holds(defurl, null, placeholder))) {
      return new Filled(url, defurl, out);
    }

    if ("query".equals(place.in)) {
      return new Filled(fillQuery(url, place.name, placeholder),
          null == defurl ? null : fillQuery(defurl, place.name, placeholder), out);
    }

    if ("cookie".equals(place.in)) {
      String pair = place.name + "=" + placeholder;
      String at = null;
      for (String h : out.keySet()) {
        if ("cookie".equals(h.toLowerCase(Locale.ROOT))) {
          at = h;
          break;
        }
      }
      if (null == at) {
        out.put("cookie", pair);
        return new Filled(url, defurl, out);
      }
      String jar = out.get(at) instanceof String ? (String) out.get(at) : "";
      for (String cookie : jar.split(";", -1)) {
        if (cookie.trim().split("=", -1)[0].equals(place.name)) {
          return new Filled(url, defurl, out);
        }
      }
      out.put(at, jar.isEmpty() ? pair : jar + "; " + pair);
      return new Filled(url, defurl, out);
    }

    String name = place.name.toLowerCase(Locale.ROOT);
    List<String> same = new ArrayList<>();
    for (Map.Entry<String, Object> h : out.entrySet()) {
      if (name.equals(h.getKey().toLowerCase(Locale.ROOT))) {
        if (h.getValue() instanceof String && !((String) h.getValue()).isEmpty()) {
          return new Filled(url, defurl, out);
        }
        same.add(h.getKey());
      }
    }
    for (String h : same) {
      out.remove(h);
    }
    out.put(name, place.prefix.isEmpty() ? placeholder : place.prefix + " " + placeholder);
    return new Filled(url, defurl, out);
  }

  // A URL holding a parameter of that name, as a form decoder reads it, keeps it.
  private static String fillQuery(String url, String name, String placeholder) {
    int hash = url.indexOf('#');
    int end = -1 == hash ? url.length() : hash;
    int q = url.substring(0, end).indexOf('?');
    if (-1 != q) {
      for (String pair : url.substring(q + 1, end).split("&", -1)) {
        int cut = pair.indexOf('=');
        if (name.equals(formDecode(-1 == cut ? pair : pair.substring(0, cut)))) {
          return url;
        }
      }
    }
    String sep = -1 == q ? "?" : q == end - 1 ? "" : "&";
    return url.substring(0, end) + sep + encodeQueryValue(name) + "="
        + encodeQueryValue(placeholder) + url.substring(end);
  }

  // A key with a malformed escape names no parameter, as Go's ParseQuery skips it.
  private static String formDecode(String text) {
    try {
      return URLDecoder.decode(text, StandardCharsets.UTF_8);
    } catch (IllegalArgumentException malformed) {
      return null;
    }
  }

  /**
   * Every form of every value is matched against the original text and the
   * union of the matches redacted, so no replacement can hide another form.
   */
  private static String redactValues(String text, List<String> values) {
    List<String> forms = new ArrayList<>();
    for (String value : values) {
      if (!value.isEmpty()) {
        forms.add(value);
        forms.add(encodeQueryValue(value));
      }
    }
    StringBuilder out = new StringBuilder();
    for (int i = 0; i < text.length();) {
      int stop = reach(text, i, forms);
      if (stop == i) {
        out.append(text.charAt(i));
        i++;
        continue;
      }
      for (int j = i + 1; j < stop; j++) {
        stop = Math.max(stop, reach(text, j, forms));
      }
      out.append("[redacted]");
      i = stop;
    }
    return out.toString();
  }

  private static int reach(String text, int at, List<String> forms) {
    int end = at;
    for (String form : forms) {
      if (at + form.length() > end && text.startsWith(form, at)) {
        end = at + form.length();
      }
    }
    return end;
  }

  // Every kind sekreto has. Its Java port reads a store beneath a folder
  // the process may not enter as an empty one, so a weaker store would
  // answer (design 5.2); a definition named for a built-in kind replaces it.
  private static final List<Definition> KINDS = kinds();

  private static List<Definition> kinds() {
    List<Definition> out = new ArrayList<>(Plugins.ALL);
    out.add(Support.providerplugin("file", spec -> {
      String dir = Support.textor(spec.get("dir"), "");
      String prefix = Support.text(spec.get("prefix"));
      return new Reached("file", name -> Paths.get(dir, Sekreto.envkey(name, prefix)), false,
          new Builtins.File(dir, prefix));
    }));
    out.add(Support.providerplugin("dotenv", spec -> {
      String file = Support.textor(spec.get("file"), ".env");
      return new Reached("dotenv", name -> Paths.get(file), true,
          new Builtins.Dotenv(file, Support.text(spec.get("prefix"))));
    }));
    return out;
  }

  /** A store in a file, which fails while the system cannot say whether the file is there. */
  private static final class Reached implements Provider {
    private final String kind;
    private final Function<String, Path> file;
    private final boolean readsonce;
    private final Provider store;
    private boolean read = false;

    Reached(String kind, Function<String, Path> file, boolean readsonce, Provider store) {
      this.kind = kind;
      this.file = file;
      this.readsonce = readsonce;
      this.store = store;
    }

    @Override
    public String lookup(String name) {
      if (!read) {
        Path at = file.apply(name);
        IOException why = refusal(at);
        if (null != why) {
          throw new SekretoError("sekreto: " + kind + " provider cannot read " + at + ": " + why);
        }
      }
      String value = store.lookup(name);
      read = readsonce;
      return value;
    }

    @Override
    public String describe() {
      return store.describe();
    }

    // Null for a file that is there, and for one that is absent or has a
    // plain file in its path.
    private static IOException refusal(Path file) {
      IOException why = null;
      for (Path at = file; null != at; at = at.getParent()) {
        try {
          return Files.readAttributes(at, BasicFileAttributes.class).isDirectory() ? why : null;
        } catch (NoSuchFileException err) {
          return null;
        } catch (IOException err) {
          why = null == why ? err : why;
        }
      }
      return why;
    }
  }

  /**
   * Providers arrive in sekreto's own declarative ProviderSpec form, as
   * the profile resolver gives them (design 5.2) - station neither extends
   * nor validates it, so every provider sekreto gains is available the day
   * it lands.
   */
  public SecretBroker(Object providerSpecs) {
    // One Options, not makechain + chainnames + the three-argument
    // constructor: sekreto folded the named-chain pair into the
    // constructor when its provider kinds moved onto voxgig/plugin
    // (sekreto 43eb579). The store name a chain entry answers to is now
    // carried in the spec itself, so the names no longer travel beside
    // the chain. Caching stays on - it is the default, which is what the
    // old `true` asked for.
    //
    // Every kind, because a control surface does not get to choose the
    // chain: the profile does, at run time, and station must honour any
    // kind a station.json names. sekreto's split put everything except
    // dotenv/env/file/memory behind a plugin definition the caller passes
    // in, so without this a profile naming `hashicorp` - or `minivault` -
    // fails at open() with "unknown provider kind". Same call as the go
    // port's plugins.All(), for the same reason.
    this.sekreto = new Sekreto(new Sekreto.Options()
        .plugins(KINDS)
        .providers(providerSpecs));
  }

  public synchronized void hoist(String instance, String value) {
    hoist(instance, value, 0);
  }

  public synchronized void hoist(String instance, String value, int index) {
    overrides.computeIfAbsent(instance, k -> new LinkedHashMap<>()).put(index, value);
    hold(value);
  }

  public synchronized boolean hoisted(String instance) {
    return hoisted(instance, 0);
  }

  public synchronized boolean hoisted(String instance, int index) {
    Map<Integer, String> own = overrides.get(instance);
    return null != own && null != own.get(index);
  }

  /** A value the scrub keeps out of events and errors, never placed. */
  public synchronized void hold(String value) {
    if (null != value && !value.isEmpty() && !held.contains(value)) {
      held.add(value);
    }
  }

  /**
   * Resolve the value for a plugin's secret name. Misses and store errors
   * keep sekreto's distinction (design 5.2): a miss is
   * station_secret_no_value, a store that could not answer is
   * station_secret_error with sekreto's message intact - and never a
   * retry against a weaker store (sekreto owns the chain).
   *
   * <p>OVERRIDES ARE KEYED BY INSTANCE; THE RESOLUTION CACHE IS KEYED BY
   * SECRET NAME (design 5.3). A hoisted credential belongs to the one
   * instance it was resident in, but a resolved VALUE belongs to the name
   * it was resolved for - so several instances sharing one api-level
   * `secret` cost one lookup rather than one each, and every client an
   * auto-tagged create() produces shares the declared instance's entry
   * instead of re-resolving per request. Keying the cache by instance
   * instead is the defect this replaces: at 26 instances over 20 apis it
   * turns one store round-trip into 26.
   */
  public synchronized String value(String instance, String name) {
    return value(instance, name, 0);
  }

  public synchronized String value(String instance, String name, int index) {
    Map<Integer, String> own = overrides.get(instance);
    String override = null == own ? null : own.get(index);
    if (null != override) {
      return override;
    }

    String cached = cache.get(name);
    if (null != cached) {
      return cached;
    }

    String value;
    try {
      value = sekreto.get(name);
    } catch (SekretoError err) {
      String message = null == err.getMessage() ? "" : err.getMessage();
      if (message.contains("unknown secret")) {
        throw new StationError("station_secret_no_value",
            "no store had \"" + name + "\" for plugin \"" + instance + "\"");
      }
      throw new StationError("station_secret_error", message);
    }

    cache.put(name, value);
    hold(value);
    return value;
  }

  /**
   * Exact-value scrub, deliberately WITHOUT sekreto's four-character
   * readability floor (design 7 as revised): on boundaries where the
   * promise is absolute, every held value is scrubbed whatever its
   * length. sekreto's own redact() runs after, covering values resolved by
   * the underlying instance that station never held; run first, its
   * raw-value replacement could split an encoded form.
   */
  public synchronized String scrub(String text) {
    return sekreto.redact(redactValues(null == text ? "" : text, held));
  }

  /**
   * Drop caches so the next resolve asks the stores again (rotation
   * support rides on sekreto's refresh, design 5.3).
   */
  public synchronized void refresh() {
    cache.clear();
    sekreto.refresh();
  }
}
