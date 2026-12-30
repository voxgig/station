// voxgig/station - C++ port (one header, C++17).
//
// A port of the canonical TypeScript implementation (typescript/src/);
// behaviour must match, case for case, through the shared conformance
// corpus (spec/station.json, run via voxgig/omni).
//
// TWO RUNTIME DEPENDENCIES. voxgig/struct validates the config grammar
// at open() (design 4). It is header-only and VENDORED, like this
// library - see the include below. voxgig/plugin holds the ref grammar,
// the feature order and the option ladder, in five sources of its C++
// port that a program links - see the includes below. Secrets resolve
// through the sekreto a generated SDK compiles for its own `secrets`
// feature, and are env-only, said at runtime, where there is none.
//
// THE CONFIG SHAPE IS DATA, and `spec/config-shape.json` is the copy
// every port reads. A vendored library inside a compiled SDK cannot see
// `spec/` at run time, so this header carries a MIRROR of it, in the
// generated region below `config_shape_json()`. It lives INSIDE the one
// header rather than beside it because "one header, one file" is this
// port's vendoring contract; `make sync-shape` regenerates it and
// test/unit.cpp fails on drift.
//
// TIER C SCOPE (design station.md 2.2, 10.1): solo mode only - no wire
// client, no proxy attachment. `proxy: "require"` therefore fails on the
// operation path with station_no_proxy (design 2.1/14), and `auto`
// degrades to solo with one warning event.
//
// SECRETS (design station.md 2.2): resolved through sekreto where it is
// compiled in (VXSTN_SEKRETO, below). Without it the chain's env stores
// answer alone, under envkey(name), said by a warning at open() and by
// status().secrets == "env-only"; a lookup reaching a store of another
// kind fails rather than read a weaker one in its place.
//
// ONE HEADER, TWO HALVES. The first half is the self-contained core
// (identity rules, canonical serializer, descriptor normalizer, profile
// resolution, event ring, env-only secret broker, the Station hub); it
// compiles anywhere and is what the conformance corpus exercises. The
// second half - guarded by `#if defined(SDK_CORE_TYPES_HPP)`, the
// include guard of a generated C++ SDK's core/types.hpp - is the
// SDK-facing seam (options(), feature_binding(), the transport
// middleware) and compiles only inside a generated SDK, where
// sdk::Value and the pipeline types exist. Within one program the
// header is always included the same way (every SDK test TU includes
// the whole SDK first), so the two shapes never mix.
//
// DESIGN DELTA, recorded (station design 3.1 lists inverted binding for
// static languages): the C++ SDK target deliberately does not wire
// `options.extend` (no extend-list-in-Value), so connect()/adopt() do
// not exist here and regeneration with the station feature is the only
// retrofit. Binding is st->options() (inverted) or a hand-written
// feature.station.active entry. A C++ options map cannot carry an
// instance handle through the generated clone/merge/validate pipeline,
// so the entry carries a string token instead: the generated
// StationFeature binds to the live station it names, else to the
// AMBIENT one.
//
// VENDORED: generated C++ SDKs receive this file vendored at
// feature/station/voxgig_station.hpp via the sdkgen-station package
// (no C++ package registry exists to declare a dependency in). The copy
// here is canonical - edit here first, then refresh the vendored copy
// byte-identically.

#ifndef VOXGIG_STATION_HPP
#define VOXGIG_STATION_HPP

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <filesystem>
#include <fstream>
#include <functional>
#include <locale.h>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>
#if defined(__APPLE__)
#include <xlocale.h>
#endif

// THE SECOND RUNTIME DEPENDENCY (design station.md 4, 9). Config
// validation is voxgig/struct's - `validate` with an `errs` collection
// so it COLLECTS rather than throwing at the first problem, closed maps
// by default, and `$OPEN` where a foreign grammar passes through - and
// not a second validator written here. It runs at open(), not only
// under test, so it is a runtime dependency and not a test one.
//
// C++ has no package registry, so struct is VENDORED exactly as this
// library is: a generated C++ SDK already carries it (the SDK's own
// `utility/voxgigstruct/`, the precedent VENDORED.md names) beside this
// library's `feature/station/`. In THIS checkout the Makefile puts the
// sibling voxgig/struct's `cpp/src` on the include path, found the way
// every port finds its siblings ($STRUCT_HOME, then a sibling
// directory, then two fixed fallbacks). struct is header-only, so
// there is nothing of it to link.
//
// Included with -isystem here for the same reason the C port compiles
// struct with struct's own flags: -Werror over somebody else's warnings
// is a build that breaks on their next release.
#include "../../utility/voxgigstruct/voxgig_struct.hpp"
#include "../../utility/voxgigstruct/value_io.hpp"

// A generated SDK compiles sekreto for its `secrets` feature where that
// feature's kinds.mk is, beside this file's directory. Every translation
// unit including this header sees the same files, whatever its flags;
// VXSTN_SEKRETO takes a sekreto on the include path instead.
#if defined(__has_include)
#if __has_include("../secrets/kinds.mk") && __has_include("../secrets/sekreto/Sekreto.hpp")
#define VXSTN_SDK_SEKRETO 1
#endif
#endif
#if defined(VXSTN_SDK_SEKRETO)
#include "../secrets/sekreto/Sekreto.hpp"
#ifndef VXSTN_SEKRETO
#define VXSTN_SEKRETO 1
#endif
#elif defined(VXSTN_SEKRETO)
#include "Sekreto.hpp"
#endif

// voxgig/plugin holds the ref grammar, the feature order and the option
// ladder (design 3.3, 6.1, 8.4). Its C++ port is sources, not headers:
// an SDK whose `secrets` build compiles it has it in the archive, and
// station calls that copy. Elsewhere it calls the five sources beside
// this header, which the payload's kinds.mk has the SDK compile, or the
// ones on the include path.
#if defined(VXSTN_SDK_SEKRETO)
#include "../secrets/plugin/config.hpp"
#include "../secrets/plugin/order.hpp"
#include "../secrets/plugin/ref.hpp"
#else
#include "plugin/config.hpp"
#include "plugin/order.hpp"
#include "plugin/ref.hpp"
#endif

namespace vstation {

inline const char* VERSION = "0.6.0";

// ---------------------------------------------------------------------
// Jval - the library's own small JSON value. The station core must
// compile with no SDK present (the corpus runs it standalone), so it
// cannot use the generated SDK's Value; the SDK seam converts at the
// boundary (to_jval, below the guard). Maps preserve insertion order;
// the canonical serializer sorts keys itself (design station.md 4).
// Absent and null are distinct by construction, mirroring ts
// undefined-vs-null: absent map values are dropped by the serializer,
// null is emitted as JSON null.
// ---------------------------------------------------------------------

class Jval {
 public:
  enum class Type { Absent, Null, Bool, Num, Str, List, Map };

  Type type = Type::Absent;
  bool bval = false;
  double nval = 0.0;
  std::string sval;
  std::vector<Jval> lval;
  std::vector<std::pair<std::string, Jval>> mval;

  Jval() = default;

  static Jval absent() { return Jval(); }

  static Jval null() {
    Jval out;
    out.type = Type::Null;
    return out;
  }

  static Jval boolean(bool v) {
    Jval out;
    out.type = Type::Bool;
    out.bval = v;
    return out;
  }

  static Jval num(double v) {
    Jval out;
    out.type = Type::Num;
    out.nval = v;
    return out;
  }

  static Jval str(const std::string& v) {
    Jval out;
    out.type = Type::Str;
    out.sval = v;
    return out;
  }

  static Jval list() {
    Jval out;
    out.type = Type::List;
    return out;
  }

  static Jval map() {
    Jval out;
    out.type = Type::Map;
    return out;
  }

  bool isabsent() const { return Type::Absent == type; }
  bool isnull() const { return Type::Null == type; }
  bool isnone() const { return isabsent() || isnull(); }
  bool isbool() const { return Type::Bool == type; }
  bool isnum() const { return Type::Num == type; }
  bool isstr() const { return Type::Str == type; }
  bool islist() const { return Type::List == type; }
  bool ismap() const { return Type::Map == type; }

  // Read a map entry; absent when missing (or when this is not a map).
  Jval get(const std::string& key) const {
    if (ismap()) {
      for (const auto& entry : mval) {
        if (entry.first == key) {
          return entry.second;
        }
      }
    }
    return Jval::absent();
  }

  bool has(const std::string& key) const {
    if (!ismap()) {
      return false;
    }
    for (const auto& entry : mval) {
      if (entry.first == key) {
        return true;
      }
    }
    return false;
  }

  void set(const std::string& key, const Jval& v) {
    if (Type::Map != type) {
      type = Type::Map;
      bval = false;
      nval = 0.0;
      sval.clear();
      lval.clear();
      mval.clear();
    }
    for (auto& entry : mval) {
      if (entry.first == key) {
        entry.second = v;
        return;
      }
    }
    mval.emplace_back(key, v);
  }

  void push(const Jval& v) {
    if (Type::List != type) {
      type = Type::List;
      bval = false;
      nval = 0.0;
      sval.clear();
      lval.clear();
      mval.clear();
    }
    lval.push_back(v);
  }

  // The string value, or a default for anything else.
  std::string str_or(const std::string& deflt = "") const {
    return isstr() ? sval : deflt;
  }
};

// A truthy non-empty string, or the next candidate (ts `a || b || ''`).
inline std::string first_truthy_str(const Jval& a, const Jval& b,
                                    const std::string& deflt = "") {
  if (a.isstr() && !a.sval.empty()) return a.sval;
  if (b.isstr() && !b.sval.empty()) return b.sval;
  return deflt;
}

// ---------------------------------------------------------------------
// Errors (design station.md 14): <subject>_<condition> house grammar,
// exact strings pinned by the `errors` corpus section.
// ---------------------------------------------------------------------

inline const std::vector<std::string>& known_codes() {
  static const std::vector<std::string> CODES = {
      "station_no_proxy",
      "station_secret_no_value",
      "station_secret_error",
      "station_secret_name",
      "station_host_allow",
      "station_blocked",
      "station_grant_expired",
      "station_wrap_order",
      "station_protocol",
      "station_no_plugin",
      "station_no_entity",
      "station_no_op",
      "station_agent_allow",
      "station_body_limit",
      "station_replay_lossy",
      "station_open_conflict",
      "station_bound_twice",

      // Declarative config (design §6.4). Only the reference ports raise
      // the config-validation codes so far (Stage 1); the catalog is
      // repo-wide, so every port knows them.
      "station_config_invalid",
      "station_config_secret",
      "station_secret_collision",
      "station_feature_reserved",

      // Instances (design §6.4). `as` is a tag, not a free name.
      "station_instance_api",

      // The declarative front door (design §6.4). Availability errors
      // are fatal at first use, not at open().
      "station_no_instance",
      "station_instance_inactive",
      "station_sdk_load",
      "station_no_factory",
      "station_factory_conflict",

      // Features (design §8.4, §8.5).
      "station_feature_unknown",
      "station_feature_option",
      "station_feature_order",

      // The allowlist station enforces itself (design §16).
      "station_op_allow",
      "station_method_allow",
  };
  return CODES;
}

inline bool known_code(const std::string& code) {
  const auto& codes = known_codes();
  return std::find(codes.begin(), codes.end(), code) != codes.end();
}

class StationError : public std::runtime_error {
 public:
  StationError(const std::string& code, const std::string& message)
      : std::runtime_error(code + ": " + message), code_(code), message_(message) {}

  const std::string& code() const { return code_; }
  const std::string& message() const { return message_; }

 private:
  std::string code_;
  std::string message_;
};

// ---------------------------------------------------------------------
// ASCII letters and digits, which <cctype> takes from the locale: in
// Turkish the capital of `i` is not `I`.
// ---------------------------------------------------------------------

namespace ascii {

inline bool digit(char c) {
  return '0' <= c && c <= '9';
}

inline bool capital(char c) {
  return 'A' <= c && c <= 'Z';
}

inline bool letter(char c) {
  return ('a' <= c && c <= 'z') || capital(c);
}

inline char upper(char c) {
  return 'a' <= c && c <= 'z' ? static_cast<char>(c - 'a' + 'A') : c;
}

inline char lower(char c) {
  return capital(c) ? static_cast<char>(c - 'A' + 'a') : c;
}

inline std::string lower(std::string text) {
  std::transform(text.begin(), text.end(), text.begin(), [](char c) { return lower(c); });
  return text;
}

}  // namespace ascii

// ---------------------------------------------------------------------
// Identity: envtoken / secret names (design station.md 5.1)
// ---------------------------------------------------------------------

// The ONLY way to build an env-var token in station, mirroring sdkgen's
// packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
// `secretname` corpus section pins the round-trip against sekreto's
// envkey() and sdkgen's envName() - the one place three grammars meet.
inline std::string envtoken(const std::string& name) {
  std::string out;
  bool gap = false;
  for (char c : name) {
    if (ascii::letter(c) || ascii::digit(c)) {
      if (gap && !out.empty()) {
        out.push_back('_');
      }
      gap = false;
      out.push_back(ascii::upper(c));
    } else {
      gap = true;
    }
  }
  return out;
}

// The default sekreto name for a plugin's credential at `index` (design
// station.md 5.1): envtoken(slug) lowercased, plus '.apikey', or
// '.secret' for the second. envkey() then yields exactly the env var
// the SDK's README documents: gnarly_pets.apikey -> GNARLY_PETS_APIKEY.
inline std::string secretname_default(const std::string& slug, size_t index = 0) {
  return ascii::lower(envtoken(slug)) + (1 == index ? ".secret" : ".apikey");
}

// Best-effort slug from a camel name, for SDKs whose embedded config
// predates main.slug (design station.md 4 legacy sentinels). The hyphen
// caveat is real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT
// 'voxgig-solardemo' - callers surface a warning event when this path
// is taken.
inline std::string legacy_slug(const std::string& name) {
  return ascii::lower(name);
}

// Is this a well-formed secret name? sekreto's grammar: dot-separated
// segments of [a-z0-9_]+ (restated for a station with no sekreto compiled
// in; the grammar is sekreto's, pinned by its spec).
inline bool validname(const std::string& name) {
  if (name.empty()) {
    return false;
  }
  size_t start = 0;
  for (;;) {
    size_t dot = name.find('.', start);
    size_t end = (std::string::npos == dot) ? name.size() : dot;
    if (end == start) {
      return false;
    }
    for (size_t i = start; i < end; i++) {
      unsigned char c = static_cast<unsigned char>(name[i]);
      bool ok = ('a' <= c && c <= 'z') || ('0' <= c && c <= '9') || '_' == c;
      if (!ok) {
        return false;
      }
    }
    if (std::string::npos == dot) {
      return true;
    }
    start = dot + 1;
    if (start >= name.size()) {
      return false;
    }
  }
}

// The environment-variable key for a name: api.token -> API_TOKEN
// (sekreto's envkey mapping - the one store mapping an env-only library
// legitimately carries, because it is the mapping it reads by).
inline std::string envkey(const std::string& name) {
  if (!validname(name)) {
    throw StationError("station_secret_error", "invalid secret name: " + name);
  }
  std::string out = name;
  for (auto& c : out) {
    c = '.' == c ? '_' : ascii::upper(c);
  }
  return out;
}

// ---------------------------------------------------------------------
// JSON: canonical serializer + a small strict parser
// ---------------------------------------------------------------------

// The bytes of the character that starts at `at`, or 0. UTF-8 is read
// strictly, as RFC 8259 §8.1 asks: no overlong form, no surrogate, nothing
// past U+10FFFF.
inline size_t utf8_char(const std::string& text, size_t at) {
  unsigned char lead = static_cast<unsigned char>(text[at]);
  size_t more = lead < 0x80 ? 0 : 0xC0 == (lead & 0xE0) ? 1 : 0xE0 == (lead & 0xF0) ? 2
              : 0xF0 == (lead & 0xF8) ? 3 : 4;
  if (4 == more || at + more >= text.size()) {
    return 0;
  }
  uint32_t cp = 0 == more ? lead : lead & (0x3F >> more);
  for (size_t k = 1; k <= more; k++) {
    unsigned char next = static_cast<unsigned char>(text[at + k]);
    if (0x80 != (next & 0xC0)) {
      return 0;
    }
    cp = (cp << 6) | (next & 0x3F);
  }
  static const uint32_t least[] = {0, 0x80, 0x800, 0x10000};
  if (cp < least[more] || (0xD800 <= cp && 0xDFFF >= cp) || 0x10FFFF < cp) {
    return 0;
  }
  return more + 1;
}

inline std::string escape_json_string(const std::string& s) {
  std::string out;
  out.reserve(s.size() + 2);
  for (size_t i = 0; i < s.size(); i++) {
    unsigned char c = static_cast<unsigned char>(s[i]);
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\b': out += "\\b"; break;
      case '\f': out += "\\f"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", c);
          out += buf;
        } else if (size_t took = utf8_char(s, i)) {
          out.append(s, i, took);
          i += took - 1;
        } else {
          out += "\xEF\xBF\xBD";
        }
    }
  }
  return out;
}

inline std::string digits_up(std::string digits) {
  size_t i = digits.size();
  while (0 < i && '9' == digits[i - 1]) {
    digits[--i] = '0';
  }
  if (0 == i) {
    return "1" + digits;
  }
  digits[i - 1]++;
  return digits;
}

// The fewest digits that read back as the number, and where the point
// falls among them: number = 0.digits x 10^point.
inline int shortest_digits(double num, std::string& digits) {
  int scale = 0;
  for (int places = 0; places <= 16; places++) {
    char text[40];
    std::snprintf(text, sizeof(text), "%.*e", places, num);
    const char* e = std::strchr(text, 'e');
    digits.clear();
    for (const char* p = text; p < e; p++) {
      if ('0' <= *p && *p <= '9') {
        digits += *p;
      }
    }
    scale = std::atoi(e + 1) - places;
    std::string exp = "e" + std::to_string(scale);
    double back = std::strtod((digits + exp).c_str(), nullptr);
    // A power of two has a narrower gap below it than above, so its
    // shortest digits can lie above it while the nearest lie below.
    if (back < num) {
      std::string up = digits_up(digits);
      if (std::strtod((up + exp).c_str(), nullptr) == num) {
        digits = up;
        back = num;
      }
    }
    if (back == num) {
      break;
    }
  }
  return static_cast<int>(digits.size()) + scale;
}

// Number::toString's text of the number, which JSON.stringify writes for a
// finite one.
inline std::string number_text(double v) {
  if (std::isnan(v)) {
    return "NaN";
  }
  std::string sign = v < 0 ? "-" : "";
  double num = std::fabs(v);
  if (std::isinf(num)) {
    return sign + "Infinity";
  }
  std::string digits;
  int point = shortest_digits(num, digits);
  int k = static_cast<int>(digits.size());
  if (k <= point && point <= 21) {
    return sign + digits + std::string(point - k, '0');
  }
  if (0 < point && point <= 21) {
    return sign + digits.substr(0, point) + "." + digits.substr(point);
  }
  if (-6 < point && point <= 0) {
    return sign + "0." + std::string(-point, '0') + digits;
  }
  int exp = point - 1;
  return sign + digits.substr(0, 1) + (1 < k ? "." + digits.substr(1) : "") +
         (0 <= exp ? "e+" : "e-") + std::to_string(0 <= exp ? exp : -exp);
}

inline std::string serialize_number(double v) {
  return std::isfinite(v) ? number_text(v) : "null";
}

// JSON.stringify's text, a map's names in the order they were written
// unless `sorted`. Absent map values are dropped (ts filters undefined);
// null is JSON null.
inline std::string json_text(const Jval& value, bool sorted = false) {
  switch (value.type) {
    case Jval::Type::Absent:
    case Jval::Type::Null:
      return "null";
    case Jval::Type::Bool:
      return value.bval ? "true" : "false";
    case Jval::Type::Num:
      return serialize_number(value.nval);
    case Jval::Type::Str:
      return "\"" + escape_json_string(value.sval) + "\"";
    case Jval::Type::List: {
      std::string out = "[";
      for (size_t i = 0; i < value.lval.size(); i++) {
        if (0 < i) {
          out += ",";
        }
        out += json_text(value.lval[i], sorted);
      }
      return out + "]";
    }
    case Jval::Type::Map: {
      std::vector<std::string> keys;
      for (const auto& entry : value.mval) {
        if (!entry.second.isabsent()) {
          keys.push_back(entry.first);
        }
      }
      if (sorted) {
        std::sort(keys.begin(), keys.end());
      }
      std::string out = "{";
      bool first = true;
      for (const auto& key : keys) {
        if (!first) {
          out += ",";
        }
        first = false;
        out += "\"" + escape_json_string(key) + "\":" + json_text(value.get(key), sorted);
      }
      return out + "}";
    }
  }
  return "null";
}

// Canonical serialization (design station.md 4): UTF-8, object keys
// sorted bytewise (std::string order IS byte order), no insignificant
// whitespace, minimal JSON escaping. The proxy dedupes registrations by
// a hash of this, so every language must produce identical bytes - the
// `canonical` corpus section carries the adversarial cases.
inline std::string canonical_serialize(const Jval& value) {
  return json_text(value, true);
}

// A block's `secret` names credentials by position; a string is a list
// of one. Empty where the position keeps its derived name.
inline std::string written_secret(const Jval& secret, size_t index) {
  if (secret.islist()) {
    return index < secret.lval.size() ? secret.lval[index].str_or() : "";
  }
  return 0 == index ? secret.str_or() : "";
}

inline const char* const SECRET_ORDINALS[] = {"first", "second"};
inline constexpr size_t SECRET_POSITIONS = sizeof(SECRET_ORDINALS) / sizeof(SECRET_ORDINALS[0]);

// A profile's `secret` and the station feature's option are checked
// alike: one name, or a list of at most two, each a name sekreto accepts.
inline void check_secret(const Jval& secret, const std::string& where) {
  auto check = [&where](const Jval& name, const std::string& ordinal) {
    if (!name.isstr() || !validname(name.sval)) {
      throw StationError("station_secret_name",
                         where + ordinal + "secret name rejected by sekreto: " + json_text(name));
    }
  };
  if (!secret.islist()) {
    check(secret, "");
    return;
  }
  if (SECRET_POSITIONS < secret.lval.size()) {
    throw StationError("station_config_invalid",
                       where + "secret lists " + std::to_string(secret.lval.size()) +
                           " secret names, but an instance has at most two credentials (§5.1)");
  }
  for (size_t i = 0; i < secret.lval.size(); i++) {
    check(secret.lval[i], std::string(SECRET_ORDINALS[i]) + " ");
  }
}

// The station feature's own `secret` option: unset when null or '', its
// default, and otherwise checked, since the SDK passes any value through.
inline Jval secret_option(const std::string& ref, const Jval& option) {
  if (option.isnone() || (option.isstr() && option.sval.empty())) {
    return Jval::absent();
  }
  check_secret(option, "instance \"" + ref + "\" feature \"station\" option \"secret\": ");
  return option;
}

// The name of an instance's credential at `index`. The option replaces
// the block's whole wherever it is set.
inline std::string secretname_of(const std::string& ref, size_t index, const Jval& secret,
                                 const Jval& option = Jval::absent()) {
  Jval governing = secret_option(ref, option);
  std::string written = written_secret(governing.isabsent() ? secret : governing, index);
  return written.empty() ? secretname_default(ref, index) : written;
}

