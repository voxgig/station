// RUN: make test          (or: ./build/unit [testname])
//
// Focused unit tests for the parts of the C++ station library the
// conformance corpus cannot reach standalone: the event ring, the secret
// broker, the ambient instance contract, registration, and profile-file
// loading. Built twice, env-only and with VXSTN_SEKRETO; a case for the
// other build is skipped, its body never compiled.

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <locale>
#include <memory>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include <unistd.h>

#include "../src/voxgig_station.hpp"

#ifdef VXSTN_SEKRETO
#include "Minivault.hpp"
#endif

namespace {

namespace vs = vstation;

std::string ONLY;
int PASSCOUNT = 0;
int FAILCOUNT = 0;

void testcase(const std::string& name, const std::function<void()>& body) {
  if (!ONLY.empty() && name != ONLY) {
    return;
  }
  vs::Station::reset();
  try {
    body();
    PASSCOUNT++;
    std::cout << "ok   - " << name << "\n";
  } catch (const std::exception& err) {
    FAILCOUNT++;
    std::cout << "FAIL - " << name << "\n  " << err.what() << "\n";
  }
  vs::Station::reset();
}

void check(bool ok, const std::string& what) {
  if (!ok) {
    throw std::runtime_error("check failed: " + what);
  }
}

void checkeq(const std::string& got, const std::string& want, const std::string& what) {
  if (got != want) {
    throw std::runtime_error("check failed: " + what + "\n    want: " + want +
                             "\n    got:  " + got);
  }
}

void skipcase(const std::string& name, const std::string& why) {
  if (ONLY.empty() || name == ONLY) {
    std::cout << "skip - " << name << ": " << why << "\n";
  }
}

#ifdef VXSTN_SEKRETO
#define SEKRETO_CASE(name, ...) testcase(name, __VA_ARGS__)
#define ENVONLY_CASE(name, ...) skipcase(name, "runs without sekreto")
#else
#define SEKRETO_CASE(name, ...) skipcase(name, "runs with sekreto")
#define ENVONLY_CASE(name, ...) testcase(name, __VA_ARGS__)
#endif

// The code of a StationError thrown by `body`, or '' when none thrown.
std::string thrown_code(const std::function<void()>& body) {
  try {
    body();
  } catch (const vs::StationError& e) {
    return e.code();
  }
  return "";
}

std::string thrown_message(const std::function<void()>& body) {
  try {
    body();
  } catch (const vs::StationError& e) {
    return e.message();
  }
  return "";
}

bool has(const std::string& text, const std::string& part) {
  return std::string::npos != text.find(part);
}

#ifdef VXSTN_SEKRETO
std::filesystem::path scratchdir(const std::string& tag) {
  static int seq = 0;
  std::filesystem::path dir =
      std::filesystem::temp_directory_path() /
      ("station-cpp-" + std::to_string(::getpid()) + "-" + tag + "-" + std::to_string(++seq));
  std::filesystem::remove_all(dir);
  std::filesystem::create_directories(dir);
  return dir;
}

void writefile(const std::filesystem::path& path, const std::string& text) {
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out << text;
}

// Options whose default profile's provider chain is `providers`.
vs::StationOptions chainopts(const std::string& providers) {
  vs::StationOptions opts;
  opts.has_config = true;
  opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
    "secrets": { "providers": )" + providers + " } } } }");
  return opts;
}

// A store kind that answers `answer`, or throws `raise` when it is set.
struct Probe : sekreto::Provider {
  std::string answer;
  std::string raise;
  std::optional<std::string> lookup(const std::string&) override {
    if (!raise.empty()) {
      throw sekreto::SekretoError(raise);
    }
    if (answer.empty()) {
      return std::nullopt;
    }
    return answer;
  }
  std::string describe() const override { return "probe"; }
};

// A plugin definition of the probe kind, type-erased as an SDK hands it
// in, recording into `seen` the spec it was built from.
std::shared_ptr<void> probedef(const std::string& kind, sekreto::ProviderSpec* seen,
                               const std::string& answer = "", const std::string& raise = "") {
  return std::static_pointer_cast<void>(sekreto::providerplugin(
      kind, [seen, answer, raise](const sekreto::ProviderSpec& spec) {
        if (nullptr != seen) {
          *seen = spec;
        }
        auto probe = std::make_shared<Probe>();
        probe->answer = answer;
        probe->raise = raise;
        return std::static_pointer_cast<sekreto::Provider>(probe);
      }));
}

// A store kind whose first answer waits for release; later ones come at
// once. Each lookup takes the next of `answers`, the last repeating.
struct Held : sekreto::Provider {
  std::vector<std::string> answers;
  std::mutex mutex;
  std::condition_variable moved;
  int calls = 0;
  bool released = false;
  std::optional<std::string> lookup(const std::string&) override {
    std::unique_lock<std::mutex> lock(mutex);
    std::string answer = answers[std::min<size_t>(calls, answers.size() - 1)];
    calls++;
    moved.notify_all();
    if (1 == calls) {
      moved.wait_for(lock, std::chrono::seconds(5), [this] { return released; });
    }
    return answer;
  }
  std::string describe() const override { return "held"; }
  bool entered() {
    std::unique_lock<std::mutex> lock(mutex);
    return moved.wait_for(lock, std::chrono::seconds(5), [this] { return 0 < calls; });
  }
  void release() {
    std::lock_guard<std::mutex> lock(mutex);
    released = true;
    moved.notify_all();
  }
  int count() {
    std::lock_guard<std::mutex> lock(mutex);
    return calls;
  }
};

std::shared_ptr<void> helddef(const std::shared_ptr<Held>& held) {
  return std::static_pointer_cast<void>(
      sekreto::providerplugin("held", [held](const sekreto::ProviderSpec&) {
        return std::static_pointer_cast<sekreto::Provider>(held);
      }));
}

const int ROUNDS = 1000;

// A vault whose master holds two names, and whose `app` key reads one.
std::shared_ptr<sekreto::MiniVault> makevault(const std::string& file) {
  sekreto::VaultOptions options;
  options.file = file;
  options.passphrase = "master-pass";
  options.iterations = ROUNDS;
  options.create = true;
  auto vault = sekreto::createvault(options);
  vault->set("unit_vault.one", "v-one");
  vault->set("unit_vault.two", "v-two");
  sekreto::GrantSpec grant;
  grant.key = "app";
  grant.passphrase = "app-pass";
  grant.names = {"unit_vault.one"};
  grant.iterations = ROUNDS;
  vault->grant(grant);
  return vault;
}

std::vector<std::shared_ptr<void>> vaultplugins() {
  return {std::static_pointer_cast<void>(sekreto::minivault())};
}
#endif

// A minimal modern embedded config, as Jval.
vs::Jval petconfig() {
  return vs::parse_json(R"({
    "main": { "name": "GnarlyPets", "slug": "gnarly-pets",
              "version": "0.0.1", "target": "cpp" },
    "feature": { "test": {} },
    "options": { "base": "http://localhost:8903",
                 "auth": { "prefix": "Bearer" }, "entity": { "pet": {} } },
    "entity": { "pet": { "fields": [ { "name": "name", "kind": "String" } ],
      "op": { "load": { "points": [ { "method": "GET",
        "orig": "/api/pet/:pet_id", "parts": ["api", "pet", ":pet_id"] } ] } } } }
  })");
}

// The shared spec directory, wherever this port is running from.
std::string specfile(const std::string& name) {
  std::filesystem::path dir = std::filesystem::current_path();
  for (int step = 0; step < 8; step++) {
    std::filesystem::path cand = dir / "spec" / name;
    if (std::filesystem::exists(cand)) {
      return cand.string();
    }
    if (!dir.has_parent_path() || dir == dir.parent_path()) {
      break;
    }
    dir = dir.parent_path();
  }
  return "";
}

// One entry of options.feature, read as a generated SDK reads it: from
// sdkgen's ordered list by name, or from a map by key.
bool warned_with(const vs::Station& st, const std::string& part) {
  for (const auto& ev : st.events()) {
    if (std::string::npos != ev.get("meta").get("warn").str_or("").find(part)) {
      return true;
    }
  }
  return false;
}

vs::Jval entry_of(const vs::Jval& feature, const std::string& name) {
  if (!feature.islist()) {
    return feature.get(name);
  }
  for (const auto& item : feature.lval) {
    if (name == item.get("name").str_or("")) {
      return item;
    }
  }
  return vs::Jval::absent();
}

std::string feature_names(const vs::Jval& feature) {
  std::string out;
  for (const auto& item : feature.lval) {
    out += (out.empty() ? "" : ",") + item.get("name").str_or("");
  }
  return out;
}

// A stand-in generated constructor: it hands back the options station
// built, which is what the assertions below are about. A real one
// returns the SDK; the library cannot name that type, which is why a
// factory's client is a shared_ptr<void> (see ConstructFn).
vs::ConstructFn petconstruct() {
  return [](const vs::Jval& options) -> std::shared_ptr<void> {
    return std::make_shared<vs::Jval>(options);
  };
}

// The names of a resolved order, outermost first.
std::string order_of(const vs::Jval& merged) {
  std::string out;
  for (const auto& row : vs::resolve_order(merged)) {
    out += (out.empty() ? "" : ",") + row.name;
  }
  return out;
}

// A band as JSON writes it, with a zero's sign.
std::string bandtext(double band) {
  return (0.0 == band && std::signbit(band) ? "-" : "") + vs::serialize_number(band);
}

vs::Jval banded(double band) {
  vs::Jval order = vs::Jval::map();
  order.set("band", vs::Jval::num(band));
  vs::Jval entry = vs::Jval::map();
  entry.set("order", order);
  return entry;
}

std::string keyorder(const vs::Jval& map) {
  std::string out;
  for (const auto& kv : map.mval) {
    out += (out.empty() ? "" : ",") + kv.first;
  }
  return out;
}

// Whether a shape node admits a map: `$MAP`, a nested spec, or a `$NOF`
// with such an alternative after its count.
bool mapish(const vs::Jval& node) {
  if (node.isstr()) {
    return "`$MAP`" == node.sval;
  }
  if (node.ismap()) {
    return true;
  }
  if (!node.islist() || node.lval.empty() || "`$NOF`" != node.lval[0].str_or("")) {
    return false;
  }
  return std::any_of(node.lval.begin() + std::min<size_t>(2, node.lval.size()),
                     node.lval.end(), mapish);
}

// The block keys the config shape lets hold a map, sorted.
std::vector<std::string> mapkeys(const std::string& level) {
  vs::Jval block =
      vs::config_shape().get("profiles").get("`$CHILD`").get(level).get("`$CHILD`");
  std::vector<std::string> keys;
  for (const auto& kv : block.mval) {
    if (mapish(kv.second)) {
      keys.push_back(kv.first);
    }
  }
  std::sort(keys.begin(), keys.end());
  return keys;
}

std::string joined(const std::vector<std::string>& parts) {
  std::string out;
  for (const auto& part : parts) {
    out += (out.empty() ? "" : ",") + part;
  }
  return out;
}

}  // namespace

