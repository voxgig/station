// The library's half of the wire (docs/design/station-attach.md), a port of
// typescript/src/attach.ts, which is canonical. The decisions are pure, so
// the corpus's `degrade`, `envelope` and `redact` sections run them as they
// are; ProxyLink.java holds the link itself.

package com.voxgig.station;

import java.io.File;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.math.MathContext;
import java.math.RoundingMode;
import java.net.URI;
import java.net.URISyntaxException;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.TreeSet;
import java.util.regex.Pattern;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import javax.xml.XMLConstants;
import javax.xml.parsers.DocumentBuilder;
import javax.xml.parsers.DocumentBuilderFactory;
import org.w3c.dom.Element;
import org.w3c.dom.Node;
import org.xml.sax.ErrorHandler;
import org.xml.sax.SAXParseException;

@SuppressWarnings("unchecked")
public final class Attach {

  public static final String PROTOCOL = "1";
  public static final String DEFAULT_URL = "http://127.0.0.1:8299";

  // Milliseconds, as the canonical's are.
  public static final int PROBE_TIMEOUT = 1000;
  public static final int ATTACH_WAIT = 3000;
  public static final int CALL_TIMEOUT = 5000;
  // The proxy's own upstream timeout is 30s; a relayed body may run past this.
  public static final int FORWARD_TIMEOUT = 35000;
  public static final int FLUSH_DELAY = 250;
  public static final int QUEUE_MAX = 1000;
  public static final int CLOSE_WAIT = 1000;
  public static final int BACKOFF_MIN = 1000;
  public static final int BACKOFF_MAX = 30000;
  // The proxy holds a long-poll for 25s by default.
  public static final int POLL_TIMEOUT = 35000;

  private static final Pattern PROOF_RE = Pattern.compile("[0-9a-f]{64}");
  private static final Pattern DIGITS_RE = Pattern.compile("[0-9]+");
  private static final Pattern PORT_RE = Pattern.compile("[0-9]{0,5}");

  private Attach() {}

  /** Where the link starts, before any probe answers: off, probing, or solo with a cause. */
  public static final class Opening {
    public final String link;
    public final String url;
    public final String cause;

    Opening(String link, String url, String cause) {
      this.link = link;
      this.url = url;
      this.cause = cause;
    }
  }

  /** The probe's answer; a null Health is no answer at all. */
  public static final class Health {
    public final int status;
    public final String proof;
    public final String body;

    public Health(int status, String proof, String body) {
      this.status = status;
      this.proof = proof;
      this.body = body;
    }
  }

  /** Attached, or solo with a cause. */
  public static final class Verdict {
    public final String link;
    public final String cause;

    Verdict(String link, String cause) {
      this.link = link;
      this.cause = cause;
    }
  }

  /** What route, aside and after decide; only the set fields apply. */
  public static final class Decision {
    public final String then;
    public final String raise;
    public final boolean warn;
    public final boolean detach;

    Decision(String then, String raise, boolean warn, boolean detach) {
      this.then = then;
      this.raise = raise;
      this.warn = warn;
      this.detach = detach;
    }

    static Decision then(String then) {
      return new Decision(then, null, false, false);
    }

    static Decision raise(String code) {
      return new Decision(null, code, false, false);
    }
  }

  /** A forward that did not answer: refused with a code, or lost. */
  public static final class Outcome {
    public final String refused;
    public final boolean lost;
    public final boolean delivered;

    private Outcome(String refused, boolean lost, boolean delivered) {
      this.refused = refused;
      this.lost = lost;
      this.delivered = delivered;
    }

    public static Outcome refused(String code) {
      return new Outcome(code, false, false);
    }

    public static Outcome lost(boolean delivered) {
      return new Outcome(null, true, delivered);
    }
  }

  public static final class ProbeCall {
    public final String method;
    public final String path;
    public final Map<String, String> headers;

    ProbeCall(String method, String path, Map<String, String> headers) {
      this.method = method;
      this.path = path;
      this.headers = headers;
    }
  }

  /** The proxy's answer to a forward, by kind: response, refused or lost. */
  public static final class Answer {
    public final String kind;
    public final int status;
    public final List<String[]> headers;
    public final boolean empty;
    public final String code;
    public final String message;

    Answer(String kind, int status, List<String[]> headers, boolean empty,
        String code, String message) {
      this.kind = kind;
      this.status = status;
      this.headers = headers;
      this.empty = empty;
      this.code = code;
      this.message = message;
    }
  }

