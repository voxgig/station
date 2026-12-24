/* RUN: make test
 * RUN-SOME: ./build/conform secretname
 *
 * The station conformance suite: the pure-contract half of the design's
 * (station.md 13) corpus, from spec/station.json, through voxgig/omni -
 * the same file every port runs. Sections that need live SDK machinery
 * (event correlation) live in the generated-SDK integration flow; the
 * corpus carries what a port can prove with no SDK present, driving the
 * library as the generated adapter does.
 *
 * EVERY SECTION RUNS, OR IS PINNED IN `PENDING` WITH A REASON. The
 * tests are REGISTERED FROM THE `DRIVERS` TABLE below rather than written
 * out by hand, so a section named there cannot silently fail to run;
 * `sections-covered` closes the other direction by reading
 * spec/station.json AS RAW JSON - not through the runner, which resolves
 * a named section and would hide one it never resolved - and asserting
 * that the sections it carries are exactly DRIVERS plus PENDING. A
 * section added to the corpus and not picked up here fails loudly
 * instead of never running; a section renamed or deleted while this port
 * still lists it fails too.
 *
 * Values cross the omni/station boundary through direct converters
 * (omni_json <-> vxstn_val), with omni_flags_nonull so a spec null
 * arrives as a real null, which is what the station subjects mean.
 */

#define _POSIX_C_SOURCE 200809L

#include <locale.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "omni.h"

#include "../src/voxgig_station.h"

/* The completeness guard reads the spec file itself and sorts its
 * section names; the library's own internal helpers do exactly that and
 * are already linked here. */
#include "../src/voxgig_station_int.h"

static omni_pool *POOL = NULL;
static const char *ONLY = NULL;
static int PASSCOUNT = 0;
static int FAILCOUNT = 0;

/* ---- converters ---------------------------------------------------- */

static vxstn_val *to_station(const omni_json *v) {
  size_t i;
  if (NULL == v || OMNI_ABSENT == v->type) {
    return vxstn_undef();
  }
  switch (v->type) {
  case OMNI_NULL:
    return vxstn_null();
  case OMNI_BOOL:
    return vxstn_bool(0 != v->boolval);
  case OMNI_NUM:
    return vxstn_num(v->numval);
  case OMNI_STR:
    return vxstn_str(NULL == v->strval ? "" : v->strval);
  case OMNI_LIST: {
    vxstn_val *out = vxstn_list();
    for (i = 0; i < v->listlen; i++) {
      vxstn_list_push(out, to_station(v->list[i]));
    }
    return out;
  }
  case OMNI_MAP: {
    vxstn_val *out = vxstn_map();
    for (i = 0; i < v->maplen; i++) {
      vxstn_map_set(out, v->keys[i], to_station(v->vals[i]));
    }
    return out;
  }
  default:
    return vxstn_undef();
  }
}

static omni_json *to_omni(const vxstn_val *v) {
  size_t i;
  if (NULL == v || VXSTN_UNDEF == v->kind) {
    return omni_absent(POOL);
  }
  switch (v->kind) {
  case VXSTN_NULL:
    return omni_null(POOL);
  case VXSTN_BOOL:
    return omni_bool(POOL, v->b ? 1 : 0);
  case VXSTN_NUM:
    return omni_num(POOL, v->isint ? (double)v->i : v->num);
  case VXSTN_STR:
    return omni_str(POOL, v->str);
  case VXSTN_LIST: {
    omni_json *out = omni_list(POOL);
    for (i = 0; i < v->len; i++) {
      omni_list_push(out, to_omni(v->items[i]));
    }
    return out;
  }
  case VXSTN_MAP: {
    omni_json *out = omni_map(POOL);
    for (i = 0; i < v->mlen; i++) {
      omni_map_set(out, v->keys[i], to_omni(v->vals[i]));
    }
    return out;
  }
  default:
    return omni_absent(POOL);
  }
}

/* ---- subjects ------------------------------------------------------ */

static omni_result subject_secretname(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  const omni_json *vin = 0 < nargs ? args[0] : NULL;
  const char *slug = omni_strval(omni_map_get(vin, "slug"));
  omni_json *index = omni_map_get(vin, "index");
  vxstn_val *secret = to_station(omni_map_get(vin, "secret"));
  vxstn_val *option = to_station(omni_map_get(vin, "option"));
  vxstn_error *err = NULL;
  char *secretname = vxstn_secretname_of(
      slug, NULL != index && OMNI_NUM == index->type ? (size_t)index->numval : 0, secret,
      option, &err);
  char *envtoken;
  char *envkey;
  omni_json *res;
  (void)self;

  vxstn_val_free(secret);
  vxstn_val_free(option);
  if (NULL == secretname) {
    out.err = omni_pool_strdup(POOL, NULL == err ? "secretname failed" : err->message);
    vxstn_error_free(err);
    return out;
  }

  envtoken = vxstn_envtoken(slug);
  envkey = vxstn_envkey(secretname, &err);
  if (NULL == envkey) {
    out.err = omni_pool_strdup(POOL, NULL == err ? "envkey failed" : err->message);
    vxstn_error_free(err);
    free(envtoken);
    free(secretname);
    return out;
  }

  res = omni_map(POOL);
  omni_map_set(res, "envtoken", omni_str(POOL, envtoken));
  omni_map_set(res, "secretname", omni_str(POOL, secretname));
  omni_map_set(res, "envkey", omni_str(POOL, envkey));
  free(envtoken);
  free(secretname);
  free(envkey);
  out.val = res;
  return out;
}

static omni_result subject_placeholder(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  const char *slug = 0 < nargs ? omni_strval(args[0]) : "";
  char *ph = vxstn_placeholder(NULL == slug ? "" : slug);
  (void)self;
  out.val = omni_str(POOL, ph);
  free(ph);
  return out;
}

static omni_result subject_substitute(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  const omni_json *vin = 0 < nargs ? args[0] : NULL;
  vxstn_val *headers = to_station(omni_map_get(vin, "headers"));
  vxstn_val *sent = vxstn_substitute(omni_strval(omni_map_get(vin, "url")), headers,
                                     omni_strval(omni_map_get(vin, "placeholder")),
                                     omni_strval(omni_map_get(vin, "value")));
  (void)self;
  out.val = to_omni(sent);
  vxstn_val_free(headers);
  vxstn_val_free(sent);
  return out;
}

