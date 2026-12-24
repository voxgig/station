// RUN: make test          (or: ./build/conform [sectionname])
//
// The station conformance suite: the pure-contract half of the design's
// (station.md 13) corpus, from spec/station.json, through voxgig/omni -
// the same file every port runs. Sections that need live SDK machinery
// (event correlation) live in generated-SDK runs; the corpus carries what
// a port can prove with no SDK present, driving the core as the SDK half
// of the header does.
//
// EVERY SECTION RUNS, OR IS PINNED IN `PENDING` WITH A REASON. The
// tests are REGISTERED FROM THE `DRIVERS` TABLE below rather than written
// out by hand, so a section named there cannot silently fail to run;
// `sections-covered` closes the other direction by reading
// spec/station.json AS RAW JSON - not through the runner, which resolves
// a named section and would hide one it never resolved - and asserting
// that the sections it carries are exactly DRIVERS plus PENDING. A
// section added to the corpus and not picked up here fails loudly
// instead of never running; a section renamed or deleted while this port
// still lists it fails too.
//
// C++ has no dynamic test registry, so the table is a static array
// iterated by main() - the same two properties the dynamic ports get
// from generating their tests.
//
// No third-party test framework: a failing omni check throws OmniError,
// printed here and reflected in the exit code (omni's own C++ harness
// pattern). omni is a sibling checkout, not a published package: point
// the Makefile's OMNI at it (or keep the default sibling path).

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <locale>
#include <optional>
#include <sstream>
#include <string>
#include <vector>

#include "omni.hpp"

#include "../src/voxgig_station.hpp"

