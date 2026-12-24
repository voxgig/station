// Station feature: binds this SDK to a voxgig/station control surface -
// registration, wire-truth http events, and placeholder credential
// injection. Thin by design - every DECISION it enforces (wrap order,
// host policy, secret resolution, event shapes, error codes) lives in
// the station library (station design 2); this file is only the bridge
// between the SDK's voxgig_value/Fetcher types and that library.
//
// The station library rides VENDORED beside this file, at
// feature/station/voxgig_station.{h,c} - C has no package registry to
// declare a dependency in (station design 9.2), so the tier-C library
// ships with the feature source and the SDK Makefile's feature/*/*.c
// wildcard compiles it. Its canonical source is the voxgig/station
// repo's c/ port; the copy here is refreshed by the sdkgen-station
// package, so never edit it in a generated project (add is overwrite).
//
// C has no extend seam and no connect/adopt (station design 3.1: for c,
// regeneration with this feature is the only retrofit), so binding is
// the INVERTED form only: the app opens a station (vxstn_open) and
// constructs the SDK with options.feature.station.active = true; this
// feature binds to the ambient instance - or to an isolated one, named
// by the token vxstn_options() puts in the entry or handed through the
// options as a station_handle_value() entry - during construction. No
// station open -> inert no-op that emits nothing and fails nothing
// (station design 3.1).
//
// Registration reads the SDK's options and writes nothing into them
// (station design 3.6): the credential is placed at the transport.
//
// C also cannot throw from init, so guard trips (station_wrap_order,
// station_bound_twice) fail LOUDLY on the operation path instead: the
// error event is emitted once at init and every request through the
// wrap returns the guard's code until the configuration is fixed. One
// honest limit of that idiom: a list-form feature order that puts
// station BEFORE test lets the mock transport REPLACE the failing wrap
// afterwards (test replaces, it does not wrap), leaving the error
// event as the only signal - the map-form default order (the generated
// make_options station-after-test splice) never produces that layout.

#include "sdk.h"

#include "station/voxgig_station.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
  Feature base;
  char* name;
  bool active;
  voxgig_value* add_opts;
  voxgig_value* options;
  vxstn_station* st; // NULL while inert (no station open at construction)
  char* slug;        // registered slug (NULL while inert/failed)
  char* fail_code;   // a tripped guard: every request fails with this
  char* fail_msg;
} StationFeature;

typedef struct {
  Fetcher* inner;
  StationFeature* sf;
} StationLink;

// ---- station handle in options -------------------------------------------
//
// The ambient instance needs no handle. An ISOLATED station (tests,
// multi-tenant hosts) rides the feature options as a FUNC value whose
// closure holds the pointer - the generated make_options deep-clones
// and merges the options, and voxgig_clone copies a FUNC's fn+ud
// verbatim, so the handle survives the trip (the lua/perl ports'
// closure device, for the same reason).

static voxgig_value* station_handle_fn(void* ud, voxgig_value* arg) {
  (void)arg;
  return v_int((int64_t)(intptr_t)ud);
}

voxgig_value* station_handle_value(vxstn_station* st) {
  return vfn(station_handle_fn, (void*)st);
}

static vxstn_station* station_resolve(voxgig_value* fopts) {
  voxgig_value* handle = getp(fopts, "station");
  if (voxgig_is_string(handle)) {
    vxstn_station* named = vxstn_token_station(voxgig_as_string(handle));
    if (NULL != named) {
      return named;
    }
  }
  if (voxgig_is_func(handle)) {
    voxgig_value* got = call_vfn(handle, voxgig_new_undef());
    if (voxgig_is_number(got)) {
      return (vxstn_station*)(intptr_t)to_int(got);
    }
  }
  return vxstn_current();
}

// ---- value bridging ------------------------------------------------------

// Shallow map copy (copy-on-inject, station design 5.3): the generated
// request machinery shares references - fetchdef.headers IS
// spec.headers, and ctrl.explain holds the fetchdef - so the fetchdef
// and its headers map are duplicated before any swap; the object graph
// reachable from ctx/spec/ctrl holds only the placeholder, ever.
static voxgig_value* shallow_copy_map(voxgig_value* m) {
  voxgig_value* out = voxgig_new_map();
  if (voxgig_is_map(m)) {
    voxgig_map* mm = voxgig_as_map(m);
    for (size_t i = 0; i < mm->len; i++) {
      setp(out, mm->entries[i].key, voxgig_retain(mm->entries[i].value));
    }
  }
  return out;
}