static omni_result subject_descriptor(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  const omni_json *vin = 0 < nargs ? args[0] : NULL;
  vxstn_val *config = to_station(omni_map_get(vin, "config"));
  vxstn_val *features = to_station(omni_map_get(vin, "feature"));
  vxstn_val *descriptor = vxstn_normalize_descriptor(config, features, NULL);
  (void)self;
  out.val = to_omni(descriptor);
  vxstn_val_free(config);
  vxstn_val_free(features);
  vxstn_val_free(descriptor);
  return out;
}

static omni_result subject_descriptorwarnings(omni_subject *self, omni_json **args,
                                              size_t nargs) {
  omni_result out = {NULL, NULL};
  const omni_json *vin = 0 < nargs ? args[0] : NULL;
  vxstn_val *config = to_station(omni_map_get(vin, "config"));
  vxstn_val *features = to_station(omni_map_get(vin, "feature"));
  vxstn_val *warnings = NULL;
  vxstn_val *descriptor = vxstn_normalize_descriptor(config, features, &warnings);
  (void)self;
  out.val = omni_num(POOL, (double)warnings->len);
  vxstn_val_free(config);
  vxstn_val_free(features);
  vxstn_val_free(descriptor);
  vxstn_val_free(warnings);
  return out;
}

static omni_result subject_canonical(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  vxstn_val *v = to_station(0 < nargs ? args[0] : NULL);
  char *text = vxstn_canonical(v);
  (void)self;
  out.val = omni_str(POOL, text);
  vxstn_val_free(v);
  free(text);
  return out;
}

/* The 3.3 merge, and the whole of this port's profile contract. A
   `ref` asks for the options that named instance is constructed with. */
static omni_result subject_instance(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  const omni_json *vin = 0 < nargs ? args[0] : NULL;
  vxstn_val *config = to_station(omni_map_get(vin, "config"));
  const char *profile = omni_strval(omni_map_get(vin, "profile"));
  const char *ref = omni_strval(omni_map_get(vin, "ref"));
  vxstn_error *err = NULL;
  vxstn_val *resolved =
      vxstn_resolve_profile(config, NULL == profile ? "default" : profile, &err);
  (void)self;
  vxstn_val_free(config);
  if (NULL == resolved) {
    out.err = omni_pool_strdup(POOL, NULL == err ? "profile failed" : err->message);
    vxstn_error_free(err);
    return out;
  }
  if (NULL != ref) {
    vxstn_val *opts = to_station(omni_map_get(vin, "opts"));
    vxstn_val *built = vxstn_instance_options(vxstn_block_of(resolved, ref), opts);
    out.val = to_omni(built);
    vxstn_val_free(built);
    vxstn_val_free(opts);
    vxstn_val_free(resolved);
    return out;
  }
  out.val = to_omni(resolved);
  vxstn_val_free(resolved);
  return out;
}

/* design 4.2's pipeline, and the whole of this port's config contract:
   the entry is a RAW config in, and either the normalized output or the
   expected error out. THE TWO STEPS ARE ONE PIPELINE - a port that
   split them would be free to validate the wrong form, which is the
   exact mistake 4.2 exists to prevent (an all-optional block is an OPEN
   map until normalization makes its keys present). */
static omni_result subject_config(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  const omni_json *vin = 0 < nargs ? args[0] : NULL;
  vxstn_error *err = NULL;
  vxstn_val *raw = NULL != vin && OMNI_STR == vin->type
                       ? vxstn_parse_config(vin->strval, &err)
                       : to_station(vin);
  vxstn_val *normalized;
  vxstn_val *validated;
  (void)self;

  if (NULL == raw) {
    out.err = omni_pool_strdup(POOL, NULL == err ? "parse failed" : err->message);
    vxstn_error_free(err);
    return out;
  }
  normalized = vxstn_normalize_config(raw);
  validated = vxstn_validate_config(normalized, &err);
  vxstn_val_free(raw);
  vxstn_val_free(normalized);
  if (NULL == validated) {
    out.err = omni_pool_strdup(POOL, NULL == err ? "validate failed" : err->message);
    vxstn_error_free(err);
    return out;
  }
  out.val = to_omni(validated);
  vxstn_val_free(validated);
  return out;
}

/* design 6.1's `as` rule: pure over (api, opts), so it is corpus-shaped
   rather than driver-shaped even though it decides a registry key. */
static omni_result subject_instanceref(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  const omni_json *vin = 0 < nargs ? args[0] : NULL;
  const char *api = omni_strval(omni_map_get(vin, "api"));
  vxstn_val *opts = to_station(omni_map_get(vin, "opts"));
  vxstn_error *err = NULL;
  char *ref = vxstn_instance_ref(NULL == api ? "" : api, opts, &err);
  (void)self;

  vxstn_val_free(opts);
  if (NULL == ref) {
    out.err = omni_pool_strdup(POOL, NULL == err ? "instanceref failed" : err->message);
    vxstn_error_free(err);
    return out;
  }
  out.val = omni_str(POOL, ref);
  free(ref);
  return out;
}

/* design 8's pure half (design 10.1): the three-level merge with its
   depth boundary, the 8.4 order resolution, and the 8.5 option checker.
   ONE DRIVER, THREE ENTRY SHAPES - `check` selects the checker, `merged`
   the resolver, anything else the merge - because a port that guessed
   from looser cues would run the wrong subject on a mistyped entry. */