namespace {

std::string ONLY;
int PASSCOUNT = 0;
int FAILCOUNT = 0;

namespace vs = vstation;

// The station spec, wherever this port is running from (cpp/ or the
// repo root).
std::string specfile() {
  std::filesystem::path dir = std::filesystem::current_path();
  for (int step = 0; step < 8; step++) {
    std::filesystem::path cand = dir / "spec" / "station.json";
    if (std::filesystem::exists(cand)) {
      return cand.string();
    }
    if (!dir.has_parent_path() || dir == dir.parent_path()) {
      break;
    }
    dir = dir.parent_path();
  }
  throw omni::OmniError("station: spec/station.json not found");
}

// ---------------------------------------------------------------------
// Bridges between omni's value model and the library's Jval. Spec nulls
// arrive as omni's NULLMARK sentinel (default runset flags); restore
// them so a subject sees what the spec means - kept as real nulls for
// `canonical` and an SDK's config, dropped (absent) for other
// config-shaped inputs, exactly as the ts/lua conform tests denull.
// ---------------------------------------------------------------------

vs::Jval to_station(const omni::Json& val, bool keepnull) {
  if (val.isnone() || (val.isstr() && omni::NULLMARK == val.strval)) {
    return keepnull ? vs::Jval::null() : vs::Jval::absent();
  }
  if (val.isbool()) {
    return vs::Jval::boolean(val.boolval);
  }
  if (val.isnum()) {
    return vs::Jval::num(val.numval);
  }
  if (val.isstr()) {
    return vs::Jval::str(val.strval);
  }
  if (val.islist()) {
    vs::Jval out = vs::Jval::list();
    for (const auto& entry : val.listval) {
      vs::Jval conv = to_station(entry, keepnull);
      out.push(conv.isabsent() ? vs::Jval::null() : conv);
    }
    return out;
  }
  if (val.ismap()) {
    vs::Jval out = vs::Jval::map();
    for (const auto& entry : val.mapval) {
      vs::Jval conv = to_station(entry.second, keepnull);
      if (!conv.isabsent()) {
        out.set(entry.first, conv);
      }
    }
    return out;
  }
  return vs::Jval::absent();
}

omni::Json to_omni(const vs::Jval& val) {
  switch (val.type) {
    case vs::Jval::Type::Absent:
      return omni::Json::absent();
    case vs::Jval::Type::Null:
      return omni::Json::null();
    case vs::Jval::Type::Bool:
      return omni::Json::boolean(val.bval);
    case vs::Jval::Type::Num:
      return omni::Json::num(val.nval);
    case vs::Jval::Type::Str:
      return omni::Json::str(val.sval);
    case vs::Jval::Type::List: {
      omni::Json out = omni::Json::list();
      for (const auto& entry : val.lval) {
        out.push(to_omni(entry));
      }
      return out;
    }
    case vs::Jval::Type::Map: {
      omni::Json out = omni::Json::map();
      for (const auto& entry : val.mval) {
        omni::Json conv = to_omni(entry.second);
        if (!conv.isabsent()) {
          out.set(entry.first, conv);
        }
      }
      return out;
    }
  }
  return omni::Json::absent();
}

// The entries the running section has handed its subject.
size_t RAN = 0;

void testcase(const std::string& name, const std::function<void()>& body) {
  if (!ONLY.empty() && name != ONLY) {
    return;
  }
  RAN = 0;
  try {
    body();
    PASSCOUNT++;
    std::cout << "ok   - " << name;
    if (0 < RAN) {
      std::cout << ": " << RAN << " cases";
    }
    std::cout << "\n";
  } catch (const std::exception& err) {
    FAILCOUNT++;
    std::cout << "FAIL - " << name << "\n" << err.what() << "\n";
  }
}

// ---------------------------------------------------------------------
// Subjects
// ---------------------------------------------------------------------

const omni::Subject SECRETNAME = [](const std::vector<omni::Json>& args) {
  std::string slug = args[0].get("slug").strval;
  omni::Json index = args[0].get("index");
  std::string secretname =
      vs::secretname_of(slug, index.isnum() ? static_cast<size_t>(index.numval) : 0,
                        to_station(args[0].get("secret"), false),
                        to_station(args[0].get("option"), false));
  omni::Json out = omni::Json::map();
  out.set("envtoken", omni::Json::str(vs::envtoken(slug)));
  out.set("secretname", omni::Json::str(secretname));
  out.set("envkey", omni::Json::str(vs::envkey(secretname)));
  return out;
};

const omni::Subject PLACEHOLDER = [](const std::vector<omni::Json>& args) {
  return omni::Json::str(vs::placeholder_for(args[0].strval));
};

const omni::Subject SUBSTITUTE = [](const std::vector<omni::Json>& args) {
  vs::Substituted sent = vs::substitute(
      args[0].get("url").strval, to_station(args[0].get("headers"), false),
      args[0].get("placeholder").strval, args[0].get("value").strval);
  omni::Json out = omni::Json::map();
  out.set("url", omni::Json::str(sent.url));
  out.set("headers", to_omni(sent.headers));
  return out;
};

const omni::Subject DESCRIPTOR = [](const std::vector<omni::Json>& args) {
  vs::Jval config = to_station(args[0].get("config"), true);
  vs::Jval feature = to_station(args[0].get("feature"), false);
  return to_omni(vs::normalize_descriptor(config, feature).descriptor);
};

const omni::Subject DESCRIPTORWARNINGS = [](const std::vector<omni::Json>& args) {
  vs::Jval config = to_station(args[0].get("config"), true);
  vs::Jval feature = to_station(args[0].get("feature"), false);
  return omni::Json::num(static_cast<double>(
      vs::normalize_descriptor(config, feature).warnings.size()));
};

const omni::Subject CANONICAL = [](const std::vector<omni::Json>& args) {
  // NULLMARK sentinels come back as real nulls: the serializer must see
  // what the spec means.
  return omni::Json::str(vs::canonical_serialize(to_station(args[0], true)));
};

// The 3.3 merge, and the whole of this port's profile contract. A `ref`
// asks for the options that named instance is constructed with.
const omni::Subject INSTANCE = [](const std::vector<omni::Json>& args) {
  vs::Jval config = to_station(args[0].get("config"), true);
  std::string profile = args[0].get("profile").strval;
  vs::ResolvedProfile resolved = vs::resolve_profile(config, profile);
  if (args[0].has("ref")) {
    vs::Jval opts = to_station(args[0].get("opts"), false);
    return to_omni(
        vs::instance_options(vs::block_of(resolved, args[0].get("ref").strval), opts));
  }
  omni::Json out = omni::Json::map();
  out.set("name", omni::Json::str(resolved.name));
  out.set("api", to_omni(resolved.api));
  out.set("sdk", to_omni(resolved.sdk));
  out.set("providers", to_omni(resolved.providers));
  return out;
};

const omni::Subject ERRORS = [](const std::vector<omni::Json>& args) {
  return omni::Json::boolean(vs::known_code(args[0].strval));
};

// One instance, solo, driven as the generated SDK's bridge drives it: one
// request through its transport, or one operation through its hooks. The
// events of that kind, less clock and corr.
const omni::Subject EVENT = [](const std::vector<omni::Json>& args) {
  const omni::Json& vin = args[0];
  std::string plugin = vin.get("plugin").strval;
  std::string kind = vin.has("http") ? "http" : "op";
  vs::StationOptions opts;
  opts.has_config = true;
  opts.proxy = "off";
  vs::Station st(opts);

  if ("http" == kind) {
    omni::Json http = vin.get("http");
    st.emit_http(plugin, "", http.get("url").strval, http.get("method").strval, 200,
                 vs::now_ms(), 0);
  } else {
    omni::Json op = vin.get("op");
    std::string corr;
    for (const auto& stage : op.get("stages").listval) {
      size_t colon = stage.strval.find(':');
      std::string hook = stage.strval.substr(0, colon);
      if ("PrePoint" == hook) {
        corr = st.open_op();
      } else if ("PreDone" == hook || "PreUnexpected" == hook) {
        std::string outcome = "PreUnexpected" == hook ? "unexpected"
                              : std::string::npos == colon ? ""
                                                           : stage.strval.substr(colon + 1);
        st.op_event(plugin, corr, op.get("entity").strval, op.get("name").strval, outcome, 0);
      }
    }
  }

  std::vector<std::string> keys = "http" == kind
                                      ? std::vector<std::string>{"method", "host", "path", "status"}
                                      : std::vector<std::string>{"entity", "op", "outcome"};
  omni::Json shown = omni::Json::list();
  for (const auto& ev : st.events()) {
    if (kind != ev.get("kind").str_or("")) {
      continue;
    }
    omni::Json row = omni::Json::map();
    omni::Json part = omni::Json::map();
    row.set("kind", omni::Json::str(kind));
    row.set("plugin", to_omni(ev.get("plugin")));
    row.set("api", to_omni(ev.get("api")));
    for (const auto& key : keys) {
      part.set(key, to_omni(ev.get(kind).get(key)));
    }
    row.set(kind, part);
    shown.push(row);
  }
  return shown;
};

// The config a fake SDK of `plugin` embeds, over `given`.
vs::Jval sdkconfig(const std::string& plugin, const vs::Jval& given) {
  vs::Jval config = given.ismap() ? given : vs::Jval::map();
  vs::Jval main = vs::Jval::map();
  main.set("name", vs::Jval::str(plugin));
  main.set("slug", vs::Jval::str(plugin));
  main.set("version", vs::Jval::str("1.0.0"));
  config.set("main", main);
  config.set("entity", vs::Jval::map());
  return config;
}

vs::Jval bearerconfig(const std::string& plugin, bool auth) {
  vs::Jval options = vs::Jval::map();
  options.set("server", vs::Jval::map());
  if (auth) {
    vs::Jval prefix = vs::Jval::map();
    prefix.set("prefix", vs::Jval::str("Bearer"));
    options.set("auth", prefix);
  }
  vs::Jval config = vs::Jval::map();
  config.set("options", options);
  return sdkconfig(plugin, config);
}

// Design 5.1 and 5.3 at the core calls the generated SDK's bridge makes:
// the held values hoisted by position before binding, the SDK's options
// read by _register, _inject at send. The fetchdef and the options go in
// as const arguments, so what the SDK keeps is the input itself.
const omni::Subject INJECT = [](const std::vector<omni::Json>& args) {
  const omni::Json& vin = args[0];
  std::string plugin = vin.get("plugin").strval;
  std::string url = vin.get("url").strval;
  omni::Json fetchdef = vin.get("fetchdef");
  vs::Jval headers = to_station(fetchdef.get("headers"), false);
  vs::Jval defurl = to_station(fetchdef.get("url"), false);
  vs::Jval options = to_station(vin.get("options"), true);

  vs::StationOptions opts;
  opts.has_config = true;
  opts.proxy = "off";
  vs::Station st(opts);
  const auto& held = vin.get("held").listval;
  for (size_t i = 0; i < held.size(); i++) {
    st._hoist(plugin, held[i].strval, i);
  }
  int client = 0;
  std::string name =
      st._register(&client, sdkconfig(plugin, to_station(vin.get("config"), false)), options,
                   vs::Jval::map())
          .name;
  std::optional<vs::Injected> plan =
      st._inject(name, "live" == vin.get("mode").strval, url, headers, defurl);

  omni::Json sent = omni::Json::map();
  sent.set("url", omni::Json::str(plan ? plan->url : url));
  sent.set("defurl", to_omni(plan && plan->defurl.isstr() ? plan->defurl : defurl));
  sent.set("headers", to_omni(plan ? plan->headers : headers));
  omni::Json kept = omni::Json::map();
  kept.set("headers", to_omni(headers));
  kept.set("options", to_omni(options));
  kept.set("url", to_omni(defurl));
  omni::Json out = omni::Json::map();
  out.set("sent", sent);
  out.set("kept", kept);
  return out;
};

// Design 3.6: what construction hands an SDK's constructor.
const omni::Subject CONSTRUCT = [](const std::vector<omni::Json>& args) {
  vs::Jval spec = to_station(args[0], true);
  return to_omni(vs::construct(spec, vs::placeholder_for(spec.get("plugin").str_or(""))));
};

// Design 5.3's placement where the SDK placed none.
const omni::Subject FILL = [](const std::vector<omni::Json>& args) {
  const omni::Json& vin = args[0];
  std::optional<std::string> defurl;
  if (vin.get("defurl").isstr()) {
    defurl = vin.get("defurl").strval;
  }
  vs::Filled filled = vs::fill(to_station(vin.get("place"), true), vin.get("placeholder").strval,
                               vin.get("url").strval, defurl,
                               to_station(vin.get("headers"), true));
  omni::Json out = omni::Json::map();
  out.set("url", omni::Json::str(filled.url));
  if (filled.defurl) {
    out.set("defurl", omni::Json::str(*filled.defurl));
  }
  out.set("headers", to_omni(filled.headers));
  return out;
};

// Design 16's check: "ok", or the code that refuses.
const omni::Subject ALLOW = [](const std::vector<omni::Json>& args) {
  const omni::Json& vin = args[0];
  std::optional<vs::OpRef> op;
  if (vin.get("op").ismap()) {
    op = vs::OpRef{vin.get("op").get("entity").isstr() ? vin.get("op").get("entity").strval : "",
                   vin.get("op").get("name").isstr() ? vin.get("op").get("name").strval : "",
                   vin.get("op").get("action").isstr() ? vin.get("op").get("action").strval : ""};
  }
  std::optional<std::string> method;
  if (vin.get("method").isstr()) {
    method = vin.get("method").strval;
  }
  return omni::Json::str(vs::allow_check(to_station(vin.get("allow"), true), op, method));
};

// A fake SDK whose features init in the order given, each wrapping the
// transport the one before it left, then each request as one operation,
// emitting as the generated SDK's bridge does: what reached the wire, and
// the http and op events station saw.
const omni::Subject ORDER = [](const std::vector<omni::Json>& args) {
  const omni::Json& vin = args[0];
  std::string plugin = vin.get("plugin").strval;
  std::vector<std::string> names;
  for (const auto& feature : vin.get("features").listval) {
    names.push_back(feature.strval);
  }
  vs::check_wrap_order(names);

  vs::StationOptions opts;
  opts.has_config = true;
  opts.proxy = "off";
  vs::Station st(opts);
  const std::string url = "https://api.example.com/v1/notes";
  std::vector<omni::Json> statuses = vin.get("statuses").listval;
  std::vector<std::optional<int>> memo(names.size());
  size_t sent = 0;
  std::string corr;

  std::function<int(long)> fetch = [&](long at) -> int {
    if (0 > at) {
      int status = sent < statuses.size() && statuses[sent].isnum()
                       ? static_cast<int>(statuses[sent].numval)
                       : 200;
      sent++;
      return status;
    }
    const std::string& name = names[at];
    if ("test" == name) {
      return 200;
    }
    if ("station" == name) {
      long long started = vs::now_ms();
      int status = fetch(at - 1);
      st.emit_http(plugin, corr, url, "GET", status, started, 0);
      return status;
    }
    if ("retry" == name) {
      int status = fetch(at - 1);
      for (int k = 0; k < 2 && 503 == status; k++) {
        status = fetch(at - 1);
      }
      return status;
    }
    if ("cache" == name) {
      if (!memo[at]) {
        memo[at] = fetch(at - 1);
      }
      return *memo[at];
    }
    return fetch(at - 1);
  };

  long requests = static_cast<long>(vin.get("requests").numval);
  for (long r = 0; r < requests; r++) {
    corr = st.open_op();
    int status = fetch(static_cast<long>(names.size()) - 1);
    st.op_event(plugin, corr, "note", "list", status < 400 ? "ok" : "err", 0);
  }

  omni::Json shown = omni::Json::list();
  for (const auto& ev : st.events()) {
    std::string kind = ev.get("kind").str_or("");
    if ("http" != kind && "op" != kind) {
      continue;
    }
    std::string key = "http" == kind ? "status" : "outcome";
    omni::Json row = omni::Json::map();
    row.set("kind", omni::Json::str(kind));
    row.set(key, to_omni(ev.get(kind).get(key)));
    shown.push(row);
  }
  omni::Json out = omni::Json::map();
  out.set("sent", omni::Json::num(static_cast<double>(sent)));
  out.set("events", shown);
  return out;
};

// Held values over a text, or one request through a fake SDK's transport
// with its credential resident or kept in its own options, its failure,
// which quotes a header where one is named, handled as the generated SDK's
// half handles one: the failure as the SDK sees it, and the http and error
// events station recorded.
const omni::Subject SCRUB = [](const std::vector<omni::Json>& args) {
  const omni::Json& vin = args[0];
  vs::StationOptions opts;
  opts.has_config = true;
  opts.proxy = "off";
  vs::Station st(opts);
  if (vin.has("text")) {
    const auto& held = vin.get("held").listval;
    for (size_t i = 0; i < held.size(); i++) {
      st._hoist("held" + std::to_string(i), held[i].strval);
    }
    return omni::Json::str(st.redact(vin.get("text").strval));
  }

  std::string plugin = vin.get("plugin").strval;
  vs::Jval config = bearerconfig(plugin, true);
  vs::Jval options = vs::Jval::map();
  if (vin.has("apikey")) {
    st._hoist(plugin, vin.get("apikey").strval);
  } else {
    for (const auto& kv : to_station(vin.get("config"), false).mval) {
      config.set(kv.first, kv.second);
    }
    config = sdkconfig(plugin, config);
    options = to_station(vin.get("options"), true);
  }
  int client = 0;
  std::string name = st._register(&client, config, options, vs::Jval::map()).name;

  omni::Json fetchdef = vin.get("fetchdef");
  std::string url = vin.get("url").strval;
  vs::Jval headers = to_station(fetchdef.get("headers"), false);
  vs::Jval defurl = to_station(fetchdef.get("url"), false);
  std::optional<vs::Injected> plan = st._inject(name, true, url, headers, defurl);
  std::string sendurl = plan ? plan->url : url;
  std::string senddef = plan && plan->defurl.isstr() ? plan->defurl.sval : defurl.sval;

  omni::Json out = omni::Json::map();
  omni::Json answer = vin.get("answer");
  long long started = vs::now_ms();
  if (answer.get("fail").isbool() && answer.get("fail").boolval) {
    std::string msg = "failed: GET " + sendurl + " (" + senddef + ")";
    if (answer.get("quote").isstr()) {
      std::string quote = answer.get("quote").strval;
      msg += " " + quote + ": " + (plan ? plan->headers : headers).get(quote).str_or("");
    }
    st.emit_http(name, "", url, "GET", 0, started, 0);
    st.emit_err(name, "", "", msg);
    out.set("err", omni::Json::str(plan && plan->placed ? st.redact(msg) : msg));
  } else {
    std::string body = answer.get("body").strval;
    st.emit_http(name, "", url, "GET", static_cast<int>(answer.get("status").numval), started,
                 static_cast<long long>(body.size()));
  }

  omni::Json shown = omni::Json::list();
  vs::Jval every = vs::Jval::list();
  for (const auto& ev : st.events()) {
    every.push(ev);
    std::string kind = ev.get("kind").str_or("");
    omni::Json row = omni::Json::map();
    if ("http" == kind) {
      row.set("status", to_omni(ev.get("http").get("status")));
    } else if ("error" == kind) {
      row.set("message", to_omni(ev.get("err").get("message")));
    } else {
      continue;
    }
    row.set("kind", omni::Json::str(kind));
    shown.push(row);
  }
  std::string all = vs::canonical_serialize(every);
  out.set("events", shown);
  out.set("clean", omni::Json::boolean(all == st.redact(all)));
  return out;
};

// One request through the solo gate as the generated SDK's bridge makes
// it, as the operation `op` where it is given: refused, with its error
// event, or sent, with its http event.
const omni::Subject SOLO = [](const std::vector<omni::Json>& args) {
  const omni::Json& vin = args[0];
  std::string plugin = vin.get("plugin").strval;
  std::string url = vin.get("url").strval;
  vs::Jval config = bearerconfig(plugin, vin.get("auth").isbool() && vin.get("auth").boolval);

  vs::Jval sdk = vs::Jval::map();
  if (vin.has("block")) {
    sdk.set(plugin, to_station(vin.get("block"), false));
  }
  vs::Jval profile = vs::Jval::map();
  profile.set("sdk", sdk);
  vs::Jval profiles = vs::Jval::map();
  profiles.set("default", profile);
  vs::StationOptions opts;
  opts.has_config = true;
  opts.config = vs::Jval::map();
  opts.config.set("station", vs::Jval::num(1));
  opts.config.set("profiles", profiles);
  opts.proxy = vin.get("proxy").strval;
  vs::Station st(opts);
  int client = 0;
  std::string name = st._register(&client, config, vs::Jval::map(), vs::Jval::map()).name;

  std::optional<vs::OpRef> op;
  if (vin.get("op").ismap()) {
    omni::Json given = vin.get("op");
    op = vs::OpRef{given.get("entity").isstr() ? given.get("entity").strval : "",
                   given.get("name").isstr() ? given.get("name").strval : "",
                   given.get("action").isstr() ? given.get("action").strval : ""};
  }
  omni::Json out = omni::Json::map();
  int sent = 0;
  bool hosts = false;
  std::optional<vs::StationError> refusal =
      st._solo_refusal(name, "live" == vin.get("mode").strval, url, op, "GET", hosts);
  if (refusal) {
    st.emit_err(name, "", refusal->code(), refusal->what());
    out.set("err", omni::Json::str(refusal->what()));
  } else {
    sent++;
    st.emit_http(name, "", url, "GET", 200, vs::now_ms(), 0);
  }

  omni::Json shown = omni::Json::list();
  for (const auto& ev : st.events()) {
    std::string kind = ev.get("kind").str_or("");
    omni::Json row = omni::Json::map();
    if ("http" == kind) {
      row.set("status", to_omni(ev.get("http").get("status")));
    } else if ("error" == kind) {
      row.set("code", to_omni(ev.get("err").get("code")));
      row.set("message", to_omni(ev.get("err").get("message")));
    } else {
      continue;
    }
    row.set("kind", omni::Json::str(kind));
    shown.push(row);
  }
  out.set("sent", omni::Json::num(sent));
  out.set("events", shown);
  return out;
};

// Design 4.2's pipeline, and the whole of this port's config contract:
// the entry is a RAW config in, and either the normalized output or the
// expected error out. THE TWO STEPS ARE ONE PIPELINE - a port that split
// them would be free to validate the wrong form, which is the exact
// mistake 4.2 exists to prevent (an all-optional block is an OPEN map
// until normalization makes its keys present).
const omni::Subject CONFIG = [](const std::vector<omni::Json>& args) {
  vs::Jval raw = omni::Json::Type::Str == args[0].type ? vs::parse_config(args[0].strval)
                                                       : to_station(args[0], false);
  return to_omni(vs::validate_config(vs::normalize_config(raw)));
};

// Design 6.1's `as` rule: pure over (api, opts), so it is corpus-shaped
// rather than driver-shaped even though it decides a registry key.
const omni::Subject INSTANCEREF = [](const std::vector<omni::Json>& args) {
  std::string api = args[0].get("api").strval;
  vs::Jval opts = to_station(args[0].get("opts"), false);
  return omni::Json::str(vs::instance_ref(api, opts));
};

// Design 8's pure half (design 10.1): the three-level merge with its
// depth boundary, the 8.4 order resolution, and the 8.5 option checker.
// ONE DRIVER, THREE ENTRY SHAPES - `check` selects the checker, `merged`
// the resolver, anything else the merge - because a port that guessed
// from looser cues would run the wrong subject on a mistyped entry.
const omni::Subject FEATURE = [](const std::vector<omni::Json>& args) {
  if (args[0].has("check")) {
    vs::Jval descriptor = vs::Jval::map();
    descriptor.set("features", to_station(args[0].get("features"), true));
    omni::Json faults = omni::Json::list();
    for (const auto& fault :
         vs::check_features(to_station(args[0].get("check"), true), descriptor)) {
      omni::Json one = omni::Json::map();
      one.set("code", omni::Json::str(fault.code));
      one.set("feature", omni::Json::str(fault.feature));
      if (!fault.key.empty()) {
        one.set("key", omni::Json::str(fault.key));
      }
      if (args[0].has("message")) {
        one.set("message", omni::Json::str(fault.message));
      }
      faults.push(one);
    }
    return faults;
  }
  if (args[0].has("merged")) {
    vs::Jval merged = to_station(args[0].get("merged"), false);
    std::vector<vs::Ordered> ordered = vs::resolve_order(merged);
    vs::check_pin(ordered);
    omni::Json names = omni::Json::list();
    for (const auto& row : ordered) {
      names.push(omni::Json::str(row.name));
    }
    return names;
  }

  vs::Jval base = to_station(args[0].get("base"), false);
  vs::Jval overlay = to_station(args[0].get("overlay"), false);
  std::string api = args[0].get("api").strval;
  std::string ref = args[0].get("ref").strval;
  return to_omni(vs::merge_features(vs::feature_sources(base, overlay, api, ref)));
};

// ---------------------------------------------------------------------
// The table: what runs.
//
// DRIVERS is the opt-in surface: a section runs if and only if it has a
// row here, and the runs below are generated from it. `sections-covered`
// then asserts that it and PENDING are exactly what the corpus carries,
// so a section quietly dropped from DRIVERS to make a red test go away
// fails instead.
// ---------------------------------------------------------------------

struct DriverRow {
  const char* name;
  const omni::Subject* subject;
};

const DriverRow DRIVERS[] = {
    {"secretname", &SECRETNAME},
    {"placeholder", &PLACEHOLDER},
    {"substitute", &SUBSTITUTE},
    {"descriptor", &DESCRIPTOR},
    {"descriptorwarnings", &DESCRIPTORWARNINGS},
    {"canonical", &CANONICAL},
    {"config", &CONFIG},
    {"instance", &INSTANCE},
    {"instanceref", &INSTANCEREF},
    {"feature", &FEATURE},
    {"errors", &ERRORS},
    {"event", &EVENT},
    {"inject", &INJECT},
    {"order", &ORDER},
    {"scrub", &SCRUB},
    {"solo", &SOLO},
    {"construct", &CONSTRUCT},
    {"fill", &FILL},
    {"allow", &ALLOW},
};

// The sections this port deliberately does NOT run, with the reason - a
// recorded decision, not an omission.
struct PendingRow {
  const char* name;
  const char* reason;
};

const char* const NO_WIRE = "tier C has no wire client in v1 (station.md 8)";

const PendingRow PENDING[] = {
    {"degrade", NO_WIRE},
    {"envelope", NO_WIRE},
    {"redact", NO_WIRE},
};

// Section completeness (design station.md 13). Reads spec/station.json
// AS RAW JSON - not through the runner, which resolves and normalizes a
// named section and would hide one it never resolved - and asserts that
// the section names it carries are EXACTLY the DRIVERS and PENDING
// rows. Not a subset either way: a section added to the corpus and not
// picked up here fails loudly instead of never running, and a stale
// driver or pin fails rather than rotting.
void sections_covered(const std::string& path) {
  std::ifstream handle(path);
  std::stringstream buffer;
  buffer << handle.rdbuf();
  vs::Jval spec = vs::parse_json(buffer.str());

  std::vector<std::string> present =
      vs::sorted_keys_of(spec.get("primary").get("station"));

  std::vector<std::string> covered;
  for (const auto& row : DRIVERS) {
    covered.push_back(row.name);
  }
  for (const auto& row : PENDING) {
    covered.push_back(row.name);
  }
  std::sort(covered.begin(), covered.end());

  if (present != covered) {
    throw omni::OmniError("  corpus:  " + vs::join_strings(present, ", ") +
                          "\n  covered: " + vs::join_strings(covered, ", "));
  }
}

}  // namespace