// The headers as vxstn_inject reads them: each string, and every other
// value as a null that keeps its key.
static vxstn_val* header_view(voxgig_value* headers) {
  vxstn_val* view = vxstn_map();
  if (voxgig_is_map(headers)) {
    voxgig_map* hm = voxgig_as_map(headers);
    for (size_t i = 0; i < hm->len; i++) {
      voxgig_value* hv = hm->entries[i].value;
      vxstn_map_set(view, hm->entries[i].key,
                    voxgig_is_string(hv) ? vxstn_str(voxgig_as_string(hv)) : vxstn_null());
    }
  }
  return view;
}

static bool has_key(voxgig_value* m, const char* key) {
  if (voxgig_is_map(m)) {
    voxgig_map* mm = voxgig_as_map(m);
    for (size_t i = 0; i < mm->len; i++) {
      if (0 == strcmp(mm->entries[i].key, key)) return true;
    }
  }
  return false;
}

// vxstn_inject's plan written into `senddef`, already a copy: the headers
// to send, a key the plan dropped gone and every other value not a string
// kept as it was, and the fetchdef url. Returns the URL to send, malloc'd.
static char* station_apply(voxgig_value* senddef, const vxstn_val* plan, bool* placed) {
  voxgig_value* old = getp(senddef, "headers");
  voxgig_value* headers = voxgig_new_map();
  const vxstn_val* sent = vxstn_map_get(plan, "headers");
  const vxstn_val* defurl = vxstn_map_get(plan, "defurl");
  const vxstn_val* placedv = vxstn_map_get(plan, "placed");

  if (voxgig_is_map(old)) {
    voxgig_map* om = voxgig_as_map(old);
    for (size_t i = 0; i < om->len; i++) {
      const vxstn_val* pv = vxstn_map_get(sent, om->entries[i].key);
      voxgig_value* ov = om->entries[i].value;
      if (NULL == pv) continue;
      if (vxstn_is_str(pv) && !(voxgig_is_string(ov) && 0 == strcmp(pv->str, voxgig_as_string(ov)))) {
        setp(headers, om->entries[i].key, v_str(pv->str));
      } else {
        setp(headers, om->entries[i].key, voxgig_retain(ov));
      }
    }
  }
  for (size_t i = 0; NULL != sent && i < sent->mlen; i++) {
    if (!has_key(old, sent->keys[i]) && vxstn_is_str(sent->vals[i])) {
      setp(headers, sent->keys[i], v_str(sent->vals[i]->str));
    }
  }
  setp(senddef, "headers", headers);
  if (NULL != defurl) {
    setp(senddef, "url", v_str(vxstn_strval(defurl)));
  }
  *placed = NULL != placedv && placedv->b;
  return strdup(vxstn_strval(vxstn_map_get(plan, "url")));
}

// The SDK's options as registration reads them, as JSON: features and
// `system` hold functions and fixtures registration never reads.
static char* options_json(Context* ctx) {
  voxgig_value* view = voxgig_new_map();
  char* out;
  if (voxgig_is_map(ctx->options)) {
    voxgig_map* mm = voxgig_as_map(ctx->options);
    for (size_t i = 0; i < mm->len; i++) {
      const char* key = mm->entries[i].key;
      if (0 != strcmp(key, "feature") && 0 != strcmp(key, "system")) {
        setp(view, key, voxgig_retain(mm->entries[i].value));
      }
    }
  }
  out = voxgig_jsonify(view, NULL);
  return out ? out : strdup("{}");
}

// The operation a context names, as the allowlist reads it (station
// design 16): an action rides the request as `$action`.
static vxstn_val* op_of(Context* ctx) {
  const char* input = ctx->op && ctx->op->input ? ctx->op->input : "";
  voxgig_value* req = 0 == strcmp(input, "data") ? ctx->reqdata : ctx->reqmatch;
  return vxstn_op_ref(ctx->op ? ctx->op->entity : NULL, ctx->op ? ctx->op->name : NULL,
                      get_str(req, "$action"));
}

