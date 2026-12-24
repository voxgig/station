/* RUN: make test
 *
 * Focused unit tests for the station C library - the SDK-independent
 * behaviors the conformance corpus does not reach: the event ring,
 * the secret broker (hoist, scrub, refresh, miss, chain), the ambient
 * instance, registration and its guards, the wrap-order check with the
 * generated make_feature's base-feature strays, host policy, and the
 * secret-name precedence chain. Zero test framework, the house style:
 * a failing check prints and the process exits non-zero.
 *
 * Stage 5 adds the half of the tranche the corpus cannot pin, because
 * it needs a live factory rather than a pure function: the shape mirror
 * drift guard and the shape's own invariants, the descriptor-derived
 * option checker, the process-global factory table, and the whole
 * declarative front door driven by a miniature "generated SDK" whose
 * constructor binds through the ambient station exactly as the
 * generated feature/station.c adapter does.
 */

#define _POSIX_C_SOURCE 200809L

#include <locale.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <xlocale.h>
#endif

#include "../src/voxgig_station.h"

/* The tests build a few strings and copy a few of their own; the
 * library's internal helpers are already linked here. */
#include "../src/voxgig_station_int.h"

static int FAILS = 0;

#define CHECK(cond)                                                        \
  do {                                                                     \
    if (!(cond)) {                                                         \
      FAILS++;                                                             \
      printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);               \
    }                                                                      \
  } while (0)

#define CHECK_STR(got, want)                                               \
  do {                                                                     \
    const char* g_ = (got);                                                \
    const char* w_ = (want);                                               \
    if (NULL == g_ || 0 != strcmp(g_, w_)) {                               \
      FAILS++;                                                             \
      printf("FAIL %s:%d: got \"%s\" want \"%s\"\n", __FILE__, __LINE__,   \
             NULL == g_ ? "(null)" : g_, w_);                              \
    }                                                                      \
  } while (0)

static void test_identity(void) {
  char* t;
  vxstn_error* err = NULL;

  t = vxstn_envtoken("gnarly-pets");
  CHECK_STR(t, "GNARLY_PETS");
  free(t);
  t = vxstn_envtoken("Weird--Name..2");
  CHECK_STR(t, "WEIRD_NAME_2");
  free(t);
  t = vxstn_envtoken("-lead-trail-");
  CHECK_STR(t, "LEAD_TRAIL");
  free(t);
  t = vxstn_envtoken("");
  CHECK_STR(t, "");
  free(t);

  t = vxstn_secretname_default("voxgig-solardemo");
  CHECK_STR(t, "voxgig_solardemo.apikey");
  free(t);

  CHECK(vxstn_validname("api.token"));
  CHECK(vxstn_validname("db.pass.main"));
  CHECK(!vxstn_validname("Not A Name"));
  CHECK(!vxstn_validname(""));
  CHECK(!vxstn_validname(".lead"));
  CHECK(!vxstn_validname("trail."));
  CHECK(!vxstn_validname("UPPER.case"));

  t = vxstn_envkey("gnarly_pets.apikey", &err);
  CHECK_STR(t, "GNARLY_PETS_APIKEY");
  CHECK(NULL == err);
  free(t);

  t = vxstn_envkey("Not A Name", &err);
  CHECK(NULL == t);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_secret_error"));
  vxstn_error_free(err);

  t = vxstn_placeholder("solardemo");
  CHECK_STR(t, "[station:solardemo]");
  free(t);
}

static void test_substitute(void) {
  vxstn_val* headers = vxstn_map();
  vxstn_val* sent;
  const vxstn_val* copy;
  const vxstn_val* length;

  vxstn_map_set(headers, "x-api-key", vxstn_str("[station:k]"));
  vxstn_map_set(headers, "content-length", vxstn_int(12));
  sent = vxstn_substitute("http://h/x?k=%5Bstation%3Ak%5D", headers, "[station:k]", "a b");
  CHECK_STR(vxstn_strval(vxstn_map_get(sent, "url")), "http://h/x?k=a%20b");
  copy = vxstn_map_get(sent, "headers");
  CHECK_STR(vxstn_strval(vxstn_map_get(copy, "x-api-key")), "a b");
  length = vxstn_map_get(copy, "content-length");
  CHECK(NULL != length && VXSTN_NUM == length->kind && 12 == length->i);
  CHECK_STR(vxstn_strval(vxstn_map_get(headers, "x-api-key")), "[station:k]");
  vxstn_val_free(sent);
  vxstn_val_free(headers);

  sent = vxstn_substitute("http://h/x", NULL, "[station:k]", "v");
  copy = vxstn_map_get(sent, "headers");
  CHECK(vxstn_is_map(copy) && 0 == copy->mlen);
  vxstn_val_free(sent);
}

/* Every form of every held value is matched against the original text. */
static void test_scrub_forms(void) {
  static const char* ORDERS[2][2] = {{"%", "secret!"}, {"secret!", "%"}};
  vxstn_open_opts opts;
  vxstn_station* st;
  char* red;
  int k;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";

  for (k = 0; k < 2; k++) {
    st = vxstn_station_new(&opts, NULL);
    vxstn_hoist(st, "a", ORDERS[k][0]);
    vxstn_hoist(st, "b", ORDERS[k][1]);
    red = vxstn_redact(st, "token=secret%21");
    CHECK_STR(red, "token=[redacted]");
    free(red);
    vxstn_station_free(st);
  }

  st = vxstn_station_new(&opts, NULL);
  vxstn_hoist(st, "a", "ab!");
  vxstn_hoist(st, "b", "!c");
  red = vxstn_redact(st, "x=ab%21c&y=!c");
  CHECK_STR(red, "x=[redacted]&y=[redacted]");
  free(red);
  vxstn_station_free(st);
}

static void test_canonical(void) {
  vxstn_val* m = vxstn_map();
  vxstn_val* inner = vxstn_map();
  char* out;

  /* Insertion order b,a - canonical sorts bytewise. */
  vxstn_map_set(m, "b", vxstn_int(1));
  vxstn_map_set(m, "a", vxstn_int(2));
  vxstn_map_set(inner, "y", vxstn_bool(true));
  vxstn_map_set(inner, "x", vxstn_null());
  vxstn_map_set(m, "n", inner);
  out = vxstn_canonical(m);
  CHECK_STR(out, "{\"a\":2,\"b\":1,\"n\":{\"x\":null,\"y\":true}}");
  free(out);
  vxstn_val_free(m);

  /* An undef map value means absent: the key is skipped. */
  m = vxstn_map();
  vxstn_map_set(m, "keep", vxstn_int(1));
  vxstn_map_set(m, "skip", vxstn_undef());
  out = vxstn_canonical(m);
  CHECK_STR(out, "{\"keep\":1}");
  free(out);
  vxstn_val_free(m);

  /* Large exact integer, string escaping, non-ASCII bytes verbatim. */
  m = vxstn_map();
  vxstn_map_set(m, "n", vxstn_int(9007199254740991LL));
  vxstn_map_set(m, "s", vxstn_str("q\"\\\n\x01é"));
  out = vxstn_canonical(m);
  CHECK_STR(out, "{\"n\":9007199254740991,\"s\":\"q\\\"\\\\\\n\\u0001é\"}");
  free(out);
  vxstn_val_free(m);

  /* JavaScript holds no such byte: it reads one as U+FFFD. */
  m = vxstn_map();
  vxstn_map_set(m, "a\xFF", vxstn_str("\xE2\x82|\xED\xA0\x80|\xF0\x9F\x98\x80\xC3"));
  out = vxstn_canonical(m);
  CHECK_STR(out, "{\"a\xEF\xBF\xBD\":\"\xEF\xBF\xBD\xEF\xBF\xBD|"
                 "\xEF\xBF\xBD\xEF\xBF\xBD\xEF\xBF\xBD|\xF0\x9F\x98\x80\xEF\xBF\xBD\"}");
  free(out);
  vxstn_val_free(m);
}

/* Each text is node's JSON.stringify of the number, or its String(). */
static void test_canonical_a_number_is_written_as_the_canonical_writes_it(void) {
  static const struct {
    double num;
    const char* text;
  } doubles[] = {
      {9223372036854775807.0, "9223372036854776000"},
      {-9223372036854775808.0, "-9223372036854776000"},
      {9007199254740991.0, "9007199254740991"},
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
  static const struct {
    int64_t num;
    const char* text;
  } ints[] = {
      {INT64_MAX, "9223372036854776000"},
      {INT64_MIN, "-9223372036854776000"},
      {9007199254740993LL, "9007199254740992"},
      {-9007199254740991LL, "-9007199254740991"},
      {100, "100"},
  };
  static const struct {
    double num;
    const char* text;
  } strings[] = {
      {INFINITY, "Infinity"},
      {-INFINITY, "-Infinity"},
      {NAN, "NaN"},
      {0.1 + 0.2, "0.30000000000000004"},
      {1234567.5, "1234567.5"},
  };
  size_t i;
  char* err = NULL;
  char* out;
  vxstn_val* v;

  for (i = 0; i < sizeof(doubles) / sizeof(doubles[0]); i++) {
    v = vxstn_num(doubles[i].num);
    out = vxstn_canonical(v);
    CHECK_STR(out, doubles[i].text);
    free(out);
    vxstn_val_free(v);
  }
  for (i = 0; i < sizeof(ints) / sizeof(ints[0]); i++) {
    v = vxstn_int(ints[i].num);
    out = vxstn_canonical(v);
    CHECK_STR(out, ints[i].text);
    free(out);
    vxstn_val_free(v);
  }

  v = vxstn_parse_json("{ \"least\": 5e-324, \"limit\": 9223372036854775807, \"over\": 1e400, "
                       "\"past\": 18446744073709551615, \"huge\": 99999999999999999999999 }",
                       &err);
  CHECK(NULL == err);
  out = vxstn_canonical(v);
  CHECK_STR(out, "{\"huge\":1e+23,\"least\":5e-324,\"limit\":9223372036854776000,\"over\":null,"
                 "\"past\":18446744073709552000}");
  free(out);
  vxstn_val_free(v);

  for (i = 0; i < sizeof(strings) / sizeof(strings[0]); i++) {
    v = vxstn_num(strings[i].num);
    out = vxstn_val_to_string(v);
    CHECK_STR(out, strings[i].text);
    free(out);
    vxstn_val_free(v);
  }
  v = vxstn_int(INT64_MAX);
  out = vxstn_val_to_string(v);
  CHECK_STR(out, "9223372036854776000");
  free(out);
  vxstn_val_free(v);
}

static void test_parse_json(void) {
  char* err = NULL;
  vxstn_val* v = vxstn_parse_json(
      "{\"a\":[1,2.5,null,true,\"x\\u00e9\"],\"b\":{}}", &err);
  char* out;
  CHECK(NULL == err);
  CHECK(vxstn_is_map(v));
  out = vxstn_canonical(v);
  CHECK_STR(out, "{\"a\":[1,2.5,null,true,\"xé\"],\"b\":{}}");
  free(out);
  vxstn_val_free(v);

  v = vxstn_parse_json("{\"a\":1,}", &err);
  CHECK(NULL == v);
  CHECK(NULL != err);
  free(err);
  err = NULL;

  v = vxstn_parse_json("[1] trailing", &err);
  CHECK(NULL == v);
  CHECK(NULL != err);
  free(err);
}

/* JSON.parse's answers, each text it takes beside JSON.stringify's text of
 * what it read. */
static void test_a_text_is_json_if_json_parse_takes_it(void) {
  static const char* const taken[][2] = {
    {"0", "0"}, {"-0", "0"}, {"-1.50", "-1.5"}, {"1E5", "100000"}, {"1e+05", "100000"},
    {"0.5e-0", "0.5"}, {"0e0", "0"}, {"1e400", "null"}, {"-1.5e-400", "0"},
    {"9007199254740993.0", "9007199254740992"}, {"0.1", "0.1"},
    {"1234.5678e-2", "12.345678"}, {"1.5e99999999999999999999", "null"},
    {"1.25e-99999999999999999999", "0"}, {"0.0e99999999999999999999", "0"},
    {"\t\r\n null \n", "null"}, {"[ ]", "[]"}, {"{\r\n}", "{}"},
    {"\"\\\"\\\\\\/\\b\\f\\n\\r\\t\\u00E9\"", "\"\\\"\\\\/\\b\\f\\n\\r\\té\""},
    {"\"\x7f\xe2\x80\xa8\"", "\"\x7f\xe2\x80\xa8\""}, {"{\"a\":1,\"b\":2,\"a\":3}", "{\"a\":3,\"b\":2}"},
  };
  static const char* const refused[] = {
    "+1", "01", "-01", "00", "1.", ".5", "-.5", "1.e5", "1e", "1e+", "1e5.5", "-", "--1", "0x10",
    "1_000", "1,5", "NaN", "Infinity", "nul", "nulls", "True", "\"a\tb\"", "\"a\nb\"",
    "\"a\r\nb\"", "\"\x1f\"", "\"\\v\"", "\"\\x41\"", "\"\\'\"", "\"\\0\"", "\"\\u12\"",
    "\"\\u12G4\"", "\"\\u+123\"", "\"\\u 123\"", "\"a", "\"\\\"", "'a'", "[1,]", "[,1]",
    "[1 2]", "[1", "[1}", "{\"a\":1,}", "{\"a\":}", "{\"a\"}", "{\"a\" 1}", "{a:1}", "{1:2}",
    "1 // c", "/* c */1", "1 1", "\xc2\xa0" "1", "\x0b""1", "\xef\xbb\xbf" "1", "", " ",
  };
  char longpoint[256];
  size_t i;
  for (i = 0; i < sizeof(taken) / sizeof(taken[0]); i++) {
    char* err = NULL;
    vxstn_val* v = vxstn_parse_json(taken[i][0], &err);
    char* out = NULL == v ? NULL : vxstn_canonical(v);
    CHECK_STR(out, taken[i][1]);
    free(out);
    free(err);
    vxstn_val_free(v);
  }
  for (i = 0; i < sizeof(refused) / sizeof(refused[0]); i++) {
    char* err = NULL;
    vxstn_val* v = vxstn_parse_json(refused[i], &err);
    if (NULL != v || NULL == err) {
      printf("took %s\n", refused[i]);
    }
    CHECK(NULL == v);
    CHECK(NULL != err);
    free(err);
    vxstn_val_free(v);
  }

  /* JSON.parse takes this one; a C string cannot hold it. */
  CHECK(NULL == vxstn_parse_json("\"a\\u0000b\"", NULL));

  memset(longpoint, '5', sizeof(longpoint) - 1);
  memcpy(longpoint, "1.", 2);
  longpoint[sizeof(longpoint) - 1] = '\0';
  {
    vxstn_val* v = vxstn_parse_json(longpoint, NULL);
    CHECK(NULL != v && 14.0 / 9.0 == v->num);
    vxstn_val_free(v);
  }
}

static void test_events_ring(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_val* events;
  vxstn_val* status;
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off"; /* no open-warning noise in the ring */
  opts.event_max = 3;
  st = vxstn_station_new(&opts, NULL);
  CHECK(NULL != st);

  vxstn_emit_warn(st, NULL, "w1");
  vxstn_emit_warn(st, NULL, "w2");
  vxstn_emit_warn(st, NULL, "w3");
  vxstn_emit_warn(st, NULL, "w4"); /* drops w1 */

  events = vxstn_events(st);
  CHECK(3 == events->len);
  CHECK_STR(vxstn_strval(vxstn_map_get(vxstn_map_get(events->items[0], "meta"), "warn")),
            "w2");
  vxstn_val_free(events);

  status = vxstn_status(st);
  CHECK(vxstn_map_get(vxstn_map_get(status, "events"), "dropped")->i == 1);
#ifdef VXSTN_ENV_ONLY
  CHECK_STR(vxstn_strval(vxstn_map_get(status, "secrets")), "env-only");
#else
  CHECK(NULL == vxstn_map_get(status, "secrets"));
#endif
  CHECK_STR(vxstn_strval(vxstn_map_get(status, "mode")), "solo");
  vxstn_val_free(status);

  vxstn_station_free(st);
}

static void tap_count(void* ud, const vxstn_val* ev) {
  (void)ev;
  (*(int*)ud)++;
}

static void test_taps(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  int count = 0;
  int id;
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);

  id = vxstn_tap(st, tap_count, &count);
  vxstn_emit_warn(st, NULL, "one");
  vxstn_emit_warn(st, NULL, "two");
  CHECK(2 == count);
  vxstn_untap(st, id);
  vxstn_emit_warn(st, NULL, "three");
  CHECK(2 == count);

  vxstn_station_free(st);
}