  /**
   * An attached operation's headers and what Station-Redact and
   * Station-Credential carry, or a gap.
   */
  public static final class Placement {
    public final String gap;
    public final Map<String, Object> headers;
    public final List<String> redact;
    public final String credential;

    Placement(String gap, Map<String, Object> headers, List<String> redact, String credential) {
      this.gap = gap;
      this.headers = headers;
      this.redact = redact;
      this.credential = credential;
    }
  }

  public static Path tokenPath() {
    return Paths.get(System.getProperty("user.home"), ".voxgig", "station", "token");
  }

  public static String proof(String token, String nonce) {
    try {
      Mac mac = Mac.getInstance("HmacSHA256");
      mac.init(new SecretKeySpec(token.getBytes(StandardCharsets.UTF_8), "HmacSHA256"));
      return hex(mac.doFinal(nonce.getBytes(StandardCharsets.UTF_8)));
    } catch (GeneralSecurityException err) {
      throw new IllegalStateException(err);
    }
  }

  /**
   * The `app` a registration names: the artifactId of the nearest pom.xml up
   * from the application root, within its repository, else the main jar's
   * or class's name. A pom is read, never evaluated.
   */
  public static String appName(String root, String main) {
    File folder = new File(null == root ? "." : root).getAbsoluteFile();
    while (null != folder) {
      String name = artifactId(new File(folder, "pom.xml"));
      if (null != name) {
        return name;
      }
      if (new File(folder, ".git").exists()) {
        break;
      }
      folder = folder.getParentFile();
    }
    return null == main ? "" : new File(main).getName();
  }

  /** What the JVM was asked to run: its jar, else its main class. */
  public static String mainName() {
    String command = System.getProperty("sun.java.command", "").trim();
    return command.isEmpty() ? "" : command.split("\\s+", 2)[0];
  }

  /** Design 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback. */
  public static String discover(String proxy, String env) {
    if (!"auto".equals(proxy) && !"require".equals(proxy)) {
      return proxy;
    }
    return null != env && !env.isEmpty() ? env : DEFAULT_URL;
  }

  /** station-attach.md §1: where the link starts. */
  public static Opening opening(String proxy, String env, boolean token) {
    if ("off".equals(proxy)) {
      return new Opening("off", null, null);
    }
    String base = discover(proxy, env);
    if (null == httpBase(base)) {
      return new Opening("solo", base, "not found: \"" + base + "\" is not an http(s) URL");
    }
    if (token) {
      return new Opening("probing", base, null);
    }
    return new Opening("solo", base, "not found");
  }

  /** station-attach.md §1: the probe carries a nonce for the proof, and no token. */
  public static ProbeCall probeRequest(String token, String nonce) {
    String path = "/v1/health?nonce=" + nonce;
    return new ProbeCall("GET", path, wireHeaders(token, path, null));
  }

  /** station-attach.md §1: the link after the probe's answer, or after none. */
  public static Verdict verdict(String token, String nonce, Health health) {
    if (null == health) {
      return new Verdict("solo", "not found");
    }
    if (401 == health.status || 403 == health.status) {
      return new Verdict("solo", "auth failed");
    }
    String[] failure = wireError(health.body);
    if (null != failure && "station_protocol".equals(failure[0])) {
      return new Verdict("solo", "protocol " + PROTOCOL + " not accepted");
    }
    if (null == health.proof || !PROOF_RE.matcher(health.proof).matches()
        || !MessageDigest.isEqual(health.proof.getBytes(StandardCharsets.UTF_8),
            proof(token, nonce).getBytes(StandardCharsets.UTF_8))) {
      return new Verdict("solo", "proof-of-token failed");
    }
    return new Verdict("attached", null);
  }

  /** station-attach.md §1 and §4: how one operation goes, by the link's state. */
  public static Decision route(String proxy, String link, String rung, boolean live) {
    if ("attached".equals(link)) {
      return Decision.then(live ? "forward" : "direct");
    }
    if (!"require".equals(proxy) && !(live && "R2".equals(rung))) {
      return Decision.then("direct");
    }
    if ("probing".equals(link)) {
      return Decision.then("wait");
    }
    return Decision.raise("station_no_proxy");
  }

  /** station-attach.md §7: an operation the envelope cannot carry. */
  public static Decision aside(String proxy, String rung) {
    if (strict(proxy, rung)) {
      return Decision.raise("station_no_proxy");
    }
    return new Decision("direct", null, true, false);
  }