static omni_result subject_feature(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  const omni_json *vin = 0 < nargs ? args[0] : NULL;
  const omni_json *mergedin = omni_map_get(vin, "merged");
  const omni_json *checkin = omni_map_get(vin, "check");
  vxstn_error *err = NULL;
  (void)self;

  if (!omni_isnone(checkin)) {
    vxstn_val *check = to_station(checkin);
    vxstn_val *descriptor = vxstn_map();
    vxstn_val *faults;
    omni_json *rows = omni_list(POOL);
    size_t i;

    vxstn_map_set(descriptor, "features", to_station(omni_map_get(vin, "features")));
    faults = vxstn_check_features(check, descriptor);
    for (i = 0; i < faults->len; i++) {
      const vxstn_val *fault = faults->items[i];
      vxstn_val *row = vxstn_map();
      vxstn_map_set(row, "code", vxstn_clone(vxstn_map_get(fault, "code")));
      vxstn_map_set(row, "feature", vxstn_clone(vxstn_map_get(fault, "feature")));
      if (NULL != vxstn_map_get(fault, "key")) {
        vxstn_map_set(row, "key", vxstn_clone(vxstn_map_get(fault, "key")));
      }
      if (!omni_isnone(omni_map_get(vin, "message"))) {
        vxstn_map_set(row, "message", vxstn_clone(vxstn_map_get(fault, "message")));
      }
      omni_list_push(rows, to_omni(row));
      vxstn_val_free(row);
    }
    vxstn_val_free(faults);
    vxstn_val_free(descriptor);
    vxstn_val_free(check);
    out.val = rows;
    return out;
  }

  if (!omni_isnone(mergedin)) {
    vxstn_val *merged = to_station(mergedin);
    vxstn_val *ordered = vxstn_resolve_order(merged, &err);
    omni_json *names;
    size_t i;

    vxstn_val_free(merged);
    if (NULL == ordered) {
      out.err = omni_pool_strdup(POOL, NULL == err ? "order failed" : err->message);
      vxstn_error_free(err);
      return out;
    }
    err = vxstn_check_pin(ordered);
    if (NULL != err) {
      out.err = omni_pool_strdup(POOL, err->message);
      vxstn_error_free(err);
      vxstn_val_free(ordered);
      return out;
    }
    names = omni_list(POOL);
    for (i = 0; i < ordered->len; i++) {
      omni_list_push(names,
                     omni_str(POOL, vxstn_strval(vxstn_map_get(ordered->items[i], "name"))));
    }
    vxstn_val_free(ordered);
    out.val = names;
    return out;
  }

  {
    vxstn_val *base = to_station(omni_map_get(vin, "base"));
    vxstn_val *overlay = to_station(omni_map_get(vin, "overlay"));
    const char *api = omni_strval(omni_map_get(vin, "api"));
    const char *ref = omni_strval(omni_map_get(vin, "ref"));
    vxstn_val *sources = vxstn_feature_sources(base, overlay, api, ref);
    vxstn_val *merged = vxstn_merge_features(sources);

    out.val = to_omni(merged);
    vxstn_val_free(base);
    vxstn_val_free(overlay);
    vxstn_val_free(sources);
    vxstn_val_free(merged);
    return out;
  }
}

static omni_result subject_errors(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  const char *code = 0 < nargs ? omni_strval(args[0]) : NULL;
  (void)self;
  out.val = omni_bool(POOL, vxstn_known_code(code) ? 1 : 0);
  return out;
}

/* One instance, solo, driven as the generated SDK's bridge drives it: one
   request through its transport, or one operation through its hooks. The
   events of that kind, less clock and corr. */
static omni_result subject_event(omni_subject *self, omni_json **args, size_t nargs) {
  static const char *const HTTPKEYS[] = {"method", "host", "path", "status", NULL};
  static const char *const OPKEYS[] = {"entity", "op", "outcome", NULL};
  omni_result out = {NULL, NULL};
  omni_json *vin = 0 < nargs ? args[0] : NULL;
  const char *plugin = omni_strval(omni_map_get(vin, "plugin"));
  omni_json *http = omni_map_get(vin, "http");
  const char *kind = NULL != http && OMNI_MAP == http->type ? "http" : "op";
  const char *const *keys = NULL != http && OMNI_MAP == http->type ? HTTPKEYS : OPKEYS;
  omni_json *shown = omni_list(POOL);
  vxstn_open_opts opts;
  vxstn_station *st;
  vxstn_val *events;
  size_t i, k;
  (void)self;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);

  if (HTTPKEYS == keys) {
    vxstn_emit_http(st, plugin, NULL, omni_strval(omni_map_get(http, "method")),
                    omni_strval(omni_map_get(http, "url")), 200, vxstn_now_ms(), 0);
  } else {
    omni_json *op = omni_map_get(vin, "op");
    omni_json *stages = omni_map_get(op, "stages");
    const char *entity = omni_strval(omni_map_get(op, "entity"));
    const char *name = omni_strval(omni_map_get(op, "name"));
    char *corr = NULL;
    for (i = 0; NULL != stages && OMNI_LIST == stages->type && i < stages->listlen; i++) {
      const char *stage = omni_strval(stages->list[i]);
      if (NULL == stage) {
        continue;
      }
      if (0 == strcmp(stage, "PrePoint")) {
        free(corr);
        corr = vxstn_next_corr(st);
      } else if (0 == strncmp(stage, "PreDone:", 8)) {
        vxstn_emit_op(st, plugin, corr, entity, name,
                      vxstn_outcome(true, false, 0 == strcmp(stage + 8, "ok")), 0);
      } else if (0 == strcmp(stage, "PreUnexpected")) {
        vxstn_emit_op(st, plugin, corr, entity, name, "unexpected", 0);
      }
    }
    free(corr);
  }

  events = vxstn_events(st);
  for (i = 0; i < events->len; i++) {
    const vxstn_val *e = events->items[i];
    const vxstn_val *detail = vxstn_map_get(e, kind);
    omni_json *row;
    omni_json *part;
    if (0 != strcmp(kind, vxstn_strval(vxstn_map_get(e, "kind")))) {
      continue;
    }
    row = omni_map(POOL);
    part = omni_map(POOL);
    omni_map_set(row, "kind", omni_str(POOL, kind));
    omni_map_set(row, "plugin", to_omni(vxstn_map_get(e, "plugin")));
    omni_map_set(row, "api", to_omni(vxstn_map_get(e, "api")));
    for (k = 0; NULL != keys[k]; k++) {
      omni_map_set(part, keys[k], to_omni(vxstn_map_get(detail, keys[k])));
    }
    omni_map_set(row, kind, part);
    omni_list_push(shown, row);
  }
  vxstn_val_free(events);
  vxstn_station_free(st);
  out.val = shown;
  return out;
}

/* design 5.1 and 5.3 at the seams the generated adapter calls: the
   held values hoisted by position before binding, the SDK's options
   handed to vxstn_register, vxstn_inject at send. The fetchdef and the
   options go in as const arguments, so what the SDK keeps is the input
   itself. */