static const char* TASKPAD_CONFIG =
    "{\"main\":{\"name\":\"Taskpad\",\"slug\":\"taskpad\","
    "\"version\":\"0.0.1\",\"target\":\"c\"},"
    "\"feature\":{\"test\":{}},"
    "\"options\":{\"base\":\"http://localhost:8902\","
    "\"auth\":{\"prefix\":\"\"},\"entity\":{\"todo\":{}}},"
    "\"entity\":{\"todo\":{\"fields\":[{\"name\":\"title\",\"kind\":\"String\"}],"
    "\"op\":{\"list\":{\"points\":[{\"method\":\"GET\",\"orig\":\"/api/todo\","
    "\"parts\":[\"api\",\"todo\"]}]}}}}}";

static void test_register(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_binding* binding;
  vxstn_error* err = NULL;
  int client_a = 0;
  int client_b = 0;
  vxstn_val* events;
  bool saw_construct = false;
  size_t i;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);

  binding = vxstn_register(st, &client_a, TASKPAD_CONFIG, NULL, NULL, &err);
  CHECK(NULL != binding);
  CHECK(NULL == err);
  CHECK_STR(binding->plugin, "taskpad");
  CHECK_STR(binding->placeholder, "[station:taskpad]");
  CHECK_STR(binding->secretname, "taskpad.apikey");
  CHECK_STR(binding->rung, "R1");
  CHECK(vxstn_bound(st, &client_a));
  CHECK(!vxstn_bound(st, &client_b));
  CHECK_STR(vxstn_rung(st, "taskpad"), "R1");
  vxstn_binding_free(binding);

  /* A second CLIENT of the same SDK slug fails the register slug check. */
  binding = vxstn_register(st, &client_b, TASKPAD_CONFIG, NULL, NULL, &err);
  CHECK(NULL == binding);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_bound_twice"));
  vxstn_error_free(err);
  err = NULL;

  events = vxstn_events(st);
  for (i = 0; i < events->len; i++) {
    if (0 == strcmp("construct",
                    vxstn_strval(vxstn_map_get(events->items[i], "kind")))) {
      saw_construct = true;
      CHECK_STR(vxstn_strval(vxstn_map_get(events->items[i], "plugin")), "taskpad");
    }
  }
  CHECK(saw_construct);
  vxstn_val_free(events);

  /* descriptor_of and its unknown-plugin candidates list. */
  {
    vxstn_val* d = vxstn_descriptor_of(st, "taskpad", &err);
    CHECK(NULL != d && NULL == err);
    CHECK_STR(vxstn_strval(vxstn_map_get(d, "envtoken")), "TASKPAD");
    vxstn_val_free(d);
    d = vxstn_descriptor_of(st, "nope", &err);
    CHECK(NULL == d);
    CHECK(NULL != err && 0 == strcmp(err->code, "station_no_plugin"));
    CHECK(NULL != strstr(err->message, "taskpad"));
    vxstn_error_free(err);
    err = NULL;
  }

  vxstn_station_free(st);
}

static void test_secret_broker(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_binding* binding;
  vxstn_error* err = NULL;
  const char* value;
  char* red;
  int client = 0;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";

  /* Miss: unset variable is station_secret_no_value (design 5.2). */
  unsetenv("TASKPAD_APIKEY");
  st = vxstn_station_new(&opts, NULL);
  binding = vxstn_register(st, &client, TASKPAD_CONFIG, NULL, NULL, &err);
  CHECK(NULL != binding);
  vxstn_binding_free(binding);
  value = vxstn_secret_value(st, "taskpad", &err);
  CHECK(NULL == value);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_secret_no_value"));
  vxstn_error_free(err);
  err = NULL;

  /* Hit through the environment, under envkey(secretname). */
  setenv("TASKPAD_APIKEY", "k1", 1);
  value = vxstn_secret_value(st, "taskpad", &err);
  CHECK_STR(value, "k1");
  CHECK(NULL == err);

  /* Cached: a changed variable is not seen until refresh. */
  setenv("TASKPAD_APIKEY", "k2", 1);
  value = vxstn_secret_value(st, "taskpad", &err);
  CHECK_STR(value, "k1");
  vxstn_refresh_secrets(st);
  value = vxstn_secret_value(st, "taskpad", &err);
  CHECK_STR(value, "k2");

  /* Exact-value scrub, no 4-char floor: both held values go. */
  red = vxstn_redact(st, "a k1 and k2 leaked");
  CHECK_STR(red, "a [redacted] and [redacted] leaked");
  free(red);

  /* Hoist wins over the environment and is scrubbed too. */
  vxstn_hoist(st, "taskpad", "resident-key");
  value = vxstn_secret_value(st, "taskpad", &err);
  CHECK_STR(value, "resident-key");
  red = vxstn_redact(st, "saw resident-key here");
  CHECK_STR(red, "saw [redacted] here");
  free(red);

  /* The form a query placement sends is scrubbed too. */
  vxstn_hoist(st, "taskpad", "tok!en 1");
  red = vxstn_redact(st, "GET /x?token=tok%21en%201 for tok!en 1");
  CHECK_STR(red, "GET /x?token=[redacted] for [redacted]");
  free(red);

  unsetenv("TASKPAD_APIKEY");
  vxstn_station_free(st);
}

static void test_secret_precedence(void) {
  /* fopt secret > profile secret > descriptor default. */
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_binding* binding;
  int client = 0;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":"
      "{\"taskpad\":{\"secret\":\"custom.name\"}}}}}";

  st = vxstn_station_new(&opts, NULL);
  binding = vxstn_register(st, &client, TASKPAD_CONFIG, NULL, NULL, NULL);
  CHECK(NULL != binding);
  CHECK_STR(binding->secretname, "custom.name");
  vxstn_binding_free(binding);
  vxstn_station_free(st);

  st = vxstn_station_new(&opts, NULL);
  binding = vxstn_register(st, &client, TASKPAD_CONFIG, NULL, "{\"secret\":\"opt.wins\"}",
                           NULL);
  CHECK(NULL != binding);
  CHECK_STR(binding->secretname, "opt.wins");
  vxstn_binding_free(binding);
  vxstn_station_free(st);
}

static const char* LOB_CONFIG =
    "{\"main\":{\"name\":\"Lob\",\"slug\":\"lob\",\"version\":\"1.0.0\",\"target\":\"c\"},"
    "\"needs\":[\"username\",\"password\"],"
    "\"schemes\":[{\"kind\":\"basic\",\"needs\":[\"username\",\"password\"]}],"
    "\"options\":{\"auth\":{\"prefix\":\"Basic\"},\"server\":{}},\"entity\":{}}";

static const char* OPEN_CONFIG =
    "{\"main\":{\"name\":\"Open\",\"slug\":\"open\",\"version\":\"1.0.0\",\"target\":\"c\"},"
    "\"options\":{},\"entity\":{}}";

/* The Authorization header a live request of the instance carries. Owned. */
static char* sent_authorization(vxstn_station* st, const char* name) {
  vxstn_error* err = NULL;
  vxstn_val* plan =
      vxstn_inject(st, name, true, "https://api.example.com/v1/notes", NULL, NULL, &err);
  char* out = NULL == plan ? NULL
                           : vxstn_sdup(vxstn_strval(
                                 vxstn_map_get(vxstn_map_get(plan, "headers"), "authorization")));
  vxstn_error_free(err);
  vxstn_val_free(plan);
  return out;
}

/* A profile's `secret` names both credentials as a list, and the station
   feature's own option, checked as it is, replaces it whole. */
static void test_secret_lists(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_binding* binding;
  vxstn_error* err = NULL;
  vxstn_val* out;
  char* header;
  int client = 0;

  setenv("LOB_USER", "alice", 1);
  setenv("LOB_PASS", "open sesame", 1);
  setenv("A_B", "bob", 1);
  setenv("C_D", "hunter2", 1);
  unsetenv("LOB_APIKEY");
  unsetenv("LOB_SECRET");
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":"
                     "{\"lob\":{\"secret\":[\"lob.user\",\"lob.pass\"]}}}}}";

  st = vxstn_station_new(&opts, NULL);
  binding = vxstn_register(st, &client, LOB_CONFIG, NULL, NULL, &err);
  CHECK(NULL != binding && NULL == err);
  CHECK_STR(NULL == binding ? NULL : binding->secretname, "lob.user");
  vxstn_binding_free(binding);
  header = sent_authorization(st, "lob");
  CHECK_STR(header, "Basic YWxpY2U6b3BlbiBzZXNhbWU=");
  free(header);
  vxstn_station_free(st);

  st = vxstn_station_new(&opts, NULL);
  binding =
      vxstn_register(st, &client, LOB_CONFIG, NULL, "{\"secret\":[\"a.b\",\"c.d\"]}", &err);
  CHECK(NULL != binding && NULL == err);
  CHECK_STR(NULL == binding ? NULL : binding->secretname, "a.b");
  vxstn_binding_free(binding);
  header = sent_authorization(st, "lob");
  CHECK_STR(header, "Basic Ym9iOmh1bnRlcjI=");
  free(header);
  vxstn_station_free(st);

  /* A refused option holds no instance, at any rung. */
  st = vxstn_station_new(&opts, NULL);
  binding = vxstn_register(st, &client, LOB_CONFIG, NULL, "{\"secret\":3}", &err);
  CHECK(NULL == binding);
  CHECK_STR(NULL == err ? NULL : err->message,
            "station_secret_name: instance \"lob\" feature \"station\" option \"secret\": "
            "secret name rejected by sekreto: 3");
  vxstn_error_free(err);
  err = NULL;
  CHECK(!vxstn_bound(st, &client));
  CHECK(NULL == vxstn_rung(st, "lob"));
  binding = vxstn_register(st, &client, OPEN_CONFIG, NULL,
                           "{\"secret\":[\"a.b\",\"c.d\",\"e.f\"]}", &err);
  CHECK(NULL == binding);
  CHECK_STR(NULL == err ? NULL : err->code, "station_config_invalid");
  vxstn_error_free(err);
  err = NULL;
  binding = vxstn_register(st, &client, OPEN_CONFIG, NULL, "{\"secret\":\"\"}", &err);
  CHECK(NULL != binding && NULL == err);
  CHECK_STR(NULL == binding ? NULL : binding->rung, "none");
  vxstn_binding_free(binding);
  vxstn_station_free(st);

  /* warm() reads the first name by the list rule. */
  st = vxstn_station_new(&opts, NULL);
  out = vxstn_warm(st, NULL);
  CHECK(1 == vxstn_map_get(out, "warmed")->len);
  vxstn_val_free(out);
  vxstn_station_free(st);
  unsetenv("LOB_USER");
  setenv("LOB_APIKEY", "derived", 1);
  st = vxstn_station_new(&opts, NULL);
  out = vxstn_warm(st, NULL);
  CHECK(1 == vxstn_map_get(out, "missed")->len);
  vxstn_val_free(out);
  vxstn_station_free(st);

  unsetenv("LOB_PASS");
  unsetenv("LOB_APIKEY");
  unsetenv("A_B");
  unsetenv("C_D");
}

static bool warned(vxstn_station* st, const char* part) {
  vxstn_val* events = vxstn_events(st);
  bool found = false;
  size_t i;
  for (i = 0; i < events->len; i++) {
    const char* warn =
        vxstn_strval(vxstn_map_get(vxstn_map_get(events->items[i], "meta"), "warn"));
    found = found || NULL != strstr(warn, part);
  }
  vxstn_val_free(events);
  return found;
}

/* What taskpad's secret is through `providers`, or the code it fails with. */
static void check_chain(const char* providers, const char* want) {
  char config[512];
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  const char* got;
  int client = 0;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  snprintf(config, sizeof(config),
           "{\"station\":1,\"profiles\":{\"default\":{\"secrets\":{\"providers\":%s}}}}",
           providers);
  opts.config_json = config;
  st = vxstn_station_new(&opts, &err);
  CHECK(NULL != st && NULL == err);
  vxstn_binding_free(vxstn_register(st, &client, TASKPAD_CONFIG, NULL, NULL, NULL));
  got = vxstn_secret_value(st, "taskpad", &err);
  CHECK_STR(NULL == err ? got : err->code, want);
  vxstn_error_free(err);
  vxstn_station_free(st);
}

/* The profile's chain is sekreto's, verbatim: order decides which store
   answers, and a kind is built in or handed in, never discovered. This
   binary links no plugin, so a chain naming one is refused at open. */