// The per-op correlation state PrePoint stashed on the SDK's own ctx
// (ctx.out_extra "station$"). corr may be NULL (direct/graphql bypass
// the hook pipeline but not the transport).
static const char* op_corr(Context* ctx, int64_t* start_out) {
  voxgig_value* stv = ctx_out_extra_get(ctx, "station$");
  if (start_out) {
    voxgig_value* start = getp(stv, "start");
    *start_out = voxgig_is_number(start) ? to_int(start) : 0;
  }
  return get_str(stv, "corr");
}

// ---- the transport middleware (station design 3.3, 5.3) ------------------

static voxgig_value* station_fetch(Fetcher* self, Context* ctx, const char* url,
                                   voxgig_value* fetchdef, PNError** err) {
  StationLink* link = (StationLink*)self->state;
  StationFeature* sf = link->sf;
  vxstn_station* st = sf->st;
  const char* corr;
  int64_t started;
  voxgig_value* senddef = fetchdef;
  char* sendurl = NULL;
  bool placed = false;
  bool live;
  bool has_policy = false;
  PNError* e = NULL;
  voxgig_value* out;

  *err = NULL;

  // A tripped construction guard fails every request loudly rather than
  // silently reporting non-wire events (station design 3.3).
  if (sf->fail_code) {
    *err = context_make_error(ctx, sf->fail_code, sf->fail_msg);
    return NULL;
  }

  corr = op_corr(ctx, NULL);
  live = ctx->client && ctx->client->mode && 0 == strcmp(ctx->client->mode, "live");

  // Every solo refusal is the library's (station design 2.1, 14, 16):
  // the allowlist in any mode, `require` on the operation path, never the
  // constructor, and for a live request the policy mode, the hosts
  // allowlist and a `resolve: proxy` instance, none of which solo can
  // serve. direct() and graphql() name the operation `direct`.
  {
    vxstn_val* op = op_of(ctx);
    vxstn_error* refusal = vxstn_solo_refusal(st, sf->slug, live, url, op,
                                              get_str(fetchdef, "method"), &has_policy);
    vxstn_val_free(op);
    if (NULL != refusal) {
      vxstn_emit_err(st, sf->slug, corr, refusal->code, refusal->message);
      *err = context_make_error(ctx, refusal->code, refusal->message);
      vxstn_error_free(refusal);
      return NULL;
    }
  }

  // Under a hosts policy the fetchdef asks for manual redirects - a 3xx
  // is a response like any other, so a Location off the allowlist cannot
  // pull an automatic credentialed follow-up to an unapproved host
  // (design 8.2's rule at the library seam). NOTE the C SDK's live
  // transport is the app-supplied options.system.fetch; it should
  // honour the redirect slot.
  if (live && has_policy) {
    senddef = shallow_copy_map(senddef);
    setp(senddef, "redirect", v_str("manual"));
  }

  // Placement: the placeholder where the SDK placed no credential, in
  // any mode, then injection at the last boundary, below every recording
  // feature, and never into mock transports (station design 3.3, 5.1) -
  // in test/mock modes the placeholder rides through untouched, so real
  // credentials never enter in-memory mock stores. Copy-on-inject
  // (design 5.3).
  {
    vxstn_error* serr = NULL;
    vxstn_val* view = header_view(getp(senddef, "headers"));
    voxgig_value* defurl = getp(senddef, "url");
    vxstn_val* plan = vxstn_inject(st, sf->slug, live, url, view,
                                   voxgig_is_string(defurl) ? voxgig_as_string(defurl) : NULL,
                                   &serr);
    vxstn_val_free(view);
    if (NULL != serr) {
      vxstn_emit_err(st, sf->slug, corr, serr->code, serr->message);
      *err = context_make_error(ctx, serr->code, serr->message);
      vxstn_error_free(serr);
      return NULL;
    }
    if (NULL != plan) {
      if (senddef == fetchdef) {
        senddef = shallow_copy_map(senddef);
      }
      sendurl = station_apply(senddef, plan, &placed);
      vxstn_val_free(plan);
    }
  }

  started = vxstn_now_ms();
  out = link->inner->fn(link->inner, ctx, sendurl ? sendurl : url, senddef, &e);

  if (e) {
    // One http event per attempt, wire truth even for failures.
    vxstn_emit_http(st, sf->slug, corr, get_str(senddef, "method"), url, 0, started, 0);
    vxstn_emit_err(st, sf->slug, corr, e->code, e->msg);
    // A transport error may quote its URL, which carries a query-placed value.
    if (placed) {
      char* msg = vxstn_redact(st, e->msg);
      free(e->msg);
      e->msg = msg;
    }
    free(sendurl);
    *err = e;
    return out;
  }

  {
    int64_t status = 0;
    int64_t bytes = 0;
    if (voxgig_is_map(out)) {
      fres_status(out, &status);
      bytes = fparse_int(fres_header(out, "content-length"), 0);
    }
    vxstn_emit_http(st, sf->slug, corr, get_str(senddef, "method"), url,
                    status, started, bytes);
  }

  free(sendurl);
  return out;
}