static omni_result subject_inject(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  omni_json *vin = 0 < nargs ? args[0] : NULL;
  omni_json *fetchdef = omni_map_get(vin, "fetchdef");
  omni_json *held = omni_map_get(vin, "held");
  const char *plugin = omni_strval(omni_map_get(vin, "plugin"));
  const char *mode = omni_strval(omni_map_get(vin, "mode"));
  const char *url = omni_strval(omni_map_get(vin, "url"));
  const char *defurl = omni_strval(omni_map_get(fetchdef, "url"));
  vxstn_val *headers = to_station(omni_map_get(fetchdef, "headers"));
  vxstn_val *options = to_station(omni_map_get(vin, "options"));
  vxstn_val *config = to_station(omni_map_get(vin, "config"));
  vxstn_val *main_ = vxstn_map();
  vxstn_open_opts opts;
  vxstn_station *st;
  vxstn_binding *binding;
  vxstn_val *plan = NULL;
  vxstn_error *err = NULL;
  char *config_json;
  char *options_json;
  int client = 0;
  size_t i;
  (void)self;

  if (!vxstn_is_map(config)) {
    vxstn_val_free(config);
    config = vxstn_map();
  }
  vxstn_map_set(main_, "name", vxstn_str(plugin));
  vxstn_map_set(main_, "slug", vxstn_str(plugin));
  vxstn_map_set(main_, "version", vxstn_str("1.0.0"));
  vxstn_map_set(config, "main", main_);
  vxstn_map_set(config, "entity", vxstn_map());
  config_json = vxstn_canonical(config);
  options_json = vxstn_canonical(options);

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);
  for (i = 0; NULL != held && OMNI_LIST == held->type && i < held->listlen; i++) {
    vxstn_hoist_at(st, plugin, omni_strval(held->list[i]), i);
  }
  binding = vxstn_register(st, &client, config_json, options_json, NULL, &err);
  if (NULL != binding) {
    plan = vxstn_inject(st, binding->plugin, NULL != mode && 0 == strcmp(mode, "live"), url,
                        headers, defurl, &err);
  }

  if (NULL != err) {
    out.err = omni_pool_strdup(POOL, err->message);
  } else {
    omni_json *sent = omni_map(POOL);
    omni_json *kept = omni_map(POOL);
    omni_map_set(sent, "url",
                 omni_str(POOL, NULL == plan ? url : vxstn_strval(vxstn_map_get(plan, "url"))));
    omni_map_set(sent, "defurl",
                 omni_str(POOL,
                          NULL == plan ? defurl : vxstn_strval(vxstn_map_get(plan, "defurl"))));
    omni_map_set(sent, "headers", to_omni(NULL == plan ? headers : vxstn_map_get(plan, "headers")));
    omni_map_set(kept, "headers", to_omni(headers));
    omni_map_set(kept, "options", to_omni(options));
    omni_map_set(kept, "url", omni_str(POOL, defurl));
    out.val = omni_map(POOL);
    omni_map_set(out.val, "sent", sent);
    omni_map_set(out.val, "kept", kept);
  }

  vxstn_error_free(err);
  vxstn_val_free(plan);
  vxstn_binding_free(binding);
  vxstn_station_free(st);
  free(config_json);
  free(options_json);
  vxstn_val_free(config);
  vxstn_val_free(options);
  vxstn_val_free(headers);
  return out;
}

/* design 3.6: what construction hands an SDK's constructor. */
static omni_result subject_construct(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  vxstn_val *spec = to_station(0 < nargs ? args[0] : NULL);
  const char *plugin = vxstn_strval(vxstn_map_get(spec, "plugin"));
  char *placeholder = vxstn_placeholder(plugin);
  vxstn_val *made = vxstn_construct(spec, placeholder);
  (void)self;
  out.val = to_omni(made);
  vxstn_val_free(made);
  free(placeholder);
  vxstn_val_free(spec);
  return out;
}

/* design 5.1: where the transport fills the placeholder. */
static omni_result subject_fill(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  omni_json *vin = 0 < nargs ? args[0] : NULL;
  omni_json *defurl = omni_map_get(vin, "defurl");
  vxstn_val *place = to_station(omni_map_get(vin, "place"));
  vxstn_val *headers = to_station(omni_map_get(vin, "headers"));
  vxstn_val *filled = vxstn_fill(place, omni_strval(omni_map_get(vin, "placeholder")),
                                 omni_strval(omni_map_get(vin, "url")),
                                 NULL != defurl && OMNI_STR == defurl->type ? defurl->strval : NULL,
                                 headers);
  (void)self;
  out.val = to_omni(filled);
  vxstn_val_free(filled);
  vxstn_val_free(headers);
  vxstn_val_free(place);
  return out;
}

/* design 16: the allowlist as station enforces it. */
static omni_result subject_allow(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  omni_json *vin = 0 < nargs ? args[0] : NULL;
  omni_json *method = omni_map_get(vin, "method");
  vxstn_val *policy = to_station(omni_map_get(vin, "allow"));
  vxstn_val *op = to_station(omni_map_get(vin, "op"));
  (void)self;
  out.val = omni_str(POOL, vxstn_allow_check(policy, op,
                                             NULL != method && OMNI_STR == method->type
                                                 ? method->strval
                                                 : NULL));
  vxstn_val_free(op);
  vxstn_val_free(policy);
  return out;
}

/* A fake SDK whose features init in the order given, each wrapping the
   transport the one before it left, then each request as one operation,
   emitting as the generated adapter does: what reached the wire, and the
   http and op events station saw. */
typedef struct {
  vxstn_station *st;
  const char *plugin;
  const char *corr;
  const char *const *names;
  omni_json *statuses;
  size_t sent;
  int64_t *memo;
  bool *cached;
} order_fake;

static int64_t order_fetch(order_fake *fake, long at, const char *url) {
  const char *name;
  int64_t status;
  int k;
  if (0 > at) {
    omni_json *scripted = NULL;
    if (NULL != fake->statuses && OMNI_LIST == fake->statuses->type &&
        fake->sent < fake->statuses->listlen) {
      scripted = fake->statuses->list[fake->sent];
    }
    fake->sent++;
    return NULL != scripted && OMNI_NUM == scripted->type ? (int64_t)scripted->numval : 200;
  }
  name = fake->names[at];
  if (0 == strcmp(name, "test")) {
    return 200;
  }
  if (0 == strcmp(name, "station")) {
    int64_t started = vxstn_now_ms();
    status = order_fetch(fake, at - 1, url);
    vxstn_emit_http(fake->st, fake->plugin, fake->corr, "GET", url, status, started, 0);
    return status;
  }
  if (0 == strcmp(name, "retry")) {
    status = order_fetch(fake, at - 1, url);
    for (k = 0; k < 2 && 503 == status; k++) {
      status = order_fetch(fake, at - 1, url);
    }
    return status;
  }
  if (0 == strcmp(name, "cache")) {
    if (!fake->cached[at]) {
      fake->memo[at] = order_fetch(fake, at - 1, url);
      fake->cached[at] = true;
    }
    return fake->memo[at];
  }
  return order_fetch(fake, at - 1, url);
}