// A small strict JSON parser (station.json profiles). The library must
// not depend on a JSON library being installed - inside a generated SDK
// one is vendored, standalone there is none.
namespace jsonparse {

inline void skipws(const std::string& text, size_t& pos) {
  while (pos < text.size()) {
    char ch = text[pos];
    if (' ' == ch || '\t' == ch || '\n' == ch || '\r' == ch) {
      pos++;
    } else {
      break;
    }
  }
}

inline Jval parseval(const std::string& text, size_t& pos);

inline void parseword(const std::string& text, size_t& pos, const std::string& word) {
  if (0 != text.compare(pos, word.size(), word)) {
    throw StationError("station_protocol", "bad JSON literal at " + std::to_string(pos));
  }
  pos += word.size();
}

// The code unit four hex digits at `at` spell, or -1.
inline long hexunit(const std::string& text, size_t at) {
  if (at + 4 > text.size()) {
    return -1;
  }
  long unit = 0;
  for (size_t k = at; k < at + 4; k++) {
    char ch = text[k];
    unit *= 16;
    if ('0' <= ch && ch <= '9') {
      unit += ch - '0';
    } else if ('a' <= ch && ch <= 'f') {
      unit += ch - 'a' + 10;
    } else if ('A' <= ch && ch <= 'F') {
      unit += ch - 'A' + 10;
    } else {
      return -1;
    }
  }
  return unit;
}

// The code unit a \u escape at `at` spells, or -1.
inline long escapeunit(const std::string& text, size_t at) {
  if (at + 2 > text.size() || '\\' != text[at] || 'u' != text[at + 1]) {
    return -1;
  }
  return hexunit(text, at + 2);
}

inline void pututf8(std::string& out, unsigned long code) {
  if (0x80 > code) {
    out.push_back(static_cast<char>(code));
  } else if (0x800 > code) {
    out.push_back(static_cast<char>(0xC0 | (code >> 6)));
    out.push_back(static_cast<char>(0x80 | (code & 0x3F)));
  } else if (0x10000 > code) {
    out.push_back(static_cast<char>(0xE0 | (code >> 12)));
    out.push_back(static_cast<char>(0x80 | ((code >> 6) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | (code & 0x3F)));
  } else {
    out.push_back(static_cast<char>(0xF0 | (code >> 18)));
    out.push_back(static_cast<char>(0x80 | ((code >> 12) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | ((code >> 6) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | (code & 0x3F)));
  }
}

inline bool highsurrogate(long unit) {
  return 0xD800 <= unit && unit <= 0xDBFF;
}

inline bool lowsurrogate(long unit) {
  return 0xDC00 <= unit && unit <= 0xDFFF;
}

// The first closed string literal, quotes included, holding a \u escape
// for a surrogate that is not half of an escaped pair, or "". Read by
// byte: no byte of a multibyte character is a quote or a backslash.
inline std::string unpairedsurrogate(const std::string& text) {
  size_t start = std::string::npos;
  bool unpaired = false;
  for (size_t i = 0; i < text.size(); i++) {
    char ch = text[i];
    if (std::string::npos == start) {
      if ('"' == ch) {
        start = i;
        unpaired = false;
      }
    } else if ('"' == ch) {
      if (unpaired) {
        return text.substr(start, i + 1 - start);
      }
      start = std::string::npos;
    } else if ('\\' == ch) {
      long unit = escapeunit(text, i);
      if (highsurrogate(unit) && lowsurrogate(escapeunit(text, i + 6))) {
        i += 11;
      } else if (highsurrogate(unit) || lowsurrogate(unit)) {
        unpaired = true;
        i += 5;
      } else {
        i++;
      }
    }
  }
  return "";
}

inline std::string parsestr(const std::string& text, size_t& pos) {
  if (pos >= text.size() || '"' != text[pos]) {
    throw StationError("station_protocol", "expected JSON string at " + std::to_string(pos));
  }
  pos++;
  std::string out;
  while (pos < text.size()) {
    char ch = text[pos++];
    if ('"' == ch) {
      return out;
    }
    if (static_cast<unsigned char>(ch) < 0x20) {
      throw StationError("station_protocol",
                         "control character in JSON string at " + std::to_string(pos - 1));
    }
    if ('\\' != ch) {
      out.push_back(ch);
      continue;
    }
    if (pos >= text.size()) {
      break;
    }
    char escape = text[pos++];
    switch (escape) {
      case '"': out.push_back('"'); break;
      case '\\': out.push_back('\\'); break;
      case '/': out.push_back('/'); break;
      case 'b': out.push_back('\b'); break;
      case 'f': out.push_back('\f'); break;
      case 'n': out.push_back('\n'); break;
      case 'r': out.push_back('\r'); break;
      case 't': out.push_back('\t'); break;
      case 'u': {
        long code = hexunit(text, pos);
        if (-1 == code) {
          throw StationError("station_protocol", "bad JSON unicode escape");
        }
        pos += 4;
        long low = 0xD800 <= code && code <= 0xDBFF ? escapeunit(text, pos) : -1;
        if (0xDC00 <= low && low <= 0xDFFF) {
          code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
          pos += 6;
        }
        pututf8(out, static_cast<unsigned long>(code));
        break;
      }
      default:
        throw StationError("station_protocol", "bad JSON escape at " + std::to_string(pos));
    }
  }
  throw StationError("station_protocol", "unterminated JSON string");
}

inline Jval parsemap(const std::string& text, size_t& pos) {
  Jval out = Jval::map();
  pos++;  // {
  skipws(text, pos);
  if (pos < text.size() && '}' == text[pos]) {
    pos++;
    return out;
  }
  for (;;) {
    skipws(text, pos);
    std::string key = parsestr(text, pos);
    skipws(text, pos);
    if (pos >= text.size() || ':' != text[pos]) {
      throw StationError("station_protocol", "expected ':' at " + std::to_string(pos));
    }
    pos++;
    skipws(text, pos);
    out.set(key, parseval(text, pos));
    skipws(text, pos);
    if (pos >= text.size()) {
      throw StationError("station_protocol", "unterminated JSON object");
    }
    if (',' == text[pos]) {
      pos++;
      continue;
    }
    if ('}' == text[pos]) {
      pos++;
      return out;
    }
    throw StationError("station_protocol", "expected ',' or '}' at " + std::to_string(pos));
  }
}

inline Jval parselist(const std::string& text, size_t& pos) {
  Jval out = Jval::list();
  pos++;  // [
  skipws(text, pos);
  if (pos < text.size() && ']' == text[pos]) {
    pos++;
    return out;
  }
  for (;;) {
    skipws(text, pos);
    out.push(parseval(text, pos));
    skipws(text, pos);
    if (pos >= text.size()) {
      throw StationError("station_protocol", "unterminated JSON array");
    }
    if (',' == text[pos]) {
      pos++;
      continue;
    }
    if (']' == text[pos]) {
      pos++;
      return out;
    }
    throw StationError("station_protocol", "expected ',' or ']' at " + std::to_string(pos));
  }
}

inline std::string parsedigits(const std::string& text, size_t& pos) {
  size_t start = pos;
  while (pos < text.size() && ascii::digit(text[pos])) {
    pos++;
  }
  return text.substr(start, pos - start);
}

// Past any double.
inline constexpr long EXPONENT_MAX = 1000000000;

// strtod reads a point by the locale, so it is given the digits with none
// and an exponent that makes up for it.
inline Jval parsenum(const std::string& text, size_t& pos) {
  size_t start = pos;
  auto next = [&text, &pos](char want) { return pos < text.size() && want == text[pos]; };
  std::string sign = next('-') ? "-" : "";
  pos += sign.size();
  std::string whole = parsedigits(text, pos);
  std::string part;
  long long exp = 0;
  bool ok = 1 == whole.size() || (!whole.empty() && '0' != whole[0]);
  if (ok && next('.')) {
    pos++;
    part = parsedigits(text, pos);
    ok = !part.empty();
  }
  if (ok && (next('e') || next('E'))) {
    pos++;
    bool less = next('-');
    if (less || next('+')) {
      pos++;
    }
    std::string power = parsedigits(text, pos);
    ok = !power.empty();
    exp = std::min(std::strtol(power.c_str(), nullptr, 10), EXPONENT_MAX);
    exp = less ? -exp : exp;
  }
  if (!ok) {
    throw StationError("station_protocol", "bad JSON number at " + std::to_string(start));
  }
  exp -= static_cast<long long>(part.size());
  return Jval::num(std::strtod((sign + whole + part + "e" + std::to_string(exp)).c_str(), nullptr));
}

inline Jval parseval(const std::string& text, size_t& pos) {
  if (pos >= text.size()) {
    throw StationError("station_protocol", "unexpected end of JSON");
  }
  char ch = text[pos];
  if ('{' == ch) return parsemap(text, pos);
  if ('[' == ch) return parselist(text, pos);
  if ('"' == ch) return Jval::str(parsestr(text, pos));
  if ('t' == ch) {
    parseword(text, pos, "true");
    return Jval::boolean(true);
  }
  if ('f' == ch) {
    parseword(text, pos, "false");
    return Jval::boolean(false);
  }
  if ('n' == ch) {
    parseword(text, pos, "null");
    return Jval::null();
  }
  return parsenum(text, pos);
}

}  // namespace jsonparse

inline Jval parse_json(const std::string& text) {
  size_t pos = 0;
  jsonparse::skipws(text, pos);
  Jval out = jsonparse::parseval(text, pos);
  jsonparse::skipws(text, pos);
  if (pos < text.size()) {
    throw StationError("station_protocol", "trailing JSON content at " + std::to_string(pos));
  }
  return out;
}

// ---------------------------------------------------------------------
// The descriptor (design station.md 4): a VIEW over the SDK's embedded
// config, normalized - never a second model. Legacy configs (no
// main.slug/version/target) get fixed sentinels plus a warning.
// ---------------------------------------------------------------------

struct Normalized {
  Jval descriptor;
  std::vector<std::string> warnings;
};

// What String(value) gives in JavaScript, "" for no value.
inline std::string string_text(const Jval& v) {
  if (v.isstr()) return v.sval;
  if (v.isnum()) return number_text(v.nval);
  if (v.isbool()) return v.bval ? "true" : "false";
  if (v.isnull()) return "null";
  if (v.ismap()) return "[object Object]";
  std::string texts;
  for (std::size_t i = 0; i < v.lval.size(); ++i) {
    if (0 < i) texts += ',';
    if (!v.lval[i].isnone()) texts += string_text(v.lval[i]);
  }
  return texts;
}

// The text of a field for which 0 and false are none.
inline std::string text_or_none(const Jval& v) {
  bool none = v.isnone() || (v.isbool() && !v.bval) || (v.isnum() && 0 == v.nval);
  return none ? "" : string_text(v);
}

// A path parameter is written `:name`, or `{name}` as sdkgen writes it.
inline bool param_of(const Jval& part, std::string& name) {
  if (!part.isstr() || part.sval.empty()) return false;
  const std::string& text = part.sval;
  if (':' == text[0]) {
    name = text.substr(1);
    return true;
  }
  if (2 <= text.size() && '{' == text.front() && '}' == text.back()) {
    name = text.substr(1, text.size() - 2);
    return true;
  }
  return false;
}

// A type is a backticked struct sentinel, or a `$ONE` list of them.
inline std::string kind_of(const Jval& type) {
  if (type.isstr()) {
    const std::string& text = type.sval;
    if (3 <= text.size() && 0 == text.compare(0, 2, "`$") && '`' == text.back()) {
      return text.substr(2, text.size() - 3);
    }
    return text;
  }
  if (type.islist() && 2 == type.lval.size() && type.lval[0].isstr() &&
      "`$ONE`" == type.lval[0].sval && type.lval[1].islist()) {
    std::string kinds;
    for (std::size_t i = 0; i < type.lval[1].lval.size(); ++i) {
      if (0 < i) kinds += '|';
      kinds += kind_of(type.lval[1].lval[i]);
    }
    return kinds;
  }
  return "";
}

// ts `String(v || '')`.
inline std::string truthy_text(const Jval& v) {
  if (v.isnone() || (v.isbool() && !v.bval) || (v.isnum() && !(v.nval < 0 || 0 < v.nval)) ||
      (v.isstr() && v.sval.empty())) {
    return "";
  }
  return string_text(v);
}

// The scheme whose `needs` are the config's, else the first.
inline Jval primary_scheme(const Jval& config) {
  Jval schemes = config.get("schemes");
  Jval needs = config.get("needs");
  Jval first;
  if (!schemes.islist()) {
    return first;
  }
  for (const auto& scheme : schemes.lval) {
    if (!scheme.ismap()) {
      continue;
    }
    if (first.isabsent()) {
      first = scheme;
    }
    if (needs.islist() && scheme.get("needs").islist() &&
        canonical_serialize(scheme.get("needs")) == canonical_serialize(needs)) {
      return scheme;
    }
  }
  return first;
}

// apikey, bearer, basic or hmac: the scheme's declared kind where it is
// one, else what sdkgen 4's options say.
inline std::string credential_kind(const Jval& declared, const Jval& opts, const Jval& where) {
  for (const char* kind : {"apikey", "bearer", "basic", "hmac"}) {
    if (declared.isstr() && kind == declared.sval) {
      return kind;
    }
  }
  if (opts.get("basic").isbool() && opts.get("basic").bval) {
    return "basic";
  }
  std::string prefix = truthy_text(opts.get("prefix"));
  for (auto& c : prefix) {
    c = ascii::lower(c);
  }
  if ("bearer" == prefix && (where.isnone() || (where.isstr() && "header" == where.sval))) {
    return "bearer";
  }
  return "apikey";
}

// The descriptor's auth (design 4): the SDK's options say whether it is
// active and how it is placed, its primary scheme what it is. sdkgen
// writes `name` and `in` only where they differ from a header named
// Authorization, and its newer configs `in` on the scheme alone.
inline Jval auth_of(const Jval& config, const std::string& slug) {
  Jval opts = config.get("options").get("auth");
  Jval activev = opts.get("active");
  bool active = !opts.isnone() && !(activev.isbool() && !activev.bval);
  Jval auth = Jval::map();
  auth.set("active", Jval::boolean(active));
  auth.set("prefix", Jval::str(text_or_none(opts.get("prefix"))));
  auth.set("secretname", Jval::str(secretname_default(slug)));
  Jval credential = Jval::list();
  if (active) {
    Jval primary = primary_scheme(config);
    Jval name = opts.get("name");
    if (name.isstr() && !name.sval.empty()) {
      auth.set("name", name);
    }
    Jval in = opts.get("in");
    Jval where = in.isstr() && !in.sval.empty() ? in : primary.get("auth").get("in");
    if (where.isstr() && !where.sval.empty()) {
      auth.set("in", where);
    }
    std::string kind = credential_kind(primary.get("kind"), opts, where);
    auth.set("kind", Jval::str(kind));

    std::vector<std::string> ids;
    Jval needs = config.get("needs");
    if (needs.islist() && !needs.lval.empty()) {
      for (size_t i = 0; i < needs.lval.size() && i < 2; i++) {
        const Jval& need = needs.lval[i];
        ids.push_back(string_text(need));
      }
    } else {
      ids.push_back("apikey");
      if ("basic" == kind) {
        ids.push_back("secret");
      }
    }
    for (size_t i = 0; i < ids.size(); i++) {
      Jval one = Jval::map();
      one.set("option", Jval::str(ids[i]));
      one.set("secretname", Jval::str(secretname_default(slug, i)));
      credential.push(one);
    }
  }
  auth.set("credential", credential);
  return auth;
}

inline Normalized normalize_descriptor(const Jval& config, const Jval& active_features) {
  Normalized out;

  Jval main = config.get("main");
  Jval options = config.get("options");

  std::string name = text_or_none(main.get("name"));

  Jval slugval = main.get("slug");
  std::string slug = slugval.isnone() ? "" : string_text(slugval);
  if (slug.empty()) {
    slug = legacy_slug(name);
    out.warnings.push_back(
        "descriptor: legacy config has no main.slug; derived \"" + slug +
        "\" from the camel name - hyphens in the original name are lost");
  }

  Jval vv = main.get("version");
  std::string version = vv.isnone() ? "0.0.0" : string_text(vv);
  Jval tv = main.get("target");
  std::string target = tv.isnone() ? "unknown" : string_text(tv);

  // server: sorted server-variable names, under `variable` from sdkgen 5.
  Jval server = Jval::list();
  Jval svr = options.get("server");
  if (svr.get("variable").ismap()) {
    svr = svr.get("variable");
  }
  if (svr.ismap()) {
    std::vector<std::string> keys;
    for (const auto& entry : svr.mval) keys.push_back(entry.first);
    std::sort(keys.begin(), keys.end());
    for (const auto& key : keys) {
      Jval item = Jval::map();
      item.set("name", Jval::str(key));
      item.set("value", Jval::str(string_text(svr.get(key))));
      server.push(item);
    }
  }

  Jval auth = auth_of(config, slug);

  // entities: sorted entity names; fields list -> map; ops sorted with
  // the points array kept (an op can multiplex routes - design 4).
  Jval entities = Jval::map();
  Jval entdefs = config.get("entity");
  if (entdefs.ismap()) {
    std::vector<std::string> enames;
    for (const auto& entry : entdefs.mval) enames.push_back(entry.first);
    std::sort(enames.begin(), enames.end());
    for (const auto& ename : enames) {
      Jval e = entdefs.get(ename);
      Jval fields = Jval::map();
      Jval fdefs = e.get("fields");
      if (fdefs.islist()) {
        for (const auto& f : fdefs.lval) {
          Jval fname = f.get("name");
          if (f.ismap() && !fname.isnone()) {
            Jval fd = Jval::map();
            Jval kind = f.get("kind");
            fd.set("kind", Jval::str(kind.isstr() && !kind.sval.empty() ? kind.sval
                                                                        : kind_of(f.get("type"))));
            Jval req = f.get("req");
            if (req.isbool() && req.bval) fd.set("req", Jval::boolean(true));
            fields.set(string_text(fname), fd);
          }
        }
      }
      Jval ops = Jval::map();
      Jval opdefs = e.get("op");
      if (opdefs.ismap()) {
        std::vector<std::string> opnames;
        for (const auto& entry : opdefs.mval) opnames.push_back(entry.first);
        std::sort(opnames.begin(), opnames.end());
        for (const auto& opname : opnames) {
          Jval op = opdefs.get(opname);
          Jval points = Jval::list();
          Jval pdefs = op.get("points");
          if (pdefs.islist()) {
            for (const auto& p : pdefs.lval) {
              if (p.isnone() || !p.ismap()) {
                continue;
              }
              Jval point = Jval::map();
              std::string orig = text_or_none(p.get("orig"));
              point.set("method", Jval::str(text_or_none(p.get("method"))));
              point.set("path", Jval::str(orig.empty() ? text_or_none(p.get("path")) : orig));
              Jval params = Jval::list();
              Jval parts = p.get("parts");
              if (parts.islist()) {
                for (const auto& part : parts.lval) {
                  std::string param;
                  if (param_of(part, param)) params.push(Jval::str(param));
                }
              }
              point.set("params", params);
              Jval select = p.get("select");
              if (!select.isnone() && !select.isabsent()) {
                point.set("select", select);
              }
              points.push(point);
            }
          }
          Jval opout = Jval::map();
          opout.set("points", points);
          ops.set(opname, opout);
        }
      }
      Jval eout = Jval::map();
      eout.set("fields", fields);
      eout.set("ops", ops);
      entities.set(ename, eout);
    }
  }

  // design 7.4: each row carries the feature's declared schema
  // (`options`, `optspec`, `strict`) and its `transport` role, which is
  // carried rather than inferred.
  Jval features = Jval::list();
  Jval fdefs = config.get("feature");
  if (fdefs.ismap()) {
    std::vector<std::string> fnames;
    for (const auto& entry : fdefs.mval) fnames.push_back(entry.first);
    std::sort(fnames.begin(), fnames.end());
    for (const auto& fname : fnames) {
      Jval fdef = fdefs.get(fname);
      Jval f = Jval::map();
      f.set("name", Jval::str(fname));
      Jval factive = active_features.get(fname).get("active");
      f.set("active", Jval::boolean(factive.isbool() && factive.bval));
      Jval fopts = fdef.get("options");
      if (fopts.ismap()) {
        f.set("options", fopts);
      }
      Jval foptspec = fdef.get("optspec");
      if (foptspec.ismap()) {
        f.set("optspec", foptspec);
      }
      Jval fstrict = fdef.get("strict");
      if (fstrict.isbool()) {
        f.set("strict", fstrict);
      }
      Jval ftransport = fdef.get("transport");
      if (!ftransport.isnone()) {
        std::string role = string_text(ftransport);
        if (!role.empty()) {
          f.set("transport", Jval::str(role));
        }
      }
      features.push(f);
    }
  }

  Jval d = Jval::map();
  d.set("station", Jval::num(1));
  d.set("name", Jval::str(name));
  d.set("slug", Jval::str(slug));
  d.set("envtoken", Jval::str(envtoken(slug)));
  d.set("version", Jval::str(version));
  d.set("target", Jval::str(target));
  d.set("base", Jval::str(text_or_none(options.get("base"))));
  d.set("server", server);
  d.set("auth", auth);
  d.set("entities", entities);
  d.set("features", features);

  out.descriptor = d;
  return out;
}

// ---------------------------------------------------------------------
// The config grammar, as data (design station.md 4).
//
// TWO STEPS, AND THE FIRST IS WHAT MAKES THE SECOND HONEST.
//
// struct drops the unexpected-key check for a map whose spec node ends
// up EMPTY - "an empty spec object means the object can be open". An
// optional key is `['$NOF',{min:1},'$NIL', spec]`, and when the data
// does not carry that key the validator REMOVES it from the spec node.
// So a block whose keys are all optional degenerates into an open map
// exactly when the data has none of them, and `{"solar": {"bass": 1}}`
// validates clean - the one property the whole exercise is for,
// silently absent in the one case that matters.
//
// So: normalize_config materializes every documented default, and
// validate_config then runs a shape WITH NO OPTIONAL CONTAINERS AT ALL.
// After normalization every container is present, so the shape can
// require them, so unexpected-key detection is live at every level and
// every error names its path.
//
// A port of typescript/src/shape.ts, which is canonical.
// ---------------------------------------------------------------------

// Map keys in insertion order.
inline std::vector<std::string> keys_of(const Jval& v) {
  std::vector<std::string> out;
  if (v.ismap()) {
    for (const auto& kv : v.mval) {
      out.push_back(kv.first);
    }
  }
  return out;
}

inline std::vector<std::string> sorted_keys_of(const Jval& v) {
  std::vector<std::string> out = keys_of(v);
  std::sort(out.begin(), out.end());
  return out;
}

inline std::string join_strings(const std::vector<std::string>& parts,
                                const std::string& sep) {
  std::string out;
  for (size_t i = 0; i < parts.size(); i++) {
    if (0 < i) {
      out += sep;
    }
    out += parts[i];
  }
  return out;
}

// --- the defaults table - ONE table, two callers ---------------------

// Profile-level containers. Safe to materialize early either way: they
// are containers, and a missing one merges as empty regardless.
inline Jval profile_defaults() {
  Jval out = Jval::map();
  Jval secrets = Jval::map();
  Jval providers = Jval::list();
  Jval env = Jval::map();
  env.set("kind", Jval::str("env"));
  providers.push(env);
  secrets.set("providers", providers);
  out.set("secrets", secrets);
  out.set("api", Jval::map());
  out.set("sdk", Jval::map());
  out.set("feature", Jval::map());
  return out;
}

// Block-level. `feature` is a container and safe early.
//
// `active` IS NOT, and that is the whole timing rule: a default
// synthesized into an OVERLAY block overwrites the base's real value
// and silently reactivates an integration the base deliberately barred
// (design 3.3). So the two consumers read this same table at DIFFERENT
// MOMENTS - validate_config BEFORE, applied to every block, because a
// block with no present keys is an open map; resolve_profile AFTER,
// applied to the merged instance, because an absent key must stay
// absent through the merge.
inline Jval block_defaults() {
  Jval out = Jval::map();
  out.set("active", Jval::boolean(true));
  out.set("feature", Jval::map());
  return out;
}

// The one block key carrying the timing rule. Named rather than
// inferred, so a reader does not have to work out which of the two it
// is, and so a test can assert it.
inline const std::vector<std::string>& merge_sensitive() {
  static const std::vector<std::string> KEYS = {"active"};
  return KEYS;
}

// --- normalize_config ------------------------------------------------

// Per feature entry, at every level: `active` -> true.
//
// A FEATURE NAMED IN THE CONFIG IS ONE YOU ARE ASKING FOR. The SDK's
// own default is `active: false` for all but `log`, and
// `{"retry": {"retries": 3}}` plainly means "retry, with three
// attempts". It also keeps the feature map closed, for the same reason
// every other block needs one present key.
//
// Defensive like the rest: a non-map is returned untouched for validate
// to reject by path.
inline Jval normfeatures(const Jval& f) {
  if (!f.ismap()) {
    return f;
  }
  Jval out = Jval::map();
  for (const auto& kv : f.mval) {
    if (kv.second.ismap() && !kv.second.has("active")) {
      Jval entry = kv.second;
      entry.set("active", Jval::boolean(true));
      out.set(kv.first, entry);
    } else {
      out.set(kv.first, kv.second);
    }
  }
  return out;
}

// Materialize every documented default, DEFENSIVELY: a node that is not
// the kind it expects is left alone for validate to reject with a
// message that names the path. Pure data-in/data-out, which is what
// makes it portable to sixteen languages and expressible in the corpus.
//
// NEVER MUTATES THE INPUT: Jval is a value type, so every `Jval x = y`
// below is already the copy the dynamic ports make by spreading.
//
// THE NORMALIZED FORM IS AN INPUT TO VALIDATION AND TO NOTHING ELSE -
// resolve_profile continues to read the RAW config.
inline Jval normalize_config(const Jval& raw) {
  if (!raw.ismap()) {
    return raw;
  }
  Jval out = raw;

  if (!out.has("station")) {
    out.set("station", Jval::num(1));
  }
  if (!out.has("profiles")) {
    out.set("profiles", Jval::map());
  }
  Jval profiles = out.get("profiles");
  if (!profiles.ismap()) {
    return out;
  }

  const Jval pdefaults = profile_defaults();
  const Jval bdefaults = block_defaults();
  static const char* const BLOCKKEYS[] = {"api", "sdk"};

  Jval outprofiles = Jval::map();
  for (const auto& pkv : profiles.mval) {
    if (!pkv.second.ismap()) {
      outprofiles.set(pkv.first, pkv.second);
      continue;
    }
    Jval prof = pkv.second;

    for (const auto& dkv : pdefaults.mval) {
      if (!prof.has(dkv.first)) {
        prof.set(dkv.first, dkv.second);
      }
    }

    // A `secrets` written without `providers` still gets the chain.
    Jval secrets = prof.get("secrets");
    if (secrets.ismap() && !secrets.has("providers")) {
      secrets.set("providers", pdefaults.get("secrets").get("providers"));
      prof.set("secrets", secrets);
    }

    prof.set("feature", normfeatures(prof.get("feature")));

    for (const char* bkey : BLOCKKEYS) {
      Jval blocks = prof.get(bkey);
      if (!blocks.ismap()) {
        continue;
      }
      Jval outblocks = Jval::map();
      for (const auto& bkv : blocks.mval) {
        if (!bkv.second.ismap()) {
          outblocks.set(bkv.first, bkv.second);
          continue;
        }
        Jval block = bkv.second;
        for (const auto& dkv : bdefaults.mval) {
          if (!block.has(dkv.first)) {
            block.set(dkv.first, dkv.second);
          }
        }
        block.set("feature", normfeatures(block.get("feature")));
        outblocks.set(bkv.first, block);
      }
      prof.set(bkey, outblocks);
    }

    outprofiles.set(pkv.first, prof);
  }
  out.set("profiles", outprofiles);
  return out;
}

// --- the shape, and the struct bridge --------------------------------

// --- BEGIN GENERATED: config-shape (cpp/tools/sync-shape.py) ---
// The mirrored bytes of `spec/config-shape.json`, verbatim, so a diff of
// this region reads like a diff of the spec.
inline const char* config_shape_json() {
  static const char* const SHAPE = R"SHAPE({
  "station": [
    "`$EXACT`",
    1
  ],
  "profiles": {
    "`$CHILD`": {
      "secrets": {
        "providers": "`$LIST`"
      },
      "api": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "package": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "export": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "base": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "secret": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`",
            [
              "`$CHILD`",
              "`$STRING`"
            ]
          ],
          "resolve": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "library"
            ],
            [
              "`$EXACT`",
              "proxy"
            ]
          ],
          "capture": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "meta"
            ],
            [
              "`$EXACT`",
              "headers"
            ],
            [
              "`$EXACT`",
              "full"
            ]
          ],
          "policy": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "allow": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "method": [
                    "`$CHILD`",
                    "`$STRING`"
                  ],
                  "op": [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                }
              ],
              "budget": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "concurrency": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$INTEGER`"
                  ],
                  "rps": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$NUMBER`"
                  ]
                }
              ],
              "hosts": [
                "`$CHILD`",
                "`$STRING`"
              ],
              "mode": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                [
                  "`$EXACT`",
                  "live"
                ],
                [
                  "`$EXACT`",
                  "record"
                ],
                [
                  "`$EXACT`",
                  "replay"
                ],
                [
                  "`$EXACT`",
                  "mock"
                ],
                [
                  "`$EXACT`",
                  "block"
                ]
              ]
            }
          ],
          "agent": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "write": "`$BOOLEAN`"
            }
          ],
          "options": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$MAP`"
          ],
          "feature": {
            "`$CHILD`": {
              "active": "`$BOOLEAN`",
              "order": {
                "before": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "after": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "band": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$INTEGER`"
                ]
              },
              "`$OPEN`": true
            }
          }
        }
      },
      "sdk": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "package": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "export": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "base": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "secret": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`",
            [
              "`$CHILD`",
              "`$STRING`"
            ]
          ],
          "resolve": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "library"
            ],
            [
              "`$EXACT`",
              "proxy"
            ]
          ],
          "capture": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "meta"
            ],
            [
              "`$EXACT`",
              "headers"
            ],
            [
              "`$EXACT`",
              "full"
            ]
          ],
          "policy": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "allow": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "method": [
                    "`$CHILD`",
                    "`$STRING`"
                  ],
                  "op": [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                }
              ],
              "budget": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "concurrency": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$INTEGER`"
                  ],
                  "rps": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$NUMBER`"
                  ]
                }
              ],
              "hosts": [
                "`$CHILD`",
                "`$STRING`"
              ],
              "mode": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                [
                  "`$EXACT`",
                  "live"
                ],
                [
                  "`$EXACT`",
                  "record"
                ],
                [
                  "`$EXACT`",
                  "replay"
                ],
                [
                  "`$EXACT`",
                  "mock"
                ],
                [
                  "`$EXACT`",
                  "block"
                ]
              ]
            }
          ],
          "agent": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "write": "`$BOOLEAN`"
            }
          ],
          "options": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$MAP`"
          ],
          "feature": {
            "`$CHILD`": {
              "active": "`$BOOLEAN`",
              "order": {
                "before": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "after": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "band": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$INTEGER`"
                ]
              },
              "`$OPEN`": true
            }
          }
        }
      },
      "feature": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "order": {
            "before": [
              "`$NOF`",
              {
                "min": 1
              },
              "`$NIL`",
              "`$STRING`",
              [
                "`$CHILD`",
                "`$STRING`"
              ]
            ],
            "after": [
              "`$NOF`",
              {
                "min": 1
              },
              "`$NIL`",
              "`$STRING`",
              [
                "`$CHILD`",
                "`$STRING`"
              ]
            ],
            "band": [
              "`$NOF`",
              {
                "min": 1
              },
              "`$NIL`",
              "`$INTEGER`"
            ]
          },
          "`$OPEN`": true
        }
      }
    }
  }
}
)SHAPE";
  return SHAPE;
}
// --- END GENERATED: config-shape ---

// A fresh deep copy on every call, so no validate that rewrites the spec
// it walks can change the shape the next one reads. Re-parsing the
// mirror is the copy.
inline Jval config_shape() { return parse_json(config_shape_json()); }

namespace detail {

// Jval -> struct's own value model. INTEGER-SHAPED NUMBERS STAY
// INTEGERS: struct's `$INTEGER` checker and its error spellings ("found
// integer: 8080" rather than "found decimal") both read the
// distinction, and Jval carries one double for both.
inline ::voxgig::structlib::Value to_struct(const Jval& v) {
  namespace vsx = ::voxgig::structlib;
  switch (v.type) {
    case Jval::Type::Absent:
      return vsx::Value::undef();
    case Jval::Type::Null:
      return vsx::Value(nullptr);
    case Jval::Type::Bool:
      return vsx::Value(v.bval);
    case Jval::Type::Num:
      if (v.nval == std::floor(v.nval) && std::fabs(v.nval) < 9007199254740992.0) {
        return vsx::Value(static_cast<int64_t>(v.nval));
      }
      return vsx::Value(v.nval);
    case Jval::Type::Str:
      return vsx::Value(v.sval);
    case Jval::Type::List: {
      vsx::Value out = vsx::Value::list();
      for (const auto& item : v.lval) {
        out.as_list()->push_back(to_struct(item));
      }
      return out;
    }
    case Jval::Type::Map: {
      vsx::Value out = vsx::Value::map();
      for (const auto& kv : v.mval) {
        if (kv.second.isabsent()) {
          continue;  // absent is absent, as in the canonical serializer
        }
        out.as_map()->set(kv.first, to_struct(kv.second));
      }
      return out;
    }
  }
  return vsx::Value::undef();
}

// Holds the thread in the C locale while it lives. struct finds a type by
// its marker in lower case, which it makes by the locale: in Turkish
// `$LIST` finds none, as it still does on Windows, which has no such calls.
class PlainLocale {
 public:
  PlainLocale(const PlainLocale&) = delete;
  PlainLocale& operator=(const PlainLocale&) = delete;
#if defined(_WIN32)
  PlainLocale() {}
#else
  PlainLocale() : plain(newlocale(LC_ALL_MASK, "C", locale_t{})) {
    if (locale_t{} != plain) {
      before = uselocale(plain);
    }
  }
  ~PlainLocale() {
    if (locale_t{} != plain) {
      uselocale(before);
      freelocale(plain);
    }
  }

 private:
  locale_t plain;
  locale_t before{};
#endif
};

// Run the shape. Appends struct's own error strings, IN ENCOUNTER
// ORDER, to `errs` - the order `config#every-error-at-once` pins.
inline void runshape(const Jval& normalized, std::vector<std::string>& errs) {
  namespace vsx = ::voxgig::structlib;
  vsx::Value data = to_struct(normalized);
  vsx::Value spec = to_struct(config_shape());
  vsx::Value collected = vsx::Value::list();
  vsx::Value opts = vsx::Value::map();
  // The errs collection is what makes struct COLLECT rather than throw
  // at the first problem, which is what "every error at once" needs.
  opts.as_map()->set("errs", collected);

  std::string thrown;
  try {
    PlainLocale plain;
    vsx::validate(data, spec, opts);
  } catch (const std::exception& err) {
    thrown = err.what();
  }

  for (const auto& item : *collected.as_list()) {
    errs.push_back(item.is_string() ? item.as_string() : vsx::stringify(item));
  }
  // A collecting validate does not throw for a validation failure, so
  // anything that arrives here is struct itself giving up - reported
  // rather than swallowed, and only when it left nothing collected.
  if (!thrown.empty() && errs.empty()) {
    errs.push_back(thrown);
  }
}

}  // namespace detail

// --- the design 5.2 / 4.4 scans --------------------------------------

// Credential-shaped keys (design 5.2). `secret` is here AND is the one
// exempt key - see secretvalue below; a blanket deny would reject the
// very mechanism that keeps values out of the file.
inline const std::vector<std::string>& credential_keys() {
  static const std::vector<std::string> KEYS = {
      "apikey", "auth", "authorization", "token",
      "secret", "password", "credential", "bearer",
  };
  return KEYS;
}

// The suffix rule catches `access_key`, `X-Api-Token` and friends in
// one rule rather than a growing list of spellings.
inline const std::vector<std::string>& credential_suffix() {
  static const std::vector<std::string> SUFFIX = {"_KEY", "_TOKEN", "_SECRET",
                                                  "_PASSWORD"};
  return SUFFIX;
}

// Design 5.2's backstop, stated as a bound rather than a grammar.
// `validname()` is a NAME grammar, not a credential filter: it rejects
// uppercase, hyphens, `+`, `/` and `=`, so it excludes most real
// credential formats - but a lowercase hex token passes it cleanly. A
// character class cannot tell a name from a secret.
//
// Derived names break on every separator (`voxgig_solardemo.apikey`
// runs 6/9/6) and a hand-written name for a human to read does too; a
// 24-character unbroken run is not a name anybody writes. Note this is
// a RUN bound, not a length bound: `acme_internal_billing_service.apikey`
// is 36 characters and passes, which is the false positive a naive
// length bound would produce.
inline constexpr int RUN_BOUND = 24;

inline bool unbroken_run(const std::string& s) {
  int run = 0;
  for (char c : s) {
    if (ascii::letter(c) || ascii::digit(c)) {
      run++;
      if (RUN_BOUND <= run) {
        return true;
      }
    } else {
      run = 0;
    }
  }
  return false;
}