static void test_secret_chain(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_binding* binding;
  vxstn_error* err = NULL;
  int client = 0;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{\"secrets\":{\"providers\":["
      "{\"kind\":\"memory\",\"values\":{\"TASKPAD_APIKEY\":\"from-memory\"}},"
      "{\"kind\":\"env\"}]}}}}";
  setenv("TASKPAD_APIKEY", "from-env", 1);
  st = vxstn_station_new(&opts, &err);
  CHECK(NULL != st && NULL == err);
  binding = vxstn_register(st, &client, TASKPAD_CONFIG, NULL, NULL, NULL);
  CHECK(NULL != binding);
  vxstn_binding_free(binding);
#ifdef VXSTN_ENV_ONLY
  CHECK(NULL == vxstn_secret_value(st, "taskpad", &err));
  CHECK(NULL != err && 0 == strcmp(err->code, "station_secret_error"));
  CHECK(NULL != err && NULL != strstr(err->message, "provider kind \"memory\" is unavailable"));
  vxstn_error_free(err);
  err = NULL;
  CHECK(warned(st, "sekreto is not compiled in: provider kind(s) [memory]"));
#else
  CHECK_STR(vxstn_secret_value(st, "taskpad", &err), "from-memory");
  CHECK(!warned(st, "env-only"));
#endif
  vxstn_station_free(st);

  setenv("SECOND_TASKPAD_APIKEY", "from-second", 1);
  check_chain("[{\"kind\":\"env\",\"prefix\":\"FIRST_\"},"
              "{\"kind\":\"env\",\"prefix\":\"SECOND_\"},"
              "{\"kind\":\"dotenv\",\"file\":\"absent.env\"}]", "from-second");
  unsetenv("SECOND_TASKPAD_APIKEY");
  check_chain("[]", "station_secret_no_value");
  unsetenv("TASKPAD_APIKEY");

  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{\"secrets\":{\"providers\":["
      "{\"kind\":\"minivault\",\"file\":\"absent.skmv\"}]}}}}";
  st = vxstn_station_new(&opts, &err);
#ifdef VXSTN_ENV_ONLY
  CHECK(NULL != st && warned(st, "[minivault]"));
  vxstn_station_free(st);
#else
  CHECK(NULL == st);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_secret_error"));
  CHECK(NULL != err && NULL != strstr(err->message, "unknown provider kind: minivault"));
  CHECK(NULL != err && NULL != strstr(err->message, "pass it in the plugins option"));
  vxstn_error_free(err);
  err = NULL;

  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{\"secrets\":{\"providers\":["
      "{\"kind\":\"envv\"}]}}}}";
  st = vxstn_station_new(&opts, &err);
  CHECK(NULL == st);
  CHECK(NULL != err && NULL != strstr(err->message, "unknown provider kind: envv"));
  CHECK(NULL != err && NULL == strstr(err->message, "plugins option"));
  vxstn_error_free(err);
  err = NULL;
#endif
}

#ifndef VXSTN_ENV_ONLY
/* A memory store's value is text, as String() gives it, and a null one is a
   miss, so the next store answers. */
static void test_memory_values(void) {
  static const char* const want[][2] = {
    {"unit.half", "7.5"}, {"unit.tenth", "0.1"}, {"unit.yes", "true"},
    {"unit.list", "1,,a"}, {"unit.none", "from-env"},
  };
  vxstn_error* err = NULL;
  vxstn_val* config = vxstn_parse_json(
      "{\"station\":1,\"profiles\":{\"default\":{\"secrets\":{\"providers\":["
      "{\"kind\":\"memory\",\"values\":{\"UNIT_HALF\":7.5,\"UNIT_TENTH\":0.1,"
      "\"UNIT_YES\":true,\"UNIT_LIST\":[1,null,\"a\"],\"UNIT_NONE\":null}},"
      "{\"kind\":\"env\"}]}}}}",
      NULL);
  vxstn_val* profile = vxstn_resolve_profile(config, "default", &err);
  vxstn_store* store = vxstn_store_new(vxstn_map_get(profile, "providers"), NULL, 0, &err);
  size_t i;
  CHECK(NULL != store && NULL == err);
  setenv("UNIT_NONE", "from-env", 1);
  for (i = 0; i < sizeof(want) / sizeof(want[0]); i++) {
    const char* got = NULL;
    CHECK(vxstn_store_get(store, want[i][0], &got, &err));
    CHECK_STR(got, want[i][1]);
  }
  unsetenv("UNIT_NONE");
  vxstn_store_free(store);
  vxstn_val_free(profile);
  vxstn_val_free(config);
}
#endif

static void test_host_policy(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  bool has_policy = false;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":"
      "{\"taskpad\":{\"policy\":{\"hosts\":[\"api.good.example\"]}}}}}}";
  st = vxstn_station_new(&opts, NULL);

  CHECK(vxstn_host_allowed(st, "taskpad", "https://api.good.example/x", &has_policy));
  CHECK(has_policy);
  CHECK(!vxstn_host_allowed(st, "taskpad", "https://api.evil.example/x", &has_policy));
  /* Non-default port: hostname (not host:port) is what the list names. */
  CHECK(vxstn_host_allowed(st, "taskpad", "http://api.good.example:8080/x", &has_policy));
  /* No policy for an unknown slug. */
  CHECK(vxstn_host_allowed(st, "other", "https://api.evil.example/x", &has_policy));
  CHECK(!has_policy);

  vxstn_station_free(st);
}

/* An IPv6 host keeps its brackets, and neither a port nor the userinfo, a
   raw `@` in its password among it, reaches the host. */
static void test_host_policy_hostname(void) {
  static const struct {
    const char* host;
    const char* url;
    bool allowed;
  } cases[] = {
      {"[::1]", "http://[::1]:8080/x", true},
      {"[::1]", "http://[::2]:8080/x", false},
      {"api.test", "https://api.test:443/x", true},
      {"api.test", "https://evil.test:443/x", false},
      {"api.test", "https://u:p@ss@api.test/x", true},
      {"api.test", "https://api.test:x@evil.test/x", false},
      {"api.test", "https://API.TEST/x", true},
      {"api.test", "https://EVIL.TEST/x", false},
  };
  char config[256];
  size_t i;

  for (i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
    vxstn_open_opts opts;
    vxstn_station* st;
    memset(&opts, 0, sizeof(opts));
    opts.proxy = "off";
    snprintf(config, sizeof(config),
             "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":"
             "{\"taskpad\":{\"policy\":{\"hosts\":[\"%s\"]}}}}}}",
             cases[i].host);
    opts.config_json = config;
    st = vxstn_station_new(&opts, NULL);
    CHECK(cases[i].allowed == vxstn_host_allowed(st, "taskpad", cases[i].url, NULL));
    vxstn_station_free(st);
  }
}

static void test_wrap_order(void) {
  vxstn_error* err;
  {
    const char* names[] = {"test", "station", "retry"};
    err = vxstn_wrap_order_check(names, 3);
    CHECK(NULL == err);
  }
  {
    const char* names[] = {"station"};
    err = vxstn_wrap_order_check(names, 1);
    CHECK(NULL == err);
  }
  {
    /* base strays (the generated make_feature fallback) are excluded. */
    const char* names[] = {"base", "test", "base", "station"};
    err = vxstn_wrap_order_check(names, 4);
    CHECK(NULL == err);
  }
  {
    const char* names[] = {"test", "retry", "station"};
    err = vxstn_wrap_order_check(names, 3);
    CHECK(NULL != err && 0 == strcmp(err->code, "station_wrap_order"));
    CHECK(NULL != strstr(err->message, "test, retry, station"));
    vxstn_error_free(err);
  }
  {
    /* Missing entirely also trips. */
    const char* names[] = {"test", "retry"};
    err = vxstn_wrap_order_check(names, 2);
    CHECK(NULL != err && 0 == strcmp(err->code, "station_wrap_order"));
    vxstn_error_free(err);
  }
}

static void test_ambient(void) {
  vxstn_error* err = NULL;
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_station* again;

  vxstn_reset();
  CHECK(NULL == vxstn_current());

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);
  CHECK(st == vxstn_current());

  again = vxstn_open(&opts, &err);
  CHECK(again == st && NULL == err);

  opts.profile = "prod";
  again = vxstn_open(&opts, &err);
  CHECK(NULL == again);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_open_conflict"));
  vxstn_error_free(err);
  err = NULL;

  vxstn_close(st);
  CHECK(NULL == vxstn_current());
  vxstn_station_free(st);
}

static void test_close_warns(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_val* events;
  bool warned = false;
  size_t i;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":"
      "{\"typod\":{\"base\":\"http://x\"}}}}}";
  st = vxstn_station_new(&opts, NULL);
  vxstn_close(st);
  events = vxstn_events(st);
  for (i = 0; i < events->len; i++) {
    const char* warn = vxstn_strval(
        vxstn_map_get(vxstn_map_get(events->items[i], "meta"), "warn"));
    if (0 == strcmp(warn, "declared instance \"typod\" was never built")) {
      warned = true;
    }
  }
  CHECK(warned);
  vxstn_val_free(events);
  vxstn_station_free(st);
}

static void test_outcome(void) {
  CHECK_STR(vxstn_outcome(false, false, false), "unknown");
  CHECK_STR(vxstn_outcome(true, true, true), "err");
  CHECK_STR(vxstn_outcome(true, false, false), "err");
  CHECK_STR(vxstn_outcome(true, false, true), "ok");
}

static void test_emit_http(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_val* events;
  const vxstn_val* http;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);

  vxstn_emit_http(st, "taskpad", "c1", "GET", "http://localhost:8902/api/todo?x=1",
                  200, vxstn_now_ms(), 42);
  events = vxstn_events(st);
  CHECK(1 == events->len);
  http = vxstn_map_get(events->items[0], "http");
  CHECK_STR(vxstn_strval(vxstn_map_get(http, "host")), "localhost:8902");
  CHECK_STR(vxstn_strval(vxstn_map_get(http, "path")), "/api/todo");
  CHECK(200 == vxstn_map_get(http, "status")->i);
  CHECK(42 == vxstn_map_get(http, "bytes")->i);
  CHECK_STR(vxstn_strval(vxstn_map_get(events->items[0], "corr")), "c1");
  vxstn_val_free(events);
  vxstn_station_free(st);
}

static void test_emit_http_userinfo_to_last_at(void) {
  static const char* const cases[][3] = {
      {"https://u:p@ss@h/x", "h", "/x"},
  };
  const size_t n = sizeof(cases) / sizeof(cases[0]);
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_val* events;
  size_t i;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);

  for (i = 0; i < n; i++) {
    vxstn_emit_http(st, "vault", NULL, "GET", cases[i][0], 200, vxstn_now_ms(), 0);
  }
  events = vxstn_events(st);
  CHECK(n == events->len);
  for (i = 0; i < n && i < events->len; i++) {
    const vxstn_val* http = vxstn_map_get(events->items[i], "http");
    CHECK_STR(vxstn_strval(vxstn_map_get(http, "host")), cases[i][1]);
    CHECK_STR(vxstn_strval(vxstn_map_get(http, "path")), cases[i][2]);
  }
  vxstn_val_free(events);
  vxstn_station_free(st);
}

static void test_emit_http_whole_without_userinfo(void) {
  static const char* const urls[] = {"https://u:s3cret@h x/y", "https://u:p@h:99999/x"};
  const size_t n = sizeof(urls) / sizeof(urls[0]);
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_val* events;
  size_t i;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);

  for (i = 0; i < n; i++) {
    vxstn_emit_http(st, "vault", NULL, "GET", urls[i], 200, vxstn_now_ms(), 0);
  }
  events = vxstn_events(st);
  CHECK(n == events->len);
  for (i = 0; i < n && i < events->len; i++) {
    const vxstn_val* http = vxstn_map_get(events->items[i], "http");
    const char* host = vxstn_strval(vxstn_map_get(http, "host"));
    const char* path = vxstn_strval(vxstn_map_get(http, "path"));
    CHECK(NULL == strstr(host, "s3cret") && NULL == strstr(path, "s3cret"));
    CHECK(NULL == strstr(host, "u:p@") && NULL == strstr(path, "u:p@"));
  }
  vxstn_val_free(events);
  vxstn_station_free(st);
}

static void test_op_event_needs_a_corr_next_corr_opened(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_val* events;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);

  vxstn_emit_op(st, "vault", "c999999", "note", "load", "unexpected", 1);

  events = vxstn_events(st);
  CHECK(0 == events->len);
  vxstn_val_free(events);
  vxstn_station_free(st);
}

/* ---- Stage 5: the config shape, the mirror, and its invariants ---- */

/* The mirror is only honest if something compares it to the spec. Walk
   up from the working directory for spec/, the way the conformance
   suite finds station.json. */
static char* specpath(const char* name) {
  static char path[4200];
  char dir[4096];
  int step;

  if (NULL == getcwd(dir, sizeof(dir))) {
    return NULL;
  }
  for (step = 0; step < 8; step++) {
    FILE* probe;
    snprintf(path, sizeof(path), "%s/spec/%s", dir, name);
    probe = fopen(path, "rb");
    if (NULL != probe) {
      fclose(probe);
      return path;
    }
    {
      char* slash = strrchr(dir, '/');
      if (NULL == slash || dir == slash) {
        break;
      }
      *slash = '\0';
    }
  }
  return NULL;
}

static void test_shape_mirror(void) {
  char* path = specpath("config-shape.json");
  FILE* f;
  long size;
  char* text;
  vxstn_val* shape;
  const vxstn_val* profile;
  const vxstn_val* apiblock;
  const vxstn_val* sdkblock;
  char* a;
  char* b;

  /* THE DRIFT GUARD: src/config_shape.h is a verbatim mirror of
     spec/config-shape.json, so the check is a byte compare. Regenerate
     with `make sync-shape` when the spec moves. */
  CHECK(NULL != path);
  if (NULL == path) {
    return;
  }
  f = fopen(path, "rb");
  CHECK(NULL != f);
  if (NULL == f) {
    return;
  }
  fseek(f, 0, SEEK_END);
  size = ftell(f);
  fseek(f, 0, SEEK_SET);
  text = (char*)malloc((size_t)size + 1);
  CHECK(1 == fread(text, (size_t)size, 1, f));
  text[size] = '\0';
  fclose(f);
  CHECK_STR(vxstn_config_shape_json(), text);
  free(text);

  /* A FRESH DEEP COPY every call: struct's validate consumes the spec
     it walks, so two calls must not hand back one tree. */
  {
    vxstn_val* one = vxstn_config_shape();
    vxstn_val* two = vxstn_config_shape();
    CHECK(one != two);
    a = vxstn_canonical(one);
    b = vxstn_canonical(two);
    CHECK_STR(a, b);
    free(a);
    free(b);
    vxstn_val_free(one);
    vxstn_val_free(two);
  }

  shape = vxstn_config_shape();
  profile = vxstn_map_get(vxstn_map_get(shape, "profiles"), "`$CHILD`");

  /* The two block specs are IDENTICAL: an api block and an sdk block
     take the same keys, and a difference between them would be a
     grammar that means one thing at one level and another at the
     other. */
  apiblock = vxstn_map_get(vxstn_map_get(profile, "api"), "`$CHILD`");
  sdkblock = vxstn_map_get(vxstn_map_get(profile, "sdk"), "`$CHILD`");
  a = vxstn_canonical(apiblock);
  b = vxstn_canonical(sdkblock);
  CHECK_STR(a, b);
  free(a);
  free(b);
  vxstn_val_free(shape);

  /* MERGE_SENSITIVE is exactly {"active"}, it is a block default, and
     every non-container block default is in it - the timing rule stated
     as an assertion rather than left to a reader to infer. */
  {
    vxstn_val* defaults = vxstn_block_defaults();
    size_t i;
    CHECK_STR(VXSTN_MERGE_SENSITIVE[0], "active");
    CHECK(NULL == VXSTN_MERGE_SENSITIVE[1]);
    CHECK(NULL != vxstn_map_get(defaults, "active"));
    for (i = 0; i < defaults->mlen; i++) {
      bool container = VXSTN_MAP == defaults->vals[i]->kind ||
                       VXSTN_LIST == defaults->vals[i]->kind;
      bool sensitive = 0 == strcmp("active", defaults->keys[i]);
      CHECK(container || sensitive);
    }
    vxstn_val_free(defaults);
  }
}

static void test_normalize_config(void) {
  const char* rawtext =
      "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"solar\":"
      "{\"feature\":{\"retry\":{\"retries\":3}}}}}}}";
  vxstn_val* raw = vxstn_parse_json(rawtext, NULL);
  char* before = vxstn_canonical(raw);
  vxstn_val* out = vxstn_normalize_config(raw);
  char* after = vxstn_canonical(raw);
  const vxstn_val* prof;
  const vxstn_val* block;

  /* NEVER MUTATES THE INPUT. */
  CHECK_STR(before, after);
  free(before);
  free(after);

  prof = vxstn_map_get(vxstn_map_get(out, "profiles"), "default");
  CHECK(NULL != vxstn_map_get(prof, "api"));
  CHECK(NULL != vxstn_map_get(prof, "feature"));
  CHECK_STR(vxstn_strval(vxstn_map_get(
                vxstn_list_get(vxstn_map_get(vxstn_map_get(prof, "secrets"),
                                             "providers"),
                               0),
                "kind")),
            "env");

  block = vxstn_map_get(vxstn_map_get(prof, "sdk"), "solar");
  CHECK(vxstn_map_get(block, "active")->b);
  /* A FEATURE NAMED IN THE CONFIG IS ONE YOU ARE ASKING FOR. */
  CHECK(vxstn_map_get(vxstn_map_get(vxstn_map_get(block, "feature"), "retry"),
                      "active")
            ->b);
  vxstn_val_free(out);
  vxstn_val_free(raw);

  /* A non-map is returned untouched, for validation to reject by
     path. */
  raw = vxstn_parse_json("[1]", NULL);
  out = vxstn_normalize_config(raw);
  CHECK(vxstn_is_list(out));
  vxstn_val_free(out);
  vxstn_val_free(raw);
}

static vxstn_error* validate_text(const char* text) {
  vxstn_val* raw = vxstn_parse_json(text, NULL);
  vxstn_val* normalized = vxstn_normalize_config(raw);
  vxstn_error* err = NULL;
  vxstn_val* out = vxstn_validate_config(normalized, &err);
  vxstn_val_free(out);
  vxstn_val_free(normalized);
  vxstn_val_free(raw);
  return err;
}