static omni_result subject_order(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  omni_json *vin = 0 < nargs ? args[0] : NULL;
  omni_json *features = omni_map_get(vin, "features");
  omni_json *requests = omni_map_get(vin, "requests");
  size_t n = NULL != features && OMNI_LIST == features->type ? features->listlen : 0;
  const char **names = (const char **)calloc(0 == n ? 1 : n, sizeof(char *));
  omni_json *shown;
  order_fake fake;
  vxstn_open_opts opts;
  vxstn_error *err;
  vxstn_val *events;
  size_t i;
  long r;
  (void)self;

  for (i = 0; i < n; i++) {
    names[i] = omni_strval(features->list[i]);
  }
  err = vxstn_wrap_order_check(names, n);
  if (NULL != err) {
    out.err = omni_pool_strdup(POOL, err->message);
    vxstn_error_free(err);
    free(names);
    return out;
  }

  memset(&fake, 0, sizeof(fake));
  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  fake.st = vxstn_station_new(&opts, NULL);
  fake.plugin = omni_strval(omni_map_get(vin, "plugin"));
  fake.names = names;
  fake.statuses = omni_map_get(vin, "statuses");
  fake.memo = (int64_t *)calloc(0 == n ? 1 : n, sizeof(int64_t));
  fake.cached = (bool *)calloc(0 == n ? 1 : n, sizeof(bool));
  for (r = 0; NULL != requests && OMNI_NUM == requests->type && r < (long)requests->numval; r++) {
    char *corr = vxstn_next_corr(fake.st);
    int64_t status;
    fake.corr = corr;
    status = order_fetch(&fake, (long)n - 1, "https://api.example.com/v1/notes");
    vxstn_emit_op(fake.st, fake.plugin, corr, "note", "list",
                  vxstn_outcome(true, false, status < 400), 0);
    free(corr);
  }

  shown = omni_list(POOL);
  events = vxstn_events(fake.st);
  for (i = 0; i < events->len; i++) {
    const vxstn_val *e = events->items[i];
    const char *kind = vxstn_strval(vxstn_map_get(e, "kind"));
    omni_json *row;
    if (NULL == kind || (0 != strcmp(kind, "http") && 0 != strcmp(kind, "op"))) {
      continue;
    }
    row = omni_map(POOL);
    omni_map_set(row, "kind", omni_str(POOL, kind));
    if (0 == strcmp(kind, "http")) {
      omni_map_set(row, "status", to_omni(vxstn_map_get(vxstn_map_get(e, "http"), "status")));
    } else {
      omni_map_set(row, "outcome", to_omni(vxstn_map_get(vxstn_map_get(e, "op"), "outcome")));
    }
    omni_list_push(shown, row);
  }
  out.val = omni_map(POOL);
  omni_map_set(out.val, "sent", omni_num(POOL, (double)fake.sent));
  omni_map_set(out.val, "events", shown);

  vxstn_val_free(events);
  vxstn_station_free(fake.st);
  free(fake.memo);
  free(fake.cached);
  free(names);
  return out;
}

/* Held values over a text, or one request through a fake SDK's transport
   with its credential resident or kept in its own options, its failure,
   which quotes a header where one is named, handled as the generated
   adapter handles one: the failure as the SDK sees it, and the http and
   error events station recorded. */