// The SHAPE kindof, in struct's own spellings. NOT the FEATURE kindof of design 8.5 (feature_kindof,
// further down) - "object"/"integer" here against "map"/"number" there
// - and unifying the two would make one of the two sets of messages
// wrong.
inline std::string shape_kindof(const Jval& v) {
  switch (v.type) {
    case Jval::Type::Null:
      return "null";
    case Jval::Type::List:
      return "list";
    case Jval::Type::Num:
      return (v.nval == std::floor(v.nval) && std::fabs(v.nval) < 9007199254740992.0)
                 ? "integer"
                 : "decimal";
    case Jval::Type::Map:
      return "object";
    case Jval::Type::Bool:
      return "boolean";
    case Jval::Type::Str:
      return "string";
    default:
      return "undefined";
  }
}

namespace detail {

inline bool endswith(const std::string& s, const std::string& tail) {
  return s.size() >= tail.size() && 0 == s.compare(s.size() - tail.size(), tail.size(), tail);
}

// A `secret`-named key holds a NAME, and that exemption is not a
// loophole - it is the whole design. THREE checks, not one, in this
// order, first failure winning, and they live in the same handful of
// lines precisely so a port cannot implement only the first and inherit
// the gap the others close.
inline void secretvalue(const Jval& val, const std::string& path,
                        std::vector<std::string>& secrets) {
  if (!val.isstr()) {
    secrets.push_back(path + " must be a secret name (a string), but found " +
                      shape_kindof(val));
    return;
  }
  if (!validname(val.sval)) {
    secrets.push_back(path +
                      " is not a valid sekreto name, so it cannot be a name and "
                      "must not be a value: " +
                      canonical_serialize(val));
    return;
  }
  if (unbroken_run(val.sval)) {
    secrets.push_back(path +
                      " contains an unbroken alphanumeric run of 24 or more "
                      "characters, which is not a name anybody writes");
  }
}

// One name, or one per credential position.
inline void secretnames(const Jval& val, const std::string& path,
                        std::vector<std::string>& secrets, std::vector<std::string>& invalid) {
  if (!val.islist()) {
    secretvalue(val, path, secrets);
    return;
  }
  if (SECRET_POSITIONS < val.lval.size()) {
    invalid.push_back(path + " lists " + std::to_string(val.lval.size()) +
                      " secret names, but an instance has at most two credentials (§5.1)");
  }
  for (size_t i = 0; i < val.lval.size(); i++) {
    secretvalue(val.lval[i], path + "." + std::to_string(i), secrets);
  }
}

// One rule about VALUES rather than keys, because the `proxy` feature
// makes it concrete: `http://user:pass@proxy.internal:8080`. A parse
// failure is not an error - it returns silently.
inline void userinfo(const Jval& val, const std::string& path,
                     std::vector<std::string>& secrets) {
  if (!val.isstr()) {
    return;
  }
  const std::string& s = val.sval;

  // ^[a-zA-Z][a-zA-Z0-9+.-]*://
  if (s.empty() || !ascii::letter(s[0])) {
    return;
  }
  size_t at = 1;
  while (at < s.size()) {
    char c = s[at];
    if (ascii::letter(c) || ascii::digit(c) || '+' == c || '.' == c || '-' == c) {
      at++;
      continue;
    }
    break;
  }
  if (0 != s.compare(at, 3, "://")) {
    return;
  }

  size_t astart = at + 3;
  size_t aend = s.find_first_of("/?#", astart);
  if (std::string::npos == aend) {
    aend = s.size();
  }
  // Everything before the LAST `@` in the authority is the userinfo.
  size_t marker = s.rfind('@', 0 == aend ? 0 : aend - 1);
  if (std::string::npos == marker || marker < astart || marker >= aend ||
      marker == astart) {
    return;
  }

  secrets.push_back(path +
                    " is a URL carrying userinfo, which puts a credential in the "
                    "config file; use the proxy feature's `fromEnv` option "
                    "instead (§8.6)");
}

inline bool credentialkey(const std::string& key) {
  std::string low;
  for (char c : key) {
    if (ascii::letter(c) || ascii::digit(c)) {
      low.push_back(ascii::lower(c));
    }
  }
  const auto& keys = credential_keys();
  if (std::find(keys.begin(), keys.end(), low) != keys.end()) {
    return true;
  }
  std::string tok = envtoken(key);
  for (const auto& suffix : credential_suffix()) {
    if (endswith(tok, suffix)) {
      return true;
    }
  }
  return false;
}

// RECURSIVE OVER EVERY NESTED MAP AND LIST, not just the top level - a
// credential one level down is the case a top-level scan misses.
inline void scan(const Jval& node, const std::string& path,
                 std::vector<std::string>& secrets, std::vector<std::string>& reserved) {
  if (node.islist()) {
    for (size_t i = 0; i < node.lval.size(); i++) {
      scan(node.lval[i], path + "." + std::to_string(i), secrets, reserved);
    }
    return;
  }
  if (node.isstr()) {
    userinfo(node, path, secrets);
    return;
  }
  if (!node.ismap()) {
    return;
  }

  for (const auto& kv : node.mval) {
    const std::string kpath = path + "." + kv.first;

    // Design 8.6: station owns feature composition, so an
    // `options.feature` in a declarative config is a second,
    // unreconciled ordering input.
    if ("feature" == kv.first) {
      reserved.push_back(kpath +
                         " is reserved: configure features under the block's own "
                         "`feature` key, not through `options`");
      continue;
    }

    if ("secret" == ascii::lower(kv.first)) {
      secretvalue(kv.second, kpath, secrets);
      continue;
    }

    if (credentialkey(kv.first)) {
      secrets.push_back(kpath +
                        " is a credential-shaped key: station.json holds secret "
                        "NAMES, never values (§5.2)");
      continue;
    }

    scan(kv.second, kpath, secrets, reserved);
  }
}

// `budget` is a map whose keys are ALL optional scalars, and struct
// removes an unsatisfied optional key from the spec node - so
// `budget: {rp: 1}` degenerates the spec into an open map and the typo
// passes. `allow` does not have this problem (its `$CHILD` keys stay in
// the spec whether or not the data carries them, keeping the map
// closed), and neither does `policy` itself (`hosts` anchors it);
// `budget` alone needs the explicit unexpected-key check, phrased as
// struct would phrase it.
inline void checkpolicy(const Jval& policy, const std::string& path,
                        std::vector<std::string>& invalid) {
  static const std::vector<std::string> BUDGET_KEYS = {"concurrency", "rps"};

  if (!policy.ismap()) {
    return;
  }

  Jval budget = policy.get("budget");
  if (budget.ismap()) {
    std::vector<std::string> unknown;
    for (const auto& key : sorted_keys_of(budget)) {
      if (std::find(BUDGET_KEYS.begin(), BUDGET_KEYS.end(), key) == BUDGET_KEYS.end()) {
        unknown.push_back(key);
      }
    }
    if (!unknown.empty()) {
      invalid.push_back("Unexpected keys at field " + path + ".budget: " +
                        join_strings(unknown, ", "));
    }
  }
}

// A feature map at any level. `station` is reserved: station composes
// its own wrap and a config that reconfigures it is asking for a state
// the ordering rules cannot express (design 8.4) - and a config file
// that can switch off the component reading it is not a surface, it is
// a trap.
inline void checkfeatures_scan(const Jval& f, const std::string& path,
                               std::vector<std::string>& secrets,
                               std::vector<std::string>& reserved) {
  if (!f.ismap()) {
    return;
  }
  for (const auto& kv : f.mval) {
    if ("station" == kv.first) {
      reserved.push_back(path +
                         ".station is reserved: station composes its own wrap and "
                         "it cannot be configured from station.json");
    }
    const std::string fpath = path + "." + kv.first;
    scan(kv.second, fpath, secrets, reserved);
  }
}

// The design 5.2 scans, over the parts of the grammar that hold
// arbitrary data. Everything else is closed by construction and needs
// no scan - and `profiles.<p>.secrets.providers` IS NOT SCANNED:
// provider blocks legitimately carry an `auth` sub-map ({method, role}),
// and config#twenty-sdk-fleet passes only because the scan does not
// reach there. Collects rather than throwing - the caller owns the
// throw order.
inline void scanconfig(const Jval& cfg, std::vector<std::string>& secrets,
                       std::vector<std::string>& reserved,
                       std::vector<std::string>& invalid) {
  static const char* const BLOCKKEYS[] = {"api", "sdk"};

  Jval profiles = cfg.get("profiles");
  if (!profiles.ismap()) {
    return;
  }

  for (const auto& pkv : profiles.mval) {
    const Jval& prof = pkv.second;
    if (!prof.ismap()) {
      continue;
    }
    const std::string ppath = "profiles." + pkv.first;

    checkfeatures_scan(prof.get("feature"), ppath + ".feature", secrets, reserved);

    for (const char* bkey : BLOCKKEYS) {
      Jval blocks = prof.get(bkey);
      if (!blocks.ismap()) {
        continue;
      }
      for (const auto& bkv : blocks.mval) {
        const Jval& block = bkv.second;
        if (!block.ismap()) {
          continue;
        }
        const std::string bpath = ppath + "." + bkey + "." + bkv.first;

        // The block's own `secret` holds NAMES. resolve_profile checks
        // them again per instance (station_secret_name); this catches
        // them at open(), for the whole file at once.
        if (block.has("secret")) {
          secretnames(block.get("secret"), bpath + ".secret", secrets, invalid);
        }

        userinfo(block.get("base"), bpath + ".base", secrets);

        // `options` is passthrough to a generated constructor, so it is
        // the one place a value can hide.
        scan(block.get("options"), bpath + ".options", secrets, reserved);
        checkfeatures_scan(block.get("feature"), bpath + ".feature", secrets, reserved);
        checkpolicy(block.get("policy"), bpath + ".policy", invalid);
      }
    }
  }
}

// `plugin` is REMOVED, not aliased (design 3.4) - a deprecated alias
// would be a second grammar for one concept in sixteen ports. The shape
// already rejects it as an unexpected key; this says WHAT TO RENAME,
// because "unexpected key: plugin" alone does not, and the migration
// for a single-instance project is exactly this one rename.
inline std::string renamehint(const Jval& cfg) {
  Jval profiles = cfg.get("profiles");
  if (!profiles.ismap()) {
    return "";
  }
  std::vector<std::string> hit;
  for (const auto& pkv : profiles.mval) {
    if (pkv.second.ismap() && pkv.second.has("plugin")) {
      hit.push_back("profiles." + pkv.first);
    }
  }
  if (hit.empty()) {
    return "";
  }
  return "; rename `plugin` to `sdk` in " + join_strings(hit, ", ") +
         " - the keys are unchanged, an untagged ref IS an api slug (§3.4)";
}

}  // namespace detail

// The joint ref grammar's rules, as every refusal words them (6.1).
inline constexpr const char* NAME_RULE =
    "a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024";
inline constexpr const char* TAG_RULE = "a tag uses `[a-zA-Z0-9.~_-]`, max 1024";

inline bool check_instance_name(const std::string& name);
inline bool check_instance_tag(const std::string& tag);

namespace detail {

inline std::vector<std::string> sortedkeys(const Jval& map) {
  std::vector<std::string> keys;
  for (const auto& kv : map.mval) {
    keys.push_back(kv.first);
  }
  std::sort(keys.begin(), keys.end());
  return keys;
}

// Each key is what its map is keyed by: an `sdk` key a canonical ref, an
// `api` key a name (design 3.1). A key that is neither could never be
// reached by the ref an SDK binds under. Sorted, so every port reports
// the same faults in the same order.
inline std::vector<std::string> checkkeys(const Jval& cfg) {
  std::vector<std::string> faults;
  Jval profiles = cfg.get("profiles");
  if (!profiles.ismap()) {
    return faults;
  }
  for (const std::string& pname : sortedkeys(profiles)) {
    Jval prof = profiles.get(pname);
    if (!prof.ismap()) {
      continue;
    }
    const std::string where = "profile \"" + pname + "\" ";

    Jval api = prof.get("api");
    if (api.ismap()) {
      for (const std::string& key : sortedkeys(api)) {
        if (!check_instance_name(key)) {
          faults.push_back(where + "api \"" + key +
                           "\": an api block is keyed by a name, and " + NAME_RULE +
                           " (§3.1)");
        }
      }
    }

    Jval sdk = prof.get("sdk");
    if (sdk.ismap()) {
      for (const std::string& key : sortedkeys(sdk)) {
        std::string::size_type cut = key.find('$');
        std::string name = std::string::npos == cut ? key : key.substr(0, cut);
        std::string tag = std::string::npos == cut ? "" : key.substr(cut + 1);
        if (!check_instance_name(name)) {
          faults.push_back(where + "sdk \"" + key + "\": invalid instance name \"" +
                           name + "\": " + NAME_RULE + " (§6.1)");
        } else if (std::string::npos != cut && tag.empty()) {
          faults.push_back(where + "sdk \"" + key +
                           "\": an empty tag is written without its `$`, so the key is \"" +
                           name + "\" (§6.1)");
        } else if (!check_instance_tag(tag)) {
          faults.push_back(where + "sdk \"" + key + "\": invalid instance tag \"" + tag +
                           "\": " + TAG_RULE + " (§6.1)");
        }
      }
    }
  }
  return faults;
}

}  // namespace detail

// Normalize, then validate (design 4.2). Raises station_config_invalid
// with EVERY error at once - an eighteen-instance config that touches
// three of them must not die because the eighteenth has a typo'd
// package name.
//
// The budget check's faults join struct's in the same throw.
//
// Takes the NORMALIZED form. Handing it a raw config is the mistake
// design 4.2 exists to prevent, so every caller goes through
// normalize_config first (Station's constructor does exactly
// validate_config(normalize_config(config))).
inline Jval validate_config(const Jval& normalized) {
  std::vector<std::string> errs;
  detail::runshape(normalized, errs);

  std::vector<std::string> secrets;
  std::vector<std::string> reserved;
  std::vector<std::string> invalid;
  detail::scanconfig(normalized, secrets, reserved, invalid);

  if (!errs.empty() || !invalid.empty()) {
    std::vector<std::string> all = errs;
    all.insert(all.end(), invalid.begin(), invalid.end());
    throw StationError("station_config_invalid",
                       join_strings(all, "; ") + detail::renamehint(normalized));
  }
  std::vector<std::string> keys = detail::checkkeys(normalized);
  if (!keys.empty()) {
    throw StationError("station_instance_api", join_strings(keys, "; "));
  }
  if (!reserved.empty()) {
    throw StationError("station_feature_reserved", join_strings(reserved, "; "));
  }
  if (!secrets.empty()) {
    throw StationError("station_config_secret", join_strings(secrets, "; "));
  }
  return normalized;
}

// ---------------------------------------------------------------------
// Feature management (design station.md 8): the three-level merge, the
// constraint-and-band resolver, and the descriptor-derived checker.
//
// A port of typescript/src/feature.ts, which is canonical.
// ---------------------------------------------------------------------

// Reserved on a feature entry: not options, and never passed through to
// the SDK's own option map.
inline const std::vector<std::string>& reserved_keys() {
  static const std::vector<std::string> KEYS = {"active", "order"};
  return KEYS;
}

// `test` substitutes the base transport, so it takes the innermost
// band; `station` sits immediately outside it, pinned; everything else
// is band 0, outside station. HIGHER IS FURTHER IN.
//
// THE DEFAULT IS TODAY'S BEHAVIOUR EXPRESSED IN THE NEW MODEL rather
// than as a special case: a project that writes no `order` anywhere
// sees exactly today's nesting.
inline constexpr int BAND_DEFAULT = 0;
inline constexpr int BAND_STATION = 100;
inline constexpr int BAND_TEST = 200;

inline int default_band(const std::string& name) {
  if ("test" == name) {
    return BAND_TEST;
  }
  if ("station" == name) {
    return BAND_STATION;
  }
  return BAND_DEFAULT;
}

// A feature named in the config is one you are ASKING for, so an entry
// with no `active` is active.
inline bool feature_active(const Jval& entry) {
  if (!entry.ismap()) {
    return !(entry.isbool() && !entry.bval);
  }
  Jval a = entry.get("active");
  return !(a.isbool() && !a.bval);
}

// `feature` is the ONE key where design 3.3's shallow-per-key rule is
// wrong: composition is the entire point, a fleet default plus a
// per-instance tweak. So it is a TWO-LEVEL merge - per feature name,
// then per option key - AND NO DEEPER. A map-valued option REPLACES
// wholesale, which is what `{"$MERGE": {"deep": 2}}` states and what a
// port defaulting to a deep merge would silently get wrong.
//
// NO DEFAULTS ARE SYNTHESIZED HERE, which is why the caller passes RAW
// blocks: an entry mentioned at one level with only a tuning key must
// NOT synthesize `active` and switch on a feature a broader level
// turned off. That is the design 3.3 defect one level down.
inline Jval merge_features(const std::vector<Jval>& sources) {
  Jval out = Jval::map();
  for (const auto& src : sources) {
    if (!src.ismap()) {
      continue;
    }
    for (const auto& kv : src.mval) {
      if (!kv.second.ismap()) {
        out.set(kv.first, kv.second);  // a non-map entry replaces wholesale
        continue;
      }
      Jval prior = out.get(kv.first);
      Jval entry = prior.ismap() ? prior : Jval::map();
      for (const auto& okv : kv.second.mval) {
        entry.set(okv.first, okv.second);  // per option key, and NOT deeper
      }
      out.set(kv.first, entry);
    }
  }
  return out;
}

// The six sources for one instance, in design 3.3's order extended by
// the profile level:
//
//   1 base.feature            4 overlay.feature
//   2 base.api[<api>].feature 5 overlay.api[<api>].feature
//   3 base.sdk[<ref>].feature 6 overlay.sdk[<ref>].feature
//
// PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and within a profile
// the narrower block wins. Assembled here rather than at the call site
// so the order lives in exactly one place.
inline std::vector<Jval> feature_sources(const Jval& base, const Jval& overlay,
                                         const std::string& api, const std::string& ref) {
  return {
      base.get("feature"),
      base.get("api").get(api).get("feature"),
      base.get("sdk").get(ref).get("feature"),
      overlay.get("feature"),
      overlay.get("api").get(api).get("feature"),
      overlay.get("sdk").get(ref).get("feature"),
  };
}

// One row of the resolved order, OUTERMOST FIRST.
struct Ordered {
  std::string name;
  double band = 0;
  Jval entry;
};

namespace detail {

// `before`/`after` take a feature name or a list of them.
inline std::vector<std::string> listof(const Jval& v) {
  std::vector<std::string> out;
  if (v.isnone()) {
    return out;
  }
  if (v.islist()) {
    for (const auto& item : v.lval) {
      out.push_back(string_text(item));
    }
    return out;
  }
  out.push_back(string_text(v));
  return out;
}

// Plugin orders by ref, and a feature's name may be none: each goes as
// its place in the merged map.
inline std::string orderref(size_t at) {
  return "f" + std::to_string(at);
}

inline size_t orderat(const std::string& ref) {
  return static_cast<size_t>(std::stoul(ref.substr(1)));
}

// The features a constraint names, as their refs. One that names no
// feature here is dropped, so plugin never matches a name by its parts.
inline plugin::V targets(const Jval& named, const std::map<std::string, size_t>& pos) {
  plugin::V out = plugin::vlist();
  for (const auto& name : listof(named)) {
    auto found = pos.find(name);
    if (pos.end() != found) {
      plugin::push(out, plugin::vstr(orderref(found->second)));
    }
  }
  return out;
}

// An older plugin's ports differ on a band that is no integer, so a band
// goes as its rank among the bands present, counted by value.
inline double rankof(const std::vector<double>& bands, double band) {
  std::vector<double> below;
  for (double b : bands) {
    if (b < band && below.end() == std::find(below.begin(), below.end(), b)) {
      below.push_back(b);
    }
  }
  return static_cast<double>(below.size());
}

}  // namespace detail

// Resolve the activation order: constraints, then bands, then the
// feature's position in the merged map. The sort is voxgig/plugin's.
//
// `before`/`after` are SATISFIED VACUOUSLY when the named feature is
// absent - `after: 'test'` loads fine in a project with no test
// feature, which is sdkgen's `__after__` behaviour kept rather than
// reinvented.
//
// Constraints beat bands; bands break ties no constraint decides;
// remaining ties break by DECLARATION POSITION, so the result is a
// stable topological sort with no alphabetical accident in it.
//
// Returns OUTERMOST FIRST, the direction the chain composes in;
// compose_features turns it into the constructor's init order.
inline std::vector<Ordered> resolve_order(const Jval& merged) {
  std::vector<std::string> names;
  for (const auto& kv : merged.mval) {
    if (feature_active(kv.second)) {
      names.push_back(kv.first);
    }
  }

  std::map<std::string, size_t> pos;
  std::vector<double> bands;
  for (size_t i = 0; i < names.size(); i++) {
    pos[names[i]] = i;
    Jval b = merged.get(names[i]).get("order").get("band");
    bands.push_back(b.isnum() ? b.nval : static_cast<double>(default_band(names[i])));
  }

  plugin::V bindings = plugin::vlist();
  for (size_t i = 0; i < names.size(); i++) {
    Jval order = merged.get(names[i]).get("order");
    plugin::V spec = plugin::vmap();
    plugin::set(spec, "band", plugin::vnum(detail::rankof(bands, bands[i])));
    plugin::set(spec, "after", detail::targets(order.get("after"), pos));
    plugin::set(spec, "before", detail::targets(order.get("before"), pos));
    plugin::V binding = plugin::vmap();
    plugin::set(binding, "ref", plugin::vstr(detail::orderref(i)));
    plugin::set(binding, "pos", plugin::vnum(static_cast<double>(i)));
    plugin::set(binding, "order", spec);
    plugin::push(bindings, binding);
  }

  plugin::V placed;
  try {
    placed = plugin::resolveorder(bindings, nullptr);
  } catch (const plugin::PluginError& err) {
    if ("plugin_order_cycle" != err.code) {
      throw;
    }
    std::vector<std::string> stuck;
    plugin::V cycle = plugin::get(err.details, "cycle");
    for (size_t i = 0; i < plugin::len(cycle); i++) {
      stuck.push_back(names[detail::orderat(plugin::asstr(plugin::at(cycle, i)))]);
    }
    std::sort(stuck.begin(), stuck.end());
    throw StationError("station_feature_order",
                       "feature ordering constraints form a cycle among [" +
                           join_strings(stuck, ", ") + "]");
  }

  std::vector<Ordered> out;
  for (size_t i = 0; i < plugin::len(placed); i++) {
    size_t at = detail::orderat(plugin::asstr(plugin::at(placed, i)));
    Ordered row;
    row.name = names[at];
    row.band = bands[at];
    row.entry = merged.get(names[at]);
    out.push_back(row);
  }
  return out;
}

// Station's own position is PINNED and not orderable (design 8.4): an
// order that moves `station` away from immediately-outside-the-base is
// REJECTED, not honoured.
//
// The pin is INNERMOST, and the spelling matters. A chain composes with
// the FIRST binding outermost, so a pin written in sort terms -
// "station first" - would place every other wrapper between the adapter
// and the base: the exact inversion of the invariant, and one that
// would leave station's wire-truth events observing the wrong boundary
// while still looking ordered.
inline void check_pin(const std::vector<Ordered>& ordered) {
  int at = -1;
  int base = -1;
  for (size_t i = 0; i < ordered.size(); i++) {
    if (-1 == at && "station" == ordered[i].name) {
      at = static_cast<int>(i);
    }
    if (-1 == base && "test" == ordered[i].name) {
      base = static_cast<int>(i);
    }
  }
  if (-1 == at) {
    return;
  }
  int want = -1 == base ? static_cast<int>(ordered.size()) - 1 : base - 1;
  if (at != want) {
    throw StationError("station_feature_order",
                       "an ordering would move `station` away from immediately "
                       "outside the base transport; its position is pinned "
                       "innermost and is not orderable (§8.4)");
  }
}

// The position guard at bind (design station.md 3.3): names in init
// order, first-inited innermost. Strays named "base" are skipped: the
// generated makeFeature falls back to an inert BaseFeature for an
// unknown name, which never wraps or records the transport.
inline void check_wrap_order(const std::vector<std::string>& names) {
  int self_at = -1;
  int test_at = -1;
  int at = 0;
  for (const auto& name : names) {
    if ("base" == name) {
      continue;
    }
    if (-1 == self_at && "station" == name) {
      self_at = at;
    }
    if (-1 == test_at && "test" == name) {
      test_at = at;
    }
    at++;
  }
  int expected = -1 == test_at ? 0 : test_at + 1;
  if (self_at != expected) {
    std::string joined;
    for (size_t i = 0; i < names.size(); i++) {
      if (0 < i) joined += ", ";
      joined += names[i];
    }
    throw StationError("station_wrap_order",
                       "station must init immediately after the base transport; "
                       "feature order is [" + joined + "]");
  }
}

// THE IMPLICIT STATION ENTRY, added for ORDERING ONLY. `station` is never
// in `merged` - feature.station is reserved and rejected at validation
// (design 8.4) - so without it check_pin finds no station row and is a
// PERMANENT NO-OP: a constraint like `retry.order.after: "station"` would
// be treated as vacuous rather than rejected.
inline std::vector<Ordered> order_pinned(const Jval& merged) {
  Jval withstation = merged;
  Jval srow = Jval::map();
  srow.set("active", Jval::boolean(true));
  withstation.set("station", srow);
  std::vector<Ordered> ordered = resolve_order(withstation);
  check_pin(ordered);
  return ordered;
}

// Compose the resolved order into the ARRAY FORM the generated
// constructor takes. Reserved keys are not options and are never passed
// through to the SDK's own option map. The resolver runs outermost
// first; the array is init order, innermost first, because each wrapper
// wraps what the earlier ones left.
inline Jval compose_features(const std::vector<Ordered>& ordered) {
  Jval out = Jval::list();
  for (const auto& row : ordered) {
    Jval entry = Jval::map();
    entry.set("name", Jval::str(row.name));
    entry.set("active", Jval::boolean(true));
    if (row.entry.ismap()) {
      for (const auto& kv : row.entry.mval) {
        const auto& reserved = reserved_keys();
        if (std::find(reserved.begin(), reserved.end(), kv.first) != reserved.end()) {
          continue;
        }
        entry.set(kv.first, kv.second);
      }
    }
    out.push(entry);
  }
  std::reverse(out.lval.begin(), out.lval.end());
  return out;
}

// sdkgen's ordered list form of options.feature, or a map, as a map.
inline Jval feature_map(const Jval& feature) {
  if (!feature.islist()) {
    return feature.ismap() ? feature : Jval::map();
  }
  Jval out = Jval::map();
  for (const auto& item : feature.lval) {
    if (item.ismap() && item.get("name").isstr()) {
      Jval entry = Jval::map();
      for (const auto& kv : item.mval) {
        if ("name" != kv.first) {
          entry.set(kv.first, kv.second);
        }
      }
      out.set(item.get("name").sval, entry);
    }
  }
  return out;
}

// The FEATURE kindof of design 8.5 - "map"/"number" where the shape
// kindof says "object"/"integer". TWO DIFFERENT FUNCTIONS, and
// unifying them would make one of the two sets of messages wrong.
inline std::string feature_kindof(const Jval& v) {
  switch (v.type) {
    case Jval::Type::Absent:
    case Jval::Type::Null:
      return "null";
    case Jval::Type::List:
      return "list";
    case Jval::Type::Num:
      return "number";
    case Jval::Type::Map:
      return "map";
    case Jval::Type::Bool:
      return "boolean";
    case Jval::Type::Str:
      return "string";
  }
  return "null";
}

// The kinds an `optspec` type admits, in order of first mention; `any`
// when it admits every kind.
struct SpecKinds {
  std::vector<std::string> kinds;
  bool any = false;

  void add(const std::string& kind) {
    if (!has(kind)) {
      kinds.push_back(kind);
    }
  }

  bool has(const std::string& kind) const {
    return std::find(kinds.begin(), kinds.end(), kind) != kinds.end();
  }
};

inline bool is_spec_token(const std::string& text) {
  if (text.size() < 4 || '`' != text[0] || '$' != text[1] || '`' != text.back()) {
    return false;
  }
  for (size_t i = 2; i + 1 < text.size(); i++) {
    if (text[i] < 'A' || 'Z' < text[i]) {
      return false;
    }
  }
  return true;
}

// The fewest alternatives a `$NOF` count requires to admit a value.
inline double spec_least(const Jval& count) {
  const Jval least = count.ismap() ? count.get("min") : count;
  return least.isnum() ? least.nval : 0;
}

inline void spec_kinds(const Jval& spec, SpecKinds& out) {
  static const std::map<std::string, std::string> token_kind = {
      {"`$MAP`", "map"},          {"`$LIST`", "list"},       {"`$ARRAY`", "list"},
      {"`$STRING`", "string"},    {"`$NUMBER`", "number"},   {"`$INTEGER`", "number"},
      {"`$DECIMAL`", "number"},   {"`$BOOLEAN`", "boolean"}, {"`$FUNCTION`", "function"},
      {"`$NULL`", "null"},        {"`$NIL`", "null"},
  };
  if (spec.isstr() && is_spec_token(spec.sval)) {
    auto found = token_kind.find(spec.sval);
    if (token_kind.end() == found) {
      out.any = true;
    } else {
      out.add(found->second);
    }
    return;
  }
  if (spec.islist() && !spec.lval.empty() && spec.lval[0].isstr()) {
    const std::string& head = spec.lval[0].sval;
    // A value has one kind, so the alternatives bound it only when at
    // least one of them has to admit it.
    if ("`$NOF`" == head) {
      if (spec_least(1 < spec.lval.size() ? spec.lval[1] : Jval::absent()) < 1) {
        out.any = true;
        return;
      }
      for (size_t i = 2; i < spec.lval.size(); i++) {
        spec_kinds(spec.lval[i], out);
      }
      return;
    }
    if ("`$EXACT`" == head) {
      for (size_t i = 1; i < spec.lval.size(); i++) {
        out.add(feature_kindof(spec.lval[i]));
      }
      return;
    }
  }
  out.add(feature_kindof(spec));
}

// One design 8.5 fault. COLLECTED, never thrown - the callers own the
// throw.
struct FeatureFault {
  std::string code;
  std::string feature;
  std::string key;
  std::string message;
};