// ---- op events (the hook bridge, station design 3 item 3) ----------------

static void station_op_event(StationFeature* sf, Context* ctx, const char* forced) {
  SdkResult* result = ctx->out_result ? ctx->out_result : ctx->result;
  const char* outcome = forced
      ? forced
      : vxstn_outcome(NULL != result, NULL != result && NULL != result->err,
                      NULL != result && result->ok);
  int64_t start = 0;
  const char* corr = op_corr(ctx, &start);
  const char* entity = ctx->op && ctx->op->entity ? ctx->op->entity : "";
  const char* opname = ctx->op && ctx->op->name ? ctx->op->name : "";
  if ('\0' == entity[0] && ctx->entity) {
    entity = ctx->entity->vt->get_name(ctx->entity);
  }
  vxstn_emit_op(sf->st, sf->slug, corr, entity, opname, outcome,
                0 != start ? vxstn_now_ms() - start : 0);
}

// ---- feature vtable ------------------------------------------------------

static const char* station_name(Feature* f) { return ((StationFeature*)f)->name; }
static bool station_active(Feature* f) { return ((StationFeature*)f)->active; }
static voxgig_value* station_add_options(Feature* f) {
  return ((StationFeature*)f)->add_opts;
}

static void station_bind_fail(StationFeature* sf, Context* ctx, vxstn_error* err) {
  sf->fail_code = strdup(err->code);
  sf->fail_msg = strdup(err->message);
  vxstn_emit_err(sf->st, sf->slug, NULL, err->code, err->message);
  vxstn_error_free(err);
  (void)ctx;
}

static void station_wrap(StationFeature* sf, Context* ctx) {
  Utility* util = context_util(ctx);
  StationLink* link = (StationLink*)calloc(1, sizeof(StationLink));
  Fetcher* wrapped = (Fetcher*)calloc(1, sizeof(Fetcher));
  link->inner = util->fetcher;
  link->sf = sf;
  wrapped->fn = station_fetch;
  wrapped->state = link;
  util->fetcher = wrapped;
}