int main(int argc, char** argv) {
  if (1 < argc) {
    ONLY = argv[1];
  }

  // An application may set any locale, so the suite takes the machine's,
  // where it is installed.
  try {
    std::locale::global(std::locale(""));
  } catch (const std::runtime_error&) {
  }

  testcase("eventbuffer-ring-drop-oldest", [] {
    vs::EventBuffer buffer(3);
    for (int i = 0; i < 5; i++) {
      vs::Jval ev = vs::Jval::map();
      ev.set("t", vs::Jval::num(i));
      ev.set("kind", vs::Jval::str("station"));
      buffer.emit(ev);
    }
    auto events = buffer.events();
    check(3 == events.size(), "ring bounded");
    check(2.0 == events[0].get("t").nval, "oldest dropped");
    vs::Jval status = buffer.status();
    check(3.0 == status.get("buffered").nval, "buffered count");
    check(2.0 == status.get("dropped").nval, "drop count");
  });

  testcase("eventbuffer-tap-untap-and-throwing-tap", [] {
    vs::EventBuffer buffer;
    int seen = 0;
    auto untap = buffer.tap([&seen](const vs::Jval&) { seen++; });
    buffer.tap([](const vs::Jval&) { throw std::runtime_error("tap boom"); });
    vs::Jval ev = vs::Jval::map();
    ev.set("kind", vs::Jval::str("station"));
    buffer.emit(ev);  // the throwing tap must not fail the emit
    check(1 == seen, "tap called");
    untap();
    buffer.emit(ev);
    check(1 == seen, "untap stops delivery");
  });

  testcase("transport-error-nested-chain", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    vs::Station st(opts);
    st._hoist("joplin", "tok!en 1");
    const std::string url = "http://localhost:41184/notes?token=tok%21en%201";
    bool nested_clean = true;
    try {
      try {
        throw std::runtime_error("GET " + url);
      } catch (...) {
        std::throw_with_nested(std::runtime_error("fetch failed"));
      }
    } catch (const std::exception& err) {
      nested_clean = st.reads_clean(err);
    }
    check(!nested_clean, "a nested error quoting the URL is found");
    // Outside a handler, throw_with_nested captures nothing to rethrow.
    bool empty_clean = false;
    try {
      std::throw_with_nested(std::runtime_error("fetch failed"));
    } catch (const std::exception& err) {
      empty_clean = st.reads_clean(err);
    }
    check(empty_clean, "an empty nested error reads clean, without terminating");
    check(st.reads_clean(std::runtime_error("fetch failed")), "a clean error reads clean");
    check(!st.reads_clean(std::runtime_error("GET " + url)), "a quoting error does not");
  });

  // The hosts policy compares parse_url's hostname: an IPv6 host keeps its
  // brackets, and neither a port nor the userinfo, a raw `@` in its
  // password among it, reaches the host.
  testcase("hosts-policy-hostname", [] {
    const std::vector<std::array<std::string, 2>> cases = {
        {"http://[::1]:8080/x", "[::1]"},
        {"https://api.test:443/x", "api.test"},
        {"https://u:p@ss@api.test/x", "api.test"},
        {"https://api.test:x@evil.test/x", "evil.test"},
        {"https://API.TEST/x", "api.test"},
        {"https://api.test:80a/x", "api.test:80a"},
    };
    for (const auto& c : cases) {
      std::string host, hostname, path;
      vs::Station::parse_url(c[0], host, hostname, path);
      checkeq(hostname, c[1], c[0]);
    }
    std::string host, hostname, path;
    vs::Station::parse_url("HTTPS://api.test:443/x", host, hostname, path);
    checkeq(host, "api.test", "a default port is dropped whatever the scheme's case");
  });

  testcase("policy-mode-refusal", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({"station": 1, "profiles": {"default": {"sdk": {
      "blocked": {"policy": {"mode": "block", "hosts": ["api.good.example"]}},
      "recorded": {"policy": {"mode": "record"}},
      "replayed": {"policy": {"mode": "replay"}},
      "mocked": {"policy": {"mode": "mock"}},
      "livened": {"policy": {"mode": "live"}},
      "open": {"policy": {"hosts": ["api.good.example"]}}}}}})");
    vs::Station st(opts);
    std::string msg;
    checkeq(vs::Station::mode_refusal(st.block_for("blocked"), "blocked", msg),
            "station_blocked", "block");
    check(std::string::npos != msg.find("mode \"block\""), msg);
    for (const char* name : {"recorded", "replayed", "mocked"}) {
      checkeq(vs::Station::mode_refusal(st.block_for(name), name, msg), "station_no_proxy",
              name);
    }
    for (const char* name : {"livened", "open", "unconfigured"}) {
      checkeq(vs::Station::mode_refusal(st.block_for(name), name, msg), "", name);
    }
  });

  testcase("emit-http-whole-without-userinfo", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    vs::Station st(opts);
    for (const char* url : {"https://u:s3cret@h x/y", "https://u:p@h:99999/x"}) {
      st.emit_http("vault", "", url, "GET", 200, vs::now_ms(), 0);
    }
    for (const auto& ev : st.events()) {
      if ("http" == ev.get("kind").str_or("")) {
        std::string shown = ev.get("http").get("host").str_or("") + " " +
                            ev.get("http").get("path").str_or("");
        check(std::string::npos == shown.find("s3cret") &&
                  std::string::npos == shown.find("u:p@"),
              shown);
      }
    }
  });

  testcase("emit-http-userinfo-to-last-at", [] {
    const std::vector<std::vector<std::string>> cases = {
        {"https://u:p@ss@h/x", "h", "/x"},
    };
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    vs::Station st(opts);
    for (const auto& c : cases) {
      st.emit_http("vault", "", c[0], "GET", 200, vs::now_ms(), 0);
    }
    std::vector<vs::Jval> http;
    for (const auto& ev : st.events()) {
      if ("http" == ev.get("kind").str_or("")) {
        http.push_back(ev.get("http"));
      }
    }
    check(cases.size() == http.size(), "one http event per request");
    for (size_t i = 0; i < cases.size() && i < http.size(); i++) {
      checkeq(http[i].get("host").str_or(""), cases[i][1], cases[i][0] + " host");
      checkeq(http[i].get("path").str_or(""), cases[i][2], cases[i][0] + " path");
    }
  });

  testcase("broker-env-resolution-and-miss", [] {
    setenv("UNIT_BROKER_APIKEY", "sk-live-x1", 1);
    vs::Jval providers = vs::parse_json(R"([{ "kind": "env" }])");
    vs::SecretBroker broker(providers);
    checkeq(broker.value("unit", "unit_broker.apikey"), "sk-live-x1", "env resolve");

    // A miss is not an error-shaped surprise: exact code, sekreto's
    // meaning (design 5.2).
    vs::SecretBroker broker2(providers);
    checkeq(thrown_code([&broker2] { broker2.value("unit", "unit_broker_absent.apikey"); }),
            "station_secret_no_value", "miss code");

    // Rotation: refresh drops the cache so the next resolve re-reads.
    setenv("UNIT_BROKER_APIKEY", "sk-live-x2", 1);
    checkeq(broker.value("unit", "unit_broker.apikey"), "sk-live-x1", "cached");
    broker.refresh();
    checkeq(broker.value("unit", "unit_broker.apikey"), "sk-live-x2", "refreshed");
    unsetenv("UNIT_BROKER_APIKEY");
  });

  testcase("broker-scrub-exact-value-no-floor", [] {
    setenv("UNIT_SCRUB_APIKEY", "xy", 1);  // BELOW sekreto's 4-char floor
    vs::Jval providers = vs::parse_json(R"([{ "kind": "env" }])");
    vs::SecretBroker broker(providers);
    broker.value("unit", "unit_scrub.apikey");
    checkeq(broker.scrub("token is xy here"), "token is [redacted] here",
            "short value scrubbed (no 4-char floor - design 7 as revised)");
    broker.hoist("other", "hoisted-secret");
    checkeq(broker.scrub("say hoisted-secret twice hoisted-secret"),
            "say [redacted] twice [redacted]", "hoisted value scrubbed everywhere");
    broker.hoist("query", "tok!en 1");
    checkeq(broker.scrub("GET /x?token=tok%21en%201 for tok!en 1"),
            "GET /x?token=[redacted] for [redacted]", "query-encoded form scrubbed too");
    unsetenv("UNIT_SCRUB_APIKEY");
  });

  testcase("broker-scrub-matches-every-form-against-the-original-text", [] {
    vs::Jval none = vs::parse_json("[]");
    const std::vector<std::vector<std::string>> orders = {{"%", "secret!"}, {"secret!", "%"}};
    for (const auto& held : orders) {
      vs::SecretBroker broker(none);
      broker.hoist("a", held[0]);
      broker.hoist("b", held[1]);
      checkeq(broker.scrub("token=secret%21"), "token=[redacted]", held[0] + " " + held[1]);
    }
    vs::SecretBroker broker(none);
    broker.hoist("a", "ab!");
    broker.hoist("b", "!c");
    checkeq(broker.scrub("x=ab%21c&y=!c"), "x=[redacted]&y=[redacted]",
            "forms that overlap in the text are one span");
  });

  testcase("substitute-copies-headers-and-passes-non-strings", [] {
    vs::Jval headers = vs::parse_json(R"({ "x-api-key": "[station:k]", "content-length": 12 })");
    vs::Substituted sent =
        vs::substitute("http://h/x?k=%5Bstation%3Ak%5D", headers, "[station:k]", "a b");
    checkeq(sent.url, "http://h/x?k=a%20b", "query value encoded");
    checkeq(sent.headers.get("x-api-key").str_or("?"), "a b", "header value raw");
    check(sent.headers.get("content-length").isnum() &&
              12 == sent.headers.get("content-length").nval,
          "a non-string header passes through");
    checkeq(headers.get("x-api-key").str_or("?"), "[station:k]", "input headers untouched");
    check(vs::substitute("http://h/x", vs::Jval::absent(), "[station:k]", "v").headers.ismap(),
          "no headers is an empty copy");
  });

  ENVONLY_CASE("broker-unsupported-kinds-env-only", [] {
    vs::Jval providers = vs::parse_json(
        R"([{ "kind": "env" }, { "kind": "hashicorp", "addr": "https://v" },
            { "kind": "dotenv", "file": ".env" }])");
    vs::SecretBroker broker(providers);
    auto missing = broker.unsupported_kinds();
    check(2 == missing.size() && "dotenv" == missing[0] && "hashicorp" == missing[1],
          "non-env kinds reported");
  });

  testcase("ambient-open-idempotent-conflict-reset", [] {
    vs::StationOptions opts;
    opts.has_config = true;  // no station.json lookup
    auto a = vs::Station::open(opts);
    auto b = vs::Station::open(opts);
    check(a.get() == b.get(), "open is idempotent");
    check(vs::Station::current().get() == a.get(), "current is the ambient");

    vs::StationOptions other = opts;
    other.profile = "prod";
    checkeq(thrown_code([&other] { vs::Station::open(other); }), "station_open_conflict",
            "conflicting open refused");

    a->close();
    check(nullptr == vs::Station::current(), "close drops the ambient");
  });

  // design 3.6: construction takes the credential out of the SDK's
  // options, and registration hoists it from the record its token names.
  testcase("construction-settles-at-registration", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    vs::Station st(opts);
    vs::Jval extra = vs::parse_json(R"({ "apikey": "exposure-key-101", "base": "http://h" })");
    vs::Jval built = st.options_for("", extra);
    vs::Jval entry = built.get("feature").get("station");
    check(built.get("apikey").isabsent(), "the SDK does not get the key");
    checkeq(built.get("base").sval, "http://h", "the rest of the options reach it");
    check(entry.get("calleropts").ismap(), "calleropts rides the entry");
    check(entry.get("calleropts").get("apikey").isabsent(), "the entry keeps no key");
    std::string token = entry.get("station").str_or("");
    check(&st == vs::Station::token_station(token).get(), "the token names its station");
    check(nullptr == vs::Station::token_station("vstation:0:1"), "an unknown serial names none");
    check(nullptr == vs::Station::token_station("elsewhere"), "nor does another string");

    int client = 0;
    st._register(&client, petconfig(), built, entry);
    check(warned_with(st, "a resident credential [apikey] was hoisted out of the SDK's options "
                          "into the broker, for instance \"gnarly-pets\""),
          "the hoist is said");
    check(!warned_with(st, "pass { instance:"), "with nothing else to fix");

    auto plan = st._inject("gnarly-pets", true, "https://api.example.com/x", vs::Jval::map(),
                           vs::Jval::absent());
    check(plan && "Bearer exposure-key-101" == plan->headers.get("authorization").sval,
          "the transport places the hoisted value where the SDK placed none");
    check(plan && !plan->placed, "in a header, not a URL");
    check(&st == vs::Station::token_station(token).get(), "a read token still names it");
  });

  testcase("a-token-names-a-live-station-alone", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    std::string token;
    {
      vs::Station st(opts);
      token = st.options_for("", vs::Jval::map()).get("feature").get("station").get("station").sval;
      auto named = vs::Station::token_station(token);
      check(&st == named.get() && 0 == named.use_count(), "an unowned station is not owned");
    }
    check(nullptr == vs::Station::token_station(token), "a destroyed station is named by none");

    auto shared = std::make_shared<vs::Station>(opts);
    token = shared->options_for("", vs::Jval::map()).get("feature").get("station").get("station").sval;
    auto owned = vs::Station::token_station(token);
    check(shared == owned && 2 == shared.use_count(), "a shared station is shared");
  });

  // A named instance of a provided api is constructed with the
  // placeholder, which registration does not hold as the SDK's own.
  testcase("named-construction-places-the-placeholder", [] {
    vs::reset_factories();
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    vs::Station st(opts);
    vs::Factory factory;
    factory.config = petconfig();
    factory.construct = [](const vs::Jval&) -> std::shared_ptr<void> { return nullptr; };
    vs::provide("gnarly-pets", factory);
    vs::Jval built = st.options_for("gnarly-pets", vs::parse_json(R"({ "token": "sk-other" })"));
    checkeq(built.get("apikey").str_or(""), "[station:gnarly-pets]", "the placeholder is planted");
    check(built.get("token").isabsent(), "the other credential is taken out");

    int client = 0;
    st._register(&client, petconfig(), built, built.get("feature").get("station"));
    check(warned_with(st, "construction took [token] out of the SDK's options, and instance "
                          "\"gnarly-pets\" does not use them"),
          "the dropped option is said");
    check(!warned_with(st, "pass { instance:"), "a named construction needs no name");
    check(!warned_with(st, "hold a credential station did not put there"),
          "the placeholder is not the SDK's own");
    vs::reset_factories();
  });

  testcase("a-credential-the-sdk-holds-is-held-to-scrub", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    vs::Station st(opts);
    int client = 0;
    st._register(&client, petconfig(), vs::parse_json(R"({ "apikey": "sk-own" })"),
                 vs::Jval::map());
    check(warned_with(st, "the SDK's options [apikey] hold a credential station did not put "
                          "there, which the SDK places itself and station holds only to scrub; "
                          "construct the SDK through station to have it hold the credential"),
          "the kept option is said");
    checkeq(st.redact("key sk-own"), "key [redacted]", "and scrubbed");
  });

  // design 16: an entity operation the policy denies is refused at
  // PrePoint, with one error event; one naming no entity is the
  // transport's to check.
  testcase("refused-at-prepoint", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "gnarly-pets": { "policy": { "allow": { "op": ["pet.list"] } } } } } } })");
    vs::Station st(opts);
    int client = 0;
    st._register(&client, petconfig(), vs::Jval::map(), vs::Jval::map());

    auto refused = st._refused("gnarly-pets", "c1", vs::OpRef{"pet", "load", ""});
    check(refused && "station_op_allow" == refused->code() &&
              std::string::npos != refused->message().find("operation \"pet.load\" denied"),
          "an entity operation is refused");
    check(!st._refused("gnarly-pets", "c2", vs::OpRef{"pet", "list", ""}), "one admitted goes");
    check(!st._refused("gnarly-pets", "c3", vs::OpRef{"", "direct", ""}),
          "raw access is not judged here");
    bool hosts = false;
    auto raw = st._solo_refusal("gnarly-pets", false, "https://api.example.com/x",
                                vs::OpRef{"", "direct", ""}, "GET", hosts);
    check(raw && "station_op_allow" == raw->code(), "but at the transport, in any mode");
    size_t errors = 0;
    for (const auto& ev : st.events()) {
      errors += "error" == ev.get("kind").str_or("") ? 1 : 0;
    }
    check(1 == errors, "one error event for the refusal at PrePoint");
  });

  testcase("options-keeps-the-list-form-with-station-in-its-pinned-place", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    vs::Station st(opts);
    auto names = [](const vs::Jval& built) {
      std::string out;
      for (const auto& item : built.get("feature").lval) {
        out += (out.empty() ? "" : ",") + item.get("name").sval;
      }
      return out;
    };

    vs::Jval bare = st.options_for("", vs::parse_json(R"({ "feature": [
      { "name": "retry", "active": true } ] })"));
    check(bare.get("feature").islist(), "the list form is kept");
    checkeq(names(bare), "station,retry", "station first without test");
    check(bare.get("feature").lval[0].get("active").bval, "station is active");

    vs::Jval tested = st.options_for("", vs::parse_json(R"({ "feature": [
      { "name": "test", "active": true }, { "name": "retry", "active": true } ] })"));
    checkeq(names(tested), "test,station,retry", "station right after test");

    vs::Jval moved = st.options_for("", vs::parse_json(R"({ "feature": [
      { "name": "retry", "active": true }, { "name": "station", "instance": "pad$eu" },
      { "name": "test", "active": true } ] })"));
    checkeq(names(moved), "retry,test,station", "the caller's entry moves");
    checkeq(moved.get("feature").lval[2].get("instance").sval, "pad$eu", "and is kept");
  });

  ENVONLY_CASE("station-solo-warning-and-env-only-honesty", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "secrets": { "providers": [ { "kind": "hashicorp", "addr": "https://v" } ] } } } })");
    vs::Station st(opts);
    auto events = st.events();
    check(2 == events.size(), "two open warnings");
    check(std::string::npos !=
              events[0].get("meta").get("warn").sval.find("proxy absent"),
          "solo degrade warning");
    check(std::string::npos !=
              events[1].get("meta").get("warn").sval.find("env-only"),
          "env-only honesty warning");
    check(has(events[1].get("meta").get("warn").sval, "sekreto is not compiled in") &&
              has(events[1].get("meta").get("warn").sval, "[hashicorp]"),
          "the warning names what is missing and the kinds it costs");
    checkeq(st.status().get("secrets").str_or(""), "env-only", "status says env-only");
  });

  testcase("an empty chain asks no store", [] {
    setenv("UNIT_EMPTY_APIKEY", "from-env", 1);
    vs::Jval config = vs::parse_json(
        R"({ "station": 1, "profiles": { "default": { "secrets": { "providers": [] } } } })");
    vs::SecretBroker broker(vs::resolve_profile(config, "default").providers);
    checkeq(thrown_code([&broker] { broker.value("unit", "unit_empty.apikey"); }),
            "station_secret_no_value", "no store had it");
    unsetenv("UNIT_EMPTY_APIKEY");
  });

  ENVONLY_CASE("env-only: the chain's other kinds are refused at lookup", [] {
    vs::Jval chain = vs::parse_json(R"([{ "kind": "env", "prefix": "UNIT_W_" },
      { "kind": "dotenv", "file": ".env" }, { "kind": "env" }])");
    setenv("UNIT_W_WALK_KEY", "from-env", 1);
    setenv("WALK_OTHER", "plain-env", 1);
    vs::SecretBroker broker(chain);
    checkeq(broker.value("unit", "walk.key"), "from-env", "an env store ahead of it answers");
    checkeq(thrown_code([&broker] { broker.value("unit", "walk.other"); }),
            "station_secret_error", "the walk stops at the dotenv store");
    check(has(thrown_message([&broker] { broker.value("unit", "walk.other"); }),
              "provider kind \"dotenv\" is unavailable"),
          "the refusal names the kind");
    unsetenv("UNIT_W_WALK_KEY");
    unsetenv("WALK_OTHER");
  });

  SEKRETO_CASE("sekreto resolves the chain, and nothing says env-only", [] {
    auto dir = scratchdir("chain");
    writefile(dir / ".env", "UNIT_CHAIN_DOTENV=from-dotenv\n");
    std::filesystem::create_directories(dir / "files");
    writefile(dir / "files" / "UNIT_CHAIN_FILE", "from-file");
    std::string providers = R"([{ "kind": "dotenv", "file": ")" + (dir / ".env").string() +
                            R"(" }, { "kind": "file", "dir": ")" + (dir / "files").string() +
                            R"(" }, { "kind": "memory", "values": {
                              "UNIT_CHAIN_MEMORY": "from-memory" } }])";
    vs::Station st(chainopts(providers));
    check(1 == st.events().size(), "the solo warning alone");
    check(st.status().get("secrets").isabsent(), "status says nothing of env-only");
    vs::SecretBroker broker(vs::parse_json(providers));
    checkeq(broker.value("unit", "unit_chain.dotenv"), "from-dotenv", "dotenv");
    checkeq(broker.value("unit", "unit_chain.file"), "from-file", "file");
    checkeq(broker.value("unit", "unit_chain.memory"), "from-memory", "memory");
    std::filesystem::remove_all(dir);
  });

  SEKRETO_CASE("a chain naming a kind not handed in is refused at open", [] {
    vs::StationOptions opts = chainopts(R"([{ "kind": "hashicorp", "addr": "https://v" }])");
    checkeq(thrown_code([&opts] { vs::Station::open(opts); }), "station_secret_error",
            "refused at open");
    std::string message = thrown_message([&opts] { vs::Station::open(opts); });
    check(has(message, "unknown provider kind: hashicorp") && has(message, "plugins option"),
          "in sekreto's words: " + message);
    check(nullptr == vs::Station::current(), "no ambient station is left");
  });

  SEKRETO_CASE("a provider's keys reach sekreto as its spec, nested auth and memory values among them", [] {
    sekreto::ProviderSpec seen;
    vs::StationOptions opts = chainopts(R"([{ "kind": "probe", "name": "p1",
        "addr": "https://v", "kv": 1, "token": null,
        "auth": { "method": "approle", "roleid": "r", "secretid": "s3cret" } },
      { "kind": "memory", "values": { "UNIT_SPEC_N": 7.5, "UNIT_SPEC_L": [1, null, "a"],
        "UNIT_SPEC_S": "b", "UNIT_SPEC_GONE": null } }])");
    vs::SecretBroker broker(vs::resolve_profile(opts.config, "default").providers,
                            {probedef("probe", &seen)});
    checkeq(seen.kind, "probe", "kind");
    checkeq(seen.name, "p1", "name");
    checkeq(seen.addr, "https://v", "addr");
    check(seen.kv && 1 == *seen.kv, "kv is a number");
    checkeq(seen.token, "", "a null key is dropped");
    check(seen.auth && "approle" == seen.auth->method && "s3cret" == seen.auth->secretid,
          "auth is an AuthSpec");
    check(!has(seen.str(), "s3cret"), "the spec prints without its secret id");
    checkeq(broker.value("unit", "unit_spec.n"), "7.5", "a number value is a string");
    checkeq(broker.value("unit", "unit_spec.l"), "1,,a", "a list value is a string");
    checkeq(broker.value("unit", "unit_spec.s"), "b", "a string value");
    checkeq(thrown_code([&broker] { broker.value("unit", "unit_spec.gone"); }),
            "station_secret_no_value", "a null value is dropped");
  });

  SEKRETO_CASE("a store that cannot answer fails the lookup and never falls through", [] {
    setenv("UNIT_BROKEN_APIKEY", "from-env", 1);
    vs::SecretBroker broker(vs::parse_json(R"([{ "kind": "broken" }, { "kind": "env" }])"),
                            {probedef("broken", nullptr, "", "broken: the store is down")});
    checkeq(thrown_code([&broker] { broker.value("unit", "unit_broken.apikey"); }),
            "station_secret_error", "a store error");
    checkeq(thrown_message([&broker] { broker.value("unit", "unit_broken.apikey"); }),
            "broken: the store is down", "in the store's words");
    unsetenv("UNIT_BROKEN_APIKEY");
  });

  SEKRETO_CASE("a store that cannot be read fails the lookup, and an absent one is a miss", [] {
    namespace fs = std::filesystem;
    fs::path dir = scratchdir("unread");
    for (const char* at : {"folder/UNIT_DEEP_APIKEY", "folder/.env", "locked/deep"}) {
      fs::create_directories(dir / at);
    }
    fs::create_symlink(dir / "loop", dir / "loop");
    writefile(dir / "plain", "");
    fs::permissions(dir / "locked", fs::perms::none);

    std::vector<std::string> unread = {"loop", "loop/deep", "folder"};
    std::error_code hidden;
    if (!fs::exists(dir / "locked/deep", hidden)) {  // root enters any folder
      unread.insert(unread.end(), {"locked", "locked/deep"});
    }
    std::vector<std::string> places = unread;
    places.insert(places.end(), {"absent/deep", "plain", "plain/deep"});
    for (std::size_t i = 0; i < places.size(); i++) {
      std::string path = (dir / places[i]).string();
      for (const std::string& store : {R"({ "kind": "file", "dir": ")" + path + R"(" })",
                                       R"({ "kind": "dotenv", "file": ")" + path + R"(/.env" })",
                                       R"({ "kind": "dotenv", "file": ")" + path + R"(" })"}) {
        vs::SecretBroker broker(vs::parse_json(
            "[" + store + R"(, { "kind": "memory", "values": { "UNIT_DEEP_APIKEY": "weaker" } }])"));
        std::string got;
        try {
          got = broker.value("unit", "unit_deep.apikey");
        } catch (const vs::StationError& e) {
          check(has(e.message(), "provider cannot read"), e.message());
          got = e.code();
        }
        checkeq(got, i < unread.size() ? "station_secret_error" : "weaker", store);
      }
    }
    fs::permissions(dir / "locked", fs::perms::owner_all);
    fs::remove_all(dir);
  });

  SEKRETO_CASE("a mini vault answers once its definition is handed in, and a key reads only its grant", [] {
    auto dir = scratchdir("vault");
    std::string file = (dir / "app.skmv").string();
    makevault(file);
    vs::SecretBroker broker(vs::parse_json(R"([{ "kind": "minivault", "file": ")" + file +
                                           R"(", "vaultkey": "app", "passphrase": "app-pass" }])"),
                            vaultplugins());
    checkeq(broker.value("unit", "unit_vault.one"), "v-one", "a granted name");
    checkeq(thrown_code([&broker] { broker.value("unit", "unit_vault.two"); }),
            "station_secret_no_value", "a name outside the grant is a miss");
    std::filesystem::remove_all(dir);
  });

  SEKRETO_CASE("a vault that cannot answer fails the lookup and never falls through", [] {
    auto dir = scratchdir("vaultbad");
    std::string file = (dir / "app.skmv").string();
    makevault(file);
    setenv("UNIT_VAULT_ONE", "from-env", 1);
    vs::SecretBroker wrong(vs::parse_json(R"([{ "kind": "minivault", "file": ")" + file +
                                          R"(", "passphrase": "not-it" }, { "kind": "env" }])"),
                           vaultplugins());
    checkeq(thrown_code([&wrong] { wrong.value("unit", "unit_vault.one"); }),
            "station_secret_error", "a wrong passphrase");
    vs::SecretBroker missing(
        vs::parse_json(R"([{ "kind": "minivault", "file": ")" + (dir / "none.skmv").string() +
                       R"(", "passphrase": "master-pass" }, { "kind": "env" }])"),
        vaultplugins());
    checkeq(thrown_code([&missing] { missing.value("unit", "unit_vault.one"); }),
            "station_secret_error", "a missing vault file");
    unsetenv("UNIT_VAULT_ONE");
    std::filesystem::remove_all(dir);
  });

  SEKRETO_CASE("a value rotated in a file store or the vault is read after refresh", [] {
    auto dir = scratchdir("rotate");
    writefile(dir / "UNIT_ROT_FILE", "file-one");
    std::string file = (dir / "app.skmv").string();
    auto vault = makevault(file);
    vs::SecretBroker broker(
        vs::parse_json(R"([{ "kind": "file", "dir": ")" + dir.string() +
                       R"(" }, { "kind": "minivault", "file": ")" + file +
                       R"(", "passphrase": "master-pass" }])"),
        vaultplugins());
    checkeq(broker.value("unit", "unit_rot.file"), "file-one", "file read");
    checkeq(broker.value("unit", "unit_vault.two"), "v-two", "vault read");
    writefile(dir / "UNIT_ROT_FILE", "file-two");
    vault->set("unit_vault.two", "v-two-rotated");
    checkeq(broker.value("unit", "unit_rot.file"), "file-one", "file cached");
    checkeq(broker.value("unit", "unit_vault.two"), "v-two", "vault cached");
    broker.refresh();
    checkeq(broker.value("unit", "unit_rot.file"), "file-two", "file rotated");
    checkeq(broker.value("unit", "unit_vault.two"), "v-two-rotated", "vault rotated");
    std::filesystem::remove_all(dir);
  });

  SEKRETO_CASE("a lookup a refresh overtook answers, and caches nothing", [] {
    auto held = std::make_shared<Held>();
    held->answers = {"old", "new"};
    vs::SecretBroker broker(vs::parse_json(R"([{ "kind": "held" }])"), {helddef(held)});
    std::string got;
    std::thread worker([&broker, &got] {
      try {
        got = broker.value("unit", "unit_held.apikey");
      } catch (const std::exception& err) {
        got = std::string("threw: ") + err.what();
      }
    });
    check(held->entered(), "the lookup reached the store");
    broker.refresh();
    held->release();
    worker.join();
    checkeq(got, "old", "the overtaken lookup answers");
    checkeq(broker.value("unit", "unit_held.apikey"), "new", "read again");
    checkeq(broker.value("unit", "unit_held.apikey"), "new", "cached");
    checkeq(std::to_string(held->count()), "2",
            "the broker caches what it read after the refresh");
    checkeq(broker.scrub("old new"), "[redacted] [redacted]", "both scrubbed");
  });

  SEKRETO_CASE("open compares plugin definitions by name", [] {
    vs::StationOptions opts = chainopts(R"([{ "kind": "env" }])");
    opts.plugins = {probedef("alpha", nullptr)};
    auto a = vs::Station::open(opts);
    vs::StationOptions same = opts;
    same.plugins = {probedef("alpha", nullptr)};
    check(a.get() == vs::Station::open(same).get(), "the same names reach the one station");
    vs::StationOptions other = opts;
    other.plugins = {probedef("beta", nullptr)};
    checkeq(thrown_code([&other] { vs::Station::open(other); }), "station_open_conflict",
            "other names conflict");
    vs::StationOptions none = opts;
    none.plugins.clear();
    checkeq(thrown_code([&none] { vs::Station::open(none); }), "station_open_conflict",
            "no plugins conflict");
  });

  SEKRETO_CASE("a null plugin definition is refused at open", [] {
    vs::StationOptions opts = chainopts(R"([{ "kind": "env" }])");
    opts.plugins = {probedef("alpha", nullptr), nullptr};
    checkeq(thrown_code([&opts] { vs::Station::open(opts); }), "station_secret_error",
            "refused at open");
    checkeq(thrown_message([&opts] { vs::Station::open(opts); }), "a plugin definition is null",
            "said as such");
    check(nullptr == vs::Station::current(), "no ambient station is left");
  });

  testcase("env stores answer under their prefix, in chain order", [] {
    vs::Jval chain = vs::parse_json(R"([{ "kind": "env", "prefix": "UNIT_A_" },
      { "kind": "env", "prefix": "UNIT_B_" }])");
    unsetenv("UNIT_A_ORDER_KEY");
    setenv("UNIT_B_ORDER_KEY", "from-b", 1);
    vs::SecretBroker first(chain);
    checkeq(first.value("unit", "order.key"), "from-b", "a miss in the first store falls to the second");
    setenv("UNIT_A_ORDER_KEY", "", 1);
    vs::SecretBroker second(chain);
    checkeq(second.value("unit", "order.key"), "", "an empty value is a hit");
    unsetenv("UNIT_A_ORDER_KEY");
    unsetenv("UNIT_B_ORDER_KEY");
  });

  testcase("a malformed name fails before any store is asked", [] {
    vs::SecretBroker broker(vs::parse_json(R"([{ "kind": "env" }])"));
    checkeq(thrown_code([&broker] { broker.value("unit", "Bad Name"); }),
            "station_secret_error", "a malformed name");
    checkeq(thrown_message([&broker] { broker.value("unit", "Bad Name"); }),
            "invalid secret name: Bad Name", "said as such");
  });

  testcase("register-descriptor-duplicate-and-canonical", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    vs::Station st(opts);
    int client = 0;

    auto reg = st._register(&client, petconfig(), vs::Jval::map(), vs::Jval::absent());
    checkeq(reg.name, "gnarly-pets", "instance name");
    checkeq(reg.api, "gnarly-pets", "api");
    checkeq(reg.slug, "gnarly-pets", "slug");
    checkeq(reg.rung, "R1", "rung");
    checkeq(reg.placeholder, "[station:gnarly-pets]", "placeholder");
    checkeq(reg.secretname, "gnarly_pets.apikey", "secretname default");
    check(st._bound(&client), "client bound");

    int client2 = 0;
    checkeq(thrown_code([&] {
              st._register(&client2, petconfig(), vs::Jval::map(), vs::Jval::absent());
            }),
            "station_bound_twice", "duplicate instance refused");

    std::string canonical = st.canonical_descriptor("gnarly-pets");
    check(0 == canonical.rfind("{\"auth\":", 0), "canonical keys sorted");
    check(std::string::npos != canonical.find("\"envtoken\":\"GNARLY_PETS\""),
          "canonical carries envtoken");

    checkeq(thrown_code([&st] { st.descriptor_of("nope"); }), "station_no_plugin",
            "unknown instance code");
  });

  // Each text is node's JSON.stringify of the number, or its String().
  // JavaScript holds no such byte: it reads one as U+FFFD.
  testcase("canonical: a byte of no character is written as U+FFFD", [] {
    vs::Jval held = vs::Jval::map();
    held.set("a\xFF", vs::Jval::str("\xE2\x82|\xED\xA0\x80|\xF0\x9F\x98\x80\xC3"));
    checkeq(vs::canonical_serialize(held),
            "{\"a\xEF\xBF\xBD\":\"\xEF\xBF\xBD\xEF\xBF\xBD|\xEF\xBF\xBD\xEF\xBF\xBD\xEF\xBF\xBD|"
            "\xF0\x9F\x98\x80\xEF\xBF\xBD\"}",
            "in a name and in a value");
  });

  testcase("canonical: a number is written as the canonical writes it", [] {
    const std::vector<std::pair<double, std::string>> cases = {
        {9223372036854775807.0, "9223372036854776000"},
        {-9223372036854775808.0, "-9223372036854776000"},
        {9007199254740991.0, "9007199254740991"},
        {9007199254740993.0, "9007199254740992"},
        {4611686018427387904.0, "4611686018427388000"},
        {18446744073709551615.0, "18446744073709552000"},
        {1e19, "10000000000000000000"},
        {1e20, "100000000000000000000"},
        {1e21, "1e+21"},
        {9.5e21, "9.5e+21"},
        {1.5e300, "1.5e+300"},
        {1.7976931348623157e308, "1.7976931348623157e+308"},
        {5e-324, "5e-324"},
        {0x1p-44, "5.684341886080802e-14"},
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
        {INFINITY, "null"},
        {-INFINITY, "null"},
        {NAN, "null"},
    };
    for (const auto& c : cases) {
      checkeq(vs::canonical_serialize(vs::Jval::num(c.first)), c.second, c.second);
    }

    checkeq(vs::canonical_serialize(vs::parse_json(
                R"({ "least": 5e-324, "limit": 9223372036854775807, "over": 1e400, )"
                R"("past": 18446744073709551615, "huge": 99999999999999999999999 })")),
            R"({"huge":1e+23,"least":5e-324,"limit":9223372036854776000,"over":null,)"
            R"("past":18446744073709552000})",
            "a parsed document");

    const std::vector<std::pair<double, std::string>> strings = {
        {INFINITY, "Infinity"},
        {-INFINITY, "-Infinity"},
        {NAN, "NaN"},
        {9223372036854775807.0, "9223372036854776000"},
        {0.1 + 0.2, "0.30000000000000004"},
        {1234567.5, "1234567.5"},
    };
    for (const auto& c : strings) {
      checkeq(vs::string_text(vs::Jval::num(c.first)), c.second, "String() " + c.second);
    }
  });

  testcase("register-secret-name-precedence", [] {
    vs::StationOptions o1;
    o1.has_config = true;
    o1.config = vs::parse_json(
        R"({ "station": 1, "profiles": { "default": {
             "sdk": { "gnarly-pets": { "secret": "profile.name" } } } } })");
    vs::Station st(o1);
    int c1 = 0;
    vs::Jval incode = vs::Jval::map();
    incode.set("secret", vs::Jval::str("code.name"));
    auto reg1 = st._register(&c1, petconfig(), vs::Jval::map(), incode);
    checkeq(reg1.secretname, "code.name", "feature option beats profile");

    vs::Station st2(o1);
    int c2 = 0;
    auto reg2 = st2._register(&c2, petconfig(), vs::Jval::map(), vs::Jval::absent());
    checkeq(reg2.secretname, "profile.name", "profile beats the instance default");

    // A TAGGED instance derives from the DECLARED ref, not the api, so
    // two live instances of one api never share a credential by
    // accident (design 5.1).
    vs::StationOptions o2;
    o2.has_config = true;
    o2.config = vs::parse_json(
        R"({ "station": 1, "profiles": { "default": {
             "sdk": { "gnarly-pets$eu": {} } } } })");
    vs::Station st3(o2);
    int c3 = 0;
    vs::Jval tagged = vs::Jval::map();
    tagged.set("instance", vs::Jval::str("gnarly-pets$eu"));
    auto reg3 = st3._register(&c3, petconfig(), vs::Jval::map(), tagged);
    checkeq(reg3.name, "gnarly-pets$eu", "tagged instance name");
    checkeq(reg3.secretname, "gnarly_pets_eu.apikey", "secret derives from the ref");
    checkeq(reg3.placeholder, "[station:gnarly-pets$eu]", "placeholder keys on the ref");
  });

  testcase("profile-bad-secret-name-at-load", [] {
    vs::Jval config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "a": { "secret": "Not A Name" } } } } })");

    // open() now VALIDATES FIRST (design 4.2), so the design 5.2 scan
    // reaches it before the profile resolver does - and for the whole
    // file at once rather than one instance at a time.
    vs::StationOptions opts;
    opts.has_config = true;
    opts.config = config;
    checkeq(thrown_code([&opts] { vs::Station st(opts); }), "station_config_secret",
            "malformed secret name caught at open, by the config scan");

    // The per-instance check is still the profile resolver's, and still
    // raises its own code when reached directly.
    checkeq(thrown_code([&config] { vs::resolve_profile(config, "default"); }),
            "station_secret_name", "resolve_profile keeps its own check");
  });

  // A profile's `secret` names both credentials as a list, and the
  // station feature's own option, checked as it is, replaces it whole.
  testcase("register-secret-lists", [] {
    vs::Jval lob = vs::parse_json(R"({
      "main": { "name": "Lob", "slug": "lob", "version": "1.0.0", "target": "cpp" },
      "needs": ["username", "password"],
      "schemes": [ { "kind": "basic", "needs": ["username", "password"] } ],
      "options": { "auth": { "prefix": "Basic" }, "server": {} }, "entity": {} })");
    vs::Jval open = vs::parse_json(R"({
      "main": { "name": "Open", "slug": "open", "version": "1.0.0", "target": "cpp" },
      "options": {}, "entity": {} })");
    auto sent = [](vs::Station& st) {
      auto plan = st._inject("lob", true, "https://api.example.com/v1/notes", vs::Jval::map(),
                             vs::Jval::absent());
      return plan ? plan->headers.get("authorization").str_or("") : std::string();
    };
    setenv("LOB_USER", "alice", 1);
    setenv("LOB_PASS", "open sesame", 1);
    setenv("A_B", "bob", 1);
    setenv("C_D", "hunter2", 1);
    unsetenv("LOB_APIKEY");
    unsetenv("LOB_SECRET");
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "lob": { "secret": ["lob.user", "lob.pass"] } } } } })");

    {
      vs::Station st(opts);
      int client = 0;
      auto reg = st._register(&client, lob, vs::Jval::map(), vs::Jval::map());
      checkeq(reg.secretname, "lob.user", "the list names the first credential");
      checkeq(sent(st), "Basic YWxpY2U6b3BlbiBzZXNhbWU=", "and the second");
    }
    {
      vs::Station st(opts);
      int client = 0;
      auto reg = st._register(&client, lob, vs::Jval::map(),
                              vs::parse_json(R"({ "secret": ["a.b", "c.d"] })"));
      checkeq(reg.secretname, "a.b", "the option replaces the profile's names");
      checkeq(sent(st), "Basic Ym9iOmh1bnRlcjI=", "both of them");
    }
    {
      vs::Station st(opts);
      int client = 0;
      checkeq(thrown_message([&] {
                st._register(&client, lob, vs::Jval::map(), vs::parse_json(R"({ "secret": 3 })"));
              }),
              "instance \"lob\" feature \"station\" option \"secret\": secret name rejected by "
              "sekreto: 3",
              "a number is refused");
      checkeq(thrown_code([&] {
                st._register(&client, open, vs::Jval::map(),
                             vs::parse_json(R"({ "secret": ["a.b", "c.d", "e.f"] })"));
              }),
              "station_config_invalid", "three names are refused at any rung");
      check(st.plugins().lval.empty(), "a refused option holds no instance");
      auto reg = st._register(&client, open, vs::Jval::map(),
                              vs::parse_json(R"({ "secret": "" })"));
      checkeq(reg.rung, "none", "'' is unset");
    }

    // warm() reads the first name by the list rule.
    {
      vs::Station st(opts);
      auto out = st.warm();
      check(1 == out.warmed.size(), "the listed first name warms");
    }
    unsetenv("LOB_USER");
    setenv("LOB_APIKEY", "derived", 1);
    {
      vs::Station st(opts);
      auto out = st.warm();
      check(1 == out.missed.size(), "not the derived one");
    }
    unsetenv("LOB_PASS");
    unsetenv("LOB_APIKEY");
    unsetenv("A_B");
    unsetenv("C_D");
  });

  testcase("close-warns-of-a-declared-instance-never-built", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "typo-plugin": { "base": "http://x" } } } } })");
    opts.proxy = "off";
    vs::Station st(opts);
    st.close();
    auto events = st.events();
    bool warned = false;
    for (const auto& ev : events) {
      if ("declared instance \"typo-plugin\" was never built" ==
          ev.get("meta").get("warn").str_or("")) {
        warned = true;
      }
    }
    check(warned, "typo'd instance warned at close");
    st.close();  // idempotent
  });

  testcase("close-warns-of-what-no-instance-used", [] {
    vs::reset_factories();
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "api": { "gnarly-pets": {}, "gnarly-ptes": {}, "pets": {}, "billing": {} },
      "sdk": { "gnarly-pets$eu": {}, "gnarly-pets$us": {}, "gnarly-pets$ca": {},
               "pets$off": { "active": false } } } } })");
    vs::Station st(opts);
    vs::Factory factory;
    factory.config = petconfig();
    factory.construct = [&st](const vs::Jval& options) -> std::shared_ptr<void> {
      auto client = std::make_shared<vs::Jval>(options);
      st._register(client.get(), petconfig(), options,
                   entry_of(options.get("feature"), "station"));
      return client;
    };
    vs::provide("gnarly-pets", factory);
    auto eu = st.sdk("gnarly-pets$eu");
    auto ca = st.create("gnarly-pets$ca");
    int billing = 0;
    st._register(&billing, vs::parse_json(R"({
      "main": { "name": "Billing", "slug": "billing", "version": "0.0.1", "target": "cpp" },
      "options": { "base": "http://localhost:8904" }, "entity": {}, "feature": {} })"),
                 vs::Jval::map(), vs::Jval::absent());
    size_t before = st.events().size();
    st.close();
    std::string warns;
    auto events = st.events();
    for (size_t i = before; i < events.size(); i++) {
      std::string warn = events[i].get("meta").get("warn").str_or("");
      if ("station" == events[i].get("kind").str_or("") && !warn.empty()) {
        warns += warn + "|";
      }
    }
    checkeq(warns,
            "declared instance \"gnarly-pets$us\" was never built|"
            "api block \"gnarly-ptes\" is referenced by no instance|",
            "close warns of what no instance used");
    vs::reset_factories();
  });

  testcase("station-json-loaded-from-disk-upward", [] {
    namespace fs = std::filesystem;
    fs::path root = fs::temp_directory_path() / "vstation-unit";
    fs::remove_all(root);
    fs::create_directories(root / "sub" / "deeper");
    {
      std::ofstream out(root / "station.json");
      out << R"({ "station": 1, "profiles": {
        "default": { "sdk": { "pets": { "base": "http://file:1" } } },
        "prod": { "sdk": { "pets": { "base": "http://file:2" } } } } })";
    }
    checkeq(vs::find_config_file((root / "sub" / "deeper").string()),
            (root / "station.json").string(), "upward walk finds station.json");

    vs::StationOptions opts;
    opts.folder = (root / "sub" / "deeper").string();
    opts.profile = "prod";
    vs::Station st(opts);
    checkeq(st.profile().sdk.get("pets").get("base").str_or(""), "http://file:2",
            "profile overlay from the file wins");
    fs::remove_all(root);
  });

  // JSON.parse's answers, each text it takes beside JSON.stringify's text
  // of what it read.
  testcase("a-text-is-json-if-json-parse-takes-it", [] {
    const std::vector<std::array<std::string, 2>> taken = {
        {"0", "0"}, {"-0", "0"}, {"-1.50", "-1.5"}, {"1E5", "100000"}, {"1e+05", "100000"},
        {"0.5e-0", "0.5"}, {"0e0", "0"}, {"1e400", "null"}, {"-1.5e-400", "0"},
        {"9007199254740993.0", "9007199254740992"}, {"0.1", "0.1"},
        {"1234.5678e-2", "12.345678"}, {"1.5e99999999999999999999", "null"},
        {"1.25e-99999999999999999999", "0"}, {"0.0e99999999999999999999", "0"},
        {"\t\r\n null \n", "null"}, {"[ ]", "[]"}, {"{\r\n}", "{}"},
        {R"("\"\\\/\b\f\n\r\t\u00E9")", R"("\"\\/\b\f\n\r\té")"},
        {"\"\x7f\xe2\x80\xa8\"", "\"\x7f\xe2\x80\xa8\""}, {R"("a\u0000b")", R"("a\u0000b")"},
        {R"({"a":1,"b":2,"a":3})", R"({"a":3,"b":2})"},
    };
    for (const auto& c : taken) {
      checkeq(vs::canonical_serialize(vs::parse_json(c[0])), c[1], c[0]);
    }

    const std::vector<std::string> refused = {
        "+1", "01", "-01", "00", "1.", ".5", "-.5", "1.e5", "1e", "1e+", "1e5.5", "-", "--1",
        "1-2", "1.2.3", "0x10", "1_000", "1,5", "NaN", "Infinity", "nul", "nulls", "True",
        "\"a\tb\"", "\"a\nb\"", "\"a\r\nb\"", {"\"\0\"", 3}, "\"\x1f\"", R"("\v")", R"("\x41")",
        R"("\'")", R"("\0")", R"("\u12")", R"("\u12G4")", R"("\u+123")", R"("\u 123")",
        "\"a", R"("\")", "'a'", "[1,]", "[,1]", "[1 2]", "[1", "[1}", R"({"a":1,})", R"({"a":})",
        R"({"a"})", R"({"a" 1})", "{a:1}", "{1:2}", "1 // c", "/* c */1", "1 1",
        "\xc2\xa0" "1", "\x0b" "1", "\xef\xbb\xbf" "1", {"1\0", 2}, "", " ",
    };
    for (const auto& text : refused) {
      bool took = true;
      try {
        vs::parse_json(text);
      } catch (const vs::StationError&) {
        took = false;
      }
      check(!took, "refused: " + text);
    }

    const std::string longpoint = "1." + std::string(253, '5');
    check(14.0 / 9.0 == vs::parse_json(longpoint).nval, "a point past 200 characters");
  });

  testcase("station-json-unpaired-surrogate-refused", [] {
    namespace fs = std::filesystem;
    fs::path root = fs::temp_directory_path() / "vstation-surrogate";
    fs::remove_all(root);
    fs::create_directories(root / ".git");
    {
      std::ofstream out(root / "station.json");
      out << R"({ "station": 1, "profiles": { "x\ud800": {} } })";
    }
    std::string file = (root / "station.json").string();
    try {
      vs::load_config(root.string());
      check(false, "an unpaired surrogate escape must be refused");
    } catch (const vs::StationError& err) {
      checkeq(err.code(), "station_config_invalid", "code");
      checkeq(std::string(err.what()), "station_config_invalid: station.json at " + file +
                                           R"( has an unpaired surrogate escape in "x\ud800")",
              "message");
    }
    checkeq(vs::parse_config(R"({"e": "\ud83d\ude00"})").get("e").str_or(""),
            "\xF0\x9F\x98\x80", "an escaped pair is one four-byte character");
    fs::remove_all(root);
  });

  // The corpus is JSON text, so it cannot carry these bytes.
  testcase("station-json-is-read-as-utf8-and-refused-when-it-is-not", [] {
    namespace fs = std::filesystem;
    fs::path root = fs::temp_directory_path() / "vstation-utf8";
    fs::remove_all(root);
    fs::create_directories(root / ".git");
    std::string file = (root / "station.json").string();
    auto write = [&file](const std::string& note, const std::string& head = "") {
      std::ofstream out(file, std::ios::binary);
      out << head << R"({ "station": 1, "profiles": { "default": { "sdk": { "joplin": )"
          << R"({ "options": { "note": ")" << note << R"(" } } } } } })";
    };

    write("\xC3\xA9\xF0\x9F\x98\x80");
    checkeq(vs::load_config(root.string()).get("profiles").get("default").get("sdk")
                .get("joplin").get("options").get("note").str_or(""),
            "\xC3\xA9\xF0\x9F\x98\x80", "raw UTF-8 keeps its bytes");

    for (const std::string& bad : {std::string("\xE9"), std::string("\xC0\xAF"),
                                   std::string("\xED\xA0\x80"), std::string("\xF4\x90\x80\x80"),
                                   std::string("\xF0\x9F\x98")}) {
      write(bad);
      try {
        vs::load_config(root.string());
        check(false, "refused: " + bad);
      } catch (const vs::StationError& err) {
        checkeq(std::string(err.what()),
                "station_config_invalid: station.json at " + file + " is not UTF-8", "message");
      }
    }

    write("ok", "\xEF\xBB\xBF");
    try {
      vs::load_config(root.string());
      check(false, "a byte order mark must be refused");
    } catch (const vs::StationError& err) {
      check(std::string::npos != std::string(err.what()).find(" is not valid JSON: "), err.what());
    }
    fs::remove_all(root);
  });

  testcase("legacy-config-warning-event-on-register", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    vs::Station st(opts);
    int client = 0;
    vs::Jval legacy = vs::parse_json(R"({
      "main": { "name": "VoxgigSolardemo" },
      "feature": {}, "options": { "base": "http://x", "auth": {} }, "entity": {} })");
    auto reg = st._register(&client, legacy, vs::Jval::map(), vs::Jval::absent());
    checkeq(reg.name, "voxgigsolardemo", "legacy slug");
    bool warned = false;
    for (const auto& ev : st.events()) {
      if (std::string::npos !=
          ev.get("meta").get("warn").str_or("").find("legacy config")) {
        warned = true;
      }
    }
    check(warned, "legacy sentinel warning emitted");
    vs::Jval d = st.descriptor_of("voxgigsolardemo");
    checkeq(d.get("version").str_or(""), "0.0.0", "version sentinel");
    checkeq(d.get("target").str_or(""), "unknown", "target sentinel");
  });

  // --- the Stage 5 later tranche -------------------------------------

  // The shape artifact is DATA and `spec/config-shape.json` is the copy
  // every port reads; this library is vendored into a compiled SDK that
  // cannot see spec/ at run time, so the header carries a MIRROR. THIS
  // IS WHAT KEEPS A MIRROR HONEST - regenerate with `make sync-shape`.
  testcase("config-shape-mirror-matches-spec", [] {
    std::string file = specfile("config-shape.json");
    check(!file.empty(), "spec/config-shape.json found");
    std::ifstream handle(file);
    std::stringstream buffer;
    buffer << handle.rdbuf();
    checkeq(std::string(vs::config_shape_json()), buffer.str(),
            "the embedded mirror is the spec, byte for byte");
  });

  // The shape's own invariants (design 4.3), asserted rather than
  // assumed: a port that reads the artifact should also be able to say
  // what it relies on about it.
  testcase("config-shape-invariants", [] {
    vs::Jval shape = vs::config_shape();
    vs::Jval block = shape.get("profiles").get("`$CHILD`");

    // THE TWO BLOCK SPECS ARE IDENTICAL: an api block and an sdk block
    // are the same grammar at two levels (design 3.1).
    checkeq(vs::canonical_serialize(block.get("api").get("`$CHILD`")),
            vs::canonical_serialize(block.get("sdk").get("`$CHILD`")),
            "api and sdk block specs identical");

    // A FRESH DEEP COPY EVERY CALL: struct's validate consumes the spec
    // it walks, so a second call must not see a half-eaten one.
    check(vs::canonical_serialize(vs::config_shape()) ==
              vs::canonical_serialize(shape),
          "config_shape() is fresh each call");

    // The only `$OPEN` nodes are the three feature-entry nodes - the
    // one place a foreign grammar passes through.
    std::function<int(const vs::Jval&)> countopen = [&countopen](const vs::Jval& v) {
      int n = 0;
      if (v.islist()) {
        for (const auto& item : v.lval) n += countopen(item);
      } else if (v.ismap()) {
        for (const auto& kv : v.mval) {
          if ("`$OPEN`" == kv.first) n++;
          n += countopen(kv.second);
        }
      }
      return n;
    };
    check(3 == countopen(shape), "exactly three `$OPEN` nodes");

    // MERGE_SENSITIVE names the timing rule rather than leaving it to
    // be inferred: it is exactly ['active'], every key in it has a
    // block default, and every block default that is NOT a container is
    // in it.
    const auto& sensitive = vs::merge_sensitive();
    check(1 == sensitive.size() && "active" == sensitive[0],
          "MERGE_SENSITIVE is exactly [active]");
    vs::Jval bdefaults = vs::block_defaults();
    for (const auto& key : sensitive) {
      check(bdefaults.has(key), "merge-sensitive key " + key + " has a default");
    }
    for (const auto& kv : bdefaults.mval) {
      bool container = kv.second.ismap() || kv.second.islist();
      bool named = std::find(sensitive.begin(), sensitive.end(), kv.first) !=
                   sensitive.end();
      check(container || named,
            "non-container block default " + kv.first + " is merge-sensitive");
    }
  });

  // Pure data-in/data-out, and the input is NEVER TOUCHED: the
  // normalized form is an input to validation and to nothing else, so
  // resolve_profile must still see what was written.
  testcase("normalize-config-never-mutates-the-input", [] {
    vs::Jval raw = vs::parse_json(
        R"({ "station": 1, "profiles": { "default": { "sdk": { "solar": {} } } } })");
    std::string before = vs::canonical_serialize(raw);
    vs::Jval normalized = vs::normalize_config(raw);
    checkeq(vs::canonical_serialize(raw), before, "input unchanged");
    check(normalized.get("profiles").get("default").get("sdk").get("solar").has("active"),
          "the copy carries the defaults");

    // A non-map is returned untouched for validate to reject by path.
    checkeq(vs::canonical_serialize(vs::normalize_config(vs::Jval::num(7))), "7",
            "a non-map config passes through");
  });

  // Design 6.1's grammar at the edges the corpus does not spell out.
  testcase("instance-ref-grammar-edges", [] {
    check(vs::check_instance_name("@scope/pkg"), "a scoped name is a name");
    check(!vs::check_instance_name("9nope"), "a name cannot start with a digit");
    check(vs::check_instance_tag("1"), "a tag may start with a digit");
    check(!vs::check_instance_tag("a/b"), "a tag admits no slash");
    check(vs::check_instance_tag(""), "the empty tag is a tag");
    checkeq(vs::check_ref("stripe$"), "stripe", "a trailing $ canonicalizes away");
  });

  // `package` is IN THE GRAMMAR and not honoured here, so the validator
  // stays (it is pure and cheap) and a config shared with a loader port
  // fails the same way in both.
  testcase("check-package-rejects-anything-but-a-module-name", [] {
    checkeq(vs::check_package("x", "@acme/sdk"), "@acme/sdk", "a module name passes");
    for (const auto& bad : {"", "./rel", "/abs", "~/home", "http://x/y",
                            "a\\\\b", "pkg/../../escape", "pkg/./here"}) {
      checkeq(thrown_code([&bad] { vs::check_package("x", bad); }), "station_sdk_load",
              std::string("rejected: ") + bad);
    }
  });

  testcase("factory-provide-is-idempotent-and-conflicts-loudly", [] {
    vs::reset_factories();
    vs::Factory factory;
    factory.config = petconfig();
    factory.construct = petconstruct();

    auto entry = vs::provide("gnarly-pets", factory);
    checkeq(entry->descriptor.get("slug").str_or(""), "gnarly-pets",
            "the descriptor is normalized AT PROVIDE TIME");
    check(entry.get() == vs::provide("gnarly-pets", factory).get(),
          "the same pair twice is a no-op");
    check(vs::factory_for("gnarly-pets").get() == entry.get(), "factory_for finds it");
    check(1 == vs::provided().size() && "gnarly-pets" == vs::provided()[0],
          "provided() lists the slug");

    // A different config IS a different factory, even with the same
    // constructor: a process has one build of an SDK.
    vs::Factory changed;
    changed.construct = factory.construct;
    changed.config = vs::parse_json(R"({ "main": { "name": "Other", "slug": "other" } })");
    checkeq(thrown_code([&changed] { vs::provide("gnarly-pets", changed); }),
            "station_factory_conflict", "a different factory is refused");

    vs::reset_factories();
    check(vs::provided().empty(), "reset_factories clears the table");
  });

  // open() runs validate_config(normalize_config(config)) BEFORE
  // resolving the profile, so a malformed config fails open() with
  // every error at once.
  testcase("open-validates-the-config", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.config = vs::parse_json(
        R"({ "station": 1, "profiles": { "default": { "sdk": {
             "a": { "bass": 1 }, "b": { "tuba": 2 },
             "c": { "feature": { "cache": { "order": { "before": 7 } } } } } } } })");
    std::string message;
    try {
      vs::Station st(opts);
    } catch (const vs::StationError& err) {
      message = err.message();
      checkeq(err.code(), "station_config_invalid", "code");
    }
    check(LC_GLOBAL_LOCALE == uselocale(locale_t{}), "the thread keeps its locale");
    check(std::string::npos != message.find("sdk.a: bass") &&
              std::string::npos != message.find("sdk.b: tuba") &&
              std::string::npos != message.find("of nil, string, [child,string], but"),
          "every error at once: " + message);
  });

  // READ THE EXPLICIT OPTION FIRST. Inferring before reading it is a
  // real precedence bug that makes repo_scoped=false unsettable for any
  // caller passing a config in code, which is every test of the rule.
  testcase("repo-scoped-reads-the-explicit-option-first", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    vs::Station inferred(opts);
    check(inferred.repo_scoped(), "an in-code config is repo-scoped by construction");

    opts.has_repo_scoped = true;
    opts.repo_scoped = false;
    vs::Station explicitly(opts);
    check(!explicitly.repo_scoped(), "the explicit option wins");
  });

  // `package` stays IN THE GRAMMAR (the corpus validates configs
  // carrying it, and one config file serves a polyglot fleet) and is
  // not honoured here - said out loud, once per api, at open.
  testcase("package-is-not-honoured-and-says-so", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "api": { "gnarly-pets": { "package": "@acme/gnarly-pets-sdk" } },
      "sdk": { "gnarly-pets": {}, "gnarly-pets$eu": {} } } } })");
    vs::Station st(opts);
    int warned = 0;
    for (const auto& ev : st.events()) {
      if (std::string::npos !=
          ev.get("meta").get("warn").str_or("").find("`package` is not honoured")) {
        warned++;
        checkeq(ev.get("plugin").str_or(""), "gnarly-pets", "the event names the api");
      }
    }
    check(1 == warned, "one warning per api, at open, once");

    // And the error names only the remedies this port actually offers.
    vs::reset_factories();
    std::string message;
    try {
      st.sdk("gnarly-pets");
    } catch (const vs::StationError& err) {
      checkeq(err.code(), "station_no_factory", "code");
      message = err.message();
    }
    check(std::string::npos != message.find("vstation::provide") &&
              std::string::npos == message.find("api.gnarly-pets.package"),
          "the remedy is provide, not package: " + message);
  });

  testcase("declarative-sdk-create-and-instances", [] {
    vs::reset_factories();
    vs::Factory factory;
    factory.config = petconfig();
    factory.construct = petconstruct();
    vs::provide("gnarly-pets", factory);

    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": {
        "gnarly-pets": { "base": "http://a", "options": { "timeout": 5 } },
        "gnarly-pets$eu": { "base": "http://b", "secret": "gnarly_pets_eu.apikey" },
        "gnarly-pets$off": { "active": false, "secret": "gnarly_pets_off.apikey" } }
      } } })");
    vs::Station st(opts);

    auto first = st.sdk("gnarly-pets");
    check(first.get() == st.sdk("gnarly-pets").get(), "sdk() caches by name");
    vs::Jval built = *std::static_pointer_cast<vs::Jval>(first);
    checkeq(built.get("base").str_or(""), "http://a", "the block's base reaches options");
    checkeq(vs::canonical_serialize(built.get("timeout")), "5",
            "the block's options reach options");
    checkeq(entry_of(built.get("feature"), "station").get("instance").str_or(""),
            "gnarly-pets", "the instance name rides the feature options");
    check(entry_of(built.get("feature"), "station").get("active").bval,
          "station's own entry is composed last and always wins");

    // create() is UNCACHED and takes the lowest free integer tag, so an
    // auto-tagged client is an ORDINARY instance rather than a parallel
    // identity scheme.
    auto extra = st.create("gnarly-pets");
    check(extra.get() != first.get(), "create() is uncached");
    checkeq(st.autotag("gnarly-pets"), "gnarly-pets$1",
            "autotag is the lowest free integer tag");

    checkeq(thrown_code([&st] { st.sdk("gnarly-pets$off"); }),
            "station_instance_inactive", "an inactive instance is barred");
    checkeq(thrown_code([&st] { st.sdk("gnarly-pets$nope"); }), "station_no_instance",
            "an undeclared instance is refused by name");

    auto rows = st.instances();
    check(3 == rows.size(), "one row per DECLARED instance");
    checkeq(rows[0].name, "gnarly-pets", "sorted by name");
    checkeq(rows[1].name, "gnarly-pets$eu", "sorted by name");
    check(!rows[2].active, "gnarly-pets$off is declared and barred");
    check(!rows[1].live, "a declared instance is not live until built");
    vs::reset_factories();
  });

  testcase("declared-order-reaches-the-constructor-as-init-order", [] {
    vs::reset_factories();
    vs::Factory factory;
    factory.config = petconfig();
    factory.config.set("feature", vs::parse_json(R"({ "retry": {}, "cache": {}, "test": {} })"));
    factory.construct = petconstruct();
    vs::provide("gnarly-pets", factory);
    vs::StationOptions opts;
    opts.has_config = true;
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "gnarly-pets": { "feature": {
        "retry": { "retries": 2 }, "cache": { "order": { "before": "retry" } } } } }
      } } })");
    vs::Station st(opts);

    // cache outside retry, so retry initialises first; a map would have
    // been sorted by name by the generated constructor.
    vs::Jval built = *std::static_pointer_cast<vs::Jval>(st.sdk("gnarly-pets"));
    checkeq(feature_names(built.get("feature")), "station,retry,cache", "init order");

    vs::Jval tuned = *std::static_pointer_cast<vs::Jval>(st.create("gnarly-pets",
        vs::parse_json(R"({ "feature": { "retry": { "retries": 5 }, "test": {} } })")));
    checkeq(feature_names(tuned.get("feature")), "test,station,retry,cache",
            "the per-call test is the base");
    vs::Jval retry = entry_of(tuned.get("feature"), "retry");
    checkeq(vs::canonical_serialize(retry.get("retries")), "5", "a per-call key merges");
    check(retry.get("active").bval, "without dropping what it did not name");

    vs::Jval listed = *std::static_pointer_cast<vs::Jval>(st.create("gnarly-pets",
        vs::parse_json(R"({ "feature": [ { "name": "retry", "retries": 7 } ] })")));
    checkeq(vs::canonical_serialize(entry_of(listed.get("feature"), "retry").get("retries")),
            "7", "the list form is read by name");
    vs::reset_factories();
  });

  testcase("create-holds-the-calls-own-order-against-stations-pin", [] {
    vs::reset_factories();
    auto built = std::make_shared<int>(0);
    vs::Factory factory;
    factory.config = petconfig();
    factory.config.set("feature", vs::parse_json(R"({ "cache": {}, "retry": {} })"));
    factory.construct = [built](const vs::Jval& options) -> std::shared_ptr<void> {
      (*built)++;
      return std::make_shared<vs::Jval>(options);
    };
    vs::provide("gnarly-pets", factory);
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "gnarly-pets": {} } } } })");
    vs::Station st(opts);

    for (const char* feature : {R"({ "retry": { "order": { "after": "station" } } })",
                                R"([ { "name": "cache", "order": { "band": 150 } } ])"}) {
      checkeq(thrown_code([&st, feature] {
                st.create("gnarly-pets",
                          vs::parse_json(std::string(R"({ "feature": )") + feature + " }"));
              }),
              "station_feature_order", feature);
    }
    check(0 == *built, "nothing was constructed");

    vs::Jval kept = *std::static_pointer_cast<vs::Jval>(st.create("gnarly-pets",
        vs::parse_json(R"({ "feature": [ { "name": "retry", "active": true },
          { "name": "cache", "order": { "before": "station" } } ] })")));
    checkeq(feature_names(kept.get("feature")), "station,cache,retry",
            "a constraint that keeps the pin is honoured");
    vs::reset_factories();
  });

  testcase("create-checks-the-calls-own-features-before-constructing", [] {
    vs::reset_factories();
    auto built = std::make_shared<int>(0);
    vs::Factory factory;
    factory.config = petconfig();
    factory.config.set("feature", vs::parse_json(R"({
      "retry": { "options": { "max": 3, "wait": 100 }, "strict": true }, "test": {} })"));
    factory.construct = [built](const vs::Jval& options) -> std::shared_ptr<void> {
      (*built)++;
      return std::make_shared<vs::Jval>(options);
    };
    vs::provide("gnarly-pets", factory);
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "gnarly-pets$t": {} } } } })");
    vs::Station st(opts);

    checkeq(thrown_code([&st] {
              st.create("gnarly-pets$t",
                        vs::parse_json(R"({ "feature": { "ratelimt": { "active": true } } })"));
            }),
            "station_feature_unknown", "an unknown per-call feature is refused");
    checkeq(thrown_code([&st] {
              st.create("gnarly-pets$t",
                        vs::parse_json(R"({ "feature": [ { "name": "retry", "retires": 5 } ] })"));
            }),
            "station_feature_option", "an undeclared per-call option is refused");
    check(0 == *built, "nothing was constructed");

    // Station's own entry stays out of the check: this SDK declares no
    // station feature, and the call's entry still reaches the constructor.
    vs::Jval made = *std::static_pointer_cast<vs::Jval>(st.create("gnarly-pets$t",
        vs::parse_json(R"({ "feature": { "station": { "active": true }, "retry": { "max": 2 } } })")));
    check(1 == *built, "a call with declared features constructs");
    checkeq(vs::canonical_serialize(entry_of(made.get("feature"), "retry").get("max")), "2",
            "the call's option reaches the constructor");
    vs::reset_factories();
  });

  testcase("features-of-answers-an-auto-tagged-client-from-its-declaration", [] {
    vs::reset_factories();
    vs::Factory factory;
    factory.config = petconfig();
    factory.config.set("feature",
                       vs::parse_json(R"({ "retry": { "options": { "max": 3 } }, "test": {} })"));
    factory.construct = petconstruct();
    vs::provide("gnarly-pets", factory);
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "api": { "gnarly-pets": { "feature": { "retry": { "active": true, "max": 1 } } } },
      "sdk": { "gnarly-pets$eu": { "feature": { "retry": { "max": 4 } } } } } } })");
    vs::Station st(opts);

    vs::Jval made = *std::static_pointer_cast<vs::Jval>(st.create("gnarly-pets$eu"));
    checkeq(st.declared_ref("gnarly-pets$1"), "gnarly-pets$eu",
            "the assigned tag stands for its declaration");
    checkeq(vs::canonical_serialize(entry_of(made.get("feature"), "retry").get("max")), "4",
            "the client is built from its declared block");

    auto set = st.features_of("gnarly-pets$1");
    checkeq(vs::canonical_serialize(set.merged.get("retry").get("max")), "4",
            "the tag answers from the block it was built from");
    checkeq(set.from.get("retry").get("max").str_or(""), "default.sdk",
            "provenance names the declared block's level");
    checkeq(set.from.get("retry").get("active").str_or(""), "default.api",
            "and the level of the key beside it");
    vs::reset_factories();
  });

  // Provenance is the half that makes a fleet view usable rather than
  // merely correct - at 26 instances "why is retry off here" is the
  // question, and a merged map alone cannot answer it.
  testcase("features-of-provenance-order-and-policy-budget", [] {
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": {
      "default": {
        "feature": { "retry": { "max": 1, "wait": 100 } },
        "api": { "gnarly-pets": { "feature": { "retry": { "max": 2 } } } },
        "sdk": { "gnarly-pets$eu": {
          "feature": { "retry": { "max": 3 } },
          "policy": { "budget": { "rps": 5, "concurrency": 2 } } } } },
      "prod": { "feature": { "debug": { "level": 1 } } } } })");
    opts.profile = "prod";
    vs::Station st(opts);

    auto set = st.features_of("gnarly-pets$eu");
    checkeq(vs::canonical_serialize(set.merged.get("retry")),
            "{\"max\":3,\"wait\":100}", "three-level merge, per option key");
    checkeq(set.from.get("retry").get("max").str_or(""), "default.sdk",
            "provenance names the level that wrote it");
    checkeq(set.from.get("retry").get("wait").str_or(""), "default.feature",
            "and the level that wrote the key beside it");
    checkeq(set.from.get("debug").get("level").str_or(""), "prod.feature",
            "profile specificity outranks block specificity");

    // The budget composes INTO the merged map, so every consumer sees
    // it: build() orders it, check() validates it, the view reports it.
    checkeq(vs::canonical_serialize(set.merged.get("ratelimit")),
            "{\"active\":true,\"burst\":2,\"rate\":5}",
            "policy.budget composes into ratelimit");
    checkeq(set.from.get("ratelimit").get("rate").str_or(""), "policy.budget",
            "and says policy set it");

    // THE IMPLICIT STATION ENTRY IS FOR ORDERING ONLY: it is in the
    // reported order and never in `merged`.
    check(!set.merged.has("station"), "station is never in merged");
    check(!set.ordered.empty() && "station" == set.ordered.back(),
          "station is pinned innermost");

    // The fleet view narrows to the question asked.
    vs::Station::FeatureFilter only;
    only.feature = "ratelimit";
    auto rows = st.features(only);
    check(1 == rows.size(), "only the instance carrying it");
    checkeq(rows[0].instance, "gnarly-pets$eu", "the row names the instance");
    check(1 == rows[0].ordered.size() && "ratelimit" == rows[0].ordered[0],
          "the row is narrowed to the feature asked about");
  });

  // The schema arrives with the FACTORY, not with a live client, so a
  // feature typo is a CI failure rather than a setting that quietly did
  // nothing in production.
  testcase("check-catches-a-feature-typo-without-constructing", [] {
    vs::reset_factories();
    vs::Factory factory;
    factory.config = petconfig();
    factory.construct = petconstruct();
    vs::provide("gnarly-pets", factory);

    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "gnarly-pets": { "feature": { "nope": { "on": true } } },
               "gnarly-pets$ok": {} } } } })");
    vs::Station st(opts);

    auto result = st.check();
    check(1 == result.ok.size() && "gnarly-pets$ok" == result.ok[0],
          "the sound instance constructs");
    check(1 == result.failed.size(), "the typo'd one is reported, not thrown");
    checkeq(result.failed[0].name, "gnarly-pets", "named");
    checkeq(result.failed[0].code, "station_feature_unknown", "code");
    check(std::string::npos != result.failed[0].message.find("it declares [test]"),
          "the message names what the SDK does declare");

    // And the SAME check fires on the production path, because every
    // path to a constructor comes through build().
    checkeq(thrown_code([&st] { st.sdk("gnarly-pets"); }), "station_feature_unknown",
            "sdk() does not silently ignore it");
    vs::reset_factories();
  });

  testcase("feature-options-optspec-kinds-and-strict", [] {
    vs::Jval descriptor = vs::normalize_descriptor(vs::parse_json(R"({
      "main": { "name": "Joplin", "slug": "joplin" },
      "feature": {
        "test": { "options": { "active": false },
                  "optspec": { "entity": "`$MAP`", "net": "`$MAP`" },
                  "strict": false, "transport": "base" },
        "retry": { "options": { "retries": 2 }, "strict": true } } })"),
                                                   vs::Jval::map())
                                .descriptor;

    check(vs::check_features(vs::parse_json(R"({
      "test": { "active": true, "entity": { "note": {} }, "net": { "offline": true },
                "seed": 1 } })"),
                             descriptor)
              .empty(),
          "optspec keys are declared, and a feature that is not strict is open");

    auto kind = vs::check_features(vs::parse_json(R"({ "test": { "net": "offline" } })"),
                                   descriptor);
    check(1 == kind.size() &&
              std::string::npos != kind[0].message.find("expects map, but found string"),
          "an optspec key is checked against its type");

    auto shown = vs::check_features(
        vs::parse_json(R"({ "test": { "net": [{ "b": 1, "a": 2 }] } })"), descriptor);
    check(1 == shown.size() &&
              std::string::npos != shown[0].message.find(R"(found list: [{"b":1,"a":2}])"),
          "the value is shown as written, its names in their own order");

    auto typo = vs::check_features(vs::parse_json(R"({ "retry": { "retires": 5 } })"),
                                   descriptor);
    check(1 == typo.size() && "retires" == typo[0].key,
          "a strict feature refuses an undeclared key");
  });

  // THE REGISTRY IS THE AUTHORITY: a name nobody declared or registered
  // is a MISS, not a lookup - a wider fallback would let a typo derive a
  // secret name, call the provider, and report a nonexistent instance
  // warmed off a shared api-level credential.
  testcase("warm-is-registry-or-declaration-and-nothing-else", [] {
    setenv("GNARLY_PETS_APIKEY", "sk-warm", 1);
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "gnarly-pets": {},
               "gnarly-pets$off": { "active": false,
                                    "secret": "gnarly_pets_off.apikey" } } } } })");
    vs::Station st(opts);

    auto all = st.warm();
    check(1 == all.warmed.size() && "gnarly-pets" == all.warmed[0],
          "with no names, the ACTIVE declared instances only");
    check(all.missed.empty(), "and nothing missed");

    auto named = st.warm({"gnarly-pets", "gnarly-pets$off", "gnarly-pets$prodd"});
    check(1 == named.warmed.size(), "an explicit name includes the inactive one");
    check(2 == named.missed.size() && "gnarly-pets$off" == named.missed[0] &&
              "gnarly-pets$prodd" == named.missed[1],
          "an undeclared name is a miss, never a lookup");
    unsetenv("GNARLY_PETS_APIKEY");
  });

  // A hoisted credential answers for its own instance alone, so the
  // instance sharing its secret name warms only off the store.
  testcase("warm-answers-a-hoisted-credential-for-its-own-instance-alone", [] {
    auto warm = [](const std::vector<std::string>& names) {
      vs::StationOptions opts;
      opts.has_config = true;
      opts.proxy = "off";
      opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
        "api": { "solar": { "secret": "shared.key" } },
        "sdk": { "solar$a": {}, "solar$b": {} } } } })");
      vs::Station st(opts);
      st._hoist("solar$a", "sk-resident-a");
      return st.warm(names);
    };
    unsetenv("SHARED_KEY");
    for (const auto& names : std::vector<std::vector<std::string>>{{"solar$a", "solar$b"},
                                                                   {"solar$b", "solar$a"}}) {
      auto out = warm(names);
      check(1 == out.warmed.size() && "solar$a" == out.warmed[0] && 1 == out.missed.size() &&
                "solar$b" == out.missed[0],
            "the hoisted instance warms alone, in either order");
    }
    setenv("SHARED_KEY", "sk-shared", 1);
    auto both = warm({"solar$a", "solar$b"});
    check(2 == both.warmed.size() && both.missed.empty(), "the store warms the other");
    unsetenv("SHARED_KEY");
  });

  testcase("resolve-proxy-runs-no-chain-in-process", [] {
    setenv("GNARLY_PETS_APIKEY", "sk-env", 1);
    setenv("GNARLY_PETS_SPARE_APIKEY", "sk-env", 1);
    vs::StationOptions opts;
    opts.has_config = true;
    opts.proxy = "off";
    opts.config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "sdk": { "gnarly-pets": { "resolve": "proxy" },
               "gnarly-pets$spare": { "resolve": "proxy" } } } } })");
    vs::Station st(opts);
    int client = 0;
    auto reg = st._register(&client, petconfig(), vs::Jval::map(), vs::Jval::absent());
    checkeq(reg.rung, "R2", "rung");

    auto out = st.warm({"gnarly-pets", "gnarly-pets$spare"});
    check(out.warmed.empty() && 2 == out.missed.size(), "warm reads no secret at R2");

    auto plan = st._inject("gnarly-pets", true, "https://api.example.com/x", vs::Jval::map(),
                           vs::Jval::absent());
    check(plan && "Bearer [station:gnarly-pets]" == plan->headers.get("authorization").sval &&
              !plan->placed,
          "the placeholder is filled and nothing is injected at R2");
    bool hosts = false;
    auto refusal = st._solo_refusal("gnarly-pets", true, "https://api.example.com/x",
                                    std::nullopt, "GET", hosts);
    check(refusal && "station_no_proxy" == refusal->code() &&
              std::string::npos != std::string(refusal->what()).find("(resolve: proxy)"),
          "a live request is refused");
    check(!st._solo_refusal("gnarly-pets", false, "https://api.example.com/x", std::nullopt,
                            "GET", hosts),
          "a test-mode request goes");
    unsetenv("GNARLY_PETS_APIKEY");
    unsetenv("GNARLY_PETS_SPARE_APIKEY");
  });

  // W8.4: the ref grammar, the feature order and the option ladder are
  // voxgig/plugin's. These hold station's side of each call.

  testcase("plugin: a name outside the ref grammar orders like any other", [] {
    checkeq(order_of(vs::parse_json(R"({
      "two words": { "order": { "after": "Cache!" } },
      "Cache!": {},
      "retry": { "order": { "before": "two words" } } })")),
            "Cache!,retry,two words", "names that are no ref");

    // A constraint names a feature, and plugin would match a ref's name
    // part too.
    checkeq(order_of(vs::parse_json(R"({
      "cache$eu": {}, "log": { "order": { "before": "cache" } }, "cache": {} })")),
            "cache$eu,log,cache", "a constraint keeps to the feature it names");

    // `f1` is no feature here, and is the ref the second one goes under.
    checkeq(order_of(vs::parse_json(R"({
      "first": { "order": { "after": "f1" } }, "second": {},
      "f1": { "active": false } })")),
            "first,second", "a constraint that names no feature names no place");

    // Declared `z!` first, and named in station's order all the same.
    auto cycle = [] {
      vs::resolve_order(vs::parse_json(R"({
        "z!": { "order": { "after": "x y" } }, "x y": { "order": { "after": "z!" } },
        "free": {} })"));
    };
    checkeq(thrown_code(cycle), "station_feature_order", "a cycle is station's error");
    checkeq(thrown_message(cycle),
            "feature ordering constraints form a cycle among [x y, z!]",
            "a cycle in station's terms");
  });

  testcase("plugin: a band orders by its value and keeps it", [] {
    vs::Jval merged = vs::Jval::map();
    merged.set("far", banded(1e12));
    merged.set("test", vs::Jval::map());
    merged.set("station", vs::Jval::map());
    merged.set("whole", banded(7));
    merged.set("retry", banded(0.5));
    merged.set("late", banded(0.1 + 0.2));
    merged.set("soon", banded(0.3));
    merged.set("cache", banded(-3));
    merged.set("log", vs::Jval::map());
    merged.set("flat", banded(0.0));
    merged.set("minus", banded(-0.0));
    merged.set("trace", vs::Jval::map());

    std::string rows;
    for (const auto& row : vs::resolve_order(merged)) {
      rows += (rows.empty() ? "" : " ") + row.name + ":" + bandtext(row.band);
    }
    checkeq(rows,
            "cache:-3 log:0 flat:0 minus:-0 trace:0 soon:0.3 late:0.30000000000000004 "
            "retry:0.5 whole:7 station:100 test:200 far:1000000000000",
            "bands that are no integer, and two zeros that are one band");
  });

  testcase("plugin: a feature freed late takes its declared place", [] {
    // `first` waits for `early`, then goes ahead of `second`, declared
    // after it.
    checkeq(order_of(vs::parse_json(R"({
      "first": { "order": { "after": "early" } }, "second": {},
      "early": { "order": { "band": -1 } } })")),
            "early,first,second", "by its place, not by when it came free");

    // Past nine features a position is two digits long.
    vs::Jval twelve = vs::Jval::map();
    for (int i = 0; i < 12; i++) {
      twelve.set("n" + std::to_string(i), vs::Jval::map());
    }
    checkeq(order_of(twelve), keyorder(twelve), "the eleventh stays behind the third");
  });

  testcase("plugin: a block's values come back as they were given", [] {
    vs::Jval given = vs::parse_json(R"({
      "zeta": 1e300,
      "alpha": [ { "half": 1.5, "none": null }, [], "x" ],
      "nested": { "m": { "z": true, "a": false }, "third": 0.30000000000000004 },
      "none": null,
      "text": "" })");
    given.set("minus", vs::Jval::num(-0.0));
    given.set("unset", vs::Jval::absent());

    vs::Jval pad = vs::Jval::map();
    pad.set("options", given);
    vs::Jval sdk = vs::Jval::map();
    sdk.set("pad", pad);
    vs::Jval live = vs::Jval::map();
    live.set("sdk", sdk);
    vs::Jval config = vs::parse_json(R"({ "station": 1, "profiles": { "default": {
      "api": { "pad": { "base": "http://base", "options": { "kept": "base", "zeta": 1 } } }
    } } })");
    vs::Jval profiles = config.get("profiles");
    profiles.set("live", live);
    config.set("profiles", profiles);

    vs::ResolvedProfile profile = vs::resolve_profile(config, "live");
    vs::Jval block = profile.sdk.get("pad");
    vs::Jval options = block.get("options");

    // The overlay's options take the place of the base's, whole.
    checkeq(keyorder(options), "zeta,alpha,nested,none,text,minus,unset",
            "the keys, in the order given");
    checkeq(keyorder(options.get("nested").get("m")), "z,a", "a nested map's too");
    checkeq(vs::canonical_serialize(options), vs::canonical_serialize(given),
            "every value, lists and nulls and all");
    check(options.get("minus").isnum() && std::signbit(options.get("minus").nval),
          "a zero keeps its sign");
    check(options.has("unset") && options.get("unset").isabsent(),
          "a key set to nothing stays so");
    checkeq(block.get("base").str_or(""), "http://base", "the api's base is under it");

    // The api level is a report of its own, and holds no instance's block.
    checkeq(vs::canonical_serialize(profile.api.get("pad")),
            R"({"base":"http://base","options":{"kept":"base","zeta":1}})",
            "the api report");
  });

  testcase("plugin: a profile resolved without validation refuses a key no ref can be", [] {
    const std::vector<std::pair<std::string, std::string>> cases = {
        {"sdk", "bad key"}, {"api", "a b"}};
    for (const auto& one : cases) {
      vs::Jval keyed = vs::Jval::map();
      keyed.set(one.second, vs::Jval::map());
      vs::Jval deflt = vs::Jval::map();
      deflt.set(one.first, keyed);
      vs::Jval profiles = vs::Jval::map();
      profiles.set("default", deflt);
      vs::Jval config = vs::Jval::map();
      config.set("station", vs::Jval::num(1));
      config.set("profiles", profiles);

      auto resolve = [&config] { vs::resolve_profile(config, "default"); };
      checkeq(thrown_code(resolve), "station_instance_api", "refused as station");
      const std::string want = "profile \"default\" " + one.first + " \"" + one.second + "\"";
      const std::string got = thrown_message(resolve);
      check(0 == got.compare(0, want.size(), want), "in station's words: " + got);
    }

    // Both faults, in one refusal.
    auto both = [] {
      vs::resolve_profile(vs::parse_json(R"({ "station": 1, "profiles": {
        "default": { "sdk": { "bad key": {} } }, "live": { "api": { "a b": {} } } } })"),
                          "default");
    };
    const std::string faults = thrown_message(both);
    check(has(faults, "sdk \"bad key\"") && has(faults, "; profile \"live\" api \"a b\""),
          "every fault is named: " + faults);
  });

  testcase("plugin: every map-valued block key replaces, and only those", [] {
    // Plugin merges a map deeply unless the shape says otherwise, so a
    // map-valued key missing here would widen an overlay silently.
    std::vector<std::string> replaces = vs::block_replaces();
    std::sort(replaces.begin(), replaces.end());
    for (const std::string level : {"api", "sdk"}) {
      check(!mapkeys(level).empty(), "the shape has a block under " + level);
      checkeq(joined(replaces), joined(mapkeys(level)),
              "the keys that replace, against the " + level + " block's");
    }

    for (const std::string& key : mapkeys("sdk")) {
      vs::Jval config = vs::parse_json(R"({ "station": 1, "profiles": {
        "default": { "api": { "pad": { ")" + key + R"(": { "a": 1, "b": { "c": 2 } } } },
                     "sdk": { "pad": {} } },
        "live": { "api": { "pad": { ")" + key + R"(": { "b": { "d": 3 } } } } } } })");
      vs::ResolvedProfile profile = vs::resolve_profile(config, "live");
      checkeq(vs::canonical_serialize(profile.sdk.get("pad").get(key)),
              R"({"b":{"d":3}})", key + " of the instance");
      checkeq(vs::canonical_serialize(profile.api.get("pad").get(key)),
              R"({"b":{"d":3}})", key + " of the api report");
    }
  });

  testcase("plugin: a block that is no map is skipped", [] {
    vs::ResolvedProfile profile = vs::resolve_profile(vs::parse_json(R"({
      "station": 1, "profiles": {
        "default": { "api": { "pad": 5, "pod": { "base": "http://pod" } },
                     "sdk": { "pad": "text", "pod": [1] } },
        "live": { "api": { "pod": true }, "sdk": { "pod": null } } } })"),
                                                      "live");
    checkeq(vs::canonical_serialize(profile.api),
            R"({"pad":{},"pod":{"base":"http://pod"}})", "the api report");
    checkeq(vs::canonical_serialize(profile.sdk),
            R"({"pad":{"active":true,"feature":{}},)"
            R"("pod":{"active":true,"base":"http://pod","feature":{}}})",
            "the instances");
  });

  testcase("plugin: the selected profile overlays the base, and no other does", [] {
    vs::Jval config = vs::parse_json(R"({ "station": 1, "profiles": {
      "default": { "api": { "pad": { "base": "http://api", "secret": "pad.base" } },
                   "sdk": { "pad$eu": { "base": "http://eu" } } },
      "live": { "api": { "pad": { "base": "http://live" } },
                "sdk": { "pad$eu": { "secret": "pad.live" } } },
      "other": { "api": { "pad": { "base": "http://other" } },
                 "sdk": { "pad$eu": { "base": "http://other-eu" } } } } })");

    // base.api + base.sdk + overlay.api + overlay.sdk, lowest first: the
    // overlay's api block outranks the base's sdk block.
    vs::ResolvedProfile live = vs::resolve_profile(config, "live");
    checkeq(vs::canonical_serialize(live.sdk.get("pad$eu")),
            R"({"active":true,"base":"http://live","feature":{},"secret":"pad.live"})",
            "the instance under `live`");
    checkeq(vs::canonical_serialize(live.api.get("pad")),
            R"({"base":"http://live","secret":"pad.base"})", "the api report under `live`");

    vs::ResolvedProfile deflt = vs::resolve_profile(config, "default");
    checkeq(vs::canonical_serialize(deflt.sdk.get("pad$eu")),
            R"({"active":true,"base":"http://eu","feature":{},"secret":"pad.base"})",
            "the instance under the base alone");

    // A profile named `default` in an overlay's place is the base, once.
    checkeq(vs::canonical_serialize(deflt.api.get("pad")),
            R"({"base":"http://api","secret":"pad.base"})", "the api report under the base");
  });

  testcase("plugin: a name reaches the grammar as its bytes, whole", [] {
    check(!vs::check_instance_name(std::string("a\0b", 3)), "a NUL ends no name early");
    check(!vs::check_instance_tag(std::string("1\0", 2)), "nor a tag");
    check(vs::check_instance_name(std::string(1024, 'a')), "1024 bytes is a name");
    check(!vs::check_instance_name(std::string(1025, 'a')), "1025 is not");
    check(vs::check_instance_tag(std::string(1024, '0')), "1024 bytes is a tag");
    check(!vs::check_instance_tag(std::string(1025, '0')), "1025 is not");
    check(!vs::check_instance_name("caf\xc3\xa9") && !vs::check_instance_name("caf\xe9"),
          "a letter is an ASCII letter");
    check(!vs::check_instance_tag("\xe9"), "in a tag too");
  });

  std::cout << "\n" << PASSCOUNT << " passed, " << FAILCOUNT << " failed\n";
  return 0 == FAILCOUNT ? 0 : 1;
}