// Check a merged feature map against the SDK'S OWN DECLARATION.
//
// The schema arrives with the FACTORY rather than with a live client
// (design 6.2), so this needs no construction and no network - which is
// what lets check() run it for every instance in CI.
//
// Derived from the descriptor, NEVER hand-written, so it cannot drift:
// when a feature gains an option, the next regeneration teaches station
// about it with no station change.
//
// SCALARS AGREE BY CONSTRUCTION; COMPOUND OPTIONS ARE KIND-CHECKED
// ONLY, and that limit is real and deliberate: an empty list default
// says nothing reliable about its element type and a nested map default
// says nothing about its value shapes.
inline std::vector<FeatureFault> check_features(const Jval& merged,
                                                const Jval& descriptor) {
  std::vector<FeatureFault> faults;

  std::map<std::string, Jval> byname;
  std::vector<std::string> declared;
  Jval features = descriptor.get("features");
  if (features.islist()) {
    for (const auto& row : features.lval) {
      std::string name = string_text(row.get("name"));
      if (0 == byname.count(name)) {
        declared.push_back(name);
      }
      byname[name] = row;
    }
  }
  std::sort(declared.begin(), declared.end());

  for (const auto& name : sorted_keys_of(merged)) {
    auto found = byname.find(name);
    if (byname.end() == found) {
      FeatureFault fault;
      fault.code = "station_feature_unknown";
      fault.feature = name;
      fault.message = "the SDK has no feature \"" + name + "\"; it declares [" +
                      join_strings(declared, ", ") + "]";
      faults.push_back(fault);
      continue;
    }

    Jval entry = merged.get(name);
    if (!entry.ismap()) {
      continue;
    }
    Jval defaults = found->second.get("options");
    if (!defaults.ismap()) {
      defaults = Jval::map();
    }
    Jval typed = found->second.get("optspec");
    if (!typed.ismap()) {
      typed = Jval::map();
    }
    Jval strictv = found->second.get("strict");
    const bool strict = strictv.isbool() && strictv.bval;
    std::vector<std::string> declaredkeys = sorted_keys_of(defaults);
    for (const auto& key : sorted_keys_of(typed)) {
      if (std::find(declaredkeys.begin(), declaredkeys.end(), key) == declaredkeys.end()) {
        declaredkeys.push_back(key);
      }
    }
    std::sort(declaredkeys.begin(), declaredkeys.end());

    for (const auto& key : sorted_keys_of(entry)) {
      const auto& reserved = reserved_keys();
      if (std::find(reserved.begin(), reserved.end(), key) != reserved.end()) {
        continue;
      }

      if (!defaults.has(key) && !typed.has(key)) {
        // A feature the SDK does not close is $OPEN in its own option
        // spec, so refusing the key would be stricter than the SDK.
        if (!strict) {
          continue;
        }
        FeatureFault fault;
        fault.code = "station_feature_option";
        fault.feature = name;
        fault.key = key;
        fault.message = "feature \"" + name + "\" declares no option \"" + key +
                        "\"; it declares [" + join_strings(declaredkeys, ", ") + "]";
        faults.push_back(fault);
        continue;
      }

      // sdkgen widens every declared option to admit null, and a null
      // default constrains nothing.
      const Jval value = entry.get(key);
      if (value.isnull() || value.isabsent()) {
        continue;
      }

      // The type outranks the default: sdkgen's option spec does too.
      SpecKinds want;
      if (typed.has(key)) {
        spec_kinds(typed.get(key), want);
      } else if (defaults.get(key).isnull()) {
        want.any = true;
      } else {
        want.add(feature_kindof(defaults.get(key)));
      }
      std::string got = feature_kindof(entry.get(key));
      if (!want.any && !want.has(got)) {
        FeatureFault fault;
        fault.code = "station_feature_option";
        fault.feature = name;
        fault.key = key;
        fault.message = "feature \"" + name + "\" option \"" + key + "\" expects " +
                        join_strings(want.kinds, " or ") + ", but found " + got + ": " +
                        json_text(entry.get(key));
        faults.push_back(fault);
      }
    }
  }

  return faults;
}

// The joined messages of a fault list, for the one error a caller
// raises from them.
inline std::string fault_messages(const std::vector<FeatureFault>& faults) {
  std::vector<std::string> parts;
  for (const auto& fault : faults) {
    parts.push_back(fault.message);
  }
  return join_strings(parts, "; ");
}

// ---------------------------------------------------------------------
// Profiles (design station.md 3.5): station.json from cwd upward to the
// repo root, then ~/.voxgig/station.json; base 'default' + selected
// overlay, deep-merge per plugin EXCEPT secrets.providers which
// replaces wholesale (chain order decides which store wins - a
// positional merge would be actively dangerous).
// ---------------------------------------------------------------------

inline std::string find_config_file(const std::string& from = "") {
  namespace fs = std::filesystem;
  std::error_code ec;
  fs::path dir = from.empty() ? fs::current_path(ec) : fs::path(from);
  dir = fs::absolute(dir, ec);
  for (;;) {
    fs::path candidate = dir / "station.json";
    if (fs::exists(candidate, ec)) {
      return candidate.string();
    }
    bool at_repo_root = fs::exists(dir / ".git", ec);
    fs::path parent = dir.parent_path();
    if (at_repo_root || parent == dir || parent.empty()) {
      break;
    }
    dir = parent;
  }
  const char* home = std::getenv("HOME");
  if (nullptr != home) {
    fs::path candidate = fs::path(home) / ".voxgig" / "station.json";
    if (fs::exists(candidate, ec)) {
      return candidate.string();
    }
  }
  return "";
}

inline bool valid_utf8(const std::string& text) {
  size_t took = 0;
  for (size_t i = 0; i < text.size(); i += took) {
    took = utf8_char(text, i);
    if (0 == took) {
      return false;
    }
  }
  return true;
}

// station.json text, parsed; a non-empty `file` names it in a refusal.
// Decoders disagree about an unpaired surrogate escape, which I-JSON
// forbids, so the text is scanned before it is decoded. A byte order mark
// stays in the text, where the JSON parse refuses it.
inline Jval parse_config(const std::string& text, const std::string& file = "") {
  std::string where = "station.json" + (file.empty() ? std::string() : " at " + file);
  if (!valid_utf8(text)) {
    throw StationError("station_config_invalid", where + " is not UTF-8");
  }
  std::string literal = jsonparse::unpairedsurrogate(text);
  if (!literal.empty()) {
    throw StationError("station_config_invalid",
                       where + " has an unpaired surrogate escape in " + literal);
  }
  try {
    return parse_json(text);
  } catch (const StationError& err) {
    throw StationError("station_config_invalid",
                       where + " is not valid JSON: " + err.message());
  }
}

// The parsed station.json, or absent when none is found. A malformed
// file is station_config_invalid NAMING THE FILE - a raw parse error
// escaping open() tells an operator nothing about which of the two
// candidate paths it read.
inline Jval load_config(const std::string& from = "") {
  std::string file = find_config_file(from);
  if (file.empty()) {
    return Jval::absent();
  }
  std::ifstream handle(file);
  std::stringstream buffer;
  buffer << handle.rdbuf();
  return parse_config(buffer.str(), file);
}

// Which side of design 6.3's review boundary the discovered
// station.json came from: 'none' when there is no file, 'user' when it
// is ~/.voxgig/station.json, else 'repo'. `package` names CODE TO LOAD
// and a user-level file sits outside the repo's review boundary, so
// this narrows one key rather than distrusting the whole file.
inline std::string config_scope(const std::string& from = "") {
  namespace fs = std::filesystem;
  std::string file = find_config_file(from);
  if (file.empty()) {
    return "none";
  }
  const char* home = std::getenv("HOME");
  if (nullptr != home) {
    std::error_code ec;
    fs::path user = fs::path(home) / ".voxgig" / "station.json";
    if (fs::path(file) == user || fs::equivalent(fs::path(file), user, ec)) {
      return "user";
    }
  }
  return "repo";
}

// Profile selection: the open() option, else VOXGIG_STATION_PROFILE,
// else 'default' (design station.md 3.5 - open() opts outrank env vars).
inline std::string select_profile(const std::string& opt_profile = "") {
  if (!opt_profile.empty()) {
    return opt_profile;
  }
  const char* env = std::getenv("VOXGIG_STATION_PROFILE");
  if (nullptr != env && '\0' != env[0]) {
    return env;
  }
  return "default";
}

struct ResolvedProfile {
  std::string name;
  Jval providers = Jval::list();  // sekreto ProviderSpec list
  // The api-level defaults in effect for this profile, keyed by api
  // slug. A REPORT, not an input to the instance merge below - collapsing
  // each namespace first and composing at the end is the exact algorithm
  // 3.3 forbids.
  Jval api = Jval::map();
  // Resolved instances, keyed by REF (`api$tag`, or a bare `api` for the
  // untagged one). An api block declares no instance of its own (3.1),
  // so it never creates an entry here.
  Jval sdk = Jval::map();
};

// The api half of a ref is the substring before the first `$`, and an
// untagged ref IS an api slug (design 3.4). LEXICAL, and that is the
// point: under the old free-form identity which api an instance used was
// itself a merged value, so a port that got the phasing wrong silently
// picked another api's defaults.
inline std::string refapi(const std::string& ref) {
  std::string::size_type at = ref.find('$');
  return std::string::npos == at ? ref : ref.substr(0, at);
}

// The block keys a higher level REPLACES whole: every key of a block
// whose value is a map. Plugin's ladder merges any other map key by
// key, and an overlay's `policy` merged into the base's is an allowlist
// that widens because two precedence levels met.
inline const std::vector<std::string>& block_replaces() {
  static const std::vector<std::string> KEYS = {"options", "policy", "agent", "feature"};
  return KEYS;
}

namespace detail {

inline plugin::V block_shape() {
  plugin::V shape = plugin::vmap();
  for (const auto& key : block_replaces()) {
    plugin::V directive = plugin::vmap();
    plugin::set(directive, "$MERGE", plugin::vstr("replace"));
    plugin::set(shape, key, directive);
  }
  return shape;
}

// A block crosses into plugin's value as its maps alone. Any other value
// goes as its place in `leaves`, and comes back as itself.
inline plugin::V lay(const Jval& v, std::vector<Jval>& leaves) {
  if (!v.ismap()) {
    leaves.push_back(v);
    return plugin::vnum(static_cast<double>(leaves.size() - 1));
  }
  plugin::V out = plugin::vmap();
  for (const auto& kv : v.mval) {
    plugin::set(out, kv.first, lay(kv.second, leaves));
  }
  return out;
}

inline Jval lift(const plugin::V& v, const std::vector<Jval>& leaves) {
  if (!plugin::ismap(v)) {
    return leaves.at(static_cast<size_t>(plugin::asnum(v)));
  }
  Jval out = Jval::map();
  for (const auto& key : plugin::keys(v)) {
    out.mval.emplace_back(key, lift(plugin::get(v, key), leaves));
  }
  return out;
}

// One level of the ladder as plugin reads it. A block that is no map
// declares nothing, and is left out.
inline plugin::V blocks(const Jval& level, std::vector<Jval>& leaves) {
  plugin::V out = plugin::vmap();
  for (const auto& kv : level.mval) {
    if (kv.second.ismap()) {
      plugin::V entry = plugin::vmap();
      plugin::set(entry, "options", lay(kv.second, leaves));
      plugin::set(out, kv.first, entry);
    }
  }
  return out;
}

// Design 3.3's four levels as plugin's document: an api block is a
// definition's default, an sdk block an instance's own, and the selected
// profile overlays both.
inline plugin::V ladderdoc(const std::string& pname, const Jval& base_api,
                           const Jval& base_sdk, const Jval& over_api,
                           const Jval& over_sdk, std::vector<Jval>& leaves) {
  plugin::V doc = plugin::vmap();
  plugin::set(doc, "default", blocks(base_api, leaves));
  plugin::set(doc, "instance", blocks(base_sdk, leaves));
  if (!pname.empty()) {
    plugin::V overlay = plugin::vmap();
    plugin::set(overlay, "default", blocks(over_api, leaves));
    plugin::set(overlay, "instance", blocks(over_sdk, leaves));
    plugin::V profiles = plugin::vmap();
    plugin::set(profiles, pname, overlay);
    plugin::set(doc, "profile", profiles);
  }
  return doc;
}

inline Jval ladder(const std::string& ref, const std::string& pname, const plugin::V& doc,
                   const std::vector<Jval>& leaves) {
  plugin::V input = plugin::vmap();
  plugin::set(input, "ref", plugin::vstr(ref));
  plugin::set(input, "shape", block_shape());
  plugin::set(input, "profile", plugin::vstr(pname));
  plugin::set(input, "doc", doc);
  try {
    return lift(plugin::resolveoptions(input), leaves);
  } catch (const plugin::PluginError& err) {
    throw StationError("station_instance_api", err.message);
  }
}

}  // namespace detail

inline std::vector<std::string> merged_keys(const Jval& a, const Jval& b) {
  std::set<std::string> keys;
  for (const Jval* m : {&a, &b}) {
    if (m->ismap()) {
      for (const auto& kv : m->mval) {
        keys.insert(kv.first);
      }
    }
  }
  return std::vector<std::string>(keys.begin(), keys.end());
}

// A configured secret name sekreto would reject is caught at profile
// load, not first request (14 station_secret_name) - and then the
// DERIVED names are checked for uniqueness, because envtoken is LOSSY.
//
// It collapses any run of non-alphanumerics to `_`, so `stripe$test` and
// an untagged instance of a `stripe-test` api both derive
// `stripe_test.apikey` and would silently share one credential.
//
// Two instances that EXPLICITLY name one secret are not a collision -
// that is the shared-key case the api-level `secret` exists for.
inline void checksecrets(const Jval& sdk, const std::string& profile_name) {
  for (const auto& entry : sdk.mval) {
    Jval secret = entry.second.get("secret");
    if (!secret.isnone()) {
      check_secret(secret, "profile \"" + profile_name + "\" sdk \"" + entry.first + "\": ");
    }
  }

  struct Seen {
    std::string ref;
    size_t index;
    bool derived;
  };
  auto credential = [](const Seen& at) {
    return "\"" + at.ref + "\"" + (0 == at.index ? "" : " (second credential)");
  };

  // Every first name before any second, so a collision of first names
  // reads the same whatever the second names hold.
  std::map<std::string, Seen> seen;
  for (size_t index = 0; index < SECRET_POSITIONS; index++) {
    for (const auto& entry : sdk.mval) {
      std::string written = written_secret(entry.second.get("secret"), index);
      Seen at{entry.first, index, written.empty()};
      std::string name = at.derived ? secretname_default(entry.first, index) : written;

      auto found = seen.find(name);
      if (seen.end() == found) {
        seen.emplace(name, at);
        continue;
      }
      const Seen& prior = found->second;
      if (!at.derived && !prior.derived) {
        continue;
      }
      if (prior.ref == at.ref) {
        throw StationError("station_secret_collision",
                           "profile \"" + profile_name + "\": instance \"" + at.ref +
                               "\" resolves both its credentials to secret name \"" + name +
                               "\", so they would be one value; name the second explicitly "
                               "too, as a list (§5.1)");
      }
      throw StationError(
          "station_secret_collision",
          "profile \"" + profile_name + "\": instances " + credential(prior) + " and " +
              credential(at) + " both resolve to secret name \"" + name +
              "\", so they would share one credential; name it explicitly on "
              "each, or at the api level to share it deliberately (§5.1)");
    }
  }
}

// sekreto's memory store takes text. A null is no value, and stays one.
inline Jval textvalues(const Jval& provider) {
  Jval held = provider.get("values");
  if (!held.ismap()) return provider;
  for (auto& entry : held.mval) {
    if (!entry.second.isnone()) entry.second = Jval::str(string_text(entry.second));
  }
  Jval out = provider;
  out.set("values", held);
  return out;
}

// Merge the base profile ('default') with the selected overlay.
//
// Design 3.3's total order for the two block levels, lowest first:
//
//   base.api[<api>] + base.sdk[<ref>] + overlay.api[<api>] + overlay.sdk[<ref>]
//
// PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE FLAT
// LEFT-TO-RIGHT MERGE. It must not be reorganized into "collapse each
// namespace, then put instance over api" - that lets every instance
// value beat every api value, so a production `api.stripe.policy` would
// fail to override a default profile's `sdk.stripe$test.policy`,
// silently keeping the wider allowlist in production. The merge is
// voxgig/plugin's ladder, which holds that order.
inline ResolvedProfile resolve_profile(const Jval& config, const std::string& profile_name) {
  Jval profiles = config.get("profiles");
  Jval base = profiles.get("default");
  Jval overlay = "default" == profile_name ? Jval::absent() : profiles.get(profile_name);

  // secrets.providers REPLACES wholesale; the default chain is env-only.
  Jval providers = overlay.get("secrets").get("providers");
  if (providers.isnone()) {
    providers = base.get("secrets").get("providers");
  }
  if (providers.isnone()) {
    providers = Jval::list();
    Jval env = Jval::map();
    env.set("kind", Jval::str("env"));
    providers.push(env);
  }

  Jval base_api = base.get("api");
  Jval over_api = overlay.get("api");
  Jval base_sdk = base.get("sdk");
  Jval over_sdk = overlay.get("sdk");

  // Plugin raises its own error on a key outside the ref grammar, and a
  // profile resolved without validation must still refuse it as station.
  std::vector<std::string> faults = detail::checkkeys(config);
  if (!faults.empty()) {
    throw StationError("station_instance_api", join_strings(faults, "; "));
  }

  const std::string pname = "default" == profile_name ? "" : profile_name;
  std::vector<Jval> leaves;

  plugin::V apidoc = detail::ladderdoc(pname, base_api, Jval::absent(), over_api,
                                       Jval::absent(), leaves);
  Jval api = Jval::map();
  for (const std::string& slug : merged_keys(base_api, over_api)) {
    api.set(slug, detail::ladder(slug, pname, apidoc, leaves));
  }

  plugin::V sdkdoc = detail::ladderdoc(pname, base_api, base_sdk, over_api, over_sdk, leaves);
  Jval sdk = Jval::map();
  for (const std::string& ref : merged_keys(base_sdk, over_sdk)) {
    Jval merged = detail::ladder(ref, pname, sdkdoc, leaves);

    // Defaults are applied ONCE, to the fully merged instance. Had the
    // overlay block carried a synthesized `active` into the merge, a
    // one-key environment override would silently re-enable an
    // integration the base declared inactive.
    if (merged.get("active").isabsent()) {
      merged.set("active", Jval::boolean(true));
    }
    if (merged.get("feature").isabsent()) {
      merged.set("feature", Jval::map());
    }

    sdk.set(ref, merged);
  }

  checksecrets(sdk, profile_name);

  ResolvedProfile out;
  out.name = profile_name;
  out.providers = providers;
  for (Jval& provider : out.providers.lval) {
    provider = textvalues(provider);
  }
  out.api = api;
  out.sdk = sdk;
  return out;
}

// The block that governs an instance: its own, else its api's.
inline Jval block_of(const ResolvedProfile& profile, const std::string& ref) {
  if (profile.sdk.has(ref)) {
    return profile.sdk.get(ref);
  }
  return profile.api.get(refapi(ref));
}

// design 3.5 for a named instance: the block's `options`, then its
// `base` (steps 3-6), under the caller's options (step 9), per top-level
// key.
inline Jval instance_options(const Jval& block, const Jval& opts) {
  Jval out = Jval::map();
  Jval blockopts = block.get("options");
  if (blockopts.ismap()) {
    for (const auto& kv : blockopts.mval) {
      out.set(kv.first, kv.second);
    }
  }
  std::string base = block.get("base").str_or("");
  if (!base.empty()) {
    out.set("base", Jval::str(base));
  }
  if (opts.ismap()) {
    for (const auto& kv : opts.mval) {
      out.set(kv.first, kv.second);
    }
  }
  return out;
}

// An entry of sdkgen's ordered list form of options.feature, by name.
inline bool feature_named(const Jval& item, const std::string& name) {
  return item.ismap() && item.get("name").isstr() && name == item.get("name").sval;
}

// The caller's station entry, from either form of options.feature.
inline Jval station_entry_of(const Jval& feature) {
  if (!feature.islist()) {
    Jval entry = feature.get("station");
    return entry.ismap() ? entry : Jval::map();
  }
  for (const auto& item : feature.lval) {
    if (feature_named(item, "station")) {
      Jval own = Jval::map();
      for (const auto& kv : item.mval) {
        if ("name" != kv.first) {
          own.set(kv.first, kv.second);
        }
      }
      return own;
    }
  }
  return Jval::map();
}

// A list is init order as given, so station takes its pinned place itself.
inline Jval with_station(const Jval& feature, const Jval& entry) {
  if (!feature.islist()) {
    Jval fmap = feature.ismap() ? feature : Jval::map();
    fmap.set("station", entry);
    return fmap;
  }
  Jval rest = Jval::list();
  for (const auto& item : feature.lval) {
    if (!feature_named(item, "station")) {
      rest.lval.push_back(item);
    }
  }
  size_t at = 0;
  for (size_t i = 0; 0 == at && i < rest.lval.size(); i++) {
    at = feature_named(rest.lval[i], "test") ? i + 1 : 0;
  }
  Jval named = Jval::map();
  named.set("name", Jval::str("station"));
  for (const auto& kv : entry.mval) {
    named.set(kv.first, kv.second);
  }
  rest.lval.insert(rest.lval.begin() + static_cast<std::ptrdiff_t>(at), named);
  return rest;
}

// ---------------------------------------------------------------------
// The instance ref grammar (design station.md 6.1), pinned by the
// `instanceref` corpus section.
//
//   REF_NAME = ^[a-zA-Z@][a-zA-Z0-9.~_\-/]*$   length 1..1024
//   REF_TAG  = ^[a-zA-Z0-9.~_-]+$  OR empty    length 0..1024
//   split on the FIRST `$`, so "a$b$c" is a good name with a bad tag
//
// A tag MAY start with a digit, because auto-tagging assigns integer
// tags, and admits neither `@` nor `/`. The empty tag is an ordinary
// tag. Both rules are voxgig/plugin's.
// ---------------------------------------------------------------------

inline bool check_instance_name(const std::string& name) {
  return plugin::checkname(plugin::vstr(name));
}

inline bool check_instance_tag(const std::string& tag) {
  return plugin::checktag(plugin::vstr(tag));
}

// Validate a ref and return its CANONICAL spelling: a trailing `$` (an
// empty tag) is never kept, so `stripe$` and `stripe` are ONE registry
// key rather than two.
inline std::string check_ref(const std::string& ref) {
  std::string::size_type cut = ref.find('$');
  std::string name = refapi(ref);
  std::string tag = std::string::npos == cut ? "" : ref.substr(cut + 1);

  if (!check_instance_name(name)) {
    throw StationError("station_instance_api",
                       "invalid instance name \"" + name + "\" in ref \"" + ref +
                           "\": " + NAME_RULE + " (§6.1)");
  }
  if (!check_instance_tag(tag)) {
    throw StationError("station_instance_api",
                       "invalid instance tag \"" + tag + "\" in ref \"" + ref +
                           "\": " + TAG_RULE + " (§6.1)");
  }
  return tag.empty() ? name : ref;
}

// `as` is a TAG, not a free name: a ref whose name half is another api
// is refused rather than quietly denoting some other definition.
inline void check_api(const std::string& api, const std::string& ref) {
  std::string named = refapi(ref);
  if (named == api) {
    return;
  }
  throw StationError("station_instance_api",
                     "instance \"" + ref + "\" names api \"" + named +
                         "\", but the SDK passed is api \"" + api +
                         "\"; `as` is a tag, not a free name (§6.1)");
}

// Design 6.1's rule. `instance` wins over `as`; a bare call returns the
// validated api slug; a `$`-LESS `as` IS ALWAYS A TAG and yields
// api+"$"+as; a `$`-bearing value is a full ref validated against the
// api.
//
// The `$`-less branch has NO EXCEPTION for "the tag happens to equal
// the api": design 6.1 says twice and emphatically that `as` is a tag
// rather than a free name, and a rule with no exceptions is the one
// that ports the same way sixteen times. Someone who wants the untagged
// instance passes no `as` at all.
inline std::string instance_ref(const std::string& api, const Jval& fopts) {
  Jval explicitref = fopts.get("instance");
  if (explicitref.isstr() && !explicitref.sval.empty()) {
    check_api(api, explicitref.sval);
    return check_ref(explicitref.sval);
  }

  Jval as = fopts.get("as");
  if (!as.isstr() || as.sval.empty()) {
    // The bare fallback is the SLUG - a name, never a ref: a `$` in it
    // is an invalid name, not an implicit tag.
    if (check_instance_name(api)) {
      return api;
    }
    throw StationError("station_instance_api",
                       "invalid instance name \"" + api + "\": " + NAME_RULE +
                           " (§6.1)");
  }

  if (std::string::npos == as.sval.find('$')) {
    return check_ref(api + "$" + as.sval);
  }
  check_api(api, as.sval);
  return check_ref(as.sval);
}

// ---------------------------------------------------------------------
// `package`: the validator this port keeps, and the loader it does not
// (design station.md 6.3, and the non-loader divergence).
// ---------------------------------------------------------------------

// Only MODULE NAMES, resolved by the host language's ordinary
// resolution from the application root - never a filesystem path, never
// a URL, never anything relative.
//
// THE SEGMENT CHECK IS NOT OPTIONAL AND IS NOT IMPLIED BY THE PREFIX
// CHECKS: "pkg/../../escape" starts with neither `.` nor `/`, so a
// first-character check passes it, and a host that resolved it would
// reach application-local code from OUTSIDE the named dependency.
//
// C++ HAS NO LOADER (see the divergence note on resolve_factory), so
// this is a pure validator here: it rejects a malformed `package` value
// with the same station_sdk_load message every loader port raises, and
// nothing in this port ever imports anything. Kept because it is pure
// and cheap and because a config shared with a loader port should fail
// the same way in both.
inline std::string check_package(const std::string& api, const std::string& pkg) {
  bool bad = pkg.empty();
  if (!bad) {
    bad = '.' == pkg[0] || '/' == pkg[0] || '~' == pkg[0];
  }
  if (!bad) {
    bad = std::string::npos != pkg.find("://") || std::string::npos != pkg.find('\\');
  }
  if (!bad) {
    size_t start = 0;
    for (size_t i = 0; i <= pkg.size(); i++) {
      if (i == pkg.size() || '/' == pkg[i]) {
        std::string seg = pkg.substr(start, i - start);
        if ("." == seg || ".." == seg) {
          bad = true;
          break;
        }
        start = i + 1;
      }
    }
  }
  if (bad) {
    throw StationError("station_sdk_load",
                       "api \"" + api +
                           "\": `package` must be a module name resolved from the "
                           "application root, not a path or URL: " +
                           canonical_serialize(Jval::str(pkg)));
  }
  return pkg;
}

// ---------------------------------------------------------------------
// The factory table (design station.md 6.2)
//
// A FACTORY IS A CONSTRUCTOR *PLUS* THE SDK'S STATIC CONFIG, not a bare
// callable. Station composes the ordered feature array FOR the
// constructor, so it needs the transport roles and the feature option
// schemas BEFORE construction - but the adapter builds and registers
// its descriptor DURING construction, so nothing would be known in
// time. The generated package emits its config as a module-level
// constant, which exists as soon as it is linked; station normalizes
// the descriptor AT PROVIDE TIME and three things follow: the per-api
// descriptor cache is populated at REGISTRATION rather than on first
// construction, check() can validate every instance's feature config
// WITHOUT constructing anything, and the adapter's registration during
// construction becomes a RECONCILIATION rather than the first sighting.
//
// PROCESS-GLOBAL, and station-independent: it holds no configuration,
// only "here is how to construct this api".
//
// THE C++ DIVERGENCE (design 6.2 path 1, and the loader's absence): of
// the three ways the table gets filled this port offers exactly ONE -
// `provide`, called by the application (or by a generated SDK's own
// registrar) before the first `sdk()`. A header vendored into a static
// C++ SDK has no module-init hook a linker is required to run, and C++
// has no import-by-name at run time at all. README.md states it in
// full.
// ---------------------------------------------------------------------

// The generated constructor, as station calls it: station-built options
// in, a client out. The client is `shared_ptr<void>` because a station
// library cannot name the generated SDK's type - the same opaque
// identity the binding seam already crosses with. A caller casts:
// `std::static_pointer_cast<TaskpadSDK>(client)`.
using ConstructFn = std::function<std::shared_ptr<void>(const Jval& options)>;

// What a generated package (or an application) hands station.
struct Factory {
  ConstructFn construct;
  Jval config;
};

// One registered api: the factory, plus the descriptor normalized at
// provide time.
struct FactoryEntry {
  std::string api;
  ConstructFn construct;
  Jval config;
  Jval descriptor;
  std::vector<std::string> warnings;
};

namespace detail {

inline std::mutex& factory_mutex() {
  static std::mutex m;
  return m;
}

inline std::map<std::string, std::shared_ptr<FactoryEntry>>& factory_table() {
  static std::map<std::string, std::shared_ptr<FactoryEntry>> table;
  return table;
}

// "The same pair", read literally. The dynamic ports compare object
// identity (`prior.construct === factory.construct`); C++ has no such
// handle - `std::function` is not equality-comparable and a generated
// SDK's config constant may be rebuilt per call - so sameness is the
// same callable TYPE and the same canonical config BYTES. Two
// registrations that differ in either are two factories.
inline bool same_factory(const FactoryEntry& prior, const Factory& incoming) {
  return prior.construct.target_type() == incoming.construct.target_type() &&
         canonical_serialize(prior.config) == canonical_serialize(incoming.config);
}

}  // namespace detail

inline std::shared_ptr<const FactoryEntry> factory_for(const std::string& api) {
  std::lock_guard<std::mutex> lock(detail::factory_mutex());
  auto& table = detail::factory_table();
  auto found = table.find(api);
  return table.end() == found ? nullptr : found->second;
}