static void test_mode_refusal(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  char* msg = NULL;
  const char* code;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{"
      "\"blocked\":{\"policy\":{\"mode\":\"block\",\"hosts\":[\"api.good.example\"]}},"
      "\"recorded\":{\"policy\":{\"mode\":\"record\"}},"
      "\"replayed\":{\"policy\":{\"mode\":\"replay\"}},"
      "\"mocked\":{\"policy\":{\"mode\":\"mock\"}},"
      "\"livened\":{\"policy\":{\"mode\":\"live\"}},"
      "\"open\":{\"policy\":{\"hosts\":[\"api.good.example\"]}}}}}}";
  st = vxstn_station_new(&opts, NULL);
  CHECK(NULL != st);

  code = vxstn_mode_refusal(st, "blocked", &msg);
  CHECK_STR(code, "station_blocked");
  CHECK(NULL != msg && NULL != strstr(msg, "mode \"block\""));
  free(msg);

  CHECK_STR(vxstn_mode_refusal(st, "recorded", NULL), "station_no_proxy");
  CHECK_STR(vxstn_mode_refusal(st, "replayed", NULL), "station_no_proxy");
  CHECK_STR(vxstn_mode_refusal(st, "mocked", NULL), "station_no_proxy");
  CHECK(NULL == vxstn_mode_refusal(st, "livened", NULL));
  CHECK(NULL == vxstn_mode_refusal(st, "open", NULL));
  CHECK(NULL == vxstn_mode_refusal(st, "unconfigured", NULL));
  vxstn_station_free(st);
}

static void test_resolve_proxy(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_binding* binding;
  vxstn_error* err = NULL;
  vxstn_val* names;
  vxstn_val* out;
  vxstn_val* plan;
  int client = 0;

  setenv("TASKPAD_APIKEY", "sk-env", 1);
  setenv("SPARE_APIKEY", "sk-env", 1);
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{"
      "\"taskpad\":{\"resolve\":\"proxy\"},\"spare\":{\"resolve\":\"proxy\"}}}}}";
  st = vxstn_station_new(&opts, NULL);
  binding = vxstn_register(st, &client, TASKPAD_CONFIG, NULL, NULL, &err);
  CHECK(NULL != binding);
  CHECK_STR(binding->rung, "R2");
  CHECK_STR(vxstn_rung(st, "taskpad"), "R2");
  vxstn_binding_free(binding);

  names = vxstn_list();
  vxstn_list_push(names, vxstn_str("taskpad"));
  vxstn_list_push(names, vxstn_str("spare"));
  out = vxstn_warm(st, names);
  CHECK(0 == vxstn_map_get(out, "warmed")->len);
  CHECK(2 == vxstn_map_get(out, "missed")->len);
  vxstn_val_free(out);
  vxstn_val_free(names);

  /* An R2 instance gets the placeholder where the SDK placed none, and
     solo never puts a value in its place. */
  plan = vxstn_inject(st, "taskpad", true, "https://api.example.com/x", NULL, NULL, &err);
  CHECK(NULL != plan && NULL == err);
  CHECK_STR(vxstn_strval(vxstn_map_get(vxstn_map_get(plan, "headers"), "authorization")),
            "[station:taskpad]");
  CHECK(!vxstn_map_get(plan, "placed")->b);
  vxstn_val_free(plan);

  err = vxstn_solo_refusal(st, "taskpad", true, "https://api.example.com/x", NULL, NULL, NULL);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_no_proxy"));
  CHECK(NULL != err && NULL != strstr(err->message, "(resolve: proxy)"));
  vxstn_error_free(err);
  CHECK(NULL ==
        vxstn_solo_refusal(st, "taskpad", false, "https://api.example.com/x", NULL, NULL, NULL));
  vxstn_station_free(st);
  unsetenv("TASKPAD_APIKEY");
  unsetenv("SPARE_APIKEY");
}

static void test_config_text_with_an_unpaired_surrogate(void) {
  vxstn_open_opts opts;
  vxstn_error* err = NULL;
  vxstn_station* st;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = "{ \"station\": 1, \"profiles\": { \"x\\ud800\": {} } }";
  st = vxstn_station_new(&opts, &err);
  CHECK(NULL == st);
  CHECK(NULL != err);
  if (NULL != err) {
    CHECK_STR(err->code, "station_config_invalid");
    CHECK_STR(err->message, "station_config_invalid: station.json has an "
                            "unpaired surrogate escape in \"x\\ud800\"");
  }
  vxstn_error_free(err);
  vxstn_station_free(st);
}

static void test_validate_config(void) {
  vxstn_error* err;

  err = validate_text("{\"station\":1,\"profiles\":{\"default\":{\"sdk\":"
                      "{\"solar\":{}}}}}");
  CHECK(NULL == err);
  vxstn_error_free(err);

  /* EVERY ERROR AT ONCE, in encounter order. */
  err = validate_text("{\"station\":1,\"profiles\":{\"default\":{\"sdk\":"
                      "{\"a\":{\"bass\":1},\"b\":{\"tuba\":2}}}}}");
  CHECK(NULL != err);
  if (NULL != err) {
    CHECK_STR(err->code, "station_config_invalid");
    CHECK(NULL != strstr(err->message, "sdk.a: bass"));
    CHECK(NULL != strstr(err->message, "sdk.b: tuba"));
  }
  vxstn_error_free(err);

  /* The `plugin` -> `sdk` rename hint, on the error that rejects it. */
  err = validate_text("{\"station\":1,\"profiles\":{\"default\":{\"plugin\":{}}}}");
  CHECK(NULL != err && NULL != strstr(err->message, "rename `plugin` to `sdk`"));
  vxstn_error_free(err);

  /* station is reserved at every feature level. */
  err = validate_text("{\"station\":1,\"profiles\":{\"default\":{\"feature\":"
                      "{\"station\":{}}}}}");
  CHECK(NULL != err && 0 == strcmp(err->code, "station_feature_reserved"));
  vxstn_error_free(err);

  /* A credential-shaped key inside `options`, one level down. */
  err = validate_text("{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"solar\":"
                      "{\"options\":{\"deep\":{\"apikey\":\"v\"}}}}}}}");
  CHECK(NULL != err && 0 == strcmp(err->code, "station_config_secret"));
  CHECK(NULL != strstr(err->message, "options.deep.apikey"));
  vxstn_error_free(err);

  /* A `secret` holding a NAME is exempt; one holding a token is not. */
  err = validate_text("{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"solar\":"
                      "{\"secret\":\"acme_internal_billing_service.apikey\"}}}}}");
  CHECK(NULL == err);
  vxstn_error_free(err);

  err = validate_text("{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"solar\":"
                      "{\"secret\":\"550e8400e29b41d4a716446655440000\"}}}}}");
  CHECK(NULL != err && 0 == strcmp(err->code, "station_config_secret"));
  CHECK(NULL != strstr(err->message, "unbroken alphanumeric run of 24"));
  vxstn_error_free(err);

  /* struct ran in a locale of its own, and the thread has its own back. */
  CHECK(LC_GLOBAL_LOCALE == uselocale((locale_t)0));
}

/* ---- Stage 5: feature merge, order, composition, the 8.5 check ---- */

static void test_feature_merge(void) {
  const char* basetext =
      "{\"feature\":{\"retry\":{\"max\":1,\"wait\":100}},"
      "\"api\":{\"solar\":{\"feature\":{\"retry\":{\"max\":2}}}},"
      "\"sdk\":{\"solar$eu\":{\"feature\":{\"audit\":{\"sink\":{\"kind\":\"file\","
      "\"path\":\"/tmp/a\"}}}}}}";
  const char* overtext =
      "{\"feature\":{\"audit\":{\"sink\":{\"kind\":\"stdout\"}}}}";
  vxstn_val* base = vxstn_parse_json(basetext, NULL);
  vxstn_val* overlay = vxstn_parse_json(overtext, NULL);
  vxstn_val* sources = vxstn_feature_sources(base, overlay, "solar", "solar$eu");
  vxstn_val* merged = vxstn_merge_features(sources);
  char* json;

  /* Six sources, always, so the provenance labels line up. */
  CHECK(6 == sources->len);

  json = vxstn_canonical(merged);
  /* Per key within a feature (max from the api block, wait from the
     profile level), and a map-valued option REPLACES wholesale - the
     depth boundary. */
  CHECK_STR(json, "{\"audit\":{\"sink\":{\"kind\":\"stdout\"}},"
                  "\"retry\":{\"max\":2,\"wait\":100}}");
  free(json);
  vxstn_val_free(merged);
  vxstn_val_free(sources);
  vxstn_val_free(base);
  vxstn_val_free(overlay);
}

static char* ordernames(const char* mergedtext, vxstn_error** err) {
  vxstn_val* merged = vxstn_parse_json(mergedtext, NULL);
  vxstn_val* ordered = vxstn_resolve_order(merged, err);
  vxstn_sb sb;
  size_t i;

  vxstn_val_free(merged);
  if (NULL == ordered) {
    return NULL;
  }
  if (NULL != err) {
    vxstn_error* pin = vxstn_check_pin(ordered);
    if (NULL != pin) {
      *err = pin;
      vxstn_val_free(ordered);
      return NULL;
    }
  }
  vxstn_sb_init(&sb);
  for (i = 0; i < ordered->len; i++) {
    vxstn_sb_put(&sb, 0 == i ? "" : ",");
    vxstn_sb_put(&sb, vxstn_strval(vxstn_map_get(ordered->items[i], "name")));
  }
  vxstn_val_free(ordered);
  return sb.buf;
}

static void test_feature_order(void) {
  vxstn_error* err = NULL;
  char* names;

  /* Bands: lower is outermost, and the default bands are today's
     nesting expressed in the new model. */
  names = ordernames("{\"debug\":{},\"station\":{},\"test\":{}}", &err);
  CHECK_STR(names, "debug,station,test");
  free(names);

  /* Constraints beat bands. */
  names = ordernames("{\"x\":{\"order\":{\"band\":10}},"
                     "\"y\":{\"order\":{\"after\":\"x\",\"band\":1}}}",
                     &err);
  CHECK_STR(names, "x,y");
  free(names);

  /* A constraint naming an ABSENT feature is satisfied vacuously. */
  names = ordernames("{\"a\":{\"order\":{\"after\":\"ghost\"}},\"b\":{}}", &err);
  CHECK_STR(names, "a,b");
  free(names);

  /* Inactive entries are excluded, not ordered. */
  names = ordernames("{\"a\":{},\"b\":{\"active\":false}}", &err);
  CHECK_STR(names, "a");
  free(names);

  /* A cycle is an error naming the sorted stuck set. */
  err = NULL;
  names = ordernames("{\"a\":{\"order\":{\"after\":\"b\"}},"
                     "\"b\":{\"order\":{\"after\":\"a\"}}}",
                     &err);
  CHECK(NULL == names);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_feature_order"));
  CHECK(NULL != err && NULL != strstr(err->message, "form a cycle among [a, b]"));
  vxstn_error_free(err);

  /* THE PIN IS INNERMOST: immediately outside the base transport. */
  err = NULL;
  names = ordernames("{\"station\":{\"order\":{\"band\":0}},\"test\":{},"
                     "\"wrap\":{\"order\":{\"band\":150}}}",
                     &err);
  CHECK(NULL == names);
  CHECK(NULL != err && NULL != strstr(err->message, "pinned innermost"));
  vxstn_error_free(err);

  /* ...and last when there is no base transport. */
  err = NULL;
  names = ordernames("{\"retry\":{},\"station\":{}}", &err);
  CHECK_STR(names, "retry,station");
  free(names);
}

/* W8.4: the ref grammar, the feature order and the option ladder are
   voxgig/plugin's. These hold station's side of each call. */

static void test_plugin_orders_a_name_outside_the_ref_grammar(void) {
  vxstn_error* err = NULL;
  char* names;

  vxstn_order_forget();
  names = ordernames("{\"two words\":{\"order\":{\"after\":\"Cache!\"}},\"Cache!\":{},"
                     "\"retry\":{\"order\":{\"before\":\"two words\"}}}",
                     NULL);
  CHECK_STR(names, "Cache!,retry,two words");
  free(names);

  /* A constraint names one feature, and not every ref that shares its
     name. */
  names = ordernames("{\"cache$eu\":{},\"log\":{\"order\":{\"before\":\"cache\"}},"
                     "\"cache\":{}}",
                     NULL);
  CHECK_STR(names, "cache$eu,log,cache");
  free(names);

  names = ordernames("{\"x y\":{\"order\":{\"after\":\"z!\"}},"
                     "\"z!\":{\"order\":{\"after\":\"x y\"}}}",
                     &err);
  CHECK(NULL == names);
  CHECK(NULL != err);
  if (NULL != err) {
    CHECK_STR(err->code, "station_feature_order");
    CHECK_STR(err->message, "station_feature_order: feature ordering constraints "
                            "form a cycle among [x y, z!]");
    vxstn_error_free(err);
  }
  free(names);
}

static void banded(vxstn_val* merged, const char* name, double band) {
  vxstn_val* entry = vxstn_map();
  vxstn_val* order = vxstn_map();
  vxstn_map_set(order, "band", vxstn_num(band));
  vxstn_map_set(entry, "order", order);
  vxstn_map_set(merged, name, entry);
}

static void test_plugin_orders_a_band_by_its_value_and_keeps_it(void) {
  static const char* const WANT[] = {"cache", "trace", "minus", "flat", "log", "soon",
                                     "late",  "retry", "station", "test", "far"};
  static const double BAND[] = {-3.0, 0.0, 0.0, 0.0, 0.0, 0.3,
                                0.1 + 0.2, 0.5, 100.0, 200.0, 1e12};
  vxstn_val* merged = vxstn_map();
  vxstn_val* ordered;
  size_t i;

  vxstn_order_forget();
  banded(merged, "far", 1e12);
  vxstn_map_set(merged, "test", vxstn_map());
  vxstn_map_set(merged, "station", vxstn_map());
  banded(merged, "retry", 0.5);
  banded(merged, "late", 0.1 + 0.2);
  banded(merged, "soon", 0.3);
  banded(merged, "trace", 0.0);
  banded(merged, "minus", -0.0);
  banded(merged, "flat", 0.0);
  vxstn_map_set(merged, "log", vxstn_map());
  banded(merged, "cache", -3.0);

  ordered = vxstn_resolve_order(merged, NULL);
  CHECK(NULL != ordered && 11 == ordered->len);
  for (i = 0; NULL != ordered && i < ordered->len && i < 11; i++) {
    const vxstn_val* row = ordered->items[i];
    const vxstn_val* band = vxstn_map_get(row, "band");
    CHECK_STR(vxstn_strval(vxstn_map_get(row, "name")), WANT[i]);
    CHECK(NULL != band && VXSTN_NUM == band->kind && BAND[i] == band->num);
  }
  CHECK(0.3 < 0.1 + 0.2);
  vxstn_val_free(ordered);
  vxstn_val_free(merged);
}

static void test_plugin_orders_a_feature_freed_late_by_its_place(void) {
  vxstn_sb text;
  vxstn_sb want;
  char* names;
  int i;

  vxstn_order_forget();
  /* `first` waits for `early`, then goes ahead of `second`, declared
     after it. */
  names = ordernames("{\"first\":{\"order\":{\"after\":\"early\"}},\"second\":{},"
                     "\"early\":{\"order\":{\"band\":-1}}}",
                     NULL);
  CHECK_STR(names, "early,first,second");
  free(names);

  /* Past nine features a position is two digits long. */
  vxstn_sb_init(&text);
  vxstn_sb_init(&want);
  vxstn_sb_put(&text, "{");
  for (i = 0; i < 12; i++) {
    vxstn_sb_putf(&text, "%s\"n%d\":{}", 0 == i ? "" : ",", i);
    vxstn_sb_putf(&want, "%sn%d", 0 == i ? "" : ",", i);
  }
  vxstn_sb_put(&text, "}");
  names = ordernames(text.buf, NULL);
  CHECK_STR(names, want.buf);
  free(names);
  free(text.buf);
  free(want.buf);
}

/* How many times plugin's sort is asked for `mergedtext`, and the order
   it gives, into `names`, which the caller frees. */
static size_t asksfor(const char* mergedtext, char** names) {
  size_t before = vxstn_order_asks();
  *names = ordernames(mergedtext, NULL);
  return vxstn_order_asks() - before;
}

static void test_plugin_is_asked_an_order_once(void) {
  char* names;

  vxstn_order_forget();
  CHECK(1 == asksfor("{\"late\":{\"order\":{\"after\":\"soon\"}},\"soon\":{},\"last\":{}}",
                     &names));
  CHECK_STR(names, "soon,late,last");
  free(names);
  CHECK(0 == asksfor("{\"late\":{\"order\":{\"after\":\"soon\"}},\"soon\":{},\"last\":{}}",
                     &names));
  CHECK_STR(names, "soon,late,last");
  free(names);

  /* Forgotten, it is asked again. */
  vxstn_order_forget();
  CHECK(1 == asksfor("{\"late\":{\"order\":{\"after\":\"soon\"}},\"soon\":{},\"last\":{}}",
                     &names));
  CHECK_STR(names, "soon,late,last");
  free(names);
}

static void test_plugin_order_kept_is_a_question_and_no_name(void) {
  vxstn_val* merged;
  vxstn_val* ordered;
  size_t asks;
  char* names;

  vxstn_order_forget();
  CHECK(1 == asksfor("{\"late\":{\"order\":{\"band\":5}},\"soon\":{\"order\":{\"band\":1}},"
                     "\"last\":{\"order\":{\"after\":\"late\"}}}",
                     &names));
  CHECK_STR(names, "soon,late,last");
  free(names);

  /* Other names, other bands in the same order, other entries: the
     same question, and each row is this call's own. */
  merged = vxstn_parse_json(
      "{\"x y\":{\"order\":{\"band\":70.5},\"kept\":1},"
      "\"z!\":{\"order\":{\"band\":1.5},\"kept\":2},"
      "\"w\":{\"order\":{\"after\":[\"x y\",\"gone\"]},\"kept\":3}}",
      NULL);
  asks = vxstn_order_asks();
  ordered = vxstn_resolve_order(merged, NULL);
  CHECK(asks == vxstn_order_asks());
  CHECK(NULL != ordered && 3 == ordered->len);
  if (NULL != ordered && 3 == ordered->len) {
    CHECK_STR(vxstn_strval(vxstn_map_get(ordered->items[0], "name")), "z!");
    CHECK_STR(vxstn_strval(vxstn_map_get(ordered->items[1], "name")), "x y");
    CHECK_STR(vxstn_strval(vxstn_map_get(ordered->items[2], "name")), "w");
    CHECK(1.5 == vxstn_map_get(ordered->items[0], "band")->num);
    CHECK(70.5 == vxstn_map_get(ordered->items[1], "band")->num);
    CHECK(0 == vxstn_map_get(ordered->items[2], "band")->i);
    CHECK(2 == vxstn_map_get(vxstn_map_get(ordered->items[0], "entry"), "kept")->i);
    CHECK(1 == vxstn_map_get(vxstn_map_get(ordered->items[1], "entry"), "kept")->i);
    CHECK(3 == vxstn_map_get(vxstn_map_get(ordered->items[2], "entry"), "kept")->i);
  }
  vxstn_val_free(ordered);
  vxstn_val_free(merged);
}

static void test_plugin_order_asks_again_for_each_part_of_a_question(void) {
  /* No two are one question: a feature more, a band, an `after`, a
     `before`, the feature that holds it, the one it names. */
  static const char* const asked[][2] = {
      {"{\"a\":{},\"b\":{}}", "a,b"},
      {"{\"a\":{},\"b\":{},\"c\":{}}", "a,b,c"},
      {"{\"a\":{\"order\":{\"band\":9}},\"b\":{},\"c\":{}}", "b,c,a"},
      {"{\"a\":{\"order\":{\"band\":9}},\"b\":{\"order\":{\"band\":9}},\"c\":{}}", "c,a,b"},
      {"{\"a\":{\"order\":{\"after\":\"c\"}},\"b\":{},\"c\":{}}", "b,c,a"},
      {"{\"a\":{\"order\":{\"before\":\"c\"}},\"b\":{},\"c\":{}}", "a,b,c"},
      {"{\"a\":{},\"b\":{\"order\":{\"before\":\"c\"}},\"c\":{}}", "a,b,c"},
      {"{\"a\":{},\"b\":{\"order\":{\"after\":\"c\"}},\"c\":{}}", "a,c,b"},
      {"{\"a\":{},\"b\":{\"order\":{\"after\":\"a\"}},\"c\":{}}", "a,b,c"},
      {"{\"a\":{},\"b\":{\"order\":{\"after\":[\"a\",\"c\"]}},\"c\":{}}", "a,c,b"},
      {"{\"a\":{},\"b\":{\"order\":{\"after\":\"a\",\"before\":\"c\"}},\"c\":{}}", "a,b,c"},
      {"{\"a\":{},\"b\":{},\"c\":{\"order\":{\"before\":[\"a\",\"b\"]}}}", "c,a,b"},
      {"{\"a\":{},\"b\":{},\"c\":{\"order\":{\"before\":\"b\"}}}", "a,c,b"}};
  size_t count = sizeof(asked) / sizeof(asked[0]);
  size_t i;
  char* names;

  vxstn_order_forget();
  for (i = 0; i < count; i++) {
    CHECK(1 == asksfor(asked[i][0], &names));
    CHECK_STR(names, asked[i][1]);
    free(names);
  }
  /* ...and each is still its own answer once all are kept. */
  for (i = 0; i < count; i++) {
    CHECK(0 == asksfor(asked[i][0], &names));
    CHECK_STR(names, asked[i][1]);
    free(names);
  }
}

static void test_plugin_order_keeps_a_cycle_and_names_this_call(void) {
  vxstn_error* err = NULL;
  size_t asks;
  char* names;

  vxstn_order_forget();
  asks = vxstn_order_asks();
  names = ordernames("{\"b\":{\"order\":{\"after\":\"a\"}},\"a\":{\"order\":{\"after\":\"b\"}},"
                     "\"free\":{}}",
                     &err);
  CHECK(NULL == names && NULL != err);
  CHECK(asks + 1 == vxstn_order_asks());
  if (NULL != err) {
    CHECK_STR(err->message,
              "station_feature_order: feature ordering constraints form a cycle among [a, b]");
  }
  vxstn_error_free(err);
  err = NULL;

  names = ordernames("{\"y\":{\"order\":{\"after\":\"x\"}},\"x\":{\"order\":{\"after\":\"y\"}},"
                     "\"loose\":{}}",
                     &err);
  CHECK(NULL == names && NULL != err);
  CHECK(asks + 1 == vxstn_order_asks());
  if (NULL != err) {
    CHECK_STR(err->message,
              "station_feature_order: feature ordering constraints form a cycle among [x, y]");
  }
  vxstn_error_free(err);
}

/* 2^53 + 1, the first integer a double cannot hold, and the double the
 * canonical writes for it. */
#define BEYOND_A_DOUBLE "9007199254740993"
#define NEAREST_DOUBLE "9007199254740992"

static void test_plugin_ladder_hands_a_value_back_as_given(void) {
  vxstn_error* err = NULL;
  vxstn_val* config = vxstn_parse_json(
      "{\"station\":1,\"profiles\":{"
      "\"default\":{\"api\":{\"taskpad\":{\"base\":\"https://base.example\","
      "\"options\":{\"big\":1,\"kept\":\"base\"}}}},"
      "\"live\":{\"sdk\":{\"taskpad\":{\"options\":{\"big\":" BEYOND_A_DOUBLE ","
      "\"nested\":{\"big\":-" BEYOND_A_DOUBLE ",\"none\":null,"
      "\"list\":[" BEYOND_A_DOUBLE ",null,{\"half\":1.5}]}}}}}}}",
      NULL);
  vxstn_val* profile = vxstn_resolve_profile(config, "live", &err);
  const vxstn_val* block = vxstn_map_get(vxstn_map_get(profile, "sdk"), "taskpad");
  const vxstn_val* options = vxstn_map_get(block, "options");
  const vxstn_val* big = vxstn_map_get(options, "big");
  const vxstn_val* nested = vxstn_map_get(options, "nested");
  const vxstn_val* minus = vxstn_map_get(nested, "big");
  const vxstn_val* first = vxstn_list_get(vxstn_map_get(nested, "list"), 0);
  char* json = vxstn_canonical(options);

  CHECK(NULL == err);
  CHECK(NULL != big && VXSTN_NUM == big->kind && big->isint &&
        INT64_C(9007199254740993) == big->i);
  CHECK(NULL != minus && minus->isint && -INT64_C(9007199254740993) == minus->i);
  CHECK(NULL != first && first->isint && INT64_C(9007199254740993) == first->i);
  /* The overlay's options take the place of the base's, whole. */
  CHECK_STR(json, "{\"big\":" NEAREST_DOUBLE ",\"nested\":{\"big\":-" NEAREST_DOUBLE
                  ",\"list\":[" NEAREST_DOUBLE ",null,{\"half\":1.5}],\"none\":null}}");
  CHECK_STR(vxstn_strval(vxstn_map_get(block, "base")), "https://base.example");
  free(json);

  /* The api level is a report of its own, and holds no instance's block. */
  json = vxstn_canonical(vxstn_map_get(vxstn_map_get(profile, "api"), "taskpad"));
  CHECK_STR(json, "{\"base\":\"https://base.example\","
                  "\"options\":{\"big\":1,\"kept\":\"base\"}}");
  free(json);

  vxstn_error_free(err);
  vxstn_val_free(profile);
  vxstn_val_free(config);
}

static void test_plugin_ladder_refuses_a_key_no_ref_can_be(void) {
  static const char* const KIND[] = {"sdk", "api"};
  static const char* const KEY[] = {"bad key", "a b"};
  size_t i;

  for (i = 0; i < 2; i++) {
    vxstn_error* err = NULL;
    vxstn_sb text;
    vxstn_sb want;
    vxstn_val* config;
    vxstn_val* profile;

    vxstn_sb_init(&text);
    vxstn_sb_init(&want);
    vxstn_sb_putf(&text, "{\"station\":1,\"profiles\":{\"default\":{\"%s\":{\"%s\":{}}}}}",
                  KIND[i], KEY[i]);
    vxstn_sb_putf(&want, "station_instance_api: profile \"default\" %s \"%s\"", KIND[i],
                  KEY[i]);
    config = vxstn_parse_json(text.buf, NULL);

    /* Resolved without validation, which would have refused the key first. */
    profile = vxstn_resolve_profile(config, "default", &err);
    CHECK(NULL == profile);
    CHECK(NULL != err);
    if (NULL != err) {
      CHECK_STR(err->code, "station_instance_api");
      CHECK(0 == strncmp(err->message, want.buf, want.len));
      vxstn_error_free(err);
    }
    vxstn_val_free(profile);
    vxstn_val_free(config);
    free(text.buf);
    free(want.buf);
  }
}

static void test_plugin_ladder_skips_a_block_that_is_no_map(void) {
  vxstn_error* err = NULL;
  vxstn_val* config = vxstn_parse_json(
      "{\"station\":1,\"profiles\":{\"default\":{"
      "\"api\":{\"taskpad\":7,\"other\":{\"base\":\"https://other.example\"}},"
      "\"sdk\":{\"taskpad\":\"x\",\"taskpad$a\":{\"secret\":\"pad.key\"},\"other\":[]}}}}",
      NULL);
  vxstn_val* profile = vxstn_resolve_profile(config, "default", &err);
  const vxstn_val* sdk = vxstn_map_get(profile, "sdk");
  char* json = vxstn_canonical(vxstn_map_get(profile, "api"));

  CHECK(NULL == err);
  CHECK_STR(json, "{\"other\":{\"base\":\"https://other.example\"},\"taskpad\":{}}");
  free(json);
  /* It resolves as a block that sets nothing, defaults and all. */
  CHECK(vxstn_is_map(vxstn_map_get(sdk, "taskpad")));
  CHECK(NULL == vxstn_map_get(vxstn_map_get(sdk, "taskpad"), "secret"));
  CHECK_STR(vxstn_strval(vxstn_map_get(vxstn_map_get(sdk, "taskpad$a"), "secret")), "pad.key");
  CHECK_STR(vxstn_strval(vxstn_map_get(vxstn_map_get(sdk, "other"), "base")),
            "https://other.example");

  vxstn_error_free(err);
  vxstn_val_free(profile);
  vxstn_val_free(config);
}

/* Whether a shape node admits a map: `$MAP`, a literal map, or a `$NOF`
   with such an alternative after its count. */
static bool mapish(const vxstn_val* node) {
  size_t i;
  if (vxstn_is_str(node)) {
    return 0 == strcmp("`$MAP`", vxstn_strval(node));
  }
  if (vxstn_is_map(node)) {
    return true;
  }
  if (!vxstn_is_list(node) || 0 == node->len || !vxstn_is_str(node->items[0]) ||
      0 != strcmp("`$NOF`", vxstn_strval(node->items[0]))) {
    return false;
  }
  for (i = 2; i < node->len; i++) {
    if (mapish(node->items[i])) {
      return true;
    }
  }
  return false;
}

static void test_plugin_ladder_replaces_every_map_valued_block_key(void) {
  vxstn_val* shape = vxstn_config_shape();
  vxstn_val* replaces = vxstn_block_shape();
  const vxstn_val* block = vxstn_map_get(
      vxstn_map_get(vxstn_map_get(vxstn_map_get(shape, "profiles"), "`$CHILD`"), "sdk"),
      "`$CHILD`");
  size_t i, want = 0;

  CHECK(vxstn_is_map(block) && vxstn_is_map(replaces));
  /* Plugin merges a map deeply unless the shape says otherwise, so a
     map-valued key missing here would widen an overlay silently. */
  for (i = 0; vxstn_is_map(block) && i < block->mlen; i++) {
    if (mapish(block->vals[i])) {
      char* directive = vxstn_canonical(vxstn_map_get(replaces, block->keys[i]));
      CHECK_STR(directive, "{\"$MERGE\":\"replace\"}");
      free(directive);
      want++;
    }
  }
  CHECK(0 < want && vxstn_is_map(replaces) && want == replaces->mlen);
  vxstn_val_free(replaces);
  vxstn_val_free(shape);
}

static void test_compose_and_check(void) {
  vxstn_val* merged = vxstn_parse_json(
      "{\"retry\":{\"active\":true,\"max\":2,\"order\":{\"band\":5}}}", NULL);
  vxstn_val* ordered = vxstn_resolve_order(merged, NULL);
  vxstn_val* composed = vxstn_compose_features(ordered);
  vxstn_val* config = vxstn_parse_json(
      "{\"main\":{\"name\":\"Solar\",\"slug\":\"solar\",\"version\":\"1\","
      "\"target\":\"c\"},\"feature\":{\"retry\":{\"options\":{\"max\":3},"
      "\"strict\":true,\"transport\":\"base\"}}}",
      NULL);
  vxstn_val* descriptor = vxstn_normalize_descriptor(config, NULL, NULL);
  vxstn_val* faults;
  char* json;

  /* The ARRAY FORM the constructor takes, with the reserved keys
     dropped: they are not options. */
  json = vxstn_canonical(composed);
  CHECK_STR(json, "[{\"active\":true,\"max\":2,\"name\":\"retry\"}]");
  free(json);

  /* design 7.4: the descriptor carries the feature's declared schema
     and its transport role. */
  {
    const vxstn_val* row = vxstn_list_get(vxstn_map_get(descriptor, "features"), 0);
    CHECK_STR(vxstn_strval(vxstn_map_get(row, "transport")), "base");
    CHECK(3 == vxstn_map_get(vxstn_map_get(row, "options"), "max")->i);
    CHECK(vxstn_map_get(row, "strict")->b);
  }

  /* Known option, right kind: no fault. */
  faults = vxstn_check_features(merged, descriptor);
  CHECK(0 == faults->len);
  vxstn_val_free(faults);

  /* A typo'd option name, on a strict feature. */
  {
    vxstn_val* typo = vxstn_parse_json("{\"retry\":{\"retires\":5}}", NULL);
    faults = vxstn_check_features(typo, descriptor);
    CHECK(1 == faults->len);
    CHECK_STR(vxstn_strval(vxstn_map_get(faults->items[0], "code")),
              "station_feature_option");
    CHECK(NULL != strstr(vxstn_strval(vxstn_map_get(faults->items[0], "message")),
                         "declares no option \"retires\""));
    vxstn_val_free(faults);
    vxstn_val_free(typo);
  }

  /* A kind mismatch on a declared option. */
  {
    vxstn_val* wrong = vxstn_parse_json("{\"retry\":{\"max\":\"two\"}}", NULL);
    faults = vxstn_check_features(wrong, descriptor);
    CHECK(1 == faults->len);
    CHECK(NULL != strstr(vxstn_strval(vxstn_map_get(faults->items[0], "message")),
                         "expects number, but found string"));
    vxstn_val_free(faults);
    vxstn_val_free(wrong);
  }

  /* A feature the SDK does not declare at all. */
  {
    vxstn_val* unknown = vxstn_parse_json("{\"nope\":{}}", NULL);
    faults = vxstn_check_features(unknown, descriptor);
    CHECK(1 == faults->len);
    CHECK_STR(vxstn_strval(vxstn_map_get(faults->items[0], "code")),
              "station_feature_unknown");
    vxstn_val_free(faults);
    vxstn_val_free(unknown);
  }

  vxstn_val_free(descriptor);
  vxstn_val_free(config);
  vxstn_val_free(composed);
  vxstn_val_free(ordered);
  vxstn_val_free(merged);
}

/* ---- Stage 5: the factory table and the package validator ---- */

static const char* SOLAR_CONFIG =
    "{\"main\":{\"name\":\"Solar\",\"slug\":\"solar\",\"version\":\"1.0.0\","
    "\"target\":\"c\"},"
    "\"feature\":{\"retry\":{\"options\":{\"max\":3,\"wait\":100},\"strict\":true},"
    "\"log\":{\"options\":{}},"
    "\"ratelimit\":{\"options\":{\"rate\":1,\"burst\":1}}},"
    "\"options\":{\"base\":\"https://solar.example.com\","
    "\"auth\":{\"prefix\":\"Bearer \"}}}";

typedef struct {
  char* instance;
  vxstn_val* options;
} fake_client;

static fake_client* LAST_CLIENT = NULL;
static int CONSTRUCTED = 0;

/* A generated C SDK's constructor, in miniature: it takes the options
   station composed and binds through the ambient station, exactly as
   the generated feature/station.c adapter does. */
/* One entry of options.feature, read as a generated SDK reads it: from
   sdkgen's ordered list by name, or from a map by key. Borrowed. */
static const vxstn_val* feature_entry(const vxstn_val* options, const char* name) {
  const vxstn_val* feature = vxstn_map_get(options, "feature");
  size_t i;
  for (i = 0; vxstn_is_list(feature) && i < feature->len; i++) {
    if (0 == strcmp(name, vxstn_strval(vxstn_map_get(feature->items[i], "name")))) {
      return feature->items[i];
    }
  }
  return vxstn_map_get(feature, name);
}

/* What a generated make_options hands its features: the list as a map by
   name, the list's own order aside. Canonical JSON, owned. */
/* The station feature's own options, from either form of
   options.feature, as the generated feature hands them to registration. */
static char* feature_json(const vxstn_val* options) {
  const vxstn_val* feature = vxstn_map_get(options, "feature");
  size_t i;
  for (i = 0; vxstn_is_list(feature) && i < feature->len; i++) {
    if (0 == strcmp("station", vxstn_strval(vxstn_map_get(feature->items[i], "name")))) {
      return vxstn_canonical(feature->items[i]);
    }
  }
  return vxstn_canonical(vxstn_is_map(feature) ? vxstn_map_get(feature, "station") : NULL);
}

/* "a,b,c" from the entry names of a list-form feature. */
static void feature_order(const vxstn_val* options, char* buf, size_t size) {
  const vxstn_val* feature = vxstn_map_get(options, "feature");
  size_t i;
  buf[0] = '\0';
  for (i = 0; vxstn_is_list(feature) && i < feature->len; i++) {
    if (0 < i) {
      strncat(buf, ",", size - strlen(buf) - 1);
    }
    strncat(buf, vxstn_strval(vxstn_map_get(feature->items[i], "name")), size - strlen(buf) - 1);
  }
}

static void* fake_construct(const vxstn_val* options, void* ud) {
  fake_client* c = (fake_client*)calloc(1, sizeof(fake_client));
  vxstn_station* st = vxstn_current();
  char* fjson = feature_json(options);
  char* ojson = vxstn_canonical(options);
  vxstn_binding* binding = vxstn_register(st, c, SOLAR_CONFIG, ojson, fjson, NULL);
  (void)ud;
  c->options = vxstn_clone(options);
  c->instance = vxstn_sdup(NULL == binding ? "" : binding->plugin);
  vxstn_binding_free(binding);
  free(ojson);
  free(fjson);
  CONSTRUCTED++;
  LAST_CLIENT = c;
  return c;
}

static void fake_free(void* client) {
  fake_client* c = (fake_client*)client;
  if (NULL == c) {
    return;
  }
  free(c->instance);
  vxstn_val_free(c->options);
  free(c);
}

static const char* JOPLIN_CONFIG =
    "{\"main\":{\"name\":\"Joplin\",\"slug\":\"joplin\",\"version\":\"1.0.0\","
    "\"target\":\"c\"},"
    "\"feature\":{\"test\":{\"options\":{\"active\":false},"
    "\"optspec\":{\"entity\":\"`$MAP`\",\"net\":\"`$MAP`\"},"
    "\"strict\":false,\"transport\":\"base\"},"
    "\"retry\":{\"options\":{\"retries\":2}}},"
    "\"options\":{\"base\":\"http://localhost:41184\"}}";

static void* joplin_construct(const vxstn_val* options, void* ud) {
  fake_client* c = (fake_client*)calloc(1, sizeof(fake_client));
  char* fjson = feature_json(options);
  char* ojson = vxstn_canonical(options);
  vxstn_binding* binding =
      vxstn_register(vxstn_current(), c, JOPLIN_CONFIG, ojson, fjson, NULL);
  (void)ud;
  c->options = vxstn_clone(options);
  c->instance = vxstn_sdup(NULL == binding ? "" : binding->plugin);
  vxstn_binding_free(binding);
  free(ojson);
  free(fjson);
  return c;
}

static void test_optspec_and_strict(void) {
  vxstn_val* config = vxstn_parse_json(JOPLIN_CONFIG, NULL);
  vxstn_val* descriptor = vxstn_normalize_descriptor(config, NULL, NULL);
  vxstn_val* accepted = vxstn_parse_json(
      "{\"test\":{\"active\":true,\"entity\":{\"note\":{}},\"net\":{\"offline\":true}},"
      "\"retry\":{\"retires\":5}}",
      NULL);
  vxstn_val* refused = vxstn_parse_json("{\"test\":{\"net\":\"offline\"}}", NULL);
  vxstn_val* faults;

  /* optspec keys are declared, and a feature with no `strict` is open. */
  faults = vxstn_check_features(accepted, descriptor);
  CHECK(0 == faults->len);
  vxstn_val_free(faults);

  faults = vxstn_check_features(refused, descriptor);
  CHECK(1 == faults->len);
  CHECK(1 == faults->len &&
        NULL != strstr(vxstn_strval(vxstn_map_get(faults->items[0], "message")),
                       "expects map, but found string"));
  vxstn_val_free(faults);

  /* The value is shown as written, its names in their own order. */
  vxstn_val_free(refused);
  refused = vxstn_parse_json("{\"test\":{\"net\":[{\"b\":1,\"a\":2}]}}", NULL);
  faults = vxstn_check_features(refused, descriptor);
  CHECK(1 == faults->len &&
        NULL != strstr(vxstn_strval(vxstn_map_get(faults->items[0], "message")),
                       "found list: [{\"b\":1,\"a\":2}]"));
  vxstn_val_free(faults);

  vxstn_val_free(refused);
  vxstn_val_free(accepted);
  vxstn_val_free(descriptor);
  vxstn_val_free(config);
}

static void test_declarative_optspec(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config;
  void* client;

  vxstn_reset_factories();
  vxstn_reset();

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"joplin\":"
                     "{\"feature\":{\"test\":{\"active\":true,"
                     "\"entity\":{\"note\":{}}}}}}}}}";
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);

  config = vxstn_parse_json(JOPLIN_CONFIG, NULL);
  vxstn_provide("joplin", joplin_construct, NULL, config, NULL);

  client = vxstn_sdk(st, "joplin", &err);
  CHECK(NULL != client && NULL == err);
  vxstn_error_free(err);

  vxstn_val_free(config);
  vxstn_reset_factories();
  vxstn_station_free(st);
  fake_free(client);
  vxstn_reset();
}

/* The corpus is JSON text, so it cannot carry these bytes. */
static void test_parse_config_reads_utf8(void) {
  static const char* const bad[] = {"\xE9", "\xC0\xAF", "\xED\xA0\x80", "\xF4\x90\x80\x80",
                                    "\xF0\x9F\x98"};
  char text[160];
  vxstn_error* err = NULL;
  vxstn_val* config;
  size_t i;

  config = vxstn_parse_config("{\"note\": \"\xC3\xA9\xF0\x9F\x98\x80\"}", &err);
  CHECK(NULL != config && NULL == err);
  CHECK_STR(vxstn_strval(vxstn_map_get(config, "note")), "\xC3\xA9\xF0\x9F\x98\x80");
  vxstn_val_free(config);

  for (i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
    snprintf(text, sizeof(text), "{\"note\": \"%s\"}", bad[i]);
    err = NULL;
    CHECK(NULL == vxstn_parse_config(text, &err));
    CHECK(NULL != err && 0 == strcmp(err->code, "station_config_invalid"));
    CHECK_STR(NULL == err ? "" : err->message, "station_config_invalid: station.json is not UTF-8");
    vxstn_error_free(err);
  }

  err = NULL;
  CHECK(NULL == vxstn_parse_config("\xEF\xBB\xBF{\"note\": \"ok\"}", &err));
  CHECK(NULL != err && NULL != strstr(err->message, " is not valid JSON: "));
  vxstn_error_free(err);
}

static void test_options_named(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* extra = vxstn_parse_json("{\"suffix\":\".json\"}", NULL);
  vxstn_val* named;
  vxstn_val* unnamed;

  vxstn_reset();
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"notes\":"
                     "{\"base\":\"http://127.0.0.1:9\",\"options\":{\"headers\":"
                     "{\"x-api-version\":\"2022-06-28\"},\"prefix\":\"/v1\"}}}}}}";
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);

  named = vxstn_options(st, "notes", extra);
  CHECK_STR(vxstn_strval(vxstn_map_get(named, "base")), "http://127.0.0.1:9");
  CHECK_STR(vxstn_strval(vxstn_map_get(vxstn_map_get(named, "headers"), "x-api-version")),
            "2022-06-28");
  CHECK_STR(vxstn_strval(vxstn_map_get(named, "prefix")), "/v1");
  CHECK_STR(vxstn_strval(vxstn_map_get(named, "suffix")), ".json");

  unnamed = vxstn_options(st, NULL, extra);
  CHECK(NULL == vxstn_map_get(unnamed, "headers"));
  CHECK_STR(vxstn_strval(vxstn_map_get(unnamed, "suffix")), ".json");

  vxstn_val_free(unnamed);
  vxstn_val_free(named);
  vxstn_val_free(extra);
  vxstn_station_free(st);
  vxstn_reset();
}