static omni_result subject_scrub(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  omni_json *vin = 0 < nargs ? args[0] : NULL;
  omni_json *text = omni_map_get(vin, "text");
  omni_json *answer = omni_map_get(vin, "answer");
  omni_json *fetchdef = omni_map_get(vin, "fetchdef");
  omni_json *fail = omni_map_get(answer, "fail");
  omni_json *status = omni_map_get(answer, "status");
  omni_json *quote = omni_map_get(answer, "quote");
  omni_json *apikey = omni_map_get(vin, "apikey");
  omni_json *sdkopts = omni_map_get(vin, "options");
  const char *url = omni_strval(omni_map_get(vin, "url"));
  const char *defurl = omni_strval(omni_map_get(fetchdef, "url"));
  const char *sendurl = url;
  const char *senddef = defurl;
  vxstn_val *headers;
  vxstn_val *config;
  vxstn_val *main_;
  vxstn_val *options;
  vxstn_val *auth;
  vxstn_val *plan;
  vxstn_val *events;
  vxstn_open_opts opts;
  vxstn_station *st;
  vxstn_binding *binding;
  vxstn_error *err = NULL;
  omni_json *shown;
  char *config_json;
  char *options_json = NULL;
  char *every;
  char *scrubbed;
  bool placed = false;
  int64_t started;
  int client = 0;
  size_t i;
  (void)self;

  memset(&opts, 0, sizeof(opts));
  opts.proxy = "off";
  st = vxstn_station_new(&opts, NULL);

  if (NULL != text && OMNI_STR == text->type) {
    omni_json *held = omni_map_get(vin, "held");
    for (i = 0; NULL != held && OMNI_LIST == held->type && i < held->listlen; i++) {
      char name[32];
      snprintf(name, sizeof(name), "held%zu", i);
      vxstn_hoist(st, name, omni_strval(held->list[i]));
    }
    scrubbed = vxstn_redact(st, omni_strval(text));
    out.val = omni_str(POOL, scrubbed);
    free(scrubbed);
    vxstn_station_free(st);
    return out;
  }

  config = to_station(omni_map_get(vin, "config"));
  if (!vxstn_is_map(config)) {
    vxstn_val_free(config);
    config = vxstn_map();
  }
  if (NULL == vxstn_map_get(config, "options")) {
    options = vxstn_map();
    auth = vxstn_map();
    vxstn_map_set(auth, "prefix", vxstn_str("Bearer"));
    vxstn_map_set(options, "server", vxstn_map());
    vxstn_map_set(options, "auth", auth);
    vxstn_map_set(config, "options", options);
  }
  main_ = vxstn_map();
  vxstn_map_set(main_, "name", vxstn_str(omni_strval(omni_map_get(vin, "plugin"))));
  vxstn_map_set(main_, "slug", vxstn_str(omni_strval(omni_map_get(vin, "plugin"))));
  vxstn_map_set(main_, "version", vxstn_str("1.0.0"));
  vxstn_map_set(config, "main", main_);
  vxstn_map_set(config, "entity", vxstn_map());
  config_json = vxstn_canonical(config);
  headers = to_station(omni_map_get(fetchdef, "headers"));
  if (NULL != sdkopts) {
    options = to_station(sdkopts);
    options_json = vxstn_canonical(options);
    vxstn_val_free(options);
  }

  if (NULL != apikey) {
    vxstn_hoist(st, omni_strval(omni_map_get(vin, "plugin")), omni_strval(apikey));
  }
  binding = vxstn_register(st, &client, config_json, options_json, NULL, &err);
  plan = vxstn_inject(st, binding->plugin, true, url, headers, defurl, &err);
  if (NULL != plan) {
    const vxstn_val *placedv = vxstn_map_get(plan, "placed");
    sendurl = vxstn_strval(vxstn_map_get(plan, "url"));
    if (NULL != vxstn_map_get(plan, "defurl")) {
      senddef = vxstn_strval(vxstn_map_get(plan, "defurl"));
    }
    placed = NULL != placedv && placedv->b;
  }

  started = vxstn_now_ms();
  out.val = omni_map(POOL);
  if (NULL != fail && OMNI_BOOL == fail->type && fail->boolval) {
    vxstn_sb sb;
    char *msg;
    vxstn_sb_init(&sb);
    vxstn_sb_put(&sb, "failed: GET ");
    vxstn_sb_put(&sb, sendurl);
    vxstn_sb_put(&sb, " (");
    vxstn_sb_put(&sb, senddef);
    vxstn_sb_put(&sb, ")");
    if (NULL != quote && OMNI_STR == quote->type) {
      const vxstn_val *sent = NULL == plan ? headers : vxstn_map_get(plan, "headers");
      vxstn_sb_put(&sb, " ");
      vxstn_sb_put(&sb, omni_strval(quote));
      vxstn_sb_put(&sb, ": ");
      vxstn_sb_put(&sb, vxstn_strval(vxstn_map_get(sent, omni_strval(quote))));
    }
    msg = sb.buf;
    vxstn_emit_http(st, binding->plugin, NULL, "GET", url, 0, started, 0);
    vxstn_emit_err(st, binding->plugin, NULL, NULL, msg);
    if (placed) {
      scrubbed = vxstn_redact(st, msg);
      free(msg);
      msg = scrubbed;
    }
    omni_map_set(out.val, "err", omni_str(POOL, msg));
    free(msg);
  } else {
    const char *body = omni_strval(omni_map_get(answer, "body"));
    vxstn_emit_http(st, binding->plugin, NULL, "GET", url,
                    NULL != status && OMNI_NUM == status->type ? (int64_t)status->numval : 0,
                    started, NULL == body ? 0 : (int64_t)strlen(body));
  }

  events = vxstn_events(st);
  shown = omni_list(POOL);
  for (i = 0; i < events->len; i++) {
    const vxstn_val *e = events->items[i];
    const char *kind = vxstn_strval(vxstn_map_get(e, "kind"));
    omni_json *row = omni_map(POOL);
    if (NULL != kind && 0 == strcmp(kind, "http")) {
      omni_map_set(row, "status", to_omni(vxstn_map_get(vxstn_map_get(e, "http"), "status")));
    } else if (NULL != kind && 0 == strcmp(kind, "error")) {
      omni_map_set(row, "message", to_omni(vxstn_map_get(vxstn_map_get(e, "err"), "message")));
    } else {
      continue;
    }
    omni_map_set(row, "kind", omni_str(POOL, kind));
    omni_list_push(shown, row);
  }
  every = vxstn_canonical(events);
  scrubbed = vxstn_redact(st, every);
  omni_map_set(out.val, "events", shown);
  omni_map_set(out.val, "clean", omni_bool(POOL, 0 == strcmp(every, scrubbed) ? 1 : 0));

  free(every);
  free(scrubbed);
  vxstn_val_free(events);
  vxstn_error_free(err);
  vxstn_val_free(plan);
  vxstn_binding_free(binding);
  vxstn_station_free(st);
  free(config_json);
  free(options_json);
  vxstn_val_free(config);
  vxstn_val_free(headers);
  return out;
}

/* One request through the solo gate as the generated adapter makes it:
   refused, with its error event, or sent, with its http event. */