// Register an api's { construct, config } pair.
//
// IDEMPOTENT per api: registering the SAME pair twice is a no-op,
// because a generated SDK's own registrar plus an explicit `provide`
// for one api is an ordinary thing for an application to end up with. A
// second registration with a DIFFERENT factory is
// station_factory_conflict - a process has one build of an SDK, and
// picking between two silently is not a thing to do quietly.
inline std::shared_ptr<const FactoryEntry> provide(const std::string& api,
                                                   const Factory& factory) {
  std::lock_guard<std::mutex> lock(detail::factory_mutex());
  auto& table = detail::factory_table();

  auto found = table.find(api);
  if (table.end() != found) {
    if (detail::same_factory(*found->second, factory)) {
      return found->second;
    }
    throw StationError("station_factory_conflict",
                       "two different factories registered for api \"" + api +
                           "\"; a process has one build of an SDK, and picking "
                           "between two silently is not a thing to do quietly");
  }

  // AT PROVIDE TIME, which is the whole point of carrying `config` -
  // and with NO per-instance features, so the shared value holds only
  // api-stable metadata.
  Normalized norm = normalize_descriptor(factory.config, Jval::absent());

  auto entry = std::make_shared<FactoryEntry>();
  entry->api = api;
  entry->construct = factory.construct;
  entry->config = factory.config;
  entry->descriptor = norm.descriptor;
  entry->warnings = norm.warnings;
  table[api] = entry;
  return entry;
}

// The api slugs currently registered, sorted.
inline std::vector<std::string> provided() {
  std::lock_guard<std::mutex> lock(detail::factory_mutex());
  std::vector<std::string> out;
  for (const auto& kv : detail::factory_table()) {
    out.push_back(kv.first);
  }
  std::sort(out.begin(), out.end());
  return out;
}

// Test seam. The table is process-global by design, so a suite that
// registers factories has to be able to put the process back.
inline void reset_factories() {
  std::lock_guard<std::mutex> lock(detail::factory_mutex());
  detail::factory_table().clear();
}

// ---------------------------------------------------------------------
// Events (design station.md 6): a bounded ring buffer plus a live tap
// with serialized callbacks. Events never fail an operation; overflow
// drops oldest and the drop count is visible in status().
// ---------------------------------------------------------------------

inline long long now_ms() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

class EventBuffer {
 public:
  explicit EventBuffer(size_t max = 1000) : max_(max) {}

  void emit(const Jval& ev) {
    std::vector<std::function<void(const Jval&)>> taps;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      ring_.push_back(ev);
      if (ring_.size() > max_) {
        ring_.erase(ring_.begin());
        drops_++;
      }
      for (const auto& t : taps_) {
        taps.push_back(t.second);
      }
    }
    // Serialized, and a throwing tap must not fail the operation that
    // emitted the event.
    for (const auto& fn : taps) {
      try {
        fn(ev);
      } catch (...) {
      }
    }
  }

  std::vector<Jval> events() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return ring_;
  }

  // Subscribe; the returned function unsubscribes.
  std::function<void()> tap(const std::function<void(const Jval&)>& fn) {
    std::lock_guard<std::mutex> lock(mutex_);
    long long id = ++tapseq_;
    taps_.emplace_back(id, fn);
    return [this, id]() {
      std::lock_guard<std::mutex> inner(mutex_);
      taps_.erase(std::remove_if(taps_.begin(), taps_.end(),
                                 [id](const auto& t) { return t.first == id; }),
                  taps_.end());
    };
  }

  Jval status() const {
    std::lock_guard<std::mutex> lock(mutex_);
    Jval out = Jval::map();
    out.set("buffered", Jval::num(static_cast<double>(ring_.size())));
    out.set("dropped", Jval::num(static_cast<double>(drops_)));
    return out;
  }

 private:
  mutable std::mutex mutex_;
  std::vector<Jval> ring_;
  size_t max_;
  long long drops_ = 0;
  std::vector<std::pair<long long, std::function<void(const Jval&)>>> taps_;
  long long tapseq_ = 0;
};

// ---------------------------------------------------------------------
// What station hands an SDK's constructor (design station.md 3.6, the
// `construct` corpus section). Nothing is written into an SDK's options
// after this.
// ---------------------------------------------------------------------

// The names any sdkgen SDK has used for a credential option.
inline const std::vector<std::string>& credential_option_names() {
  static const std::vector<std::string> NAMES = {"apikey", "token", "username", "password",
                                                 "secret"};
  return NAMES;
}

namespace detail {

inline bool active_auth(const Jval& auth) {
  return auth.get("active").isbool() && auth.get("active").bval;
}

inline bool kind_is(const Jval& auth, const char* kind) {
  return auth.get("kind").isstr() && kind == auth.get("kind").sval;
}

inline bool listed(const std::vector<std::string>& names, const std::string& name) {
  return names.end() != std::find(names.begin(), names.end(), name);
}

inline std::vector<std::string> dotted(const std::string& id) {
  std::vector<std::string> keys;
  size_t start = 0;
  for (;;) {
    size_t dot = id.find('.', start);
    keys.push_back(id.substr(start, std::string::npos == dot ? std::string::npos : dot - start));
    if (std::string::npos == dot) {
      return keys;
    }
    start = dot + 1;
  }
}

inline Jval take_key(Jval& map, const std::string& key) {
  for (auto it = map.mval.begin(); it != map.mval.end(); ++it) {
    if (it->first == key) {
      Jval value = it->second;
      map.mval.erase(it);
      return value;
    }
  }
  return Jval::absent();
}

// Takes the value at keys[at..] out of map, removing each nested map the
// removal leaves empty; false when the path is absent.
inline bool take_out(Jval& map, const std::vector<std::string>& keys, size_t at, Jval& value) {
  if (!map.ismap() || !map.has(keys[at])) {
    return false;
  }
  if (at + 1 == keys.size()) {
    value = take_key(map, keys[at]);
    return true;
  }
  for (auto& entry : map.mval) {
    if (entry.first != keys[at]) {
      continue;
    }
    if (!take_out(entry.second, keys, at + 1, value)) {
      return false;
    }
    if (entry.second.ismap() && entry.second.mval.empty()) {
      take_key(map, keys[at]);
    }
    return true;
  }
  return false;
}

inline bool take_id(Jval& map, const std::string& id, Jval& value) {
  return take_out(map, dotted(id), 0, value);
}

inline void put_in(Jval& map, const std::vector<std::string>& keys, size_t at,
                   const Jval& value) {
  if (!map.ismap()) {
    map = Jval::map();
  }
  if (at + 1 == keys.size()) {
    map.set(keys[at], value);
    return;
  }
  Jval inner = map.get(keys[at]);
  put_in(inner, keys, at + 1, value);
  map.set(keys[at], inner);
}

inline bool held_value(const Jval& v, const std::string& placeholder) {
  return v.isstr() && !v.sval.empty() && placeholder != v.sval;
}

}  // namespace detail

inline std::vector<std::string> credential_options(const Jval& auth) {
  std::vector<std::string> ids;
  if (!detail::active_auth(auth) || !auth.get("credential").islist()) {
    return ids;
  }
  for (const auto& one : auth.get("credential").lval) {
    if (one.get("option").isstr()) {
      ids.push_back(one.get("option").sval);
    }
  }
  return ids;
}

// Auth is switched off where the options' `auth` is null or not active.
inline bool switched_off(const Jval& opts) {
  Jval auth = opts.get("auth");
  return opts.ismap() &&
         (auth.isnull() ||
          (auth.ismap() && auth.get("active").isbool() && !auth.get("active").bval));
}

inline Jval option_value(const Jval& options, const std::string& id) {
  Jval at = options;
  for (const auto& key : detail::dotted(id)) {
    if (!at.ismap() || !at.has(key)) {
      return Jval::absent();
    }
    at = at.get(key);
  }
  return at;
}

// The options construction takes out of the SDK's options, those it
// takes out of calleropts, and those that get the placeholder.
struct StripNames {
  std::vector<std::string> take;
  std::vector<std::string> callers;
  std::vector<std::string> plant;
};

inline StripNames strip_names(const Jval& auth, bool known, bool switched) {
  std::vector<std::string> ids = credential_options(auth);
  bool signs = detail::kind_is(auth, "hmac");
  StripNames out;
  out.take = credential_option_names();
  if (known) {
    for (const auto& id : ids) {
      if (!detail::listed(out.take, id)) {
        out.take.push_back(id);
      }
    }
    std::sort(out.take.begin(), out.take.end());
    if (signs) {
      out.take.erase(std::remove_if(out.take.begin(), out.take.end(),
                                    [&ids](const std::string& name) {
                                      return detail::listed(ids, name);
                                    }),
                     out.take.end());
    }
  }
  out.callers = credential_option_names();
  out.callers.push_back("key");
  if (known) {
    out.callers.insert(out.callers.end(), ids.begin(), ids.end());
  }
  if (known && detail::active_auth(auth) && !switched &&
      (detail::kind_is(auth, "apikey") || detail::kind_is(auth, "bearer"))) {
    out.plant = ids;
  }
  return out;
}

struct Stripped {
  Jval options;
  Jval calleropts;
  // Every credential option taken out, whatever its value.
  Jval taken;
};

// The credential options taken out of `opts`, the options without them,
// and, for a known API key or bearer token, the placeholder at each.
inline Stripped strip(const Jval& auth, bool known, const Jval& opts,
                      const std::string& placeholder) {
  StripNames names = strip_names(auth, known, switched_off(opts));
  Stripped out;
  out.options = opts.ismap() ? opts : Jval::map();
  out.taken = Jval::map();
  for (const auto& name : names.take) {
    Jval value;
    if (detail::take_id(out.options, name, value)) {
      out.taken.set(name, value);
    }
  }
  out.calleropts = out.options;
  for (const auto& name : names.callers) {
    Jval ignored;
    detail::take_id(out.calleropts, name, ignored);
  }
  for (const auto& id : names.plant) {
    detail::put_in(out.options, detail::dotted(id), 0, Jval::str(placeholder));
  }
  return out;
}

inline std::string rung_of(const Jval& auth, bool switched, const std::string& resolve) {
  if (!auth.ismap() || !detail::active_auth(auth) || detail::kind_is(auth, "hmac") || switched) {
    return "none";
  }
  return "proxy" == resolve ? "R2" : "R1";
}

struct Classified {
  // option -> value
  Jval hoisted;
  std::vector<std::string> dropped;
  std::vector<std::string> kept;
};

// What became of the values construction took out, once the instance's
// auth is known, and which credential options the SDK still holds.
inline Classified classify(const Jval& auth, const Jval& taken, const Jval& options,
                           const std::string& placeholder, const std::string& rung) {
  std::vector<std::string> ids = credential_options(auth);
  Classified out;
  out.hoisted = Jval::map();
  std::vector<std::string> names;
  for (const auto& kv : taken.mval) {
    names.push_back(kv.first);
  }
  std::sort(names.begin(), names.end());
  for (const auto& name : names) {
    Jval value = taken.get(name);
    if (!detail::held_value(value, placeholder)) {
      continue;
    }
    if ("none" != rung && detail::listed(ids, name)) {
      out.hoisted.set(name, value);
    } else {
      out.dropped.push_back(name);
    }
  }
  for (const auto& id : ids) {
    if (detail::held_value(option_value(options, id), placeholder)) {
      out.kept.push_back(id);
    }
  }
  std::sort(out.kept.begin(), out.kept.end());
  return out;
}

// Where the transport wrap puts the placeholder the SDK did not: false,
// or { in, name, prefix }.
inline Jval place_of(const Jval& auth, const Jval& opts, const std::string& rung) {
  if ("none" == rung || auth.isnone()) {
    return Jval::boolean(false);
  }
  Jval own = opts.get("auth").ismap() ? opts.get("auth") : Jval::map();
  std::string where =
      ascii::lower(auth.get("in").isnone() ? "header" : truthy_text(auth.get("in")));
  std::string at = "query" == where || "cookie" == where ? where : "header";
  std::string name = first_truthy_str(own.get("name"), auth.get("name"), "Authorization");
  if ("header" == at) {
    name = ascii::lower(name);
  }
  Jval prefix = auth.get("prefix");
  Jval place = Jval::map();
  place.set("in", Jval::str(at));
  place.set("name", Jval::str(name));
  place.set("prefix", Jval::str(own.get("prefix").isstr() ? own.get("prefix").sval
                                : prefix.isnone()           ? ""
                                                            : string_text(prefix)));
  return place;
}

// The whole construction step, as the corpus states it.
inline Jval construct(const Jval& spec, const std::string& placeholder) {
  Jval auth = spec.get("auth");
  Jval opts = spec.get("opts");
  bool known = spec.get("known").isbool() && spec.get("known").bval;
  Stripped stripped = strip(auth, known, opts, placeholder);
  std::string rung = rung_of(auth, switched_off(opts), spec.get("resolve").str_or(""));
  Classified classed = classify(auth, stripped.taken, stripped.options, placeholder, rung);
  Jval dropped = Jval::list();
  for (const auto& name : classed.dropped) {
    dropped.push(Jval::str(name));
  }
  Jval kept = Jval::list();
  for (const auto& name : classed.kept) {
    kept.push(Jval::str(name));
  }
  Jval out = Jval::map();
  out.set("calleropts", stripped.calleropts);
  out.set("dropped", dropped);
  out.set("hoisted", classed.hoisted);
  out.set("kept", kept);
  out.set("options", stripped.options);
  out.set("place", place_of(auth, stripped.options, rung));
  out.set("rung", Jval::str(rung));
  return out;
}

// ---------------------------------------------------------------------
// The allowlist, as station enforces it (design station.md 16, the
// `allow` corpus section): the keys a generated SDK checks against its
// own `allow.op`.
// ---------------------------------------------------------------------

// An operation. An empty entity or action is absent.
struct OpRef {
  std::string entity;
  std::string name;
  std::string action;
};

// The keys an operation is admitted by, most specific first. Raw access
// is admitted by its own name alone.
inline std::vector<std::string> op_keys(const OpRef& op) {
  if (op.entity.empty() && ("direct" == op.name || "graphql" == op.name)) {
    return {op.name};
  }
  std::vector<std::string> keys;
  if (!op.entity.empty()) {
    std::string base = op.entity + "." + op.name;
    if (!op.action.empty()) {
      keys.push_back(base + ":" + op.action);
    }
    keys.push_back(base);
  }
  keys.push_back(op.name);
  keys.push_back("*");
  return keys;
}

namespace detail {

inline std::string upper(std::string text) {
  for (auto& c : text) {
    c = ascii::upper(c);
  }
  return text;
}

inline std::set<std::string> allow_entries(const Jval& list) {
  std::set<std::string> out;
  for (const auto& entry : list.lval) {
    if (!entry.isstr()) {
      continue;
    }
    size_t start = entry.sval.find_first_not_of(" \t\n\v\f\r");
    if (std::string::npos != start) {
      size_t end = entry.sval.find_last_not_of(" \t\n\v\f\r");
      out.insert(upper(entry.sval.substr(start, end - start + 1)));
    }
  }
  return out;
}

}  // namespace detail

// "ok", station_op_allow or station_method_allow. A null op or method is
// not checked.
inline std::string allow_check(const Jval& policy, const std::optional<OpRef>& op,
                               const std::optional<std::string>& method) {
  if (!policy.ismap()) {
    return "ok";
  }
  if (op && policy.get("op").islist()) {
    std::set<std::string> admitted = detail::allow_entries(policy.get("op"));
    bool any = false;
    for (const auto& key : op_keys(*op)) {
      any = any || 0 < admitted.count(detail::upper(key));
    }
    if (!any) {
      return "station_op_allow";
    }
  }
  if (method && policy.get("method").islist() &&
      0 == detail::allow_entries(policy.get("method")).count(detail::upper(*method))) {
    return "station_method_allow";
  }
  return "ok";
}

inline StationError allow_refusal(const std::string& code, const std::string& plugin,
                                  const std::optional<OpRef>& op,
                                  const std::optional<std::string>& method) {
  if ("station_op_allow" == code) {
    return StationError(code, "operation \"" + op_keys(op ? *op : OpRef())[0] +
                                  "\" denied by the allow.op policy of plugin \"" + plugin +
                                  "\"");
  }
  return StationError(code, "method \"" + detail::upper(method ? *method : "") +
                                "\" denied by the allow.method policy of plugin \"" + plugin +
                                "\"");
}

// ---------------------------------------------------------------------
// Secrets (design station.md 5): sekreto resolves, station places. The
// broker holds resolved values privately; the SDK sees only the
// placeholder.
// ---------------------------------------------------------------------

inline std::string placeholder_for(const std::string& slug) {
  return "[station:" + slug + "]";
}

namespace detail {

inline bool unreserved(unsigned char c) {
  return ('A' <= c && c <= 'Z') || ('a' <= c && c <= 'z') || ('0' <= c && c <= '9') ||
         '-' == c || '.' == c || '_' == c || '~' == c;
}

inline int hexdigit(char c) {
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

// The length of the placeholder's match at url[at], each character
// literal or a %XX escape of it, within url[..end); 0 for no match.
inline size_t query_match(const std::string& url, size_t at, size_t end,
                          const std::string& placeholder) {
  size_t i = at;
  for (char ch : placeholder) {
    if (i < end && url[i] == ch) {
      i++;
    } else if (i + 3 <= end && '%' == url[i] && 0 <= hexdigit(url[i + 1]) &&
               0 <= hexdigit(url[i + 2]) &&
               hexdigit(url[i + 1]) * 16 + hexdigit(url[i + 2]) ==
                   static_cast<unsigned char>(ch)) {
      i += 3;
    } else {
      return 0;
    }
  }
  return i - at;
}

inline std::string replace_all(std::string text, const std::string& find,
                               const std::string& rep) {
  if (find.empty()) {
    return text;
  }
  size_t pos = 0;
  while ((pos = text.find(find, pos)) != std::string::npos) {
    text.replace(pos, find.size(), rep);
    pos += rep.size();
  }
  return text;
}

}  // namespace detail

// Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX.
inline std::string encode_query_value(const std::string& value) {
  static const char HEX[] = "0123456789ABCDEF";
  std::string out;
  for (unsigned char byte : value) {
    if (detail::unreserved(byte)) {
      out += static_cast<char>(byte);
    } else {
      out += '%';
      out += HEX[byte >> 4];
      out += HEX[byte & 0x0F];
    }
  }
  return out;
}

namespace detail {

inline std::string base64(const std::string& text) {
  static const char ALPHABET[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  size_t i = 0;
  for (; i + 2 < text.size(); i += 3) {
    unsigned a = static_cast<unsigned char>(text[i]);
    unsigned b = static_cast<unsigned char>(text[i + 1]);
    unsigned c = static_cast<unsigned char>(text[i + 2]);
    out += ALPHABET[a >> 2];
    out += ALPHABET[((a & 3) << 4) | (b >> 4)];
    out += ALPHABET[((b & 15) << 2) | (c >> 6)];
    out += ALPHABET[c & 63];
  }
  if (i < text.size()) {
    unsigned a = static_cast<unsigned char>(text[i]);
    unsigned b = i + 1 < text.size() ? static_cast<unsigned char>(text[i + 1]) : 0;
    out += ALPHABET[a >> 2];
    out += ALPHABET[((a & 3) << 4) | (b >> 4)];
    out += i + 1 < text.size() ? ALPHABET[(b & 15) << 2] : '=';
    out += '=';
  }
  return out;
}

}  // namespace detail

// A Basic credential's one value: the Base64 of the first, a colon and the second.
inline std::string basic_composite(const std::string& first, const std::string& second) {
  return detail::base64(first + ":" + second);
}

struct Substituted {
  std::string url;
  Jval headers;
};

// What Station::_inject sends in place of the request's own: `defurl`
// only when the fetchdef had a url, and `placed` when either URL now
// carries the value.
struct Injected {
  std::string url;
  Jval headers;
  Jval defurl;
  bool placed = false;
};

// The placeholder becomes the value in string header values and in the
// URL query, where it may arrive percent-encoded (either hex case) and
// the value goes in strictly encoded; the path and fragment are never
// touched. The headers are a copy.
inline Substituted substitute(const std::string& url, const Jval& headers,
                              const std::string& placeholder, const std::string& value) {
  Substituted out{url, Jval::map()};
  if (headers.ismap()) {
    for (const auto& entry : headers.mval) {
      out.headers.set(entry.first,
                      !placeholder.empty() && entry.second.isstr()
                          ? Jval::str(detail::replace_all(entry.second.sval, placeholder, value))
                          : entry.second);
    }
  }

  size_t q = url.find('?');
  size_t hash = url.find('#');
  if (placeholder.empty() || std::string::npos == q || (std::string::npos != hash && hash < q)) {
    return out;
  }
  size_t end = std::string::npos == hash ? url.size() : hash;
  std::string encoded = encode_query_value(value);
  std::string query;
  for (size_t i = q + 1; i < end;) {
    size_t n = detail::query_match(url, i, end, placeholder);
    if (0 < n) {
      query += encoded;
      i += n;
    } else {
      query += url[i];
      i++;
    }
  }
  out.url = url.substr(0, q + 1) + query + url.substr(end);
  return out;
}

// Whether the placeholder is already in a string header value or in the
// URL query.
inline bool holds(const std::string& url, const Jval& headers, const std::string& placeholder) {
  if (placeholder.empty()) {
    return false;
  }
  if (headers.ismap()) {
    for (const auto& entry : headers.mval) {
      if (entry.second.isstr() && std::string::npos != entry.second.sval.find(placeholder)) {
        return true;
      }
    }
  }
  size_t q = url.find('?');
  size_t hash = url.find('#');
  if (std::string::npos == q || (std::string::npos != hash && hash < q)) {
    return false;
  }
  size_t end = std::string::npos == hash ? url.size() : hash;
  for (size_t i = q + 1; i < end; i++) {
    if (0 < detail::query_match(url, i, end, placeholder)) {
      return true;
    }
  }
  return false;
}

namespace detail {

// As decodeURIComponent after `+` becomes a space; nothing where it
// would throw.
inline std::optional<std::string> form_decode(const std::string& text) {
  std::string out;
  for (size_t i = 0; i < text.size(); i++) {
    if ('%' == text[i]) {
      if (i + 2 >= text.size() || 0 > hexdigit(text[i + 1]) || 0 > hexdigit(text[i + 2])) {
        return std::nullopt;
      }
      out += static_cast<char>(hexdigit(text[i + 1]) * 16 + hexdigit(text[i + 2]));
      i += 2;
    } else {
      out += '+' == text[i] ? ' ' : text[i];
    }
  }
  if (!valid_utf8(out)) {
    return std::nullopt;
  }
  return out;
}

// The query parameter `name` holding the placeholder, appended where the
// query names no such parameter as a form decoder reads it.
inline std::string fill_query(const std::string& url, const std::string& name,
                              const std::string& placeholder) {
  size_t hash = url.find('#');
  size_t end = std::string::npos == hash ? url.size() : hash;
  size_t q = url.substr(0, end).find('?');
  if (std::string::npos != q) {
    for (size_t start = q + 1;;) {
      size_t amp = url.find('&', start);
      size_t stop = std::string::npos == amp || amp > end ? end : amp;
      std::string pair = url.substr(start, stop - start);
      size_t cut = pair.find('=');
      auto key = form_decode(std::string::npos == cut ? pair : pair.substr(0, cut));
      if (key && name == *key) {
        return url;
      }
      if (end == stop) {
        break;
      }
      start = stop + 1;
    }
  }
  std::string sep = std::string::npos == q ? "?" : q + 1 == end ? "" : "&";
  return url.substr(0, end) + sep + encode_query_value(name) + "=" +
         encode_query_value(placeholder) + url.substr(end);
}

inline std::string trim_space(const std::string& text) {
  size_t start = text.find_first_not_of(" \t\n\v\f\r");
  if (std::string::npos == start) {
    return "";
  }
  return text.substr(start, text.find_last_not_of(" \t\n\v\f\r") - start + 1);
}

inline bool cookie_named(const std::string& jar, const std::string& name) {
  for (size_t start = 0;;) {
    size_t semi = jar.find(';', start);
    std::string cookie =
        trim_space(jar.substr(start, std::string::npos == semi ? std::string::npos : semi - start));
    if (name == cookie.substr(0, cookie.find('='))) {
      return true;
    }
    if (std::string::npos == semi) {
      return false;
    }
    start = semi + 1;
  }
}

}  // namespace detail

// The request as the transport sends it: `defurl` only when the fetchdef
// had a url.
struct Filled {
  std::string url;
  std::optional<std::string> defurl;
  Jval headers;
};

// The placeholder where the SDK placed no credential, by the proxy's
// rules: a request that holds one keeps what it holds. The headers are
// a copy.
inline Filled fill(const Jval& place, const std::string& placeholder, const std::string& url,
                   const std::optional<std::string>& defurl, const Jval& headers) {
  Filled out{url, defurl, headers.ismap() ? headers : Jval::map()};
  if (!place.ismap() || holds(url, out.headers, placeholder) ||
      (defurl && holds(*defurl, Jval::absent(), placeholder))) {
    return out;
  }
  std::string in = place.get("in").str_or("");
  std::string name = place.get("name").str_or("");

  if ("query" == in) {
    out.url = detail::fill_query(url, name, placeholder);
    if (defurl) {
      out.defurl = detail::fill_query(*defurl, name, placeholder);
    }
    return out;
  }

  if ("cookie" == in) {
    std::string pair = name + "=" + placeholder;
    for (auto& entry : out.headers.mval) {
      if ("cookie" == ascii::lower(entry.first)) {
        std::string jar = entry.second.str_or("");
        if (!detail::cookie_named(jar, name)) {
          entry.second = Jval::str(jar.empty() ? pair : jar + "; " + pair);
        }
        return out;
      }
    }
    out.headers.set("cookie", Jval::str(pair));
    return out;
  }

  std::string lowered = ascii::lower(name);
  auto same = [&lowered](const std::pair<std::string, Jval>& entry) {
    return lowered == ascii::lower(entry.first);
  };
  for (const auto& entry : out.headers.mval) {
    if (same(entry) && entry.second.isstr() && !entry.second.sval.empty()) {
      return out;
    }
  }
  auto& mval = out.headers.mval;
  mval.erase(std::remove_if(mval.begin(), mval.end(), same), mval.end());
  std::string prefix = place.get("prefix").str_or("");
  out.headers.set(lowered, Jval::str(prefix.empty() ? placeholder : prefix + " " + placeholder));
  return out;
}

#ifdef VXSTN_SEKRETO
namespace detail {

// sekreto's C++ port builds and reads its chains unsynchronised.
inline std::mutex& sekreto_mutex() {
  static std::mutex mutex;
  return mutex;
}

// A provider entry as the plugin value sekreto::specof reads, nulls dropped.
inline plugin::V plugin_value(const Jval& v) {
  if (v.isstr()) {
    return plugin::vstr(v.sval);
  }
  if (v.islist()) {
    plugin::V out = plugin::vlist();
    for (const auto& item : v.lval) {
      plugin::push(out, plugin_value(item));
    }
    return out;
  }
  if (v.ismap()) {
    plugin::V out = plugin::vmap();
    for (const auto& entry : v.mval) {
      if (!entry.second.isnone()) {
        plugin::set(out, entry.first, plugin_value(entry.second));
      }
    }
    return out;
  }
  if (v.isbool()) {
    return plugin::vbool(v.bval);
  }
  if (v.isnum()) {
    return plugin::vnum(v.nval);
  }
  return plugin::vnull();
}

inline plugin::DefinitionPtr plugin_definition(const std::shared_ptr<void>& erased) {
  return std::static_pointer_cast<plugin::Definition>(erased);
}

}  // namespace detail
#endif

class SecretBroker {
 public:
  // `plugins` are sekreto plugin definitions, type-erased as a generated
  // SDK's featurePlugins("secrets") gives them. A chain sekreto cannot
  // build fails here.
  explicit SecretBroker(const Jval& providers,
                        const std::vector<std::shared_ptr<void>>& plugins = {})
      : providers_(providers) {
#ifdef VXSTN_SEKRETO
    std::lock_guard<std::mutex> lock(detail::sekreto_mutex());
    try {
      sekreto::SekretoOptions built;
      if (providers.islist()) {
        for (const auto& provider : providers.lval) {
          built.providers.push_back(sekreto::specof(detail::plugin_value(provider)));
        }
      }
      for (const auto& erased : plugins) {
        if (nullptr == erased) {
          throw std::invalid_argument("a plugin definition is null");
        }
        built.plugins.push_back(detail::plugin_definition(erased));
      }
      // The broker's cache is the only one, so refresh() reaches a lookup
      // in flight.
      built.cache = false;
      sekreto_ = std::make_shared<sekreto::Sekreto>(built);
    } catch (const std::exception& err) {
      throw StationError("station_secret_error", err.what());
    }
#else
    (void)plugins;
#endif
  }

  bool env_only() const {
#ifdef VXSTN_SEKRETO
    return false;
#else
    return true;
#endif
  }

  // The provider kinds an env-only broker cannot serve, for the warning
  // at open (design station.md 2.2); none when sekreto resolves.
  std::vector<std::string> unsupported_kinds() const {
    std::vector<std::string> out;
    if (!env_only()) {
      return out;
    }
    if (providers_.islist()) {
      for (const auto& p : providers_.lval) {
        std::string kind = p.ismap() ? p.get("kind").str_or("?") : "?";
        if ("env" != kind && std::find(out.begin(), out.end(), kind) == out.end()) {
          out.push_back(kind);
        }
      }
    }
    std::sort(out.begin(), out.end());
    return out;
  }

  // A hoisted credential belongs to the ONE CLIENT it was resident in,
  // so the override is keyed by INSTANCE and position (design 3.6, 5.3).
  void hoist(const std::string& instance, const std::string& value, size_t index = 0) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto& held = overrides_[instance];
    if (held.size() <= index) {
      held.resize(index + 1);
    }
    held[index] = value;
    hold_locked(value);
  }

  bool hoisted(const std::string& instance, size_t index = 0) const {
    std::lock_guard<std::mutex> lock(mutex_);
    return nullptr != override_locked(instance, index);
  }

  // A value the scrub keeps out of events and errors, never placed.
  void hold(const std::string& value) {
    std::lock_guard<std::mutex> lock(mutex_);
    hold_locked(value);
  }

  // Resolve the value for an INSTANCE's secret name. A miss and a store
  // that could not answer keep sekreto's distinction (design station.md
  // 5.2): station_secret_no_value, and station_secret_error with no retry
  // against a weaker store. A set-but-empty value is a hit.
  //
  // TWO KEYS, DELIBERATELY (design 5.3): the hoisted override by
  // INSTANCE, because a resident credential belongs to the one client
  // it came from; the resolution cache by SECRET NAME, because a
  // resolved value belongs to the name it was resolved for - so several
  // instances sharing one api-level `secret` cost one lookup rather
  // than one each. At 26 instances over 20 apis, keying the cache by
  // instance turns one store round-trip into 26.
  std::string value(const std::string& instance, const std::string& name, size_t index = 0) {
    uint64_t refreshes = 0;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      const std::string* override_ = override_locked(instance, index);
      if (nullptr != override_) {
        return *override_;
      }
      auto cached = cache_.find(name);
      if (cached != cache_.end()) {
        return cached->second;
      }
      refreshes = refreshes_;
    }

