// RFC 8259 JSON, checked strictly before sekreto's reader decodes it. That
// reader never throws and answers whatever it can read, so `{"a": 1,`
// would load as a config; csharp checks with the BCL's JsonDocument for
// the same reason, and java's standard library has no parser to ask.

package com.voxgig.station;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

final class StrictJson {
  private static final int MAX_DEPTH = 512;
  private static final String HEX = "0123456789abcdefABCDEF";

  private final String text;
  private int at;
  private int depth;

  private StrictJson(String text) {
    this.text = text;
  }

  /** Returns when the text is a JSON value with nothing after it; else throws, saying where. */
  static void check(String text) {
    parse(text);
  }

  /**
   * The value, as the SDKs' own reader gives one: a whole number as a Long
   * where it fits, else a Double. Throws as check() does.
   */
  static Object parse(String text) {
    StrictJson json = new StrictJson(text);
    json.space();
    Object out = json.value();
    json.space();
    if (json.at < text.length()) {
      throw json.fail("unexpected text after the value");
    }
    return out;
  }

  private IllegalArgumentException fail(String what) {
    return new IllegalArgumentException(what + " at offset " + at);
  }

  private boolean next(char c) {
    return at < text.length() && c == text.charAt(at);
  }

  private boolean digit() {
    return at < text.length() && '0' <= text.charAt(at) && '9' >= text.charAt(at);
  }

  private void expect(char c) {
    if (!next(c)) {
      throw fail(at < text.length() ? "expected '" + c + "'" : "unexpected end of text");
    }
    at++;
  }

  private void space() {
    while (next(' ') || next('\t') || next('\n') || next('\r')) {
      at++;
    }
  }

  private Object value() {
    if (at >= text.length()) {
      throw fail("unexpected end of text");
    }
    char c = text.charAt(at);
    if ('{' == c || '[' == c) {
      if (MAX_DEPTH < ++depth) {
        throw fail("nested too deeply");
      }
      Object out = '{' == c ? object() : array();
      depth--;
      return out;
    }
    if ('"' == c) {
      return string();
    }
    if ('-' == c || ('0' <= c && '9' >= c)) {
      return number();
    }
    if ('t' == c) {
      word("true");
      return Boolean.TRUE;
    }
    if ('f' == c) {
      word("false");
      return Boolean.FALSE;
    }
    word("null");
    return null;
  }

  private void word(String word) {
    if (!text.startsWith(word, at)) {
      throw fail("unexpected character");
    }
    at += word.length();
  }

  private Map<String, Object> object() {
    Map<String, Object> out = new LinkedHashMap<>();
    at++;
    space();
    if (next('}')) {
      at++;
      return out;
    }
    while (true) {
      space();
      if (!next('"')) {
        throw fail(at < text.length() ? "expected a string key" : "unexpected end of text");
      }
      String key = string();
      space();
      expect(':');
      space();
      out.put(key, value());
      space();
      if (!next(',')) {
        expect('}');
        return out;
      }
      at++;
    }
  }

  private List<Object> array() {
    List<Object> out = new ArrayList<>();
    at++;
    space();
    if (next(']')) {
      at++;
      return out;
    }
    while (true) {
      space();
      out.add(value());
      space();
      if (!next(',')) {
        expect(']');
        return out;
      }
      at++;
    }
  }

  private String string() {
    StringBuilder out = new StringBuilder();
    at++;
    while (at < text.length()) {
      char c = text.charAt(at++);
      if ('"' == c) {
        return out.toString();
      }
      if (0x20 > c) {
        throw fail("unescaped control character in a string");
      }
      out.append('\\' == c ? escape() : c);
    }
    throw fail("unterminated string");
  }

  private char escape() {
    if (at >= text.length()) {
      throw fail("unterminated string");
    }
    char e = text.charAt(at++);
    if ('u' == e) {
      int code = 0;
      for (int i = 0; i < 4; i++) {
        int digit = at < text.length() ? HEX.indexOf(text.charAt(at)) : -1;
        if (0 > digit) {
          throw fail("bad \\u escape");
        }
        code = code * 16 + (15 < digit ? digit - 6 : digit);
        at++;
      }
      return (char) code;
    }
    int known = "\"\\/bfnrt".indexOf(e);
    if (0 > known) {
      throw fail("bad escape");
    }
    return "\"\\/\b\f\n\r\t".charAt(known);
  }

  private Number number() {
    int start = at;
    if (next('-')) {
      at++;
    }
    if (next('0')) {
      at++;
    } else if (digit()) {
      while (digit()) {
        at++;
      }
    } else {
      throw fail("expected a digit");
    }
    boolean whole = true;
    if (next('.')) {
      whole = false;
      at++;
      digits();
    }
    if (next('e') || next('E')) {
      whole = false;
      at++;
      if (next('+') || next('-')) {
        at++;
      }
      digits();
    }
    String token = text.substring(start, at);
    if (whole) {
      try {
        return Long.parseLong(token);
      } catch (NumberFormatException err) {
        return Double.parseDouble(token);
      }
    }
    return Double.parseDouble(token);
  }

  private void digits() {
    if (!digit()) {
      throw fail("expected a digit");
    }
    while (digit()) {
      at++;
    }
  }
}