  /** station-attach.md §5 and §6: what is left after a forward that did not answer. */
  public static Decision after(String proxy, String rung, int attempt, Outcome outcome) {
    boolean strictly = strict(proxy, rung);
    if (outcome.lost) {
      if (strictly) {
        return new Decision(null, "station_no_proxy", false, true);
      }
      return new Decision(outcome.delivered ? "transport" : "direct", null, false, true);
    }
    String code = outcome.refused;
    if (0 == attempt
        && ("station_no_session".equals(code) || "station_grant_expired".equals(code))) {
      return Decision.then("renew");
    }
    if ("station_upstream".equals(code)) {
      return Decision.then("transport");
    }
    if (StationError.isKnownCode(code)) {
      return Decision.raise(code);
    }
    if ("station_forward_invalid".equals(code) || "station_register_invalid".equals(code)) {
      return Decision.raise("station_protocol");
    }
    if (strictly) {
      return new Decision(null, "station_no_proxy", false, true);
    }
    return new Decision("direct", null, false, true);
  }

  /** station-attach.md §6: under auto, a link that never attached is not probed again. */
  public static boolean reprobes(String proxy, boolean ever) {
    return ever || "require".equals(proxy);
  }

  /** The reprobe backoff of station-attach.md §6. */
  public static int nextBackoff(int wait) {
    return Math.min(wait * 2, BACKOFF_MAX);
  }

  /**
   * station-attach.md §4 and §7: an attached operation's headers, and what
   * Station-Redact and Station-Credential carry.
   */
  public static Placement placed(String rung, String fullurl, Map<String, Object> headers,
      String placeholder, String value, Object carries) {
    boolean urls = carried(carries, "url");
    if ("R1".equals(rung)) {
      SecretBroker.Substituted sent =
          SecretBroker.substitute(fullurl, headers, placeholder, value);
      boolean query = !sent.url.equals(fullurl);
      if (query && !urls) {
        return new Placement("url", null, null, null);
      }
      List<String> changed = new ArrayList<>();
      if (null != headers) {
        for (Map.Entry<String, Object> header : headers.entrySet()) {
          if (header.getValue() instanceof String
              && !header.getValue().equals(sent.headers.get(header.getKey()))) {
            changed.add(header.getKey());
          }
        }
      }
      return new Placement(null, sent.headers, redactNames(changed), query ? value : null);
    }
    if ("R2".equals(rung) && !urls
        && !SecretBroker.substitute(fullurl, null, placeholder, "\u0000").url.equals(fullurl)) {
      return new Placement("url", null, null, null);
    }
    Map<String, Object> copied = null == headers ? new LinkedHashMap<>() : new LinkedHashMap<>(headers);
    return new Placement(null, copied, new ArrayList<>(), null);
  }

  /**
   * station-attach.md §4: protocol 1's envelope, or null for a body it
   * cannot carry. The body is a string, or {base64}.
   */
  public static Map<String, Object> envelopeOf(String fullurl, String method,
      Map<String, Object> headers, Object body, Object carries) {
    Object sent = envelopeBody(body, carried(carries, "body"));
    if (null == sent) {
      return null;
    }
    Map<String, Object> out = new LinkedHashMap<>();
    out.put("url", fullurl);
    out.put("method", null == method || method.isEmpty()
        ? "GET" : method.toUpperCase(Locale.ROOT));
    out.put("headers", envelopeHeaders(headers));
    out.put("body", sent);
    return out;
  }

  /** station-attach.md §2: does the binding say the proxy carries this? */
  public static boolean carried(Object carries, String what) {
    return carries instanceof List && ((List<Object>) carries).contains(what);
  }

  /**
   * station-attach.md §4: the headers one POST /v1/forward adds. A null
   * grant or credential is none.
   */
  public static Map<String, String> forwardHeaders(String session, String instance,
      String corr, String grant, List<String> redact, String credential) {
    Map<String, String> headers = new LinkedHashMap<>();
    headers.put("station-session", session);
    headers.put("station-plugin", instance);
    headers.put("content-type", "application/json");
    if (null != corr && !corr.isEmpty()) {
      headers.put("station-corr", corr);
    }
    if (null != grant) {
      headers.put("station-grant", grant);
    }
    List<String> names = redactNames(null == redact ? List.of() : redact);
    if (!names.isEmpty()) {
      headers.put("station-redact", String.join(", ", names));
    }
    if (null != credential) {
      headers.put("station-credential", SecretBroker.encodeQueryValue(credential));
    }
    return headers;
  }