    std::optional<std::string> found = lookup(name);
    if (!found) {
      throw StationError("station_secret_no_value", "no store had \"" + name +
                                                        "\" for instance \"" +
                                                        instance + "\"");
    }

    std::lock_guard<std::mutex> lock(mutex_);
    if (refreshes == refreshes_) {
      cache_[name] = *found;
    }
    hold_locked(*found);
    return *found;
  }

  // Exact-value scrub, deliberately WITHOUT sekreto's four-character
  // readability floor (design station.md 7 as revised): on boundaries
  // where the promise is absolute, every held value is scrubbed
  // whatever its length, as is the form a query placement sends. Every
  // form is matched against the original text and the union of the
  // matches redacted, so no replacement can hide another form.
  std::string scrub(const std::string& text) const {
    std::vector<std::string> forms;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      for (const auto& value : held_) {
        if (!value.empty()) {
          forms.push_back(value);
          forms.push_back(encode_query_value(value));
        }
      }
    }
    auto reach = [&](size_t at) {
      size_t end = at;
      for (const auto& form : forms) {
        if (at + form.size() > end && 0 == text.compare(at, form.size(), form)) {
          end = at + form.size();
        }
      }
      return end;
    };

    std::string out;
    for (size_t i = 0; i < text.size();) {
      size_t stop = reach(i);
      if (stop == i) {
        out += text[i];
        i++;
        continue;
      }
      for (size_t j = i + 1; j < stop; j++) {
        stop = std::max(stop, reach(j));
      }
      out += "[redacted]";
      i = stop;
    }
    return out;
  }

  // Drop the cache so the next resolve asks the stores again, a lookup in
  // flight included (rotation support, design station.md 5.3). sekreto
  // keeps no cache to drop, so a refresh never waits on a lookup for
  // sekreto's lock. Hoisted overrides survive.
  void refresh() {
    std::lock_guard<std::mutex> lock(mutex_);
    refreshes_++;
    cache_.clear();
  }

 private:
  const std::string* override_locked(const std::string& instance, size_t index) const {
    auto held = overrides_.find(instance);
    if (held == overrides_.end() || held->second.size() <= index || !held->second[index]) {
      return nullptr;
    }
    return &*held->second[index];
  }

  void hold_locked(const std::string& value) {
    if (!value.empty() && held_.end() == std::find(held_.begin(), held_.end(), value)) {
      held_.push_back(value);
    }
  }

  // envkey(name) refuses a malformed name before any store is asked.
  std::optional<std::string> lookup(const std::string& name) const {
#ifdef VXSTN_SEKRETO
    envkey(name);
    std::lock_guard<std::mutex> lock(detail::sekreto_mutex());
    try {
      return sekreto_->tryget(name);
    } catch (const std::exception& err) {
      throw StationError("station_secret_error", err.what());
    }
#else
    std::string key = envkey(name);
    // A store of another kind ends the walk as an error, so no weaker
    // store answers in its place.
    if (providers_.islist()) {
      for (const auto& provider : providers_.lval) {
        std::string kind = provider.ismap() ? provider.get("kind").str_or("?") : "?";
        if ("env" != kind) {
          throw StationError("station_secret_error",
                             "provider kind \"" + kind +
                                 "\" is unavailable: sekreto is not compiled in, so solo "
                                 "mode is env-only (§2.2); the chain stops here rather than "
                                 "falling through to a weaker store (§5.2)");
        }
        const char* raw = std::getenv((provider.get("prefix").str_or("") + key).c_str());
        if (nullptr != raw) {
          return std::string(raw);
        }
      }
    }
    return std::nullopt;
#endif
  }

  mutable std::mutex mutex_;
  Jval providers_;
#ifdef VXSTN_SEKRETO
  std::shared_ptr<sekreto::Sekreto> sekreto_;
#endif
  std::map<std::string, std::vector<std::optional<std::string>>> overrides_;
  std::map<std::string, std::string> cache_;
  uint64_t refreshes_ = 0;
  std::vector<std::string> held_;
};

#if defined(SDK_CORE_TYPES_HPP)
// Convert an SDK Value into the library's own value model at the seam.
// Function-typed values (injectors, json thunks) have no JSON meaning
// and convert to absent, which the serializer drops.
inline Jval to_jval(const ::sdk::Value& v) {
  if (v.is_null()) {
    return Jval::null();
  }
  if (v.is_bool()) {
    return Jval::boolean(v.as_bool());
  }
  if (v.is_number()) {
    return Jval::num(v.as_double());
  }
  if (v.is_string()) {
    return Jval::str(v.as_string());
  }
  if (v.is_list()) {
    Jval out = Jval::list();
    for (const auto& item : *v.as_list()) {
      out.push(to_jval(item));
    }
    return out;
  }
  if (v.is_map()) {
    Jval out = Jval::map();
    for (const auto& kv : *v.as_map()) {
      Jval conv = to_jval(kv.second);
      if (!conv.isabsent()) {
        out.set(kv.first, conv);
      }
    }
    return out;
  }
  return Jval::absent();
}

namespace detail {

template <typename T, typename = void>
struct options_method : std::false_type {};

template <typename T>
struct options_method<T, std::void_t<decltype(std::declval<const T&>().options())>>
    : std::true_type {};

}  // namespace detail

// A context's options: a method from sdkgen 5, a field before.
template <typename Ctx>
::sdk::Value sdk_options(const Ctx& ctx) {
  if constexpr (detail::options_method<Ctx>::value) {
    return ctx.options();
  } else {
    return ctx.options;
  }
}
#endif  // SDK_CORE_TYPES_HPP

// ---------------------------------------------------------------------
// The Station (design D1: the in-process hub, solo mode)
// ---------------------------------------------------------------------

// open() options. `has_config`+`config` stand in for ts's explicit
// undefined-vs-null: has_config=false loads station.json from disk;
// has_config=true uses `config` verbatim (absent/null = no config at
// all, no file lookup).
struct StationOptions {
  std::string profile;         // '' = VOXGIG_STATION_PROFILE, else 'default'
  std::string proxy = "auto";  // 'auto' | 'off' | 'require' | <url> (tier C: never attaches)
  std::string folder;          // config search start ('' = cwd)
  bool has_config = false;
  Jval config;
  // Which side of design 6.3's review boundary this config is on.
  // has_repo_scoped=false infers it (true for an in-code config,
  // else config_scope(folder) != "user"); true reads `repo_scoped`.
  // READ THE EXPLICIT OPTION FIRST - inferring before reading it is a
  // real precedence bug that makes repo_scoped=false unsettable for any
  // caller passing a config in code, which is every test of the rule.
  bool has_repo_scoped = false;
  bool repo_scoped = true;
  // Accepted and INERT (the non-loader divergence, item 4): the preload
  // exists so one startup sequence serves a polyglot fleet.
  bool load = true;
  // sekreto plugin definitions a chain may name beyond the four built-in
  // kinds, as a generated SDK's featurePlugins("secrets") gives them;
  // inert where no sekreto is compiled in.
  std::vector<std::shared_ptr<void>> plugins;
};

class Station;

namespace detail {
inline std::mutex& ambient_mutex() {
  static std::mutex m;
  return m;
}
inline std::shared_ptr<Station>& ambient_ref() {
  static std::shared_ptr<Station> ambient;
  return ambient;
}
inline std::string& ambient_key_ref() {
  static std::string key;
  return key;
}
inline std::string opts_key(const StationOptions& opts) {
  Jval k = Jval::map();
  k.set("profile", Jval::str(opts.profile));
  k.set("proxy", Jval::str(opts.proxy));
  k.set("folder", Jval::str(opts.folder));
  k.set("has_config", Jval::boolean(opts.has_config));
  k.set("config", opts.config);
  k.set("has_repo_scoped", Jval::boolean(opts.has_repo_scoped));
  k.set("repo_scoped", Jval::boolean(opts.repo_scoped));
  k.set("load", Jval::boolean(opts.load));
#ifdef VXSTN_SEKRETO
  // Plugin definitions carry functions, so they are compared by name.
  Jval plugins = Jval::list();
  for (const auto& erased : opts.plugins) {
    plugins.push(Jval::str(nullptr == erased ? "" : plugin_definition(erased)->name));
  }
  k.set("plugins", plugins);
#endif
  return canonical_serialize(k);
}
inline long long next_corr() {
  static std::atomic<long long> seq{0};
  return ++seq;
}
}  // namespace detail

class Station : public std::enable_shared_from_this<Station> {
 public:
  // One registered INSTANCE. The registry is keyed by instance name,
  // not api slug: two clients of one api is the NORMAL case now, and
  // everything downstream keys on the instance - the placeholder (two
  // live instances of one api MUST have distinct placeholders or the
  // injection seam cannot tell which credential a header wants), the
  // transport wrap, op events, error events. `slug` is retained and
  // equal to `api`, which is what groups an instance with its siblings.
  struct PluginEntry {
    std::string name;
    std::string api;
    std::string slug;
    Jval descriptor;
    std::string rung;  // 'R1' | 'R2' | 'none'
    const void* client = nullptr;
    std::string secretname;
    // One per credential option, empty at rung "none" (design 3.6).
    std::vector<std::string> secretnames;
    // Where the transport puts the placeholder the SDK did not: false, or
    // { in, name, prefix }.
    Jval place;
    std::vector<std::string> warnings;
  };

  // What a construction took out of the SDK's options, waiting for the
  // registration its token names (design 3.6).
  struct Pending {
    Jval taken;
    bool named = false;
  };

  // What _register hands back to the binding (design station.md 3 item 1).
  struct Reg {
    std::string name;
    std::string api;
    std::string slug;  // == api, kept for the pre-instance spelling
    std::string placeholder;
    std::string secretname;
    std::string rung = "none";
    Jval block;  // the profile block that GOVERNS this instance
  };

  // One row of instances() (design 6.10).
  struct Instance {
    std::string name;
    std::string api;
    bool active = true;
    bool live = false;
    std::string rung = "none";
    Jval block;
  };

  // featuresOf()'s answer (design 8.7).
  struct FeatureSet {
    std::vector<std::string> ordered;
    Jval merged;
    // feature -> option key -> the level that wrote it.
    Jval from;
  };

  // One row of features() (design 6.7).
  struct FeatureRow {
    std::string instance;
    std::string api;
    std::vector<std::string> ordered;
    Jval merged;
    Jval from;
  };

  // features()'s filter. The string shorthand is `loose`; only the
  // object form can express `{feature: "debug"}` - "is debug on
  // anywhere?", the one that is twenty greps today.
  struct FeatureFilter {
    bool loose = false;
    std::string instance;
    std::string api;
    std::string feature;

    // The string shorthand: "this instance or this api", loose.
    static FeatureFilter of(const std::string& text);
  };

  struct CheckFailure {
    std::string name;
    std::string code;
    std::string message;
  };

  struct CheckResult {
    std::vector<std::string> ok;
    std::vector<CheckFailure> failed;
  };

  struct WarmResult {
    std::vector<std::string> warmed;
    std::vector<std::string> missed;
  };

  // Ambient instance (design station.md 10.2): open() is the idempotent
  // process-wide singleton; a second open() with conflicting options is
  // an error; a direct `Station st(opts)` stays isolated for tests.
  // open() is non-blocking - solo involves no network.
  static std::shared_ptr<Station> open(const StationOptions& opts = StationOptions()) {
    std::lock_guard<std::mutex> lock(detail::ambient_mutex());
    std::string key = detail::opts_key(opts);
    auto& ambient = detail::ambient_ref();
    if (nullptr != ambient) {
      if (key != detail::ambient_key_ref()) {
        throw StationError("station_open_conflict",
                           "Station::open() was already called with different options");
      }
      return ambient;
    }
    ambient = std::make_shared<Station>(opts);
    detail::ambient_key_ref() = key;
    return ambient;
  }

  // The ambient instance, or null - never creates one. The generated
  // station feature binds through this (design station.md 3.1: binding
  // is never implicit; only open() creates the ambient instance).
  static std::shared_ptr<Station> current() {
    std::lock_guard<std::mutex> lock(detail::ambient_mutex());
    return detail::ambient_ref();
  }

  // The static front door onto the ONE process-global factory table
  // (design 6.2). Station-independent: it holds no configuration, only
  // "here is how to construct this api", so it is deliberately not a
  // per-instance method.
  static void provide(const std::string& api, const Factory& factory) {
    ::vstation::provide(api, factory);
  }

  // Test seam: drop the ambient instance.
  static void reset() {
    std::lock_guard<std::mutex> lock(detail::ambient_mutex());
    detail::ambient_ref().reset();
    detail::ambient_key_ref().clear();
  }

  // The live station a construction token names (design 3.1): the token
  // rides the SDK's options as a string, where a closure cannot. A
  // station no shared_ptr owns is referenced without being owned, so it
  // must outlive the clients it builds; one being destroyed names none.
  static std::shared_ptr<Station> token_station(const std::string& token) {
    static const std::string PREFIX = "vstation:";
    if (0 != token.compare(0, PREFIX.size(), PREFIX)) {
      return nullptr;
    }
    unsigned long long serial = std::strtoull(token.c_str() + PREFIX.size(), nullptr, 10);
    std::lock_guard<std::mutex> lock(live_mutex());
    auto found = live().find(serial);
    if (live().end() == found) {
      return nullptr;
    }
    std::weak_ptr<Station> weak = found->second->weak_from_this();
    std::shared_ptr<Station> owned = weak.lock();
    if (nullptr != owned) {
      return owned;
    }
    std::weak_ptr<Station> none;
    bool unowned = !weak.owner_before(none) && !none.owner_before(weak);
    return unowned ? std::shared_ptr<Station>(std::shared_ptr<Station>(), found->second) : nullptr;
  }

  // The config as it was written, KEPT FOR PROVENANCE: the resolved
  // profile has already collapsed the levels that provenance has to
  // name, and featuresOf() reads these levels directly.
  //
  // Design 6.1's order: read the config, decide the scope, VALIDATE
  // (normalize first - handing validate a raw config is the mistake
  // design 4.2 exists to prevent), then resolve the profile from the
  // RAW config, never the normalized one.
  static Jval readconfig(const StationOptions& opts) {
    Jval raw = opts.has_config ? opts.config : load_config(opts.folder);
    if (!raw.isnone()) {
      validate_config(normalize_config(raw));
    }
    return raw;
  }

  static bool readscope(const StationOptions& opts) {
    if (opts.has_repo_scoped) {
      return opts.repo_scoped;
    }
    // A config that came IN CODE is repo-scoped by construction - the
    // application wrote it.
    if (opts.has_config) {
      return true;
    }
    return "user" != config_scope(opts.folder);
  }

  explicit Station(const StationOptions& opts = StationOptions())
      : opts_(opts),
        raw_(readconfig(opts)),
        repo_scoped_(readscope(opts)),
        profile_(resolve_profile(raw_, select_profile(opts.profile))),
        broker_(profile_.providers, opts.plugins),
        require_proxy_("require" == opts.proxy) {
    if ("auto" == opts_.proxy) {
      // The probe is deferred with the proxy itself (tier C: no wire
      // client); absence degrades to solo with a single warning event
      // naming the cause (design 14).
      Jval ev = Jval::map();
      ev.set("t", Jval::num(static_cast<double>(now_ms())));
      ev.set("kind", Jval::str("station"));
      Jval meta = Jval::map();
      meta.set("warn", Jval::str("proxy absent (not found); running solo"));
      ev.set("meta", meta);
      emit(ev);
    }

    // A chain naming a kind this station has no sekreto for is said at
    // open, not discovered at the first request.
    std::vector<std::string> missing = broker_.unsupported_kinds();
    if (!missing.empty()) {
      std::string kinds;
      for (size_t i = 0; i < missing.size(); i++) {
        if (0 < i) kinds += ", ";
        kinds += missing[i];
      }
      Jval ev = Jval::map();
      ev.set("t", Jval::num(static_cast<double>(now_ms())));
      ev.set("kind", Jval::str("station"));
      Jval meta = Jval::map();
      meta.set("warn",
               Jval::str("sekreto is not compiled in: provider kind(s) [" + kinds +
                         "] are unavailable in solo mode - secrets are env-only (§2.2), "
                         "and resolution reaching such a provider fails rather than "
                         "falling through. A generated SDK compiles sekreto with its "
                         "`secrets` feature"));
      ev.set("meta", meta);
      emit(ev);
    }

    warn_packages();

    std::lock_guard<std::mutex> lock(live_mutex());
    static unsigned long long serials = 0;
    serial_ = ++serials;
    live()[serial_] = this;
  }

  ~Station() {
    std::lock_guard<std::mutex> lock(live_mutex());
    live().erase(serial_);
  }

  Station(const Station&) = delete;
  Station& operator=(const Station&) = delete;

  // --- registration (design station.md 3 item 1, called by the binding) ---

  // Is this client already bound here? Same construction, second
  // arrival must no-op (design 10.2 / ts Station._boundEntry).
  bool _bound(const void* client) const {
    std::lock_guard<std::mutex> lock(mutex_);
    for (const auto& entry : registry_) {
      if (entry.second.client == client) {
        return true;
      }
    }
    return false;
  }

  bool _wrapped(const void* utility) const {
    std::lock_guard<std::mutex> lock(mutex_);
    return 0 < wrapped_.count(utility);
  }

  void _mark_wrapped(const void* utility) {
    std::lock_guard<std::mutex> lock(mutex_);
    wrapped_.insert(utility);
  }