static void test_options_top_level_names(void) {
  static const char* const forms[] = {"{\"instance\":\"notes$eu\",\"suffix\":\".json\"}",
                                      "{\"as\":\"notes$eu\",\"suffix\":\".json\"}"};
  static const char* const notes =
      "{\"main\":{\"name\":\"Notes\",\"slug\":\"notes\",\"version\":\"1.0.0\","
      "\"target\":\"c\"},\"options\":{\"base\":\"http://127.0.0.1:9\"}}";
  size_t i;
  for (i = 0; i < sizeof(forms) / sizeof(forms[0]); i++) {
    vxstn_open_opts opts;
    vxstn_station* st;
    vxstn_error* err = NULL;
    vxstn_val* extra = vxstn_parse_json(forms[i], NULL);
    vxstn_val* built;
    vxstn_binding* binding;
    char* fjson;
    char* ojson;
    int client = 0;

    vxstn_reset();
    memset(&opts, 0, sizeof(opts));
    opts.proxy = "off";
    opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{"
                       "\"notes\":{\"options\":{\"headers\":{\"x-api-version\":\"1\"}}},"
                       "\"notes$eu\":{\"options\":{\"prefix\":\"/eu\"}}}}}}";
    st = vxstn_open(&opts, &err);
    CHECK(NULL != st && NULL == err);

    built = vxstn_options(st, NULL, extra);
    CHECK(NULL == vxstn_map_get(built, "instance"));
    CHECK(NULL == vxstn_map_get(built, "as"));
    CHECK(NULL == vxstn_map_get(built, "headers"));
    CHECK_STR(vxstn_strval(vxstn_map_get(built, "prefix")), "/eu");
    CHECK_STR(vxstn_strval(vxstn_map_get(built, "suffix")), ".json");

    fjson = feature_json(built);
    ojson = vxstn_canonical(built);
    binding = vxstn_register(st, &client, notes, ojson, fjson, &err);
    CHECK(NULL != binding);
    CHECK_STR(NULL == binding ? "" : binding->plugin, "notes$eu");
    vxstn_error_free(err);
    vxstn_binding_free(binding);
    free(ojson);
    free(fjson);
    vxstn_val_free(built);
    vxstn_val_free(extra);
    vxstn_station_free(st);
    vxstn_reset();
  }
}

static bool warned_with(vxstn_station* st, const char* part) {
  vxstn_val* events = vxstn_events(st);
  bool hit = false;
  size_t i;
  for (i = 0; i < events->len; i++) {
    const char* warn = vxstn_strval(vxstn_map_get(vxstn_map_get(events->items[i], "meta"), "warn"));
    hit = hit || NULL != strstr(warn, part);
  }
  vxstn_val_free(events);
  return hit;
}

static void* taskpad_construct(const vxstn_val* options, void* ud) {
  (void)options;
  return ud;
}

/* design 3.6: construction takes the credential out of the SDK's options,
   and registration hoists it from the record its token names; the token
   names its station for as long as the station lives. */
static void test_construction_settles_at_registration(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* extra = vxstn_parse_json("{\"apikey\":\"sk-resident\",\"base\":\"http://h\"}", NULL);
  vxstn_val* built;
  vxstn_val* plan;
  vxstn_binding* binding;
  const vxstn_val* entry;
  char* token;
  char* ojson;
  char* fjson;
  int client = 0;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);

  built = vxstn_options(st, NULL, extra);
  entry = vxstn_map_get(vxstn_map_get(built, "feature"), "station");
  CHECK(NULL == vxstn_map_get(built, "apikey"));
  CHECK_STR(vxstn_strval(vxstn_map_get(built, "base")), "http://h");
  CHECK(vxstn_is_str(vxstn_map_get(entry, "station")));
  token = vxstn_sdup(vxstn_strval(vxstn_map_get(entry, "station")));
  CHECK(st == vxstn_token_station(token));
  CHECK(NULL == vxstn_token_station("vxstn:0:1"));
  CHECK(NULL == vxstn_token_station("elsewhere"));

  fjson = vxstn_canonical(entry);
  ojson = vxstn_canonical(built);
  binding = vxstn_register(st, &client, TASKPAD_CONFIG, ojson, fjson, &err);
  CHECK(NULL != binding && NULL == err);
  CHECK(warned_with(st, "a resident credential [apikey] was hoisted out of the SDK's options "
                        "into the broker, for instance \"taskpad\""));
  CHECK(!warned_with(st, "pass { instance:"));
  vxstn_binding_free(binding);

  /* The transport places the hoisted value where the SDK placed none. */
  plan = vxstn_inject(st, "taskpad", true, "https://api.example.com/x", NULL, NULL, &err);
  CHECK(NULL != plan && NULL == err);
  CHECK_STR(vxstn_strval(vxstn_map_get(vxstn_map_get(plan, "headers"), "authorization")),
            "sk-resident");
  CHECK(!vxstn_map_get(plan, "placed")->b);
  vxstn_val_free(plan);

  /* Consumed at registration, the token still names its station. */
  CHECK(st == vxstn_token_station(token));
  vxstn_station_free(st);
  CHECK(NULL == vxstn_token_station(token));

  free(token);
  free(ojson);
  free(fjson);
  vxstn_val_free(built);
  vxstn_val_free(extra);
}