static omni_result subject_solo(omni_subject *self, omni_json **args, size_t nargs) {
  omni_result out = {NULL, NULL};
  omni_json *vin = 0 < nargs ? args[0] : NULL;
  omni_json *authin = omni_map_get(vin, "auth");
  omni_json *blockin = omni_map_get(vin, "block");
  const char *plugin = omni_strval(omni_map_get(vin, "plugin"));
  const char *url = omni_strval(omni_map_get(vin, "url"));
  const char *mode = omni_strval(omni_map_get(vin, "mode"));
  vxstn_val *config = vxstn_map();
  vxstn_val *main_ = vxstn_map();
  vxstn_val *options = vxstn_map();
  vxstn_val *station = vxstn_map();
  vxstn_val *profiles = vxstn_map();
  vxstn_val *profile = vxstn_map();
  vxstn_val *sdk = vxstn_map();
  vxstn_val *events;
  vxstn_open_opts opts;
  vxstn_station *st;
  vxstn_binding *binding;
  vxstn_error *err = NULL;
  vxstn_error *refusal;
  omni_json *shown;
  char *config_json;
  char *station_json;
  bool has_policy = false;
  int sent = 0;
  int client = 0;
  size_t i;
  (void)self;

  vxstn_map_set(main_, "name", vxstn_str(plugin));
  vxstn_map_set(main_, "slug", vxstn_str(plugin));
  vxstn_map_set(main_, "version", vxstn_str("1.0.0"));
  vxstn_map_set(config, "main", main_);
  vxstn_map_set(options, "server", vxstn_map());
  if (NULL != authin && OMNI_BOOL == authin->type && authin->boolval) {
    vxstn_val *auth = vxstn_map();
    vxstn_map_set(auth, "prefix", vxstn_str("Bearer"));
    vxstn_map_set(options, "auth", auth);
  }
  vxstn_map_set(config, "options", options);
  vxstn_map_set(config, "entity", vxstn_map());
  config_json = vxstn_canonical(config);

  if (NULL != blockin) {
    vxstn_map_set(sdk, plugin, to_station(blockin));
  }
  vxstn_map_set(profile, "sdk", sdk);
  vxstn_map_set(profiles, "default", profile);
  vxstn_map_set(station, "station", vxstn_int(1));
  vxstn_map_set(station, "profiles", profiles);
  station_json = vxstn_canonical(station);

  memset(&opts, 0, sizeof(opts));
  opts.proxy = omni_strval(omni_map_get(vin, "proxy"));
  opts.config_json = station_json;
  st = vxstn_station_new(&opts, &err);
  binding = NULL == st ? NULL : vxstn_register(st, &client, config_json, NULL, NULL, &err);
  if (NULL == binding) {
    out.err = omni_pool_strdup(POOL, NULL == err ? "register failed" : err->message);
    vxstn_error_free(err);
    vxstn_station_free(st);
    free(station_json);
    free(config_json);
    vxstn_val_free(station);
    vxstn_val_free(config);
    return out;
  }

  out.val = omni_map(POOL);
  {
    omni_json *opin = omni_map_get(vin, "op");
    omni_json *entity = omni_map_get(opin, "entity");
    omni_json *action = omni_map_get(opin, "action");
    vxstn_val *op =
        NULL == opin || OMNI_MAP != opin->type
            ? NULL
            : vxstn_op_ref(NULL != entity && OMNI_STR == entity->type ? entity->strval : NULL,
                           omni_strval(omni_map_get(opin, "name")),
                           NULL != action && OMNI_STR == action->type ? action->strval : NULL);
    refusal = vxstn_solo_refusal(st, binding->plugin, NULL != mode && 0 == strcmp(mode, "live"),
                                 url, op, "GET", &has_policy);
    vxstn_val_free(op);
  }
  if (NULL != refusal) {
    vxstn_emit_err(st, binding->plugin, NULL, refusal->code, refusal->message);
    omni_map_set(out.val, "err", omni_str(POOL, refusal->message));
    vxstn_error_free(refusal);
  } else {
    int64_t started = vxstn_now_ms();
    sent++;
    vxstn_emit_http(st, binding->plugin, NULL, "GET", url, 200, started, 0);
  }

  events = vxstn_events(st);
  shown = omni_list(POOL);
  for (i = 0; i < events->len; i++) {
    const vxstn_val *e = events->items[i];
    const char *kind = vxstn_strval(vxstn_map_get(e, "kind"));
    omni_json *row = omni_map(POOL);
    if (NULL != kind && 0 == strcmp(kind, "http")) {
      omni_map_set(row, "status", to_omni(vxstn_map_get(vxstn_map_get(e, "http"), "status")));
    } else if (NULL != kind && 0 == strcmp(kind, "error")) {
      omni_map_set(row, "code", to_omni(vxstn_map_get(vxstn_map_get(e, "err"), "code")));
      omni_map_set(row, "message", to_omni(vxstn_map_get(vxstn_map_get(e, "err"), "message")));
    } else {
      continue;
    }
    omni_map_set(row, "kind", omni_str(POOL, kind));
    omni_list_push(shown, row);
  }
  omni_map_set(out.val, "sent", omni_num(POOL, (double)sent));
  omni_map_set(out.val, "events", shown);

  vxstn_val_free(events);
  vxstn_binding_free(binding);
  vxstn_station_free(st);
  free(station_json);
  free(config_json);
  vxstn_val_free(station);
  vxstn_val_free(config);
  return out;
}

/* ---- the driver table: what runs -----------------------------------
 *
 * DRIVERS is the opt-in surface: a section runs if and only if it has a
 * row here, and the runs below are generated from it. `sections-covered`
 * then asserts that it and PENDING are exactly what the corpus carries,
 * so a section quietly dropped from DRIVERS to make a red test go away
 * fails loudly instead of going unnoticed.
 *
 * C has no dynamic test registry, so the table is a static array
 * iterated by main() - the same two properties the dynamic ports get
 * from generating their tests. */

typedef struct {
  const char *name;
  omni_result (*call)(omni_subject *, omni_json **, size_t);
} driver_row;

static const driver_row DRIVERS[] = {
    {"secretname", subject_secretname},
    {"placeholder", subject_placeholder},
    {"substitute", subject_substitute},
    {"descriptor", subject_descriptor},
    {"descriptorwarnings", subject_descriptorwarnings},
    {"canonical", subject_canonical},
    {"config", subject_config},
    {"instance", subject_instance},
    {"instanceref", subject_instanceref},
    {"feature", subject_feature},
    {"errors", subject_errors},
    {"event", subject_event},
    {"inject", subject_inject},
    {"order", subject_order},
    {"scrub", subject_scrub},
    {"solo", subject_solo},
    {"construct", subject_construct},
    {"fill", subject_fill},
    {"allow", subject_allow},
};

#define DRIVER_COUNT (sizeof(DRIVERS) / sizeof(DRIVERS[0]))

/* The entries the running section has handed its subject. */
static size_t RAN = 0;

static omni_result counted(omni_subject *self, omni_json **args, size_t nargs) {
  RAN++;
  return ((const driver_row *)self->data)->call(self, args, nargs);
}

static omni_subject *makesubject(const driver_row *row) {
  omni_subject *subject = (omni_subject *)omni_pool_alloc(POOL, sizeof(omni_subject));
  subject->call = counted;
  subject->data = (void *)row;
  return subject;
}

/* The sections this port deliberately does NOT run, with the reason - a
 * recorded decision, not an omission. */
typedef struct {
  const char *name;
  const char *reason;
} pending_row;

#define NO_WIRE "tier C has no wire client in v1 (station.md 8)"

static const pending_row PENDING[] = {
    {"degrade", NO_WIRE},
    {"envelope", NO_WIRE},
    {"redact", NO_WIRE},
};

#define PENDING_COUNT (sizeof(PENDING) / sizeof(PENDING[0]))

/* ---- harness (the omni c fib harness pattern) ---------------------- */