  /** §8.1: every call names the protocol, and every call but the probe carries the token. */
  public static Map<String, String> wireHeaders(String token, String path,
      Map<String, String> headers) {
    Map<String, String> all = null == headers ? new LinkedHashMap<>() : new LinkedHashMap<>(headers);
    all.put("station-protocol", PROTOCOL);
    if (!path.startsWith("/v1/health")) {
      all.put("authorization", "Bearer " + token);
    }
    return all;
  }

  /**
   * station-attach.md §4 and §5: the proxy's answer to a forward, from its
   * raw header pairs, flattened.
   */
  public static Answer answerOf(List<String> raw, byte[] body) {
    String text = rawHeader(raw, "station-status");
    if (null == text) {
      String[] failure = null == body ? null : wireError(new String(body, StandardCharsets.UTF_8));
      if (null != failure) {
        return new Answer("refused", 0, null, false, failure[0], failure[1]);
      }
      return new Answer("lost", 0, null, false, null, null);
    }
    int status = 0;
    if (DIGITS_RE.matcher(text).matches()) {
      BigInteger number = new BigInteger(text);
      status = 0 > number.compareTo(BigInteger.valueOf(1000)) ? number.intValue() : 0;
    }
    if (!(200 <= status && status <= 599)) {
      return new Answer("refused", 0, null, false, "station_upstream",
          "upstream status " + text + " cannot be carried");
    }
    List<String[]> headers = new ArrayList<>();
    for (int i = 0; i + 1 < raw.size(); i += 2) {
      String name = raw.get(i).toLowerCase(Locale.ROOT);
      if (name.startsWith("station-up-")) {
        headers.add(new String[] {name.substring("station-up-".length()), raw.get(i + 1)});
      }
    }
    return new Answer("response", status, headers,
        204 == status || 205 == status || 304 == status, null, null);
  }

  /** The token the daemon wrote, or null for none. */
  public static String readToken() {
    try {
      String token = utf8(Files.readAllBytes(tokenPath()));
      if (null == token) {
        return null;
      }
      token = token.strip();
      return token.isEmpty() ? null : token;
    } catch (Exception err) {
      return null;
    }
  }

  /** The value as JSON in insertion order, numbers and strings as JSON.stringify writes them. */
  public static String json(Object value) {
    StringBuilder out = new StringBuilder();
    writeJson(value, out);
    return out.toString();
  }

  /** The JSON text as plain values, or null for text that is not strictly JSON. */
  static Object parseJson(String text) {
    try {
      return StrictJson.parse(text);
    } catch (IllegalArgumentException err) {
      return null;
    }
  }

  // R2 and `require` never send around the proxy.
  static boolean strict(String proxy, String rung) {
    return "require".equals(proxy) || "R2".equals(rung);
  }

  /** The parts of an http(s) URL the link connects to. */
  static final class Base {
    final boolean secure;
    final String host;
    final int port;
    final String authority;
    final String path;

    Base(boolean secure, String host, int port, String authority, String path) {
      this.secure = secure;
      this.host = host;
      this.port = port;
      this.authority = authority;
      this.path = path;
    }
  }

  // URI reads a host such as station_proxy as a registry name, with no host
  // or port of its own, so the authority is read here.
  static Base httpBase(String text) {
    if (null == text) {
      return null;
    }
    URI uri;
    try {
      uri = new URI(text);
    } catch (URISyntaxException err) {
      return null;
    }
    String scheme = null == uri.getScheme() ? "" : uri.getScheme().toLowerCase(Locale.ROOT);
    String authority = uri.getRawAuthority();
    if (!("http".equals(scheme) || "https".equals(scheme)) || null == authority) {
      return null;
    }
    String hostport = authority.substring(authority.lastIndexOf('@') + 1);
    int colon = hostport.lastIndexOf(':');
    boolean ported = colon > hostport.lastIndexOf(']');
    String host = ported ? hostport.substring(0, colon) : hostport;
    String port = ported ? hostport.substring(colon + 1) : "";
    if (host.isEmpty() || !PORT_RE.matcher(port).matches()) {
      return null;
    }
    int number = port.isEmpty() ? ("https".equals(scheme) ? 443 : 80) : Integer.parseInt(port);
    if (65535 < number) {
      return null;
    }
    String path = null == uri.getRawPath() ? "" : uri.getRawPath().replaceAll("/+$", "");
    return new Base("https".equals(scheme), host, number, hostport, path);
  }