/* A named instance of a provided api is constructed with the
   placeholder, which registration does not hold as the SDK's own. */
static void test_named_construction_places_the_placeholder(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config = vxstn_parse_json(TASKPAD_CONFIG, NULL);
  vxstn_val* extra = vxstn_parse_json("{\"token\":\"sk-other\"}", NULL);
  vxstn_val* built;
  int client = 0;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);
  CHECK(NULL != vxstn_provide("taskpad", taskpad_construct, &client, config, &err));
  built = vxstn_options(st, "taskpad", extra);
  CHECK_STR(vxstn_strval(vxstn_map_get(built, "apikey")), "[station:taskpad]");
  CHECK(NULL == vxstn_map_get(built, "token"));
  {
    char* fjson = vxstn_canonical(vxstn_map_get(vxstn_map_get(built, "feature"), "station"));
    char* ojson = vxstn_canonical(built);
    vxstn_binding* binding = vxstn_register(st, &client, TASKPAD_CONFIG, ojson, fjson, &err);
    CHECK(NULL != binding && NULL == err);
    CHECK(warned_with(st, "construction took [token] out of the SDK's options, and instance "
                          "\"taskpad\" does not use them"));
    CHECK(!warned_with(st, "hold a credential station did not put there"));
    vxstn_binding_free(binding);
    free(ojson);
    free(fjson);
  }
  vxstn_val_free(built);
  vxstn_val_free(extra);
  vxstn_val_free(config);
  vxstn_station_free(st);
}

/* design 16: an entity operation the policy denies is refused at
   PrePoint, with one error event; one naming no entity is the
   transport's to check. */