  // The DECLARED instance an assigned tag stands for, or the name
  // itself. create("stripe$prod") registers under `stripe$1`, and every
  // question about that client's configuration - its secret, its base,
  // its egress policy - is a question about `stripe$prod`.
  std::string declared_ref(const std::string& name) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto found = alias_of_.find(name);
    return alias_of_.end() == found ? name : found->second;
  }

  // The profile block that GOVERNS an instance - its own if the profile
  // declares it, otherwise its API's.
  //
  // ONE RULE, ONE PLACE. resolve_profile builds profile.sdk from the
  // declared refs alone (an api block declares no instance, design
  // 3.1), which leaves an IMPERATIVE instance - named but never written
  // into config - with no block at all, so the api-level `secret`,
  // `base` and most seriously `policy.hosts` did not reach it, and a
  // profile that denied egress everywhere denied nothing for a tagged
  // client. Registration and the transport seam must both ask HERE.
  Jval block_for(const std::string& name) const {
    return block_of(profile_, declared_ref(name));
  }

  // The per-api descriptor cache (design 6.11). THE DESCRIPTOR IS
  // SHARED because it describes the API rather than any use of it: at
  // 26 instances over 20 apis that is 20 normalizations, not 26, and
  // the canonical serialization is computed once per api too.
  //
  // Normalized with NO per-instance features, so the shared value holds
  // only api-stable metadata - which is what the factory table already
  // does at provide time. Per-instance activation is features_of()'s
  // answer; a cache keyed by slug but built from the first instance's
  // feature map would make descriptor_of() construction-order-dependent.
  Normalized describe(const Jval& config) {
    Jval slug = config.get("main").get("slug");
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (!slug.isnone()) {
        auto hit = descriptor_cache_.find(string_text(slug));
        if (descriptor_cache_.end() != hit) {
          return hit->second;
        }
      }
    }
    Normalized norm = normalize_descriptor(config, Jval::absent());
    {
      std::lock_guard<std::mutex> lock(mutex_);
      descriptor_cache_[norm.descriptor.get("slug").str_or("")] = norm;
    }
    return norm;
  }

  // `fopts` is the station feature's own option map - the seam's
  // options.feature.station entry. Station knows the instance name
  // before construction begins and passes it through there, so
  // registration has one spelling on both entry paths; a bare build
  // with no name falls back to the api slug, which is today's behaviour
  // and why the single-instance case is unchanged. `options` are the
  // SDK's own, which registration reads and never writes (design 3.6).
  Reg _register(const void* client, const Jval& config, const Jval& options, const Jval& fopts) {
    Normalized norm = describe(config);
    std::string api = norm.descriptor.get("slug").str_or("");
    std::string name = instance_ref(api, fopts);

    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (0 < registry_.count(name)) {
        throw StationError("station_bound_twice",
                           "instance \"" + name +
                               "\" is already registered; binding one client twice is "
                               "an error (§10.2)");
      }
    }

    Jval block = block_for(name);
    Jval auth = norm.descriptor.get("auth");
    std::string rung = rung_of(auth, switched_off(options), block.get("resolve").str_or(""));

    // Secret names by position: the feature option (in-code, design
    // station.md 9 config.options.secret), where set, replaces the
    // profile block's names whole, and a position neither names takes
    // the INSTANCE-derived default.
    //
    // The default takes the DECLARED ref, not the assigned tag, so
    // every per-request client of one instance shares one broker cache
    // entry (design 5.3). The descriptor's own auth.secretname stays
    // the API-level default and is NOT used here (design 6.11): one
    // descriptor is shared by every instance of an api and cannot hold
    // two instance-derived names.
    std::string declared = declared_ref(name);
    Jval option = secret_option(declared, fopts.get("secret"));
    std::string secretname = secretname_of(declared, 0, block.get("secret"), option);
    std::vector<std::string> secretnames;
    if ("none" != rung) {
      for (size_t i = 0; i < auth.get("credential").lval.size(); i++) {
        secretnames.push_back(secretname_of(declared, i, block.get("secret"), option));
      }
    }

    Reg reg;
    reg.name = name;
    reg.api = api;
    reg.slug = api;
    reg.rung = rung;
    reg.placeholder = "none" == rung ? "" : placeholder_for(name);
    reg.secretname = "none" == rung ? "" : secretname;
    reg.block = block;

    PluginEntry entry;
    entry.name = name;
    entry.api = api;
    entry.slug = api;
    entry.descriptor = norm.descriptor;
    entry.rung = rung;
    entry.client = client;
    // Stored ON THE ENTRY and read from there at the transport seam
    // with NO FALLBACK: re-deriving it there is how a tagged instance
    // with no explicit `secret` reads `stripe.apikey` where
    // registration recorded `stripe_test.apikey`.
    entry.secretname = secretname;
    entry.secretnames = secretnames;
    entry.place = place_of(auth, options, rung);
    entry.warnings = norm.warnings;

    {
      std::lock_guard<std::mutex> lock(mutex_);
      registry_[name] = entry;
      order_.push_back(name);
    }

    for (const auto& w : norm.warnings) {
      emit_warn(name, w);
    }
    settle_credentials(name, api, auth, options, rung, fopts);

    Jval ev = Jval::map();
    ev.set("t", Jval::num(static_cast<double>(now_ms())));
    ev.set("kind", Jval::str("construct"));
    ev.set("plugin", Jval::str(name));
    ev.set("api", Jval::str(api));
    Jval meta = Jval::map();
    meta.set("name", norm.descriptor.get("name"));
    meta.set("version", norm.descriptor.get("version"));
    meta.set("rung", Jval::str(rung));
    ev.set("meta", meta);
    emit(ev);

    return reg;
  }

  void _hoist(const std::string& name, const std::string& value, size_t index = 0) {
    broker_.hoist(name, value, index);
  }

  bool _at_rung(const std::string& name, const std::string& rung) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = registry_.find(name);
    return it != registry_.end() && rung == it->second.rung;
  }

  // What the transport sends in place of the request's own (design 5.3):
  // the placeholder filled where the SDK placed none, in any mode, and,
  // live at R1 where the request carries it, the credential in its place.
  // The arguments are never written. Nothing at rung "none";
  // StationError when the broker has no value.
  std::optional<Injected> _inject(const std::string& name, bool live, const std::string& url,
                                  const Jval& headers, const Jval& defurl) {
    PluginEntry entry;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto it = registry_.find(name);
      if (registry_.end() == it || "none" == it->second.rung) {
        return std::nullopt;
      }
      entry = it->second;
    }
    std::string placeholder = placeholder_for(name);
    std::optional<std::string> def;
    if (defurl.isstr()) {
      def = defurl.sval;
    }
    Filled filled = fill(entry.place, placeholder, url, def, headers);
    Injected out{filled.url, filled.headers,
                 filled.defurl ? Jval::str(*filled.defurl) : Jval::absent(), false};
    if (!live || "R1" != entry.rung ||
        !(holds(filled.url, filled.headers, placeholder) ||
          (filled.defurl && holds(*filled.defurl, Jval::absent(), placeholder)))) {
      return out;
    }
    std::string value = credential_of(name, entry);
    Substituted sent = substitute(filled.url, filled.headers, placeholder, value);
    out.url = sent.url;
    out.headers = sent.headers;
    out.placed = sent.url != filled.url;
    if (filled.defurl) {
      std::string sentdef = substitute(*filled.defurl, Jval::map(), placeholder, value).url;
      out.placed = out.placed || sentdef != *filled.defurl;
      out.defurl = Jval::str(sentdef);
    }
    return out;
  }

  // An entity operation the allowlist does not admit, refused at
  // PrePoint before its request (design 16).
  std::optional<StationError> _refused(const std::string& name, const std::string& corr,
                                       const std::optional<OpRef>& op) {
    Jval policy = block_for(name).get("policy").get("allow");
    if (policy.isnone() || !op || op->entity.empty()) {
      return std::nullopt;
    }
    std::string code = allow_check(policy, op, std::nullopt);
    if ("ok" == code) {
      return std::nullopt;
    }
    StationError err = allow_refusal(code, name, op, std::nullopt);
    emit_err(name, corr, err.code(), err.what());
    return err;
  }

  // Every refusal a solo station makes before a request goes out, in
  // the canonical order: the allowlist and `require` in any mode, then,
  // for a live request, the policy mode, the hosts allowlist, and an R2
  // instance (design 14, 16), which never falls back to this process's
  // own chain. `hosts` says whether a hosts policy governs the request.
  std::optional<StationError> _solo_refusal(const std::string& name, bool live,
                                            const std::string& fullurl,
                                            const std::optional<OpRef>& op,
                                            const std::string& method, bool& hosts) const {
    hosts = false;
    Jval block = block_for(name);
    Jval policy = block.get("policy").get("allow");
    if (!policy.isnone()) {
      std::string verb = method.empty() ? "GET" : method;
      std::string code = allow_check(policy, op, verb);
      if ("ok" != code) {
        return allow_refusal(code, name, op, verb);
      }
    }
    if (require_proxy_) {
      return StationError("station_no_proxy",
                          "proxy: \"require\" is set and no proxy is attached");
    }
    if (!live) {
      return std::nullopt;
    }
    std::string msg;
    std::string code = mode_refusal(block, name, msg);
    if (!code.empty()) {
      return StationError(code, msg);
    }
    Jval allow = block.get("policy").get("hosts");
    if (allow.islist()) {
      hosts = true;
      std::string host, hostname, path;
      parse_url(fullurl, host, hostname, path);
      bool allowed = false;
      for (const auto& h : allow.lval) {
        if (h.isstr() && h.sval == hostname) {
          allowed = true;
          break;
        }
      }
      if (!allowed) {
        return StationError("station_host_allow", "egress to \"" + hostname +
                                                      "\" denied by the hosts policy of plugin \"" +
                                                      name + "\"");
      }
    }
    if (_at_rung(name, "R2")) {
      return StationError("station_no_proxy",
                          "instance \"" + name +
                              "\" resolves its secret through the proxy (resolve: proxy), "
                              "and no proxy is attached");
    }
    return std::nullopt;
  }

  // --- the query/observe surface (design station.md 3.2, 6) ---

  // One entry per LIVE INSTANCE, and EXHAUSTIVE: auto-tagged entries
  // are NOT collapsed here, because inspection, health reporting and
  // cleanup all need to enumerate the clients create() produced, which
  // is exactly when you most want them. Truncation is a presentation
  // decision and belongs to status().
  Jval plugins() const {
    std::lock_guard<std::mutex> lock(mutex_);
    Jval out = Jval::list();
    for (const auto& name : order_) {
      const auto& entry = registry_.at(name);
      Jval p = Jval::map();
      p.set("name", Jval::str(entry.name));
      p.set("api", Jval::str(entry.api));
      p.set("slug", Jval::str(entry.slug));
      p.set("descriptor", entry.descriptor);
      p.set("rung", Jval::str(entry.rung));
      p.set("secretname", Jval::str(entry.secretname));
      Jval warnings = Jval::list();
      for (const auto& w : entry.warnings) {
        warnings.push(Jval::str(w));
      }
      p.set("warnings", warnings);
      out.push(p);
    }
    return out;
  }

  // Takes an INSTANCE name and returns its api's descriptor - one
  // object shared by every instance of that api (design 6.11).
  Jval descriptor_of(const std::string& name) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = registry_.find(name);
    if (it == registry_.end()) {
      throw StationError("station_no_plugin", "unknown instance \"" + name +
                                                  "\"; known: [" +
                                                  join_strings(order_, ", ") + "]");
    }
    return it->second.descriptor;
  }

  std::string canonical_descriptor(const std::string& name) const {
    return canonical_serialize(descriptor_of(name));
  }

  std::vector<Jval> events() const { return buffer_.events(); }

  std::function<void()> tap(const std::function<void(const Jval&)>& fn) {
    return buffer_.tap(fn);
  }

  Jval status() const {
    Jval out = Jval::map();
    out.set("mode", Jval::str("solo"));
    out.set("profile", Jval::str(profile_.name));
    Jval plugins_out = Jval::list();
    {
      std::lock_guard<std::mutex> lock(mutex_);
      for (const auto& name : order_) {
        const auto& entry = registry_.at(name);
        Jval p = Jval::map();
        p.set("name", Jval::str(entry.name));
        p.set("api", Jval::str(entry.api));
        p.set("slug", Jval::str(entry.slug));
        p.set("rung", Jval::str(entry.rung));
        plugins_out.push(p);
      }
    }
    out.set("plugins", plugins_out);
    out.set("events", buffer_.status());
    // Env-only, stated where an operator will read it (design 2.2).
    if (broker_.env_only()) {
      out.set("secrets", Jval::str("env-only"));
    }
    return out;
  }

  std::string redact(const std::string& text) const { return broker_.scrub(text); }

  // what() cannot be rewritten, so a transport error that quotes a held
  // value, or nests one that does (std::throw_with_nested), is replaced. A
  // nested_exception that captured nothing terminates on rethrow.
  bool reads_clean(const std::exception& err) const {
    std::string text = err.what();
    if (redact(text) != text) {
      return false;
    }
    const auto* nested = dynamic_cast<const std::nested_exception*>(&err);
    if (nullptr == nested || nullptr == nested->nested_ptr()) {
      return true;
    }
    try {
      nested->rethrow_nested();
    } catch (const std::exception& inner) {
      return reads_clean(inner);
    } catch (...) {
    }
    return true;
  }

  void refresh_secrets() { broker_.refresh(); }

  const ResolvedProfile& profile() const { return profile_; }
  bool requires_proxy() const { return require_proxy_; }

  // --- the declarative front door (design station.md 6) ---------------

  // Which side of design 6.3's review boundary this station's config
  // came from.
  bool repo_scoped() const { return repo_scoped_; }

  // The config AS WRITTEN. Kept for provenance - the resolved profile
  // has already collapsed the levels provenance has to name.
  const Jval& raw() const { return raw_; }

  // THE NON-LOADER DIVERGENCE (design 6.2/6.3, item 3). resolve_factory
  // has TWO paths everywhere the language has no import-by-name, and
  // C++ is one of them: the registered factory, then the error. THE
  // LOADER IS THE THIRD PATH EVERYWHERE ELSE AND DOES NOT EXIST HERE,
  // so the message names only the remedies this port actually offers -
  // a message telling a C++ user to set `api.<slug>.package` would send
  // them down a road with no end.
  std::shared_ptr<const FactoryEntry> resolve_factory(const std::string& api,
                                                      const Jval& block) const {
    (void)block;
    std::shared_ptr<const FactoryEntry> direct = factory_for(api);
    if (nullptr != direct) {
      return direct;
    }
    throw StationError("station_no_factory",
                       "no factory for api \"" + api +
                           "\"; call vstation::provide(\"" + api +
                           "\", ...) before the first sdk() - a generated C++ SDK "
                           "does that from its own registrar. `package` is not "
                           "honoured in the C++ port: C++ links its dependencies "
                           "and a vendored header has no module-init "
                           "hook a linker must run, so there is no import-by-name "
                           "at run time (§6.3)");
  }

  // Always empty here, and open() says why once per api (item 2).
  // `package` and `export` stay IN THE GRAMMAR - they are shape keys,
  // the corpus validates configs carrying them, and removing them would
  // break one-config-file-serves-a-polyglot-fleet - but this port
  // cannot honour them, and silence about that is worse than a warning.
  std::string loader_package(const std::string& api, const Jval& block) const {
    (void)api;
    (void)block;
    return "";
  }

  // Present and INERT (item 4): the preload exists so one startup
  // sequence serves a polyglot fleet. StationOptions{load=false} is
  // accepted and equally inert.
  void load() {}

  // One warning event per api whose declared block carries a non-empty
  // `package`, at open, once.
  void warn_packages() {
    Jval blocks = Jval::map();
    for (const auto& kv : profile_.sdk.mval) {
      blocks.set(kv.first, kv.second);
    }
    for (const auto& kv : profile_.api.mval) {
      if (!blocks.has(kv.first)) {
        blocks.set(kv.first, kv.second);
      }
    }

    std::set<std::string> seen;
    for (const auto& ref : sorted_keys_of(blocks)) {
      if (blocks.get(ref).get("package").str_or("").empty()) {
        continue;
      }
      std::string api = refapi(ref);
      if (0 < seen.count(api)) {
        continue;
      }
      seen.insert(api);
      emit_warn(api, api,
                "`package` is not honoured in the C++ port: C++ links its "
                "dependencies and a vendored header has no "
                "module-init hook a linker must run, so there is no "
                "import-by-name at run time. api \"" +
                    api +
                    "\" must arrive through vstation::provide (§6.3); "
                    "everything else in this config still applies");
    }
  }

  // Every DECLARED instance, sorted by name. A different question from
  // plugins(), and the answers differ routinely: a lazily-started
  // instance is active and not yet live.
  std::vector<Instance> instances() const {
    std::vector<Instance> out;
    for (const auto& name : sorted_keys_of(profile_.sdk)) {
      Jval block = profile_.sdk.get(name);
      Instance row;
      row.name = name;
      row.api = refapi(name);
      // `active: false` means BARRED FROM RUNNING - a declaration that
      // stays in the file and here while being refused a client.
      Jval act = block.get("active");
      row.active = !(act.isbool() && !act.bval);
      row.block = block;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        auto found = registry_.find(name);
        row.live = registry_.end() != found;
        row.rung = row.live ? found->second.rung : "none";
      }
      out.push_back(row);
    }
    return out;
  }

  // The merged, ordered feature set for one instance, WITH PROVENANCE
  // (design 8.7): which config level set each value. Provenance is the
  // half that makes a fleet view usable rather than merely correct - at
  // 26 instances "why is retry off here" is the question, and a merged
  // map alone cannot answer it.
  FeatureSet features_of(const std::string& name) const {
    std::string ref = declared_ref(name);
    std::string api = refapi(ref);
    Jval profiles = raw_.get("profiles");
    Jval base = profiles.get("default");
    Jval overlay = "default" == profile_.name ? Jval::map() : profiles.get(profile_.name);

    // LEVELS: one label per source, in design 3.3's order.
    const std::vector<std::string> levels = {
        "default.feature",           "default.api",           "default.sdk",
        profile_.name + ".feature",  profile_.name + ".api",  profile_.name + ".sdk",
    };
    std::vector<Jval> sources = feature_sources(base, overlay, api, ref);

    // LAST WRITER PER (feature, key) WINS, and the level that wrote it
    // is what `from` records.
    Jval from = Jval::map();
    for (size_t i = 0; i < sources.size(); i++) {
      if (!sources[i].ismap()) {
        continue;
      }
      for (const auto& fkv : sources[i].mval) {
        if (!fkv.second.ismap()) {
          continue;
        }
        Jval slot = from.get(fkv.first);
        if (!slot.ismap()) {
          slot = Jval::map();
        }
        for (const auto& okv : fkv.second.mval) {
          slot.set(okv.first, Jval::str(levels[i]));
        }
        from.set(fkv.first, slot);
      }
    }

    Jval merged = merge_features(sources);

    // Policy budget (design 16): rps/concurrency ceilings ride the
    // SDK's own `ratelimit` feature, configured by station. Composed
    // HERE, into the merged map every consumer reads, rather than
    // patched in at construction - so build() orders it with the
    // ordinary constraint-and-band rules, check()'s design 8.5 pass
    // catches a budget on an SDK with no ratelimit feature as
    // station_feature_unknown rather than a setting that quietly did
    // nothing, and the fleet view answers "is ratelimit on?" truthfully.
    //
    // `rps` maps to the token bucket's refill `rate` (per second - the
    // same unit); `concurrency` to its capacity `burst`, the number of
    // requests that can be in flight from a full bucket. POLICY WINS
    // over a `feature.ratelimit` config entry on exactly the keys it
    // sets - it is enforcement, not a default - and other tuning keys
    // survive beside it.
    Jval budget = block_for(name).get("policy").get("budget");
    if (budget.ismap()) {
      Jval prior = merged.get("ratelimit");
      Jval entry = prior.ismap() ? prior : Jval::map();
      Jval slot = from.get("ratelimit");
      if (!slot.ismap()) {
        slot = Jval::map();
      }
      entry.set("active", Jval::boolean(true));
      slot.set("active", Jval::str("policy.budget"));
      if (!budget.get("rps").isnone()) {
        entry.set("rate", budget.get("rps"));
        slot.set("rate", Jval::str("policy.budget"));
      }
      if (!budget.get("concurrency").isnone()) {
        entry.set("burst", budget.get("concurrency"));
        slot.set("burst", Jval::str("policy.budget"));
      }
      merged.set("ratelimit", entry);
      from.set("ratelimit", slot);
    }

    std::vector<Ordered> ordered = order_pinned(merged);

    FeatureSet out;
    for (const auto& row : ordered) {
      out.ordered.push_back(row.name);
    }
    out.merged = merged;
    out.from = from;
    return out;
  }

  // The fleet feature view: instance x feature, effective options, and
  // which config level set each (design 8.7). The default filter is
  // everything; FeatureFilter::of(text) is the string shorthand.
  std::vector<FeatureRow> features() const;

  std::vector<FeatureRow> features(const FeatureFilter& filter) const {
    std::vector<FeatureRow> rows;
    for (const auto& one : instances()) {
      if (filter.loose) {
        if (!filter.instance.empty() && one.name != filter.instance &&
            one.api != filter.api) {
          continue;
        }
      } else {
        if (!filter.instance.empty() && one.name != filter.instance &&
            one.api != filter.instance) {
          continue;
        }
        if (!filter.api.empty() && one.api != filter.api) {
          continue;
        }
      }

      FeatureSet resolved = features_of(one.name);
      FeatureRow row;
      row.instance = one.name;
      row.api = one.api;
      row.ordered = resolved.ordered;
      row.merged = resolved.merged;
      row.from = resolved.from;
      rows.push_back(row);
    }

    // `feature` filters the ROWS, not the instances: an instance that
    // does not carry the named feature is not part of the answer, and
    // the rows that remain are narrowed to it, so the view answers
    // "where is debug on, and with what" rather than "here is
    // everything, go and look".
    if (filter.feature.empty()) {
      return rows;
    }
    std::vector<FeatureRow> narrowed;
    for (const auto& row : rows) {
      if (!row.merged.has(filter.feature)) {
        continue;
      }
      FeatureRow one;
      one.instance = row.instance;
      one.api = row.api;
      for (const auto& n : row.ordered) {
        if (n == filter.feature) {
          one.ordered.push_back(n);
        }
      }
      one.merged = Jval::map();
      one.merged.set(filter.feature, row.merged.get(filter.feature));
      one.from = Jval::map();
      if (row.from.has(filter.feature)) {
        one.from.set(filter.feature, row.from.get(filter.feature));
      }
      narrowed.push_back(one);
    }
    return narrowed;
  }

  // The lowest positive integer tag not already taken, by a LIVE
  // instance or a DECLARED one.
  //
  // THE REGISTRY ALONE IS NOT ENOUGH: a profile may declare `stripe$1`,
  // and until something constructs it the registry says false - so
  // create("stripe$prod") would take that identity, instances() would
  // report the declared `stripe$1` as live with the wrong client, and a
  // later sdk("stripe$1") would fail station_bound_twice against a
  // binding that was never its own. Declaration reserves the name
  // whether or not it has been built.
  std::string autotag(const std::string& name) const {
    std::string api = refapi(name);
    std::lock_guard<std::mutex> lock(mutex_);
    for (long long n = 1;; n++) {
      std::string ref = api + "$" + std::to_string(n);
      if (0 == registry_.count(ref) && !profile_.sdk.has(ref)) {
        return ref;
      }
    }
  }

  // The inverted binding form, with the INSTANCE NAME the construction
  // registers under (design 6.1). C++ cannot overload on a leading
  // optional argument the way the canonical `options(instanceName?,
  // extra?)` does, so the name gets its own entry point and every
  // existing options({...}) call is unchanged.
  //
  // Design 3.6: the credentials come out of the options here, and wait
  // under a token in station's entry for the registration that names
  // them. A named instance whose factory is provided gets its
  // placeholder in their place.
  Jval options_for(const std::string& instance, const Jval& extra) const {
    Jval entry = station_entry_of(extra.get("feature"));
    Jval given = Jval::map();
    if (extra.ismap()) {
      for (const auto& kv : extra.mval) {
        ("as" == kv.first || "instance" == kv.first ? entry : given).set(kv.first, kv.second);
      }
    }
    if (!instance.empty()) {
      entry.set("instance", Jval::str(instance));
    }
    std::string ref = named_ref_of(entry);
    Jval auth = auth_for(ref);
    Stripped stripped =
        strip(auth, !auth.isnone(), ref.empty() ? given : instance_options(block_for(ref), given),
              ref.empty() ? "" : placeholder_for(ref));

    entry.set("active", Jval::boolean(true));
    entry.set("station", Jval::str(pending_add(stripped.taken, !ref.empty())));
    // The caller's options without a credential: the entry rides in
    // options an app may print.
    entry.set("calleropts", stripped.calleropts);
    stripped.options.set("feature", with_station(stripped.options.get("feature"), entry));
    return stripped.options;
  }

  // The ref an entry names before construction: an explicit instance, or
  // an `as` that is a full ref. A bare tag needs the SDK's api, and an
  // invalid name is left for registration to refuse.
  static std::string named_ref_of(const Jval& entry) {
    std::string name = entry.get("instance").str_or("");
    std::string as = entry.get("as").str_or("");
    if (name.empty() && std::string::npos != as.find('$')) {
      name = as;
    }
    if (name.empty()) {
      return "";
    }
    try {
      return check_ref(name);
    } catch (const StationError&) {
      return "";
    }
  }

  // The auth of a named instance's api where its factory is provided
  // before construction, else absent.
  static Jval auth_for(const std::string& ref) {
    std::shared_ptr<const FactoryEntry> entry = ref.empty() ? nullptr : factory_for(refapi(ref));
    return nullptr == entry ? Jval::absent() : entry->descriptor.get("auth");
  }

  // The shared construction path behind sdk() and create(). `as` is the
  // ASSIGNED tag, or "" when the instance is built under its own name.
  std::shared_ptr<void> build(const std::string& name, const std::string& as = "",
                              const Jval& overrides = Jval::absent()) {
    if (closed()) {
      throw StationError("station_no_plugin", "station is closed");
    }
    if (!profile_.sdk.has(name)) {
      throw StationError("station_no_instance",
                         "no declared instance \"" + name + "\"; declared: [" +
                             join_strings(sorted_keys_of(profile_.sdk), ", ") + "]");
    }
    Jval block = profile_.sdk.get(name);
    Jval act = block.get("active");
    if (act.isbool() && !act.bval) {
      throw StationError("station_instance_inactive",
                         "instance \"" + name +
                             "\" is declared with `active: false`, which bars it "
                             "from running while keeping it visible in instances()");
    }

    std::string api = refapi(name);
    std::shared_ptr<const FactoryEntry> entry = resolve_factory(api, block);

    FeatureSet resolved = features_of(name);

    // DESIGN 8.5 VALIDATES HERE, not only in check(): the schema
    // arrives with the factory, and EVERY path to a constructor comes
    // through this line. Per-call features are the last source of the
    // §8.3 merge (§3.3 step 9), so they are checked with the rest.
    Jval given = feature_map(overrides.ismap() ? overrides.get("feature") : Jval::absent());
    Jval extra = Jval::map();
    for (const auto& kv : given.mval) {
      if ("station" != kv.first) {
        extra.set(kv.first, kv.second);
      }
    }
    Jval merged = merge_features({resolved.merged, extra});
    std::vector<FeatureFault> faults = check_features(merged, entry->descriptor);
    if (!faults.empty()) {
      throw StationError(faults[0].code, fault_messages(faults));
    }

    // §8.4: the merged features reach the constructor as sdkgen's
    // ordered list, since a generated constructor sorts a map by name,
    // so the resolver orders the call's features with the rest. Station's
    // own entry is composed AFTER the user merge and always wins, which
    // is why `station` is dropped here and re-added by options_for: a
    // config file that can switch off the component reading it is not a
    // surface, it is a trap. A caller's own per-call entry rides through.
    std::vector<Ordered> rows;
    for (const auto& row : order_pinned(merged)) {
      if ("station" != row.name) {
        rows.push_back(row);
      }
    }
    Jval feature = compose_features(rows);
    if (given.get("station").ismap()) {
      Jval own = Jval::map();
      for (const auto& kv : given.get("station").mval) {
        own.set(kv.first, kv.second);
      }
      own.set("name", Jval::str("station"));
      feature.push(own);
    }

    Jval opts = instance_options(block, overrides);
    opts.set("feature", feature);

    // RECORD THE ALIAS, NOT THE FIELDS. Carrying the declared `secret`
    // through the feature options and stopping there leaves `policy`,
    // `base` and everything else behind, so an auto-tagged client
    // silently loses its declared instance's HOSTS ALLOWLIST and falls
    // back to the wider api-level one. Recording what the tag STANDS
    // FOR is one rule that every lookup already goes through.
    //
    // Only when the tag was ASSIGNED - a caller naming its own is
    // naming an instance, not aliasing one.
    std::string register_as = name;
    if (!as.empty() && as != name) {
      {
        std::lock_guard<std::mutex> lock(mutex_);
        alias_of_[as] = name;
      }
      register_as = as;
    }

    // The instance name reaches the adapter the same way it does on the
    // imperative path, so registration has one spelling. C++ has no
    // carried adapter - there is no `options.extend` in the generated
    // C++ SDK (see the header's design delta) - so the retrofit path
    // here is regeneration with the station feature installed, and the
    // constructor's own feature is what binds.
    return entry->construct(options_for(register_as, opts));
  }

  // Construct on first ask and CACHE by name. Synchronous - the caching
  // is what makes "get it where you need it" a real instruction.
  std::shared_ptr<void> sdk(const std::string& name) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto found = clients_.find(name);
      if (clients_.end() != found) {
        return found->second;
      }
    }
    std::shared_ptr<void> client = build(name, "", Jval::absent());
    std::lock_guard<std::mutex> lock(mutex_);
    clients_[name] = client;
    return client;
  }

  // An UNCACHED client from the same resolved config plus overrides,
  // for the case that genuinely wants a distinct one - a per-request
  // credential scope, a test double. Deliberately the longer name.
  //
  // It registers under an AUTO-ASSIGNED TAG, because every constructed
  // adapter registers under its instance name and station_bound_twice
  // fires on a second binding of one name: a second create("stripe")
  // would otherwise fail, which is exactly the per-request case this
  // exists for.
  std::shared_ptr<void> create(const std::string& name,
                               const Jval& overrides = Jval::absent()) {
    return build(name, autotag(name), overrides);
  }

  // Eagerly validate and construct every ACTIVE declared instance - for
  // CI (design 6.8). The point is to turn availability errors, which
  // are deliberately deferred to first use, into ONE failure at a
  // moment somebody is watching.
  CheckResult check() {
    CheckResult out;
    for (const auto& row : instances()) {
      if (!row.active) {
        continue;
      }
      try {
        // Design 8.5 runs FIRST and needs no construction: the schema
        // arrives with the factory, not with a live client, so a
        // feature typo is a CI failure rather than a setting that
        // quietly did nothing in production.
        std::shared_ptr<const FactoryEntry> entry = factory_for(row.api);
        if (nullptr != entry) {
          FeatureSet resolved = features_of(row.name);
          std::vector<FeatureFault> faults =
              check_features(resolved.merged, entry->descriptor);
          if (!faults.empty()) {
            CheckFailure fail;
            fail.name = row.name;
            fail.code = faults[0].code;
            fail.message = fault_messages(faults);
            out.failed.push_back(fail);
            continue;
          }
        }
        sdk(row.name);
        out.ok.push_back(row.name);
      } catch (const StationError& err) {
        CheckFailure fail;
        fail.name = row.name;
        fail.code = err.code();
        fail.message = err.message();
        out.failed.push_back(fail);
      }
    }
    return out;
  }

  // Batch-resolve secrets (design 6.9).
  //
  // With no names it warms the ACTIVE declared instances only, because
  // reaching for a credential belonging to a disabled integration is
  // the wrong default. warm(names) warms exactly what it is given,
  // inactive included, because an explicit name is an explicit request.
  //
  // THE REGISTRY IS THE AUTHORITY: a registered instance already
  // carries the resolved name, in-code `secret` feature option
  // included. A NAME NOBODY DECLARED OR REGISTERED IS A MISS, not a
  // lookup - a wider fallback would let a typo like `stripe$prodd`
  // derive a secret name, call the provider, and report a nonexistent
  // instance `warmed` off a shared api-level credential. Registered OR
  // declared, and nothing else.
  //
  // ONE RESOLUTION PER DISTINCT SECRET NAME. The broker's resolution
  // cache is keyed by secret name (design 5.3), so several instances
  // sharing one api-level `secret` cost one lookup. THE DEDUPLICATED
  // SET IS RESOLVED SERIALLY HERE: sekreto's C++ port reads its chain
  // unsynchronised, so lookups through it take turns anyway, and
  // env-only a resolution is a getenv. README.md states it.
  WarmResult warm(const std::vector<std::string>& names,
                  bool all_active = false) {
    std::vector<std::string> wanted = names;
    if (all_active) {
      wanted.clear();
      for (const auto& row : instances()) {
        if (row.active) {
          wanted.push_back(row.name);
        }
      }
    }

    WarmResult out;
    std::map<std::string, std::vector<std::string>> bysecret;
    std::vector<std::string> order;

    for (const auto& name : wanted) {
      bool live = false;
      bool r2 = false;
      std::string secretname;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        auto found = registry_.find(name);
        live = registry_.end() != found;
        if (live) {
          secretname = found->second.secretname;
          r2 = "R2" == found->second.rung;
        }
      }
      bool declared = profile_.sdk.has(name);
      if (!live && !declared) {
        out.missed.push_back(name);
        continue;
      }
      // R2 runs no chain here, and solo has no proxy to hold its grant.
      if (r2 || "proxy" == block_for(name).get("resolve").str_or("")) {
        out.missed.push_back(name);
        continue;
      }
      // A hoisted credential answers for its own instance alone, so it
      // stays out of the lookup a secret name shares.
      if (broker_.hoisted(name)) {
        out.warmed.push_back(name);
        continue;
      }
      if (secretname.empty()) {
        secretname = secretname_of(declared_ref(name), 0, block_for(name).get("secret"));
      }
      if (0 == bysecret.count(secretname)) {
        order.push_back(secretname);
      }
      bysecret[secretname].push_back(name);
    }

    std::sort(order.begin(), order.end());
    for (const auto& secretname : order) {
      bool ok = true;
      try {
        broker_.value(bysecret[secretname][0], secretname);
      } catch (const StationError&) {
        ok = false;
      }
      for (const auto& name : bysecret[secretname]) {
        (ok ? out.warmed : out.missed).push_back(name);
      }
    }

    std::sort(out.warmed.begin(), out.warmed.end());
    std::sort(out.missed.begin(), out.missed.end());
    return out;
  }

  // warm() with no argument: the ACTIVE declared instances.
  WarmResult warm() { return warm(std::vector<std::string>(), true); }

  // close(): flush (solo: nothing in flight), then warn of what
  // validation cannot see - a typo'd key silently configuring nothing is
  // the worst outcome for a secrets-and-policy file.
  void close() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (closed_) {
        return;
      }
      closed_ = true;
    }
    for (const auto& warn : unused()) {
      Jval ev = Jval::map();
      ev.set("t", Jval::num(static_cast<double>(now_ms())));
      ev.set("kind", Jval::str("station"));
      Jval meta = Jval::map();
      meta.set("warn", Jval::str(warn));
      ev.set("meta", meta);
      emit(ev);
    }
    {
      std::lock_guard<std::mutex> lock(detail::ambient_mutex());
      if (detail::ambient_ref().get() == this) {
        detail::ambient_ref().reset();
        detail::ambient_key_ref().clear();
      }
    }
  }

  // A declared instance nothing built, and an api block whose free-form
  // key no instance shares.
  std::vector<std::string> unused() const {
    std::vector<std::string> names;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      for (const auto& entry : registry_) {
        names.push_back(entry.first);
      }
    }
    std::set<std::string> built;
    std::set<std::string> apis;
    for (const auto& name : names) {
      built.insert(declared_ref(name));
      apis.insert(refapi(name));
    }
    std::vector<std::string> out;
    std::set<std::string> refs;
    for (const auto& entry : profile_.sdk.mval) {
      refs.insert(entry.first);
    }
    for (const auto& ref : refs) {
      apis.insert(refapi(ref));
      Jval active = profile_.sdk.get(ref).get("active");
      if (0 == built.count(ref) && !(active.isbool() && !active.bval)) {
        out.push_back("declared instance \"" + ref + "\" was never built");
      }
    }
    std::set<std::string> slugs;
    for (const auto& entry : profile_.api.mval) {
      slugs.insert(entry.first);
    }
    for (const auto& slug : slugs) {
      if (0 == apis.count(slug)) {
        out.push_back("api block \"" + slug + "\" is referenced by no instance");
      }
    }
    return out;
  }

  bool closed() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return closed_;
  }

  // --- event emitters (shared by core and the SDK seam) ---

  void emit(const Jval& ev) { buffer_.emit(ev); }

  // The api an instance belongs to: what the registry recorded, else
  // the lexical half of the ref. EVENTS CARRY BOTH `plugin` (the
  // instance) and `api` (what groups its siblings) ON EVERY KIND -
  // construction events carrying both while runtime events carried only
  // one is grouping that works exactly until it is used.
  std::string api_of(const std::string& name) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto found = registry_.find(name);
    return registry_.end() == found ? refapi(name) : found->second.api;
  }

  void emit_warn(const std::string& name, const std::string& api,
                 const std::string& warn) {
    Jval ev = Jval::map();
    ev.set("t", Jval::num(static_cast<double>(now_ms())));
    ev.set("kind", Jval::str("station"));
    if (!name.empty()) {
      ev.set("plugin", Jval::str(name));
      ev.set("api", Jval::str(api));
    }
    Jval meta = Jval::map();
    meta.set("warn", Jval::str(warn));
    ev.set("meta", meta);
    emit(ev);
  }

  void emit_warn(const std::string& name, const std::string& warn) {
    emit_warn(name, name.empty() ? "" : api_of(name), warn);
  }

  // Policy mode (design station.md 16): "" when the instance may send
  // live traffic, else the code a live request fails with, and `msg` its
  // message. `block` is the kill switch; record, replay and mock need the
  // proxy solo mode lacks.
  static std::string mode_refusal(const Jval& block, const std::string& name,
                                  std::string& msg) {
    Jval mode = block.get("policy").get("mode");
    if (mode.isnone() || (mode.isstr() && "live" == mode.sval)) {
      return "";
    }
    std::string text = mode.isstr() ? mode.sval : "";
    if ("block" == text) {
      msg = "egress denied: plugin \"" + name +
            "\" is policy mode \"block\", the kill switch (§16)";
      return "station_blocked";
    }
    msg = "policy mode \"" + text + "\" for plugin \"" + name +
          "\" needs an attached proxy, and none is attached";
    return "station_no_proxy";
  }

  // ( host-with-port, hostname, path ) from a URL, stdlib only. Mirrors
  // ts URL semantics: host keeps a non-default port, hostname strips
  // it, an empty path reads as '/'.
  static void parse_url(const std::string& url, std::string& host, std::string& hostname,
                        std::string& path) {
    host.clear();
    hostname.clear();
    path = url;
    size_t sep = url.find("://");
    if (std::string::npos == sep || 0 == sep) {
      return;
    }
    std::string scheme = ascii::lower(url.substr(0, sep));
    size_t astart = sep + 3;
    size_t aend = url.find_first_of("/?#", astart);
    std::string authority =
        url.substr(astart, (std::string::npos == aend ? url.size() : aend) - astart);
    std::string rest = std::string::npos == aend ? "" : url.substr(aend);
    size_t q = rest.find_first_of("?#");
    path = std::string::npos == q ? rest : rest.substr(0, q);
    if (path.empty() || '?' == path[0] || '#' == path[0]) {
      path = "/";
    }
    // The host follows the LAST '@', so a raw '@' in a password stays out.
    size_t at = authority.rfind('@');
    if (std::string::npos != at) {
      authority = authority.substr(at + 1);
    }
    hostname = authority;
    std::string port;
    size_t colon = authority.rfind(':');
    if (std::string::npos != colon) {
      std::string cand = authority.substr(colon + 1);
      bool digits = true;
      for (char c : cand) {
        if (!ascii::digit(c)) {
          digits = false;
          break;
        }
      }
      if (digits) {
        hostname = authority.substr(0, colon);
        port = cand;
      }
    }
    // As in URL.host: an ASCII host lower-cased, the port read as a number,
    // and an empty or default port dropped.
    hostname = ascii::lower(hostname);
    size_t lead = port.find_first_not_of('0');
    port = std::string::npos == lead ? (port.empty() ? "" : "0") : port.substr(lead);
    std::string dflt = "http" == scheme ? "80" : ("https" == scheme ? "443" : "");
    host = hostname;
    if (!port.empty() && port != dflt) {
      host = hostname + ":" + port;
    }
  }

  void emit_http(const std::string& name, const std::string& corr, const std::string& fullurl,
                 const std::string& method, int status, long long started, long long bytes) {
    std::string host, hostname, path;
    parse_url(fullurl, host, hostname, path);
    Jval ev = Jval::map();
    ev.set("t", Jval::num(static_cast<double>(started)));
    ev.set("kind", Jval::str("http"));
    ev.set("plugin", Jval::str(name));
    ev.set("api", Jval::str(api_of(name)));
    if (!corr.empty()) {
      ev.set("corr", Jval::str(corr));
    }
    Jval http = Jval::map();
    http.set("method", Jval::str(method.empty() ? "GET" : method));
    http.set("host", Jval::str(host));
    http.set("path", Jval::str(path));
    http.set("status", Jval::num(static_cast<double>(status)));
    http.set("durationMs", Jval::num(static_cast<double>(now_ms() - started)));
    http.set("bytes", Jval::num(static_cast<double>(bytes)));
    ev.set("http", http);
    emit(ev);
  }

  void emit_err(const std::string& name, const std::string& corr, const std::string& code,
                const std::string& message) {
    Jval ev = Jval::map();
    ev.set("t", Jval::num(static_cast<double>(now_ms())));
    ev.set("kind", Jval::str("error"));
    ev.set("plugin", Jval::str(name));
    ev.set("api", Jval::str(api_of(name)));
    if (!corr.empty()) {
      ev.set("corr", Jval::str(corr));
    }
    Jval err = Jval::map();
    if (!code.empty()) {
      err.set("code", Jval::str(code));
    }
    // The scrub keeps an upstream echo of a credential out of the event
    // stream (design station.md 7 as revised: exact-value, no floor).
    err.set("message", Jval::str(redact(message)));
    ev.set("err", err);
    emit(ev);
  }

  void emit_op(const std::string& name, const std::string& corr, const std::string& entity,
               const std::string& op, const std::string& outcome, long long duration_ms) {
    Jval ev = Jval::map();
    ev.set("t", Jval::num(static_cast<double>(now_ms())));
    ev.set("kind", Jval::str("op"));
    ev.set("plugin", Jval::str(name));
    ev.set("api", Jval::str(api_of(name)));
    if (!corr.empty()) {
      ev.set("corr", Jval::str(corr));
    }
    Jval opv = Jval::map();
    opv.set("entity", Jval::str(entity));
    opv.set("op", Jval::str(op));
    opv.set("outcome", Jval::str(outcome));
    opv.set("durationMs", Jval::num(static_cast<double>(duration_ms)));
    ev.set("op", opv);
    emit(ev);
  }

  // The correlation id of a new operation, open until op_event closes it.
  std::string open_op() {
    std::string corr = "c" + std::to_string(detail::next_corr());
    std::lock_guard<std::mutex> lock(mutex_);
    open_ops_.insert(corr);
    return corr;
  }

  // The first terminal stage of an operation open_op opened emits; a
  // correlation that is not open emits nothing.
  void op_event(const std::string& name, const std::string& corr, const std::string& entity,
                const std::string& op, const std::string& outcome, long long duration_ms) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (0 == open_ops_.erase(corr)) {
        return;
      }
    }
    emit_op(name, corr, entity, op, outcome, duration_ms);
  }