static void station_init(Feature* f, Context* ctx, voxgig_value* options) {
  StationFeature* sf = (StationFeature*)f;
  vxstn_station* st;
  vxstn_binding* binding;
  vxstn_error* err = NULL;
  char* config_json;
  char* sdk_json;
  char* own_json;

  sf->options = options;
  sf->active = fopt_bool(options, "active", false);
  if (!sf->active) return;

  // Resolve the station this activation binds to: an explicit handle in
  // the feature options, else the ambient instance. No station open ->
  // inert no-op that emits nothing and fails nothing (design 3.1;
  // binding is never implicit - the activation entry is).
  st = station_resolve(options);
  if (NULL == st) return;
  sf->st = st;

  // Same client, second arrival: the first bind won, this one is inert.
  if (ctx->client && vxstn_bound(st, (void*)ctx->client)) {
    sf->st = NULL;
    return;
  }

  // Position guard (station design 3.3): the wrap must sit immediately
  // outside the base transport - inside retry/cache/ratelimit - or its
  // http events stop being wire truth. Position in client->features IS
  // init order; the library's check excludes the inert "base" strays
  // the generated make_feature falls back to for unknown names.
  if (ctx->client) {
    size_t n = ctx->client->features_len;
    const char** names = (const char**)malloc((0 == n ? 1 : n) * sizeof(char*));
    vxstn_error* oerr;
    for (size_t i = 0; i < n; i++) {
      names[i] = ctx->client->features[i]->vt->name(ctx->client->features[i]);
    }
    oerr = vxstn_wrap_order_check(names, n);
    free(names);
    if (oerr) {
      station_bind_fail(sf, ctx, oerr);
      station_wrap(sf, ctx); // requests fail station_wrap_order loudly
      return;
    }
  }

  // A double wrap is a second binding of the same client (design 10.2).
  {
    Utility* util = context_util(ctx);
    if (util->fetcher && station_fetch == util->fetcher->fn) {
      station_bind_fail(sf, ctx,
                        vxstn_error_new("station_bound_twice",
                                        "client already carries a station wrap"));
      station_wrap(sf, ctx);
      return;
    }
  }

  // Registration (station design 3 item 1): the descriptor is a view
  // over the embedded config, and registration reads the SDK's options
  // and this feature's own, each serialized across the value-model
  // boundary as JSON.
  config_json = voxgig_jsonify(ctx->config, NULL);
  sdk_json = options_json(ctx);
  own_json = voxgig_jsonify(options, NULL);
  binding = vxstn_register(st, ctx->client ? (void*)ctx->client : (void*)sf,
                           config_json ? config_json : "{}", sdk_json, own_json, &err);
  free(config_json);
  free(sdk_json);
  free(own_json);
  if (NULL == binding) {
    station_bind_fail(sf, ctx, err ? err : vxstn_error_new("station_protocol", "register failed"));
    station_wrap(sf, ctx);
    return;
  }
  sf->slug = strdup(binding->plugin);
  vxstn_binding_free(binding);

  // Wrap the transport (station design 3 item 2). The wrap covers
  // direct() and graphql() traffic, which skip the hook pipeline but
  // not the transport.
  station_wrap(sf, ctx);
}

static void station_hook(Feature* f, const char* name, Context* ctx) {
  StationFeature* sf = (StationFeature*)f;
  if (NULL == sf->st || NULL == sf->slug || sf->fail_code) return;

  if (0 == strcmp(name, "PrePoint")) {
    // The per-operation correlation id, carried on the SDK's own ctx
    // (ctx.out_extra) so the op and http events correlate (design 3).
    char* corr = vxstn_next_corr(sf->st);
    vxstn_val* op = op_of(ctx);
    vxstn_error* refused;
    ctx_out_extra_set(ctx, "station$",
                      cmap(2, "corr", v_str(corr), "start",
                           v_num((double)vxstn_now_ms())));
    // An entity operation the allowlist does not admit fails before its
    // request, through the SDK's own PrePoint short-circuit (design 16).
    refused = vxstn_refused(sf->st, sf->slug, corr, op);
    if (NULL != refused) {
      ctx_out_set_point_err(ctx, context_make_error(ctx, refused->code, refused->message));
      vxstn_error_free(refused);
    }
    vxstn_val_free(op);
    free(corr);
  } else if (0 == strcmp(name, "PreDone")) {
    station_op_event(sf, ctx, NULL);
  } else if (0 == strcmp(name, "PreUnexpected")) {
    station_op_event(sf, ctx, "unexpected");
  }
}

static const FeatureVT STATION_VT = {
  station_name, station_active, station_add_options, station_init, station_hook,
  NULL, // no activity tracking; the event stream is the record
};

Feature* feature_station_new(void) {
  StationFeature* sf = (StationFeature*)calloc(1, sizeof(StationFeature));
  sf->base.vt = &STATION_VT;
  sf->name = strdup("station");
  sf->active = true; // overridden by init from options, like every feature
  sf->add_opts = NULL;
  sf->options = voxgig_new_undef();
  return (Feature*)sf;
}