  // The proxy reads the names case-insensitively; one spelling and order keeps
  // ports alike.
  static List<String> redactNames(List<String> names) {
    TreeSet<String> out = new TreeSet<>();
    for (String name : names) {
      out.add(name.toLowerCase(Locale.ROOT));
    }
    return new ArrayList<>(out);
  }

  // Text travels as a JSON string, and so do bytes that are UTF-8, byte order
  // mark included; other bytes only as base64, and a stream not at all.
  static Object envelopeBody(Object body, boolean bytesCarried) {
    if (null == body) {
      return "";
    }
    if (body instanceof String) {
      return body;
    }
    if (body instanceof byte[]) {
      String text = utf8((byte[]) body);
      if (null != text) {
        return text;
      }
      if (bytesCarried) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("base64", Base64.getEncoder().encodeToString((byte[]) body));
        return out;
      }
    }
    return null;
  }

  // The proxy's client negotiates compression itself and hands back plain bytes.
  static Map<String, Object> envelopeHeaders(Map<String, Object> headers) {
    Map<String, Object> out = new LinkedHashMap<>();
    if (null == headers) {
      return out;
    }
    for (Map.Entry<String, Object> header : headers.entrySet()) {
      Object raw = header.getValue();
      if (null == raw || "accept-encoding".equals(header.getKey().toLowerCase(Locale.ROOT))) {
        continue;
      }
      if (raw instanceof List) {
        List<String> texts = new ArrayList<>();
        for (Object item : (List<Object>) raw) {
          texts.add(stringText(item));
        }
        out.put(header.getKey(), texts);
      } else {
        out.put(header.getKey(), stringText(raw));
      }
    }
    return out;
  }

  // What String(value) gives in JavaScript, for a value JSON can hold.
  static String stringText(Object raw) {
    if (raw instanceof Number) {
      return numberText((Number) raw);
    }
    if (raw instanceof List) {
      List<String> texts = new ArrayList<>();
      for (Object one : (List<Object>) raw) {
        texts.add(null == one ? "" : stringText(one));
      }
      return String.join(",", texts);
    }
    return raw instanceof Map ? "[object Object]" : String.valueOf(raw);
  }

  // The Number::toString of the canonical's language, of the double nearest
  // the number.
  static String numberText(Number raw) {
    double value = raw.doubleValue();
    if (Double.isNaN(value)) {
      return "NaN";
    }
    if (Double.isInfinite(value)) {
      return 0 < value ? "Infinity" : "-Infinity";
    }
    if (0 == value) {
      return "0";
    }
    BigDecimal shortest = shortestDecimal(Math.abs(value)).stripTrailingZeros();
    String digits = shortest.unscaledValue().toString();
    int k = digits.length();
    int point = k - shortest.scale();
    String sign = 0 > value ? "-" : "";
    if (k <= point && point <= 21) {
      return sign + digits + "0".repeat(point - k);
    }
    if (0 < point && point <= 21) {
      return sign + digits.substring(0, point) + "." + digits.substring(point);
    }
    if (-6 < point && point <= 0) {
      return sign + "0." + "0".repeat(-point) + digits;
    }
    int exponent = point - 1;
    return sign + digits.charAt(0) + (1 < k ? "." + digits.substring(1) : "")
        + "e" + (0 <= exponent ? "+" : "-") + Math.abs(exponent);
  }

  // The fewest digits that read back as the double, and of those the nearest,
  // which Double.toString does not always give. At a power of two the gap
  // below is half the gap above, so they can lie in the next decimal up.
  private static BigDecimal shortestDecimal(double size) {
    BigDecimal exact = new BigDecimal(size);
    for (int places = 1; ; places++) {
      BigDecimal near = exact.round(new MathContext(places, RoundingMode.HALF_EVEN));
      if (size == near.doubleValue()) {
        return near;
      }
      BigDecimal up = near.add(near.ulp());
      if (0 > near.compareTo(exact) && size == up.doubleValue()) {
        return up;
      }
    }
  }


  static String rawHeader(List<String> raw, String name) {
    for (int i = 0; i + 1 < raw.size(); i += 2) {
      if (raw.get(i).toLowerCase(Locale.ROOT).equals(name)) {
        return raw.get(i + 1);
      }
    }
    return null;
  }

  // {code, message} of a proxy's refusal, or null for a body that is not one.
  static String[] wireError(String body) {
    Object failure = Descriptor.getprop(null == body ? null : parseJson(body), "error");
    Object code = Descriptor.getprop(failure, "code");
    if (!(code instanceof String)) {
      return null;
    }
    Object message = Descriptor.getprop(failure, "message");
    return new String[] {(String) code, message instanceof String ? (String) message : ""};
  }

  static String utf8(byte[] bytes) {
    try {
      return StandardCharsets.UTF_8.newDecoder()
          .onMalformedInput(CodingErrorAction.REPORT)
          .onUnmappableCharacter(CodingErrorAction.REPORT)
          .decode(ByteBuffer.wrap(bytes)).toString();
    } catch (CharacterCodingException err) {
      return null;
    }
  }

  static String hex(byte[] bytes) {
    StringBuilder out = new StringBuilder();
    for (byte b : bytes) {
      out.append(Character.forDigit((b >> 4) & 0xF, 16)).append(Character.forDigit(b & 0xF, 16));
    }
    return out.toString();
  }

  private static String artifactId(File pom) {
    if (!pom.isFile()) {
      return null;
    }
    try {
      DocumentBuilderFactory factory = DocumentBuilderFactory.newInstance();
      factory.setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true);
      factory.setFeature("http://apache.org/xml/features/disallow-doctype-decl", true);
      factory.setXIncludeAware(false);
      factory.setExpandEntityReferences(false);
      DocumentBuilder builder = factory.newDocumentBuilder();
      builder.setErrorHandler(new ErrorHandler() {
        public void warning(SAXParseException err) {}

        public void error(SAXParseException err) throws SAXParseException {
          throw err;
        }

        public void fatalError(SAXParseException err) throws SAXParseException {
          throw err;
        }
      });
      Element project = builder.parse(pom).getDocumentElement();
      for (Node child = project.getFirstChild(); null != child; child = child.getNextSibling()) {
        if (Node.ELEMENT_NODE == child.getNodeType() && "artifactId".equals(child.getNodeName())) {
          String name = child.getTextContent().strip();
          return name.isEmpty() ? null : name;
        }
      }
    } catch (Exception err) {
      return null;
    }
    return null;
  }

  private static void writeJson(Object value, StringBuilder out) {
    if (null == value) {
      out.append("null");
    } else if (value instanceof String) {
      quote((String) value, out);
    } else if (value instanceof Boolean) {
      out.append(value);
    } else if (value instanceof Number) {
      double num = ((Number) value).doubleValue();
      out.append(Double.isNaN(num) || Double.isInfinite(num) ? "null" : numberText((Number) value));
    } else if (value instanceof Map) {
      out.append('{');
      boolean first = true;
      for (Map.Entry<Object, Object> entry : ((Map<Object, Object>) value).entrySet()) {
        if (!first) {
          out.append(',');
        }
        first = false;
        quote(String.valueOf(entry.getKey()), out);
        out.append(':');
        writeJson(entry.getValue(), out);
      }
      out.append('}');
    } else if (value instanceof List) {
      out.append('[');
      boolean first = true;
      for (Object item : (List<Object>) value) {
        if (!first) {
          out.append(',');
        }
        first = false;
        writeJson(item, out);
      }
      out.append(']');
    } else {
      quote(String.valueOf(value), out);
    }
  }

  // JSON.stringify's escapes, a lone surrogate included.
  static void quote(String text, StringBuilder out) {
    out.append('"');
    for (int i = 0; i < text.length(); i++) {
      char c = text.charAt(i);
      boolean paired = Character.isHighSurrogate(c) && i + 1 < text.length()
          && Character.isLowSurrogate(text.charAt(i + 1));
      if (paired) {
        out.append(c).append(text.charAt(++i));
      } else if ('"' == c) {
        out.append("\\\"");
      } else if ('\\' == c) {
        out.append("\\\\");
      } else if ('\b' == c) {
        out.append("\\b");
      } else if ('\f' == c) {
        out.append("\\f");
      } else if ('\n' == c) {
        out.append("\\n");
      } else if ('\r' == c) {
        out.append("\\r");
      } else if ('\t' == c) {
        out.append("\\t");
      } else if (0x20 > c || Character.isSurrogate(c)) {
        out.append(String.format("\\u%04x", (int) c));
      } else {
        out.append(c);
      }
    }
    out.append('"');
  }
}