static void report(const char *name, int failed, const char *message) {
  if (failed) {
    FAILCOUNT++;
    printf("FAIL - %s\n%s\n", name, NULL == message ? "" : message);
  } else if (0 < RAN) {
    PASSCOUNT++;
    printf("ok   - %s: %lu cases\n", name, (unsigned long)RAN);
  } else {
    PASSCOUNT++;
    printf("ok   - %s\n", name);
  }
}

static int wanted(const char *name) { return NULL == ONLY || 0 == strcmp(ONLY, name); }

/* Find the shared spec directory by walking up from the working dir. */
static char *specfile(const char *name) {
  static char path[4200];
  char dir[4096];
  int step;

  if (NULL == getcwd(dir, sizeof(dir))) {
    return NULL;
  }

  for (step = 0; step < 8; step++) {
    FILE *probe;
    snprintf(path, sizeof(path), "%s/spec/%s", dir, name);
    probe = fopen(path, "rb");
    if (NULL != probe) {
      fclose(probe);
      return path;
    }

    {
      char *slash = strrchr(dir, '/');
      if (NULL == slash || dir == slash) {
        break;
      }
      *slash = '\0';
    }
  }

  return NULL;
}

static void rungroup(omni_runpack *pack, const char *name, omni_subject *subject) {
  char *err = NULL;
  int failed;
  omni_json *set;

  if (!wanted(name)) {
    return;
  }

  /* The corpus must actually carry a set of this name - a renamed
   * section quietly matching nothing is the failure mode a table-driven
   * suite would otherwise hide. */
  set = omni_set(pack, name);
  if (NULL == set) {
    report(name, 1, "corpus section missing");
    return;
  }

  /* nonull: spec nulls arrive as real nulls, which is what the station
   * subjects mean (the ts port denulls by hand; same effect). */
  RAN = 0;
  failed = omni_runsetflags(pack, set, omni_flags_nonull(), subject, &err);
  report(name, failed, err);
  RAN = 0;
}

/* Section completeness (design 13). Reads spec/station.json AS RAW
   JSON - not through the runner, which resolves and normalizes a named
   section and would hide one it never resolved - and asserts that the
   section names it carries are EXACTLY the DRIVERS and PENDING rows.
   Not a subset either way: a section added to the corpus and not picked
   up here fails loudly instead of never running, and a stale driver or
   pin fails rather than rotting. */
static int cmp_names(const void *a, const void *b) {
  return strcmp(*(const char *const *)a, *(const char *const *)b);
}

static void sections_covered(const char *specpath) {
  FILE *f = fopen(specpath, "rb");
  char *text;
  long size;
  vxstn_val *spec;
  const vxstn_val *sections;
  const char **present;
  const char **covered;
  size_t npresent, ncovered = DRIVER_COUNT + PENDING_COUNT;
  size_t i;
  vxstn_sb msg;
  int failed = 0;

  if (!wanted("sections-covered")) {
    return;
  }
  if (NULL == f) {
    report("sections-covered", 1, "cannot read spec/station.json");
    return;
  }
  fseek(f, 0, SEEK_END);
  size = ftell(f);
  fseek(f, 0, SEEK_SET);
  text = (char *)malloc((size_t)size + 1);
  if (1 != fread(text, (size_t)size, 1, f)) {
    fclose(f);
    free(text);
    report("sections-covered", 1, "cannot read spec/station.json");
    return;
  }
  text[size] = '\0';
  fclose(f);

  spec = vxstn_parse_json(text, NULL);
  free(text);
  if (NULL == spec) {
    report("sections-covered", 1, "cannot parse spec/station.json");
    return;
  }

  sections = vxstn_map_get(vxstn_map_get(spec, "primary"), "station");
  present = vxstn_sortedkeys(sections, &npresent);

  covered = (const char **)malloc(ncovered * sizeof(char *));
  for (i = 0; i < DRIVER_COUNT; i++) {
    covered[i] = DRIVERS[i].name;
  }
  for (i = 0; i < PENDING_COUNT; i++) {
    covered[DRIVER_COUNT + i] = PENDING[i].name;
  }
  qsort(covered, ncovered, sizeof(char *), cmp_names);

  vxstn_sb_init(&msg);
  if (npresent != ncovered) {
    failed = 1;
  } else {
    for (i = 0; i < npresent; i++) {
      if (0 != strcmp(present[i], covered[i])) {
        failed = 1;
        break;
      }
    }
  }
  if (failed) {
    vxstn_sb_put(&msg, "  corpus:  ");
    for (i = 0; i < npresent; i++) {
      vxstn_sb_put(&msg, 0 == i ? "" : ", ");
      vxstn_sb_put(&msg, present[i]);
    }
    vxstn_sb_put(&msg, "\n  covered: ");
    for (i = 0; i < ncovered; i++) {
      vxstn_sb_put(&msg, 0 == i ? "" : ", ");
      vxstn_sb_put(&msg, covered[i]);
    }
  }
  report("sections-covered", failed, msg.buf);

  free(msg.buf);
  free(present);
  free((void *)covered);
  vxstn_val_free(spec);
}

int main(int argc, char **argv) {
  char *path;
  char *err = NULL;
  omni_runner *runner;
  omni_runpack *pack;

  POOL = omni_pool_new();

  if (1 < argc) {
    ONLY = argv[1];
  }

  path = specfile("station.json");
  if (NULL == path) {
    printf("station: spec not found: station.json\n");
    omni_pool_free(POOL);
    return 1;
  }

  runner = omni_make_runner(POOL, path, NULL, NULL, &err);
  if (NULL == runner) {
    printf("%s\n", err);
    omni_pool_free(POOL);
    return 1;
  }

  pack = omni_runner_run(runner, "station", NULL, &err);
  if (NULL == pack) {
    printf("%s\n", err);
    omni_pool_free(POOL);
    return 1;
  }

  /* Only now, as omni's reader takes a number's point from the locale. */
  setlocale(LC_ALL, "");

  sections_covered(path);

  /* REGISTERED FROM THE TABLE, never written out by hand: a section
     named in DRIVERS cannot silently fail to execute. */
  {
    size_t i;
    for (i = 0; i < DRIVER_COUNT; i++) {
      rungroup(pack, DRIVERS[i].name, makesubject(&DRIVERS[i]));
    }
  }

  printf("\n%d passed, %d failed\n", PASSCOUNT, FAILCOUNT);

  omni_pool_free(POOL);

  return 0 == FAILCOUNT ? 0 : 1;
}