int main(int argc, char** argv) {
  if (1 < argc) {
    ONLY = argv[1];
  }

  std::string path = specfile();
  omni::RunPack R = omni::makeRunner(path).runner("station");

  // An application may set any locale, so the suite takes the machine's,
  // where it is installed. Only now, as omni's reader takes a number's
  // point from the locale.
  try {
    std::locale::global(std::locale(""));
  } catch (const std::runtime_error&) {
  }

  testcase("sections-covered", [&path] { sections_covered(path); });

  // REGISTERED FROM THE TABLE, never written out by hand: a section
  // named in DRIVERS cannot silently fail to execute.
  for (const auto& row : DRIVERS) {
    testcase(row.name, [&R, &row] {
      omni::Json set = R.set(row.name);
      // The corpus must actually carry a set of this name - a renamed
      // section quietly matching nothing is the failure mode a
      // table-driven suite would otherwise hide.
      if (set.isnone()) {
        throw omni::OmniError("corpus section missing: " + std::string(row.name));
      }
      const omni::Subject& subject = *row.subject;
      R.runset(set, [&subject](const std::vector<omni::Json>& args) {
        RAN++;
        return subject(args);
      });
    });
  }

  std::cout << "\n" << PASSCOUNT << " passed, " << FAILCOUNT << " failed\n";
  return 0 == FAILCOUNT ? 0 : 1;
}