#if defined(SDK_CORE_TYPES_HPP)
  // -------------------------------------------------------------------
  // The SDK seam (compiled only inside a generated C++ SDK; see the
  // header comment). All logic the generated StationFeature calls lives
  // here, not in the adapter - design station.md 2, "thin by design".
  // -------------------------------------------------------------------

  // Inverted binding (design station.md 3.1): build the plain options
  // map the generated constructor already accepts - the caller's own,
  // without a credential (design 3.6), and the activation entry, whose
  // token names this station to the feature the SDK builds.
  ::sdk::Value options(const ::sdk::Value& extra = ::sdk::Value()) const {
    return options(std::string(), extra);
  }

  // The ref a caller names before construction: an explicit instance, or
  // an `as` that is a full ref. A bare tag needs the SDK's api, and an
  // invalid name is left for registration to refuse.
  static std::string _named_ref(const std::string& instance, const ::sdk::Value& extra,
                                const ::sdk::Value& entry) {
    auto text = [](const ::sdk::Value& v) { return v.is_string() ? v.as_string() : std::string(); };
    std::string name = instance;
    std::string as = text(::sdk::getp(extra, "as"));
    if (as.empty()) {
      as = text(::sdk::getp(entry, "as"));
    }
    if (name.empty()) {
      name = text(::sdk::getp(extra, "instance"));
    }
    if (name.empty()) {
      name = text(::sdk::getp(entry, "instance"));
    }
    if (name.empty() && std::string::npos != as.find('$')) {
      name = as;
    }
    if (name.empty()) {
      return "";
    }
    try {
      return check_ref(name);
    } catch (const StationError&) {
      return "";
    }
  }

  // The library's own value model as an SDK Value, for the block options
  // the inverted binding hands the constructor.
  static ::sdk::Value _sdk_value(const Jval& v) {
    switch (v.type) {
      case Jval::Type::Bool:
        return ::sdk::Value(v.bval);
      case Jval::Type::Num:
        if (v.nval > -9.0e15 && v.nval < 9.0e15 &&
            v.nval == static_cast<double>(static_cast<long long>(v.nval))) {
          return ::sdk::Value(static_cast<long long>(v.nval));
        }
        return ::sdk::Value(v.nval);
      case Jval::Type::Str:
        return ::sdk::Value(v.sval);
      case Jval::Type::List: {
        ::sdk::Value out = ::sdk::vlist();
        for (const auto& item : v.lval) {
          out.as_list()->push_back(_sdk_value(item));
        }
        return out;
      }
      case Jval::Type::Map: {
        ::sdk::Value out = ::sdk::vmap();
        for (const auto& kv : v.mval) {
          if (Jval::Type::Absent != kv.second.type) {
            ::sdk::map_put(out, kv.first, _sdk_value(kv.second));
          }
        }
        return out;
      }
      case Jval::Type::Absent:
      case Jval::Type::Null:
        break;
    }
    return ::sdk::Value(nullptr);
  }

  // An entry of sdkgen's ordered list form of options.feature, by name.
  static bool _feature_named(const ::sdk::Value& item, const char* name) {
    ::sdk::Value found = ::sdk::getp(item, "name");
    return item.is_map() && found.is_string() && name == found.as_string();
  }

  static ::sdk::Value _station_entry(const ::sdk::Value& feature) {
    if (!feature.is_list()) {
      return ::sdk::getp(feature, "station");
    }
    for (const auto& item : *feature.as_list()) {
      if (_feature_named(item, "station")) {
        return item;
      }
    }
    return ::sdk::Value();
  }

  // The station entry of out's options.feature, made if absent. A list is
  // init order as given, so the entry moves to its pinned place itself:
  // right after test, or first.
  static ::sdk::Value _station_slot(const ::sdk::Value& out) {
    ::sdk::Value feature = ::sdk::getp(out, "feature");
    if (!feature.is_list()) {
      ::sdk::Value fmap = ::sdk::Helpers::toMapAny(feature);
      if (!fmap.is_map()) {
        fmap = ::sdk::vmap();
        ::sdk::map_put(out, "feature", fmap);
      }
      ::sdk::Value entry = ::sdk::Helpers::toMapAny(::sdk::getp(fmap, "station"));
      if (!entry.is_map()) {
        entry = ::sdk::vmap();
        ::sdk::map_put(fmap, "station", entry);
      }
      return entry;
    }
    ::sdk::Value entry = ::sdk::vmap();
    ::sdk::map_put(entry, "name", ::sdk::Value("station"));
    ::sdk::Value found = _station_entry(feature);
    if (found.is_map()) {
      for (const auto& kv : *found.as_map()) {
        ::sdk::map_put(entry, kv.first, kv.second);
      }
    }
    ::sdk::Value rest = ::sdk::vlist();
    size_t at = 0;
    for (const auto& item : *feature.as_list()) {
      if (!_feature_named(item, "station")) {
        rest.as_list()->push_back(item);
        at = 0 == at && _feature_named(item, "test") ? rest.as_list()->size() : at;
      }
    }
    rest.as_list()->insert(rest.as_list()->begin() + static_cast<std::ptrdiff_t>(at), entry);
    ::sdk::map_put(out, "feature", rest);
    return entry;
  }

  // options() with the INSTANCE NAME the construction registers under
  // (design 6.1). C++ cannot overload on a LEADING optional argument
  // the way the canonical `options(instanceName?, extra?)` does, so the
  // name gets its own overload and every existing options({...}) call
  // is unchanged. The core's factory path builds the same map as Jval
  // (options_for) - this is its SDK-Value spelling.
  ::sdk::Value options(const std::string& instance, const ::sdk::Value& extra) const {
    ::sdk::Value out = extra.is_map() ? ::sdk::Struct::clone(extra) : ::sdk::vmap();
    std::string ref = _named_ref(instance, extra, _station_entry(::sdk::getp(extra, "feature")));
    ::sdk::map_remove(out, "as");
    ::sdk::map_remove(out, "instance");
    if (!ref.empty()) {
      for (const auto& kv : instance_options(block_for(ref), Jval::map()).mval) {
        if (!::sdk::map_contains(out, kv.first)) {
          ::sdk::map_put(out, kv.first, _sdk_value(kv.second));
        }
      }
    }

    // options_for's strip, on the SDK's own values: a function option
    // has no Jval form.
    Jval auth = auth_for(ref);
    Jval image = to_jval(out);
    StripNames names = strip_names(auth, !auth.isnone(), switched_off(image));
    Jval taken = Jval::map();
    for (const auto& name : names.take) {
      Jval value = option_value(image, name);
      if (_take_path(out, detail::dotted(name), 0)) {
        taken.set(name, value.isabsent() ? Jval::null() : value);
      }
    }
    ::sdk::Value callers = ::sdk::Struct::clone(out);
    for (const auto& name : names.callers) {
      _take_path(callers, detail::dotted(name), 0);
    }
    for (const auto& id : names.plant) {
      _put_path(out, detail::dotted(id), 0, ::sdk::Value(placeholder_for(ref)));
    }

    ::sdk::Value entry = _station_slot(out);
    ::sdk::map_put(entry, "active", ::sdk::Value(true));
    ::sdk::map_put(entry, "station", ::sdk::Value(pending_add(taken, !ref.empty())));
    ::sdk::map_put(entry, "calleropts", callers);
    for (const char* key : {"as", "instance"}) {
      if (::sdk::map_contains(extra, key)) {
        ::sdk::map_put(entry, key, ::sdk::getp(extra, key));
      }
    }
    if (!instance.empty()) {
      ::sdk::map_put(entry, "instance", ::sdk::Value(instance));
    }
    return out;
  }

  // detail::take_out on an SDK map, whose maps are shared by reference.
  static bool _take_path(const ::sdk::Value& map, const std::vector<std::string>& keys,
                         size_t at) {
    if (!map.is_map() || !::sdk::map_contains(map, keys[at])) {
      return false;
    }
    if (at + 1 == keys.size()) {
      ::sdk::map_remove(map, keys[at]);
      return true;
    }
    ::sdk::Value inner = ::sdk::getp(map, keys[at]);
    if (!_take_path(inner, keys, at + 1)) {
      return false;
    }
    if (inner.is_map() && inner.as_map()->empty()) {
      ::sdk::map_remove(map, keys[at]);
    }
    return true;
  }

  static void _put_path(const ::sdk::Value& map, const std::vector<std::string>& keys, size_t at,
                        const ::sdk::Value& value) {
    if (at + 1 == keys.size()) {
      ::sdk::map_put(map, keys[at], value);
      return;
    }
    ::sdk::Value inner = ::sdk::getp(map, keys[at]);
    if (!inner.is_map()) {
      inner = ::sdk::vmap();
      ::sdk::map_put(map, keys[at], inner);
    }
    _put_path(inner, keys, at + 1, value);
  }

  // The operation the allowlist judges (design 16): an SDK names no
  // entity, action or operation as "" or "_".
  static std::optional<OpRef> _op_of(const ::sdk::CtxPtr& ctx) {
    auto named = [](const std::string& v) { return !v.empty() && "_" != v; };
    if (!ctx || !ctx->op || !named(ctx->op->name)) {
      return std::nullopt;
    }
    ::sdk::Value req = "data" == ctx->op->input ? ctx->reqdata : ctx->reqmatch;
    ::sdk::Value action = ::sdk::getp(req, "$action");
    OpRef op;
    op.entity = named(ctx->op->entity) ? ctx->op->entity : "";
    op.name = ctx->op->name;
    op.action = action.is_string() ? action.as_string() : "";
    return op;
  }

  // The per-op correlation slot, id-guarded so direct()/graphql()
  // traffic (which skips the hook pipeline but not the transport) never
  // reads a stale correlation from a previous operation.
  static std::string _corr_of(const ::sdk::CtxPtr& ctx) {
    if (!ctx || !ctx->shared.is_map()) {
      return "";
    }
    ::sdk::Value st = ::sdk::Helpers::toMapAny(::sdk::getp(ctx->shared, "station$"));
    if (!st.is_map()) {
      return "";
    }
    if (::sdk::as_str(::sdk::getp(st, "id")) != ctx->id) {
      return "";
    }
    return ::sdk::as_str(::sdk::getp(st, "corr"));
  }

  static long long _start_of(const ::sdk::CtxPtr& ctx) {
    if (!ctx || !ctx->shared.is_map()) {
      return 0;
    }
    ::sdk::Value st = ::sdk::Helpers::toMapAny(::sdk::getp(ctx->shared, "station$"));
    if (!st.is_map() || ::sdk::as_str(::sdk::getp(st, "id")) != ctx->id) {
      return 0;
    }
    return ::sdk::as_long(::sdk::getp(st, "start"), 0);
  }

  // The transport middleware (design station.md 3.3, 5.3). `inner` is
  // the transport that was current at init time. Failure follows the
  // C++ SDK convention: thrown SdkErrorPtr - a wrap must catch to
  // observe, then rethrow, scrubbed only when the URL carries a value.
  //
  // KEYED ON THE INSTANCE NAME, not the api slug: two live instances of
  // one api must have distinct placeholders or this seam cannot tell
  // which credential a header wants, and the block that governs the
  // instance is block_for()'s answer, never profile.sdk[slug] (which
  // has no entry at all for an imperative tagged instance - so its
  // policy.hosts would silently not apply).
  ::sdk::Value _transport(
      const std::string& name,
      const std::function<::sdk::Value(::sdk::CtxPtr, const std::string&,
                                       const ::sdk::Value&)>& inner,
      ::sdk::CtxPtr fctx, const std::string& fullurl, const ::sdk::Value& fetchdef) {
    std::string corr = _corr_of(fctx);
    bool live = nullptr != fctx->client && "live" == fctx->client->mode;
    bool has_hosts = false;
    std::string method = ::sdk::as_str(::sdk::getp(fetchdef, "method"), "GET");
    if (method.empty()) {
      method = "GET";
    }

    // Every solo refusal is the core's (design 2.1, 14, 16): the
    // allowlist in every mode, `require` on the operation path, never
    // the constructor, and a live request meets the policy mode, the
    // hosts allowlist and a `resolve: proxy` instance, none of which
    // solo can serve. direct() and graphql() reach here as `direct`.
    if (std::optional<StationError> refusal =
            _solo_refusal(name, live, fullurl, _op_of(fctx), method, has_hosts)) {
      emit_err(name, corr, refusal->code(), refusal->what());
      throw fctx->makeError(refusal->code(), refusal->what());
    }

    // Under a hosts policy the fetchdef asks for manual redirects - a
    // 3xx is a response like any other, so a Location off the allowlist
    // cannot pull an automatic credentialed follow-up to an unapproved
    // host (design 8.2's rule at the library seam). NOTE the generated
    // C++ SDK has no built-in live transport; an app-supplied
    // options.system.fetch should honour the redirect slot.
    ::sdk::Value senddef = fetchdef;
    std::string sendurl = fullurl;
    bool placed = false;
    bool copied = false;
    auto ensure_copy = [&]() {
      if (copied) {
        return;
      }
      ::sdk::Value fresh = ::sdk::vmap();
      if (fetchdef.is_map()) {
        for (const auto& kv : *fetchdef.as_map()) {
          ::sdk::map_put(fresh, kv.first, kv.second);
        }
      }
      senddef = fresh;
      copied = true;
    };

    if (has_hosts && live) {
      ensure_copy();
      ::sdk::map_put(senddef, "redirect", ::sdk::Value(std::string("manual")));
    }

    // The placeholder is filled where the SDK placed none, in any mode;
    // the credential replaces it at the last boundary, below every
    // recording feature, and never in mock transports (design 3.3), so
    // real credentials never enter in-memory mock stores. Copy-on-inject
    // (design 5.3): the generated request machinery shares references -
    // fetchdef.headers IS spec.headers, and ctrl.explain holds the
    // fetchdef - so the fetchdef and its headers map are duplicated
    // before either change; the object graph reachable from ctx/spec/ctrl
    // holds only the placeholder, ever. The plan reads string headers
    // alone, so any other value stands in as null and is kept as it was.
    ::sdk::Value oldheaders = ::sdk::Helpers::toMapAny(::sdk::getp(senddef, "headers"));
    Jval view = Jval::map();
    if (oldheaders.is_map()) {
      for (const auto& kv : *oldheaders.as_map()) {
        view.set(kv.first, kv.second.is_string() ? Jval::str(kv.second.as_string()) : Jval::null());
      }
    }
    ::sdk::Value defurl = ::sdk::getp(senddef, "url");
    std::optional<Injected> plan;
    try {
      plan = _inject(name, live, fullurl, view,
                     defurl.is_string() ? Jval::str(defurl.as_string()) : Jval::absent());
    } catch (const StationError& e) {
      emit_err(name, corr, e.code(), e.what());
      throw fctx->makeError(e.code(), e.what());
    }
    if (plan) {
      ensure_copy();
      sendurl = plan->url;
      placed = plan->placed;
      ::sdk::Value headers = ::sdk::vmap();
      for (const auto& kv : plan->headers.mval) {
        ::sdk::map_put(headers, kv.first,
                       kv.second.isstr() ? ::sdk::Value(kv.second.sval)
                                         : ::sdk::getp(oldheaders, kv.first));
      }
      ::sdk::map_put(senddef, "headers", headers);
      if (plan->defurl.isstr()) {
        ::sdk::map_put(senddef, "url", ::sdk::Value(plan->defurl.sval));
      }
    }

    long long started = now_ms();

    ::sdk::Value res;
    try {
      res = inner(fctx, sendurl, senddef);
    } catch (const ::sdk::SdkErrorPtr& err) {
      emit_http(name, corr, fullurl, method, 0, started, 0);
      emit_err(name, corr, err ? err->code : "", err ? err->getMessage() : "");
      // A transport error may quote its URL, which carries a query-placed value.
      if (placed && err) {
        err->msg = redact(err->msg);
      }
      throw;
    } catch (const std::exception& err) {
      emit_http(name, corr, fullurl, method, 0, started, 0);
      emit_err(name, corr, "", err.what());
      if (placed && !reads_clean(err)) {
        throw std::runtime_error(redact(err.what()));
      }
      throw;
    }

    int status = 0;
    long long bytes = 0;
    if (res.is_map()) {
      ::sdk::Value sv = ::sdk::getp(res, "status");
      if (sv.is_number()) {
        status = static_cast<int>(sv.as_int());
      }
      ::sdk::Value rheaders = ::sdk::Helpers::toMapAny(::sdk::getp(res, "headers"));
      if (rheaders.is_map()) {
        ::sdk::Value cl = ::sdk::getp(rheaders, "content-length");
        if (cl.is_number()) {
          bytes = static_cast<long long>(cl.as_int());
        } else if (cl.is_string()) {
          bytes = std::atoll(cl.as_string().c_str());
        }
      }
    }
    emit_http(name, corr, fullurl, method, status, started, bytes);

    return res;
  }

  // Op events from the hook bridge (design station.md 3 item 3). PrePoint
  // opens the operation; op_event lets its first terminal stage alone emit.
  void _op_event(const std::string& name, const ::sdk::CtxPtr& ctx,
                 const std::string& outcome) {
    std::string corr = _corr_of(ctx);
    if (corr.empty()) {
      return;
    }
    long long start = _start_of(ctx);

    // ctx->op is the SDK's resolved Operation: name + entity, with '_'
    // as the generated C++ SDK's absence sentinel.
    std::string entity = ctx && ctx->op ? ctx->op->entity : "";
    if ("_" == entity) {
      entity = "";
    }
    if (entity.empty() && ctx && nullptr != ctx->entity) {
      entity = ctx->entity->getName();
    }
    std::string opname = ctx && ctx->op ? ctx->op->name : "";
    if ("_" == opname) {
      opname = "";
    }

    op_event(name, corr, entity, opname, outcome, now_ms() - start);
  }
#endif  // SDK_CORE_TYPES_HPP

 private:
  static std::mutex& live_mutex() {
    static std::mutex mutex;
    return mutex;
  }

  // Every station alive in the process, by serial.
  static std::map<unsigned long long, Station*>& live() {
    static std::map<unsigned long long, Station*> stations;
    return stations;
  }

  std::string pending_add(const Jval& taken, bool named) const {
    std::lock_guard<std::mutex> lock(mutex_);
    std::string token =
        "vstation:" + std::to_string(serial_) + ":" + std::to_string(++pending_seq_);
    pending_[token] = Pending{taken, named};
    return token;
  }

  // A token is read by the first registration that names it.
  std::optional<Pending> pending_take(const Jval& token) {
    if (!token.isstr()) {
      return std::nullopt;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    auto found = pending_.find(token.sval);
    if (pending_.end() == found) {
      return std::nullopt;
    }
    Pending out = found->second;
    pending_.erase(found);
    return out;
  }

  // What construction took out, now that the instance is known, and what
  // the SDK's options still hold: one warning for each (design 3.6).
  void settle_credentials(const std::string& name, const std::string& api, const Jval& auth,
                          const Jval& options, const std::string& rung, const Jval& fopts) {
    std::optional<Pending> pending = pending_take(fopts.get("station"));
    std::string placeholder = placeholder_for(name);
    Classified classed =
        classify(auth, pending ? pending->taken : Jval::map(), options, placeholder, rung);
    std::vector<std::string> ids = credential_options(auth);

    std::vector<std::string> took;
    for (const auto& kv : classed.hoisted.mval) {
      size_t index = std::find(ids.begin(), ids.end(), kv.first) - ids.begin();
      broker_.hoist(name, kv.second.sval, index);
      took.push_back(kv.first);
    }
    if (!took.empty()) {
      emit_warn(name, api,
                "a resident credential [" + join_strings(took, ", ") +
                    "] was hoisted out of the SDK's options into the broker, for instance \"" +
                    name +
                    "\", which places it on each request; prefer configuring the secret name "
                    "and letting sekreto resolve it");
    }

    for (const auto& option : classed.kept) {
      broker_.hold(option_value(options, option).str_or(""));
    }
    // The SDK sends a Basic pair it keeps as one value, which neither half matches.
    auto kept = [&](size_t index) {
      return index < ids.size() &&
             classed.kept.end() != std::find(classed.kept.begin(), classed.kept.end(), ids[index]);
    };
    if (detail::kind_is(auth, "basic") && kept(0)) {
      broker_.hold(basic_composite(option_value(options, ids[0]).str_or(""),
                                   kept(1) ? option_value(options, ids[1]).str_or("") : ""));
    }
    std::vector<std::string> found;
    if (!classed.kept.empty()) {
      found.push_back("the SDK's options [" + join_strings(classed.kept, ", ") +
                      "] hold a credential station did not put there, which the SDK places "
                      "itself and station holds only to scrub" +
                      (detail::kind_is(auth, "hmac") ? ", since station does not hold an hmac key"
                                                     : ""));
    }
    if (!classed.dropped.empty()) {
      found.push_back("construction took [" + join_strings(classed.dropped, ", ") +
                      "] out of the SDK's options, and instance \"" + name +
                      "\" does not use them");
    }
    if (found.empty()) {
      return;
    }
    std::string fix = !pending ? "; construct the SDK through station to have it hold the credential"
                      : pending->named
                          ? ""
                          : "; pass { instance: \"" + name +
                                "\" } to name the instance before construction";
    emit_warn(name, api, join_strings(found, "; ") + fix);
  }

  // A Basic credential is placed as one value, its second empty where no
  // store has it (design 5.3).
  std::string credential_of(const std::string& name, const PluginEntry& entry) {
    std::string first = broker_.value(name, entry.secretnames.at(0), 0);
    if (!detail::kind_is(entry.descriptor.get("auth"), "basic")) {
      return first;
    }
    std::string second;
    if (1 < entry.secretnames.size()) {
      try {
        second = broker_.value(name, entry.secretnames[1], 1);
      } catch (const StationError& err) {
        if ("station_secret_no_value" != err.code()) {
          throw;
        }
      }
    }
    std::string composite = basic_composite(first, second);
    broker_.hold(composite);
    return composite;
  }

  mutable std::mutex mutex_;
  StationOptions opts_;
  // DECLARATION ORDER IS INITIALIZATION ORDER: raw_ (which validates)
  // before profile_ (which resolves from it) before broker_ (which
  // takes its providers).
  Jval raw_;
  bool repo_scoped_ = true;
  ResolvedProfile profile_;
  SecretBroker broker_;
  EventBuffer buffer_;
  // Keyed by INSTANCE NAME, not api slug (design 6.3).
  std::map<std::string, PluginEntry> registry_;
  std::vector<std::string> order_;
  // sdk()'s cache, name -> client.
  std::map<std::string, std::shared_ptr<void>> clients_;
  // assigned tag -> declared ref.
  std::map<std::string, std::string> alias_of_;
  // api slug -> normalized descriptor + warnings (design 6.11).
  std::map<std::string, Normalized> descriptor_cache_;
  std::set<const void*> wrapped_;
  std::set<std::string> open_ops_;
  bool require_proxy_ = false;
  bool closed_ = false;
  unsigned long long serial_ = 0;
  // construction token -> what it took (design 3.6).
  mutable std::map<std::string, Pending> pending_;
  mutable unsigned long long pending_seq_ = 0;
};

inline std::vector<Station::FeatureRow> Station::features() const {
  return features(Station::FeatureFilter());
}

inline Station::FeatureFilter Station::FeatureFilter::of(const std::string& text) {
  Station::FeatureFilter out;
  out.loose = true;
  out.instance = text;
  out.api = text;
  return out;
}

#if defined(SDK_CORE_TYPES_HPP)
// ---------------------------------------------------------------------
// The SDK adapter seam (design station.md 3), in ONE place:
// feature_binding() is what the GENERATED station feature delegates to
// from its init() and hook overrides. Registration at init, wrap
// position verified, transport wrapped with copy-on-inject, hooks
// bridged to op events. (The library-carried adapter of connect/adopt
// does not exist for C++ - no extend seam; see the header comment.)
// ---------------------------------------------------------------------

// The hook bridge handed back to the generated feature (design
// station.md 3 item 3): operation semantics correlated with the HTTP
// events via a per-operation id on the SDK's own ctx (the `station$`
// slot in ctx->shared, id-guarded).
class FeatureBinding {
 public:
  FeatureBinding(std::shared_ptr<Station> station, const std::string& name)
      : station_(std::move(station)), name_(name) {}

  // The INSTANCE this binding is for. Op events, http events and error
  // events all key on it (design 6.3).
  const std::string& name() const { return name_; }

  // An operation the allowlist refuses short-circuits here, before its
  // request, as the SDK's own PrePoint features do (design 16).
  void PrePoint(const ::sdk::CtxPtr& ctx) {
    if (!ctx) {
      return;
    }
    std::string corr = station_->open_op();
    if (ctx->shared.is_map()) {
      ::sdk::Value st = ::sdk::vmap();
      ::sdk::map_put(st, "id", ::sdk::Value(ctx->id));
      ::sdk::map_put(st, "corr", ::sdk::Value(corr));
      ::sdk::map_put(st, "start", ::sdk::Value(static_cast<int64_t>(now_ms())));
      ::sdk::map_put(ctx->shared, "station$", st);
    }
    if (std::optional<StationError> refused =
            station_->_refused(name_, corr, Station::_op_of(ctx))) {
      ctx->out.pointError = ctx->makeError(refused->code(), refused->what());
    }
  }

  void PreDone(const ::sdk::CtxPtr& ctx) {
    station_->_op_event(name_, ctx, result_outcome(ctx));
  }

  void PreUnexpected(const ::sdk::CtxPtr& ctx) {
    station_->_op_event(name_, ctx, "unexpected");
  }

  static std::string result_outcome(const ::sdk::CtxPtr& ctx) {
    if (!ctx || !ctx->result) {
      return "unknown";
    }
    if (ctx->result->err) {
      return "err";
    }
    if (!ctx->result->ok) {
      return "err";
    }
    return "ok";
  }

 private:
  std::shared_ptr<Station> station_;
  std::string name_;
};

// Resolve the station this activation binds to: the one whose options
// built the SDK, named by the token in station's entry while it lives,
// else the ambient instance. No station -> null: an activated feature
// with no station is an inert no-op that emits nothing and fails
// nothing (design 3.1).
inline std::shared_ptr<FeatureBinding> feature_binding(const ::sdk::CtxPtr& ctx,
                                                       const ::sdk::Value& fopts) {
  ::sdk::Value token = ::sdk::getp(fopts, "station");
  std::shared_ptr<Station> station =
      token.is_string() ? Station::token_station(token.as_string()) : nullptr;
  if (nullptr == station) {
    station = Station::current();
  }
  if (nullptr == station || !ctx || nullptr == ctx->client) {
    return nullptr;
  }

  ::sdk::SdkClient* client = ctx->client;

  // Second arrival on one client: the first bind won, this one is
  // inert. See Station::_bound.
  if (station->_bound(client)) {
    return nullptr;
  }

  ::sdk::UtilityPtr utility = ctx->utility;

  // Position guard (design station.md 3.3): the wrap must sit
  // immediately outside the base transport - inside retry/cache/
  // ratelimit/netsim - or its http events stop being wire truth.
  // Position in client->features IS init order.
  std::vector<std::string> names;
  for (const auto& f : client->features) {
    names.push_back(f ? f->getName() : "");
  }
  try {
    check_wrap_order(names);
  } catch (const StationError& e) {
    throw ctx->makeError(e.code(), e.what());
  }

  // Registration (design station.md 3 item 1): descriptor from the
  // embedded config, converted at the seam. It reads the SDK's options
  // and writes nothing into them: an SDK reads its options once, before
  // any feature inits (design 3.6).
  //
  // `fopts` is the station feature's own option map, and station put
  // the INSTANCE NAME there before construction began (design 6.1), so
  // registration has one spelling on both entry paths. A bare build
  // with no name falls back to the api slug, which is today's
  // behaviour and why the single-instance case is unchanged.
  Jval options = to_jval(sdk_options(*ctx));
  for (const char* key : {"feature", "system"}) {
    detail::take_key(options, key);
  }
  Station::Reg reg;
  try {
    reg = station->_register(client, to_jval(ctx->config), options, to_jval(fopts));
  } catch (const StationError& e) {
    throw ctx->makeError(e.code(), e.what());
  }
  const std::string& name = reg.name;

  // Wrap the transport. Copy-on-inject (design station.md 5.3) happens
  // inside Station::_transport; auth-inactive plugins skip credential
  // planning but the wrap still observes.
  if (station->_wrapped(utility.get())) {
    throw ctx->makeError("station_bound_twice",
                         "station_bound_twice: instance \"" + name +
                             "\" already carries a station wrap");
  }
  auto inner = utility->fetcher;
  std::shared_ptr<Station> held = station;
  std::string bound = name;
  utility->fetcher = [held, bound, inner](::sdk::CtxPtr fctx, const std::string& fullurl,
                                          const ::sdk::Value& fetchdef) -> ::sdk::Value {
    return held->_transport(bound, inner, fctx, fullurl, fetchdef);
  };
  station->_mark_wrapped(utility.get());

  return std::make_shared<FeatureBinding>(station, name);
}
#endif  // SDK_CORE_TYPES_HPP

}  // namespace vstation

#endif  // VOXGIG_STATION_HPP