static void test_refused_at_prepoint(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_binding* binding;
  vxstn_val* op;
  int client = 0;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{"
                     "\"taskpad\":{\"policy\":{\"allow\":{\"op\":[\"todo.list\"]}}}}}}}";
  st = vxstn_station_new(&opts, NULL);
  binding = vxstn_register(st, &client, TASKPAD_CONFIG, NULL, NULL, &err);
  CHECK(NULL != binding && NULL == err);
  vxstn_binding_free(binding);

  op = vxstn_op_ref("todo", "load", NULL);
  err = vxstn_refused(st, "taskpad", "c1", op);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_op_allow"));
  CHECK(NULL != err && NULL != strstr(err->message, "operation \"todo.load\" denied"));
  vxstn_error_free(err);
  vxstn_val_free(op);

  op = vxstn_op_ref("todo", "list", NULL);
  CHECK(NULL == vxstn_refused(st, "taskpad", "c2", op));
  vxstn_val_free(op);

  op = vxstn_op_ref(NULL, "direct", NULL);
  CHECK(NULL == vxstn_refused(st, "taskpad", "c3", op));
  err = vxstn_solo_refusal(st, "taskpad", false, "https://api.example.com/x", op, "GET", NULL);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_op_allow"));
  vxstn_error_free(err);
  vxstn_val_free(op);
  vxstn_station_free(st);
}

/* "a,b,c" from the entry names of a list-form feature; "" for a map. */
static void feature_names(const vxstn_val* built, char* buf, size_t size) {
  const vxstn_val* feature = vxstn_map_get(built, "feature");
  size_t i;
  buf[0] = '\0';
  for (i = 0; vxstn_is_list(feature) && i < feature->len; i++) {
    if (0 < i) {
      strncat(buf, ",", size - strlen(buf) - 1);
    }
    strncat(buf, vxstn_strval(vxstn_map_get(feature->items[i], "name")), size - strlen(buf) - 1);
  }
}

static void test_options_list_form(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* bare_in =
      vxstn_parse_json("{\"feature\":[{\"name\":\"retry\",\"active\":true}]}", NULL);
  vxstn_val* tested_in = vxstn_parse_json(
      "{\"feature\":[{\"name\":\"test\",\"active\":true},"
      "{\"name\":\"retry\",\"active\":true}]}",
      NULL);
  vxstn_val* moved_in = vxstn_parse_json(
      "{\"feature\":[{\"name\":\"retry\",\"active\":true},"
      "{\"name\":\"station\",\"instance\":\"notes$eu\"},"
      "{\"name\":\"test\",\"active\":true}]}",
      NULL);
  vxstn_val* bare;
  vxstn_val* tested;
  vxstn_val* moved;
  const vxstn_val* active;
  char names[128];

  vxstn_reset();
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{"
                     "\"notes$eu\":{\"options\":{\"prefix\":\"/eu\"}}}}}}";
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);

  bare = vxstn_options(st, NULL, bare_in);
  feature_names(bare, names, sizeof(names));
  CHECK_STR(names, "station,retry");
  active = vxstn_map_get(vxstn_list_get(vxstn_map_get(bare, "feature"), 0), "active");
  CHECK(NULL != active && VXSTN_BOOL == active->kind && active->b);

  tested = vxstn_options(st, NULL, tested_in);
  feature_names(tested, names, sizeof(names));
  CHECK_STR(names, "test,station,retry");

  moved = vxstn_options(st, NULL, moved_in);
  feature_names(moved, names, sizeof(names));
  CHECK_STR(names, "retry,test,station");
  CHECK_STR(vxstn_strval(vxstn_map_get(vxstn_list_get(vxstn_map_get(moved, "feature"), 2),
                                       "instance")),
            "notes$eu");
  CHECK_STR(vxstn_strval(vxstn_map_get(moved, "prefix")), "/eu");

  vxstn_val_free(moved);
  vxstn_val_free(tested);
  vxstn_val_free(bare);
  vxstn_val_free(moved_in);
  vxstn_val_free(tested_in);
  vxstn_val_free(bare_in);
  vxstn_station_free(st);
  vxstn_reset();
}

static void test_factory_table(void) {
  vxstn_val* config = vxstn_parse_json(SOLAR_CONFIG, NULL);
  vxstn_val* same = vxstn_parse_json(SOLAR_CONFIG, NULL);
  vxstn_error* err = NULL;
  const vxstn_factory* one;
  const vxstn_factory* two;
  vxstn_val* slugs;

  vxstn_reset_factories();

  one = vxstn_provide("solar", fake_construct, NULL, config, &err);
  CHECK(NULL != one && NULL == err);
  /* NORMALIZED AT PROVIDE TIME: check() can validate a feature config
     without constructing anything. */
  CHECK_STR(vxstn_strval(vxstn_map_get(one->descriptor, "slug")), "solar");

  /* Idempotent for the same pair - a generated registrar plus an
     explicit provide is an ordinary thing to end up with. */
  two = vxstn_provide("solar", fake_construct, NULL, same, &err);
  CHECK(one == two && NULL == err);

  /* A DIFFERENT factory is a conflict, not a silent replacement. */
  two = vxstn_provide("solar", NULL, NULL, same, &err);
  CHECK(NULL == two);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_factory_conflict"));
  vxstn_error_free(err);
  err = NULL;

  slugs = vxstn_provided();
  CHECK(1 == slugs->len);
  CHECK_STR(vxstn_strval(slugs->items[0]), "solar");
  vxstn_val_free(slugs);

  vxstn_reset_factories();
  CHECK(NULL == vxstn_factory_for("solar"));

  vxstn_val_free(config);
  vxstn_val_free(same);
}

static void test_check_package(void) {
  vxstn_error* err = NULL;

  CHECK(vxstn_check_package("solar", "@acme-sdk/solar-sdk", &err));
  CHECK(NULL == err);

  /* THE SEGMENT CHECK IS NOT IMPLIED BY THE PREFIX CHECKS: this one
     starts with neither `.` nor `/` and still escapes the dependency. */
  CHECK(!vxstn_check_package("solar", "pkg/../../escape", &err));
  CHECK(NULL != err && 0 == strcmp(err->code, "station_sdk_load"));
  vxstn_error_free(err);
  err = NULL;

  CHECK(!vxstn_check_package("solar", "./local", &err));
  vxstn_error_free(err);
  err = NULL;
  CHECK(!vxstn_check_package("solar", "https://example.com/x.js", &err));
  vxstn_error_free(err);
  err = NULL;
  CHECK(!vxstn_check_package("solar", "", &err));
  vxstn_error_free(err);
}

/* ---- Stage 5: the declarative front door ---- */

static const char* FLEET_CONFIG =
    "{\"station\":1,\"profiles\":{\"default\":{"
    "\"api\":{\"solar\":{\"package\":\"@acme-sdk/solar-sdk\","
    "\"feature\":{\"retry\":{\"max\":2}}}},"
    "\"sdk\":{\"solar\":{},"
    "\"solar$eu\":{\"base\":\"https://eu.solar.example.com\","
    "\"secret\":\"solar_eu.apikey\","
    "\"policy\":{\"hosts\":[\"eu.solar.example.com\"],"
    "\"budget\":{\"rps\":10,\"concurrency\":4}}},"
    "\"solar$off\":{\"active\":false}}}}}";

static void test_declarative(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config;
  vxstn_val* rows;
  vxstn_val* resolved;
  fake_client* a;
  fake_client* b;

  vxstn_reset_factories();
  vxstn_reset();

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = FLEET_CONFIG;
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);
  if (NULL == st) {
    return;
  }

  /* design 6.3's review boundary: an in-code config is repo-scoped by
     construction. */
  CHECK(vxstn_repo_scoped(st));

  /* design 5.4 item 2: `package` stays in the grammar and is WARNED
     ABOUT at open, once per api, rather than imported or refused. */
  {
    vxstn_val* events = vxstn_events(st);
    bool saw = false;
    size_t i;
    for (i = 0; i < events->len; i++) {
      const char* warn =
          vxstn_strval(vxstn_map_get(vxstn_map_get(events->items[i], "meta"), "warn"));
      if (NULL != strstr(warn, "`package` is not honoured in the c port")) {
        saw = true;
        CHECK_STR(vxstn_strval(vxstn_map_get(events->items[i], "api")), "solar");
      }
    }
    CHECK(saw);
    vxstn_val_free(events);
  }

  /* Every DECLARED instance, sorted, whether or not it is live. */
  rows = vxstn_instances(st);
  CHECK(3 == rows->len);
  CHECK_STR(vxstn_strval(vxstn_map_get(rows->items[0], "name")), "solar");
  CHECK_STR(vxstn_strval(vxstn_map_get(rows->items[1], "api")), "solar");
  CHECK(!vxstn_map_get(rows->items[2], "active")->b);
  CHECK(!vxstn_map_get(rows->items[0], "live")->b);
  vxstn_val_free(rows);

  /* No factory yet: the message names the remedies THIS port offers,
     and says `package` is not one of them. */
  CHECK(NULL == vxstn_sdk(st, "solar", &err));
  CHECK(NULL != err && 0 == strcmp(err->code, "station_no_factory"));
  CHECK(NULL != err && NULL != strstr(err->message, "vxstn_provide"));
  CHECK(NULL != err && NULL != strstr(err->message, "not honoured here"));
  vxstn_error_free(err);
  err = NULL;

  config = vxstn_parse_json(SOLAR_CONFIG, NULL);
  CHECK(NULL != vxstn_provide("solar", fake_construct, NULL, config, &err));
  CHECK(NULL == err);

  /* An undeclared name, and an instance barred from running. */
  CHECK(NULL == vxstn_sdk(st, "solar$nope", &err));
  CHECK(NULL != err && 0 == strcmp(err->code, "station_no_instance"));
  CHECK(NULL != strstr(err->message, "declared: [solar, solar$eu, solar$off]"));
  vxstn_error_free(err);
  err = NULL;

  CHECK(NULL == vxstn_sdk(st, "solar$off", &err));
  CHECK(NULL != err && 0 == strcmp(err->code, "station_instance_inactive"));
  vxstn_error_free(err);
  err = NULL;

  /* CONSTRUCTED ON FIRST ASK AND CACHED: same name, same object. */
  CONSTRUCTED = 0;
  a = (fake_client*)vxstn_sdk(st, "solar$eu", &err);
  CHECK(NULL != a && NULL == err);
  CHECK(1 == CONSTRUCTED);
  CHECK(a == (fake_client*)vxstn_sdk(st, "solar$eu", &err));
  CHECK(1 == CONSTRUCTED);
  CHECK_STR(a->instance, "solar$eu");

  /* The block's `base` reaches the constructor, and the composed
     feature map does too - with the api-level `retry` in it. */
  CHECK_STR(vxstn_strval(vxstn_map_get(a->options, "base")),
            "https://eu.solar.example.com");
  CHECK(2 == vxstn_map_get(feature_entry(a->options, "retry"), "max")->i);
  /* Station's own entry is composed AFTER the user merge and always
     wins, so it is added by vxstn_options rather than by the config. */
  CHECK(vxstn_map_get(feature_entry(a->options, "station"), "active")->b);
  /* sdkgen's list form, init order: station innermost, then the
     budget's ratelimit and the api's retry, outermost last. */
  {
    char names[128];
    feature_order(a->options, names, sizeof(names));
    CHECK_STR(names, "station,ratelimit,retry");
  }


  /* The declared `secret` wins over the derived default, and the
     registry stores the effective name. */
  {
    vxstn_val* plugins = vxstn_plugins(st);
    CHECK(1 == plugins->len);
    CHECK_STR(vxstn_strval(vxstn_map_get(plugins->items[0], "name")), "solar$eu");
    CHECK_STR(vxstn_strval(vxstn_map_get(plugins->items[0], "api")), "solar");
    CHECK_STR(vxstn_strval(vxstn_map_get(plugins->items[0], "secretname")),
              "solar_eu.apikey");
    vxstn_val_free(plugins);
  }

  /* design 8.7: provenance per (feature, key), and the policy budget
     composed into `ratelimit` with `policy.budget` as its level. */
  resolved = vxstn_features_of(st, "solar$eu", &err);
  CHECK(NULL != resolved && NULL == err);
  CHECK_STR(vxstn_strval(vxstn_map_get(
                vxstn_map_get(vxstn_map_get(resolved, "from"), "retry"), "max")),
            "default.api");
  CHECK(vxstn_map_get(vxstn_map_get(vxstn_map_get(resolved, "merged"), "ratelimit"),
                      "active")
            ->b);
  CHECK(10 == vxstn_map_get(vxstn_map_get(vxstn_map_get(resolved, "merged"),
                                          "ratelimit"),
                            "rate")
                  ->i);
  CHECK(4 == vxstn_map_get(vxstn_map_get(vxstn_map_get(resolved, "merged"),
                                         "ratelimit"),
                           "burst")
                 ->i);
  CHECK_STR(vxstn_strval(vxstn_map_get(
                vxstn_map_get(vxstn_map_get(resolved, "from"), "ratelimit"), "rate")),
            "policy.budget");
  /* The implicit station row is in the ORDER and not in `merged`. */
  CHECK(NULL == vxstn_map_get(vxstn_map_get(resolved, "merged"), "station"));
  {
    const vxstn_val* ordered = vxstn_map_get(resolved, "ordered");
    CHECK_STR(vxstn_strval(ordered->items[ordered->len - 1]), "station");
  }
  vxstn_val_free(resolved);

  /* An UNCACHED client under an auto-assigned tag; the secret name
     follows the DECLARED instance, not the tag. */
  b = (fake_client*)vxstn_create(st, "solar$eu", NULL, &err);
  CHECK(NULL != b && NULL == err);
  CHECK(b != a);
  CHECK_STR(b->instance, "solar$1");
  CHECK_STR(vxstn_declared_ref(st, "solar$1"), "solar$eu");
  /* ...and so does everything else the declared block carries: the
     alias is recorded, not the fields. */
  CHECK_STR(vxstn_strval(vxstn_map_get(vxstn_block_for(st, "solar$1"), "base")),
            "https://eu.solar.example.com");

  /* The fleet view, narrowed to one feature. */
  {
    vxstn_val* filter = vxstn_map();
    vxstn_val* view;
    vxstn_map_set(filter, "feature", vxstn_str("ratelimit"));
    view = vxstn_features(st, filter);
    CHECK(1 == view->len);
    CHECK_STR(vxstn_strval(vxstn_map_get(view->items[0], "instance")), "solar$eu");
    CHECK(1 == vxstn_map_get(view->items[0], "merged")->mlen);
    vxstn_val_free(view);
    vxstn_val_free(filter);
  }

  /* check(): every ACTIVE declared instance, constructed or refused,
     and the inactive one skipped rather than failed. */
  {
    vxstn_val* result = vxstn_check(st);
    const vxstn_val* ok = vxstn_map_get(result, "ok");
    const vxstn_val* failed = vxstn_map_get(result, "failed");
    CHECK(2 == ok->len);
    CHECK(0 == failed->len);
    vxstn_val_free(result);
  }

  /* warm(): a name nobody declared or registered is a MISS, never a
     lookup, and the active declared set is what a bare call warms. */
  {
    vxstn_val* names = vxstn_list();
    vxstn_val* result;
    vxstn_list_push(names, vxstn_str("solar$prodd"));
    result = vxstn_warm(st, names);
    CHECK(0 == vxstn_map_get(result, "warmed")->len);
    CHECK(1 == vxstn_map_get(result, "missed")->len);
    vxstn_val_free(result);
    vxstn_val_free(names);

    result = vxstn_warm(st, NULL);
    /* No environment variable is set for either yet, so both miss - the
       point here is the PLAN: the two ACTIVE declared instances, and
       the barred one left alone. */
    CHECK(2 == vxstn_map_get(result, "missed")->len);
    CHECK(0 == vxstn_map_get(result, "warmed")->len);
    CHECK_STR(vxstn_strval(vxstn_map_get(result, "missed")->items[0]), "solar");
    vxstn_val_free(result);

    /* With the environment answering, both warm - `solar` under its
       derived name and `solar$eu` under the one its block wrote. */
    setenv("SOLAR_APIKEY", "sk-a", 1);
    setenv("SOLAR_EU_APIKEY", "sk-b", 1);
    result = vxstn_warm(st, NULL);
    CHECK(2 == vxstn_map_get(result, "warmed")->len);
    CHECK(0 == vxstn_map_get(result, "missed")->len);
    CHECK_STR(vxstn_strval(vxstn_map_get(result, "warmed")->items[0]), "solar");
    CHECK_STR(vxstn_strval(vxstn_map_get(result, "warmed")->items[1]), "solar$eu");
    vxstn_val_free(result);
    unsetenv("SOLAR_APIKEY");
    unsetenv("SOLAR_EU_APIKEY");
  }

  fake_free(a);
  fake_free(b);
  vxstn_reset_factories();
  vxstn_station_free(st);
  vxstn_reset();
}

static const char* warm_hoisted(const char* first, const char* second) {
  static char said[256];
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* names;
  vxstn_val* out;
  size_t i, k;

  vxstn_reset();
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{"
      "\"api\":{\"solar\":{\"secret\":\"shared.key\"}},"
      "\"sdk\":{\"solar$a\":{},\"solar$b\":{}}}}}";
  st = vxstn_open(&opts, &err);
  if (NULL == st) {
    vxstn_error_free(err);
    return "open failed";
  }
  vxstn_hoist(st, "solar$a", "sk-resident-a");
  names = vxstn_list();
  vxstn_list_push(names, vxstn_str(first));
  vxstn_list_push(names, vxstn_str(second));
  out = vxstn_warm(st, names);
  said[0] = '\0';
  for (k = 0; k < 2; k++) {
    const vxstn_val* list = vxstn_map_get(out, 0 == k ? "warmed" : "missed");
    for (i = 0; i < list->len; i++) {
      if (0 < i) {
        strcat(said, ",");
      }
      strcat(said, vxstn_strval(list->items[i]));
    }
    if (0 == k) {
      strcat(said, " / ");
    }
  }
  vxstn_val_free(out);
  vxstn_val_free(names);
  vxstn_station_free(st);
  vxstn_reset();
  return said;
}

static void test_warm_hoisted(void) {
  unsetenv("SHARED_KEY");
  CHECK_STR(warm_hoisted("solar$a", "solar$b"), "solar$a / solar$b");
  CHECK_STR(warm_hoisted("solar$b", "solar$a"), "solar$a / solar$b");
  setenv("SHARED_KEY", "sk-shared", 1);
  CHECK_STR(warm_hoisted("solar$a", "solar$b"), "solar$a,solar$b / ");
  unsetenv("SHARED_KEY");
}

static void test_close_warns_unused(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config = vxstn_parse_json(SOLAR_CONFIG, NULL);
  vxstn_val* events;
  fake_client* a = NULL;
  fake_client* b = NULL;
  int taskpad = 0;
  size_t before, i;
  char warns[256] = "";

  vxstn_reset_factories();
  vxstn_reset();
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{"
      "\"api\":{\"solar\":{},\"slaor\":{},\"pets\":{},\"taskpad\":{}},"
      "\"sdk\":{\"solar$eu\":{},\"solar$us\":{},\"solar$ca\":{},"
      "\"pets$off\":{\"active\":false}}}}}";
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);
  if (NULL == st) {
    vxstn_val_free(config);
    return;
  }
  CHECK(NULL != vxstn_provide("solar", fake_construct, NULL, config, &err));
  a = (fake_client*)vxstn_sdk(st, "solar$eu", &err);
  b = (fake_client*)vxstn_create(st, "solar$ca", NULL, &err);
  CHECK(NULL != a && NULL != b && NULL == err);
  vxstn_binding_free(vxstn_register(st, &taskpad, TASKPAD_CONFIG, NULL, NULL, NULL));

  events = vxstn_events(st);
  before = events->len;
  vxstn_val_free(events);
  vxstn_close(st);
  events = vxstn_events(st);
  for (i = before; i < events->len; i++) {
    if (0 == strcmp(vxstn_strval(vxstn_map_get(events->items[i], "kind")), "station")) {
      const char* warn =
          vxstn_strval(vxstn_map_get(vxstn_map_get(events->items[i], "meta"), "warn"));
      if ('\0' != warn[0]) {
        strncat(warns, warn, sizeof(warns) - strlen(warns) - 1);
        strncat(warns, "|", sizeof(warns) - strlen(warns) - 1);
      }
    }
  }
  CHECK_STR(warns, "declared instance \"solar$us\" was never built|"
                   "api block \"slaor\" is referenced by no instance|");
  vxstn_val_free(events);
  fake_free(a);
  fake_free(b);
  vxstn_val_free(config);
  vxstn_reset_factories();
  vxstn_station_free(st);
  vxstn_reset();
}

/* create()'s per-call features join the merge: log, declared outside
   retry, is placed by the resolver rather than by the alphabet, and retry
   keeps the api's max beside the per-call key. */
static void test_create_feature_overrides(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config = vxstn_parse_json(SOLAR_CONFIG, NULL);
  vxstn_val* over = vxstn_parse_json(
      "{\"feature\":{\"log\":{\"order\":{\"before\":\"retry\"}},"
      "\"retry\":{\"wait\":5}}}",
      NULL);
  fake_client* made = NULL;
  char names[128];

  vxstn_reset_factories();
  vxstn_reset();
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = FLEET_CONFIG;
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);
  CHECK(NULL != vxstn_provide("solar", fake_construct, NULL, config, &err));

  if (NULL != st) {
    made = (fake_client*)vxstn_create(st, "solar$eu", over, &err);
  }
  CHECK(NULL != made && NULL == err);
  if (NULL != made) {
    feature_order(made->options, names, sizeof(names));
    CHECK_STR(names, "station,retry,log,ratelimit");
    CHECK(2 == vxstn_map_get(feature_entry(made->options, "retry"), "max")->i);
    CHECK(5 == vxstn_map_get(feature_entry(made->options, "retry"), "wait")->i);
  }

  fake_free(made);

  /* sdkgen's list form is read by entry name. */
  {
    vxstn_val* listed_over =
        vxstn_parse_json("{\"feature\":[{\"name\":\"retry\",\"wait\":7}]}", NULL);
    fake_client* listed =
        NULL == st ? NULL : (fake_client*)vxstn_create(st, "solar$eu", listed_over, &err);
    CHECK(NULL != listed && NULL == err);
    if (NULL != listed) {
      CHECK(7 == vxstn_map_get(feature_entry(listed->options, "retry"), "wait")->i);
    }
    fake_free(listed);
    vxstn_val_free(listed_over);
  }

  vxstn_val_free(over);
  vxstn_val_free(config);
  vxstn_reset_factories();
  vxstn_station_free(st);
  vxstn_reset();
}

/* A per-call constraint against station meets station's pin, as one in
   station.json does, before anything is constructed. */
static void test_create_holds_call_order_pin(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config = vxstn_parse_json(SOLAR_CONFIG, NULL);
  vxstn_val* after =
      vxstn_parse_json("{\"feature\":{\"retry\":{\"order\":{\"after\":\"station\"}}}}", NULL);
  vxstn_val* band =
      vxstn_parse_json("{\"feature\":[{\"name\":\"ratelimit\",\"order\":{\"band\":150}}]}", NULL);
  vxstn_val* kept = vxstn_parse_json(
      "{\"feature\":[{\"name\":\"retry\",\"active\":true},"
      "{\"name\":\"ratelimit\",\"order\":{\"before\":\"station\"}}]}",
      NULL);
  fake_client* made = NULL;
  char names[128];

  vxstn_reset_factories();
  vxstn_reset();
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"solar\":{}}}}}";
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);
  CHECK(NULL != vxstn_provide("solar", fake_construct, NULL, config, &err));
  CONSTRUCTED = 0;

  if (NULL != st) {
    CHECK(NULL == vxstn_create(st, "solar", after, &err));
    CHECK(NULL != err && 0 == strcmp(err->code, "station_feature_order"));
    vxstn_error_free(err);
    err = NULL;

    CHECK(NULL == vxstn_create(st, "solar", band, &err));
    CHECK(NULL != err && 0 == strcmp(err->code, "station_feature_order"));
    vxstn_error_free(err);
    err = NULL;
    CHECK(0 == CONSTRUCTED);

    made = (fake_client*)vxstn_create(st, "solar", kept, &err);
  }
  CHECK(NULL != made && NULL == err);
  if (NULL != made) {
    feature_order(made->options, names, sizeof(names));
    CHECK_STR(names, "station,ratelimit,retry");
  }

  fake_free(made);
  vxstn_val_free(kept);
  vxstn_val_free(band);
  vxstn_val_free(after);
  vxstn_val_free(config);
  vxstn_reset_factories();
  vxstn_station_free(st);
  vxstn_reset();
}

/* A client made for each request is the case vxstn_create is for
   (design 6.1), so it must ask plugin nothing after the first: plugin's
   C host holds what one call allocates until the process ends. */
static void test_a_client_for_each_request_asks_plugin_nothing_more(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config;
  vxstn_val* resolved;
  fake_client* made;
  size_t asks;
  int i;

  vxstn_reset_factories();
  vxstn_reset();
  vxstn_order_forget();

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = FLEET_CONFIG;
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);
  if (NULL == st) {
    return;
  }
  config = vxstn_parse_json(SOLAR_CONFIG, NULL);
  CHECK(NULL != vxstn_provide("solar", fake_construct, NULL, config, &err));

  asks = vxstn_order_asks();
  made = (fake_client*)vxstn_create(st, "solar$eu", NULL, &err);
  CHECK(NULL != made && NULL == err);
  fake_free(made);
  CHECK(asks < vxstn_order_asks());

  asks = vxstn_order_asks();
  for (i = 0; i < 20; i++) {
    made = (fake_client*)vxstn_create(st, "solar$eu", NULL, &err);
    CHECK(NULL != made && NULL == err);
    fake_free(made);
    resolved = vxstn_features_of(st, "solar$eu", &err);
    CHECK(NULL != resolved && NULL == err);
    vxstn_val_free(resolved);
  }
  CHECK(asks == vxstn_order_asks());

  vxstn_val_free(config);
  vxstn_reset_factories();
  vxstn_station_free(st);
  vxstn_reset();
}

/* The call's own features are checked before anything is constructed.
   SOLAR_CONFIG declares no station feature, so station's own entry stays
   out of the check and still reaches the constructor. */
static void test_create_checks_call_features(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config = vxstn_parse_json(SOLAR_CONFIG, NULL);
  vxstn_val* unknown =
      vxstn_parse_json("{\"feature\":{\"ratelimt\":{\"active\":true}}}", NULL);
  vxstn_val* option =
      vxstn_parse_json("{\"feature\":[{\"name\":\"retry\",\"retires\":5}]}", NULL);
  vxstn_val* own = vxstn_parse_json(
      "{\"feature\":{\"station\":{\"active\":true},\"retry\":{\"max\":2}}}", NULL);
  fake_client* made = NULL;

  vxstn_reset_factories();
  vxstn_reset();
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"solar$t\":{}}}}}";
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);
  CHECK(NULL != vxstn_provide("solar", fake_construct, NULL, config, &err));
  CONSTRUCTED = 0;

  if (NULL != st) {
    CHECK(NULL == vxstn_create(st, "solar$t", unknown, &err));
    CHECK(NULL != err && 0 == strcmp(err->code, "station_feature_unknown"));
    CHECK(NULL != err && NULL != strstr(err->message, "no feature \"ratelimt\""));
    vxstn_error_free(err);
    err = NULL;

    CHECK(NULL == vxstn_create(st, "solar$t", option, &err));
    CHECK(NULL != err && 0 == strcmp(err->code, "station_feature_option"));
    vxstn_error_free(err);
    err = NULL;
    CHECK(0 == CONSTRUCTED);

    made = (fake_client*)vxstn_create(st, "solar$t", own, &err);
  }
  CHECK(NULL != made && NULL == err);
  CHECK(1 == CONSTRUCTED);
  if (NULL != made) {
    const vxstn_val* max = vxstn_map_get(feature_entry(made->options, "retry"), "max");
    CHECK(NULL != max && 2 == max->i);
  }

  fake_free(made);
  vxstn_val_free(own);
  vxstn_val_free(option);
  vxstn_val_free(unknown);
  vxstn_val_free(config);
  vxstn_reset_factories();
  vxstn_station_free(st);
  vxstn_reset();
}

/* An auto-tagged client answers vxstn_features_of from the block it was
   built from, as vxstn_block_for does. */
static void test_features_of_auto_tagged(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config = vxstn_parse_json(SOLAR_CONFIG, NULL);
  vxstn_val* resolved = NULL;
  fake_client* made = NULL;

  vxstn_reset_factories();
  vxstn_reset();
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json =
      "{\"station\":1,\"profiles\":{\"default\":{"
      "\"api\":{\"solar\":{\"feature\":{\"retry\":{\"active\":true,\"max\":1}}}},"
      "\"sdk\":{\"solar$eu\":{\"feature\":{\"retry\":{\"max\":4}}}}}}}";
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);
  CHECK(NULL != vxstn_provide("solar", fake_construct, NULL, config, &err));

  if (NULL != st) {
    made = (fake_client*)vxstn_create(st, "solar$eu", NULL, &err);
  }
  CHECK(NULL != made && NULL == err);
  if (NULL != made) {
    const vxstn_val* max = vxstn_map_get(feature_entry(made->options, "retry"), "max");
    CHECK_STR(made->instance, "solar$1");
    CHECK(NULL != max && 4 == max->i);
  }

  if (NULL != st) {
    resolved = vxstn_features_of(st, "solar$1", &err);
  }
  CHECK(NULL != resolved && NULL == err);
  if (NULL != resolved) {
    const vxstn_val* max =
        vxstn_map_get(vxstn_map_get(vxstn_map_get(resolved, "merged"), "retry"), "max");
    const vxstn_val* from = vxstn_map_get(vxstn_map_get(resolved, "from"), "retry");
    CHECK(NULL != max && 4 == max->i);
    CHECK_STR(vxstn_strval(vxstn_map_get(from, "max")), "default.sdk");
    CHECK_STR(vxstn_strval(vxstn_map_get(from, "active")), "default.api");
  }

  vxstn_val_free(resolved);
  fake_free(made);
  vxstn_val_free(config);
  vxstn_reset_factories();
  vxstn_station_free(st);
  vxstn_reset();
}

static void test_declarative_feature_faults(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;
  vxstn_val* config;
  void* client;

  vxstn_reset_factories();
  vxstn_reset();

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  /* A typo'd option name: accepted by the grammar (a feature entry is
     `$OPEN`) and caught by the descriptor-derived checker. */
  opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"solar\":"
                     "{\"feature\":{\"retry\":{\"retires\":5}}}}}}}";
  st = vxstn_open(&opts, &err);
  CHECK(NULL != st && NULL == err);

  config = vxstn_parse_json(SOLAR_CONFIG, NULL);
  vxstn_provide("solar", fake_construct, NULL, config, NULL);

  client = vxstn_sdk(st, "solar", &err);
  CHECK(NULL == client);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_feature_option"));
  CHECK(NULL != err && NULL != strstr(err->message, "declares no option \"retires\""));
  vxstn_error_free(err);

  /* ...and check() reports it WITHOUT constructing anything. */
  {
    vxstn_val* result = vxstn_check(st);
    CHECK(0 == vxstn_map_get(result, "ok")->len);
    CHECK(1 == vxstn_map_get(result, "failed")->len);
    CHECK_STR(vxstn_strval(vxstn_map_get(vxstn_map_get(result, "failed")->items[0],
                                         "code")),
              "station_feature_option");
    vxstn_val_free(result);
  }

  vxstn_val_free(config);
  vxstn_reset_factories();
  vxstn_station_free(st);
  vxstn_reset();
}

/* A malformed config fails open() with EVERY error at once, rather than
   at the first request that touches the bad key. */
static void test_open_validates(void) {
  vxstn_open_opts opts;
  vxstn_station* st;
  vxstn_error* err = NULL;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  opts.config_json = "{\"station\":1,\"profiles\":{\"default\":{\"sdk\":{\"solar\":"
                     "{\"bass\":1}}}}}";
  st = vxstn_station_new(&opts, &err);
  CHECK(NULL == st);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_config_invalid"));
  CHECK(NULL != err && NULL != strstr(err->message, "sdk.solar: bass"));
  vxstn_error_free(err);
  err = NULL;

  opts.config_json = "{not json";
  st = vxstn_station_new(&opts, &err);
  CHECK(NULL == st);
  CHECK(NULL != err && 0 == strcmp(err->code, "station_config_invalid"));
  vxstn_error_free(err);
}

int main(void) {
  /* An application may set any locale, so the suite takes the machine's. */
  setlocale(LC_ALL, "");
  test_identity();
  test_substitute();
  test_scrub_forms();
  test_canonical();
  test_canonical_a_number_is_written_as_the_canonical_writes_it();
  test_parse_json();
  test_a_text_is_json_if_json_parse_takes_it();
  test_events_ring();
  test_taps();
  test_register();
  test_secret_broker();
  test_secret_precedence();
  test_secret_lists();
  test_secret_chain();
#ifndef VXSTN_ENV_ONLY
  test_memory_values();
#endif
  test_host_policy();
  test_host_policy_hostname();
  test_wrap_order();
  test_ambient();
  test_close_warns();
  test_close_warns_unused();
  test_outcome();
  test_emit_http();
  test_emit_http_userinfo_to_last_at();
  test_emit_http_whole_without_userinfo();
  test_op_event_needs_a_corr_next_corr_opened();
  test_shape_mirror();
  test_normalize_config();
  test_mode_refusal();
  test_resolve_proxy();
  test_config_text_with_an_unpaired_surrogate();
  test_validate_config();
  test_feature_merge();
  test_feature_order();
  test_plugin_orders_a_name_outside_the_ref_grammar();
  test_plugin_orders_a_band_by_its_value_and_keeps_it();
  test_plugin_orders_a_feature_freed_late_by_its_place();
  test_plugin_is_asked_an_order_once();
  test_plugin_order_kept_is_a_question_and_no_name();
  test_plugin_order_asks_again_for_each_part_of_a_question();
  test_plugin_order_keeps_a_cycle_and_names_this_call();
  test_plugin_ladder_hands_a_value_back_as_given();
  test_plugin_ladder_refuses_a_key_no_ref_can_be();
  test_plugin_ladder_skips_a_block_that_is_no_map();
  test_plugin_ladder_replaces_every_map_valued_block_key();
  test_compose_and_check();
  test_optspec_and_strict();
  test_options_named();
  test_options_top_level_names();
  test_construction_settles_at_registration();
  test_named_construction_places_the_placeholder();
  test_refused_at_prepoint();
  test_parse_config_reads_utf8();
  test_options_list_form();
  test_factory_table();
  test_check_package();
  test_declarative();
  test_a_client_for_each_request_asks_plugin_nothing_more();
  test_warm_hoisted();
  test_create_feature_overrides();
  test_create_holds_call_order_pin();
  test_create_checks_call_features();
  test_features_of_auto_tagged();
  test_declarative_feature_faults();
  test_declarative_optspec();
  test_open_validates();

  if (0 == FAILS) {
    printf("station c unit: all tests passed\n");
    return 0;
  }
  printf("station c unit: %d FAILED\n", FAILS);
  return 1;
}
