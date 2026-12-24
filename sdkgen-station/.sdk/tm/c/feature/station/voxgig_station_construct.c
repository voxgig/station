/* voxgig/station - what station hands an SDK's constructor (design
 * station.md 3.6, the `construct` corpus section; C port). Nothing is
 * written into an SDK's options after this. */

#include "voxgig_station_int.h"

#include <stdlib.h>
#include <string.h>

/* The names any sdkgen SDK has used for a credential option. */
static const char* const CREDENTIAL_OPTIONS[] = {"apikey", "token", "username", "password",
                                                 "secret"};
#define NCREDENTIAL (sizeof(CREDENTIAL_OPTIONS) / sizeof(CREDENTIAL_OPTIONS[0]))

static bool auth_active(const vxstn_val* auth) {
  const vxstn_val* active = vxstn_map_get(auth, "active");
  return NULL != active && VXSTN_BOOL == active->kind && active->b;
}

static bool kind_is(const vxstn_val* auth, const char* kind) {
  return 0 == strcmp(kind, vxstn_strval(vxstn_map_get(auth, "kind")));
}

static bool nonempty(const vxstn_val* v) {
  return vxstn_is_str(v) && '\0' != v->str[0];
}

static bool list_has(const vxstn_val* list, const char* s) {
  size_t i;
  for (i = 0; vxstn_is_list(list) && i < list->len; i++) {
    if (vxstn_is_str(list->items[i]) && 0 == strcmp(list->items[i]->str, s)) {
      return true;
    }
  }
  return false;
}

static int cmp_strp(const void* a, const void* b) {
  return strcmp(*(const char* const*)a, *(const char* const*)b);
}

vxstn_val* vxstn_credential_ids(const vxstn_val* auth) {
  vxstn_val* ids = vxstn_list();
  const vxstn_val* credential = vxstn_map_get(auth, "credential");
  size_t i;
  if (!auth_active(auth)) {
    return ids;
  }
  for (i = 0; vxstn_is_list(credential) && i < credential->len; i++) {
    vxstn_list_push(ids, vxstn_str(vxstn_strval(vxstn_map_get(credential->items[i], "option"))));
  }
  return ids;
}

bool vxstn_switched_off(const vxstn_val* opts) {
  const vxstn_val* auth = vxstn_map_get(opts, "auth");
  const vxstn_val* active;
  if (!vxstn_is_map(opts) || NULL == auth) {
    return false;
  }
  if (VXSTN_NULL == auth->kind) {
    return true;
  }
  active = vxstn_map_get(auth, "active");
  return vxstn_is_map(auth) && NULL != active && VXSTN_BOOL == active->kind && !active->b;
}

/* `id` cut at each `.`. The pieces are owned by the returned array's
 * first allocation: free(parts[0]) and free(parts). */
static char** path_of(const char* id, size_t* n) {
  char* copy = vxstn_sdup(id);
  char** parts;
  size_t count = 1;
  size_t k = 0;
  char* p;
  for (p = copy; *p; p++) {
    count += '.' == *p;
  }
  parts = (char**)malloc(count * sizeof(char*));
  parts[k++] = copy;
  for (p = copy; *p; p++) {
    if ('.' == *p) {
      *p = '\0';
      parts[k++] = p + 1;
    }
  }
  *n = count;
  return parts;
}

/* Takes the value at keys out of map, in place, removing each nested map
 * the removal leaves empty. *out owned; false when the path is absent. */
static bool take_out(vxstn_val* map, char** keys, size_t n, vxstn_val** out) {
  vxstn_val* inner;
  if (!vxstn_is_map(map) || NULL == vxstn_map_get(map, keys[0])) {
    return false;
  }
  if (1 == n) {
    *out = vxstn_map_take(map, keys[0]);
    return true;
  }
  inner = vxstn_map_get(map, keys[0]);
  if (!take_out(inner, keys + 1, n - 1, out)) {
    return false;
  }
  if (vxstn_is_map(inner) && 0 == inner->mlen) {
    vxstn_val_free(vxstn_map_take(map, keys[0]));
  }
  return true;
}

static bool take_id(vxstn_val* map, const char* id, vxstn_val** out) {
  size_t n;
  char** keys = path_of(id, &n);
  vxstn_val* value = NULL;
  bool had = take_out(map, keys, n, &value);
  free(keys[0]);
  free(keys);
  if (NULL != out) {
    *out = value;
  } else {
    vxstn_val_free(value);
  }
  return had;
}

static void put_in(vxstn_val* map, char** keys, size_t n, const char* value) {
  vxstn_val* inner;
  if (1 == n) {
    vxstn_map_set(map, keys[0], vxstn_str(value));
    return;
  }
  inner = vxstn_map_get(map, keys[0]);
  if (!vxstn_is_map(inner)) {
    inner = vxstn_map();
    vxstn_map_set(map, keys[0], inner);
  }
  put_in(inner, keys + 1, n - 1, value);
}

const vxstn_val* vxstn_option_at(const vxstn_val* options, const char* id) {
  size_t n, i;
  char** keys = path_of(id, &n);
  const vxstn_val* at = options;
  for (i = 0; i < n && NULL != at; i++) {
    at = vxstn_is_map(at) ? vxstn_map_get(at, keys[i]) : NULL;
  }
  free(keys[0]);
  free(keys);
  return at;
}

vxstn_val* vxstn_strip(const vxstn_val* auth, bool known, const vxstn_val* opts,
                       const char* placeholder, vxstn_val** calleropts,
                       vxstn_val** taken) {
  vxstn_val* ids = vxstn_credential_ids(auth);
  bool signs = kind_is(auth, "hmac");
  vxstn_val* options = vxstn_is_map(opts) ? vxstn_clone(opts) : vxstn_map();
  vxstn_val* took = vxstn_map();
  vxstn_val* callers;
  const char** names = (const char**)malloc((NCREDENTIAL + ids->len) * sizeof(char*));
  size_t nnames = 0;
  size_t i;

  for (i = 0; i < NCREDENTIAL; i++) {
    names[nnames++] = CREDENTIAL_OPTIONS[i];
  }
  if (known) {
    for (i = 0; i < ids->len; i++) {
      size_t k;
      bool seen = false;
      for (k = 0; k < nnames && !seen; k++) {
        seen = 0 == strcmp(names[k], ids->items[i]->str);
      }
      if (!seen) {
        names[nnames++] = ids->items[i]->str;
      }
    }
    qsort(names, nnames, sizeof(char*), cmp_strp);
  }
  for (i = 0; i < nnames; i++) {
    vxstn_val* value = NULL;
    if (known && signs && list_has(ids, names[i])) {
      continue;
    }
    if (take_id(options, names[i], &value)) {
      vxstn_map_set(took, names[i], NULL == value ? vxstn_undef() : value);
    }
  }
  free(names);

  callers = vxstn_clone(options);
  for (i = 0; i < NCREDENTIAL; i++) {
    take_id(callers, CREDENTIAL_OPTIONS[i], NULL);
  }
  take_id(callers, "key", NULL);
  for (i = 0; known && i < ids->len; i++) {
    take_id(callers, ids->items[i]->str, NULL);
  }

  if (known && auth_active(auth) && !vxstn_switched_off(opts) &&
      (kind_is(auth, "apikey") || kind_is(auth, "bearer"))) {
    for (i = 0; i < ids->len; i++) {
      size_t n;
      char** keys = path_of(ids->items[i]->str, &n);
      put_in(options, keys, n, NULL == placeholder ? "" : placeholder);
      free(keys[0]);
      free(keys);
    }
  }

  vxstn_val_free(ids);
  if (NULL != calleropts) {
    *calleropts = callers;
  } else {
    vxstn_val_free(callers);
  }
  if (NULL != taken) {
    *taken = took;
  } else {
    vxstn_val_free(took);
  }
  return options;
}

const char* vxstn_rung_of(const vxstn_val* auth, bool switched, const char* resolve) {
  if (!vxstn_is_map(auth) || !auth_active(auth) || kind_is(auth, "hmac") || switched) {
    return "none";
  }
  return NULL != resolve && 0 == strcmp(resolve, "proxy") ? "R2" : "R1";
}

/* A taken value worth holding: a non-empty string that is not the
 * placeholder. */
static bool held_value(const vxstn_val* v, const char* placeholder) {
  return nonempty(v) && (NULL == placeholder || 0 != strcmp(v->str, placeholder));
}

vxstn_val* vxstn_classify(const vxstn_val* auth, const vxstn_val* taken,
                          const vxstn_val* options, const char* placeholder,
                          const char* rung) {
  vxstn_val* ids = vxstn_credential_ids(auth);
  vxstn_val* hoisted = vxstn_map();
  vxstn_val* dropped = vxstn_list();
  vxstn_val* kept = vxstn_list();
  vxstn_val* out = vxstn_map();
  bool none = NULL == rung || 0 == strcmp(rung, "none");
  const char** keys;
  const char** keptnames;
  size_t nkeys, nkept = 0, i;

  keys = vxstn_sortedkeys(taken, &nkeys);
  for (i = 0; i < nkeys; i++) {
    const vxstn_val* value = vxstn_map_get(taken, keys[i]);
    if (!held_value(value, placeholder)) {
      continue;
    }
    if (!none && list_has(ids, keys[i])) {
      vxstn_map_set(hoisted, keys[i], vxstn_str(value->str));
    } else {
      vxstn_list_push(dropped, vxstn_str(keys[i]));
    }
  }
  free(keys);

  keptnames = (const char**)malloc((0 == ids->len ? 1 : ids->len) * sizeof(char*));
  for (i = 0; i < ids->len; i++) {
    if (held_value(vxstn_option_at(options, ids->items[i]->str), placeholder)) {
      keptnames[nkept++] = ids->items[i]->str;
    }
  }
  qsort(keptnames, nkept, sizeof(char*), cmp_strp);
  for (i = 0; i < nkept; i++) {
    vxstn_list_push(kept, vxstn_str(keptnames[i]));
  }
  free(keptnames);
  vxstn_val_free(ids);

  vxstn_map_set(out, "hoisted", hoisted);
  vxstn_map_set(out, "dropped", dropped);
  vxstn_map_set(out, "kept", kept);
  return out;
}

vxstn_val* vxstn_place_of(const vxstn_val* auth, const vxstn_val* opts, const char* rung) {
  const vxstn_val* own;
  const vxstn_val* inv;
  const vxstn_val* ownname;
  const vxstn_val* ownprefix;
  const vxstn_val* prefix;
  vxstn_val* place;
  char* where;
  char* name;
  const char* at;

  if (NULL == rung || 0 == strcmp(rung, "none") || !vxstn_is_map(auth)) {
    return NULL;
  }
  own = vxstn_map_get(opts, "auth");
  if (!vxstn_is_map(own)) {
    own = NULL;
  }
  inv = vxstn_map_get(auth, "in");
  where = vxstn_is_nil(inv) ? vxstn_sdup("header") : vxstn_val_to_string(inv);
  vxstn_lower(where);
  at = 0 == strcmp(where, "query") ? "query" : 0 == strcmp(where, "cookie") ? "cookie" : "header";
  free(where);

  ownname = vxstn_map_get(own, "name");
  name = vxstn_sdup(nonempty(ownname)                         ? ownname->str
                    : nonempty(vxstn_map_get(auth, "name")) ? vxstn_map_get(auth, "name")->str
                                                             : "Authorization");
  if (0 == strcmp(at, "header")) {
    vxstn_lower(name);
  }

  place = vxstn_map();
  vxstn_map_set(place, "in", vxstn_str(at));
  vxstn_map_set(place, "name", vxstn_str(name));
  free(name);
  ownprefix = vxstn_map_get(own, "prefix");
  prefix = vxstn_map_get(auth, "prefix");
  if (vxstn_is_str(ownprefix)) {
    vxstn_map_set(place, "prefix", vxstn_str(ownprefix->str));
  } else if (vxstn_is_nil(prefix)) {
    vxstn_map_set(place, "prefix", vxstn_str(""));
  } else {
    char* text = vxstn_val_to_string(prefix);
    vxstn_map_set(place, "prefix", vxstn_str(text));
    free(text);
  }
  return place;
}

vxstn_val* vxstn_construct(const vxstn_val* spec, const char* placeholder) {
  const vxstn_val* auth = vxstn_map_get(spec, "auth");
  const vxstn_val* knownv = vxstn_map_get(spec, "known");
  const vxstn_val* opts = vxstn_map_get(spec, "opts");
  const vxstn_val* resolve = vxstn_map_get(spec, "resolve");
  bool known = NULL != knownv && VXSTN_BOOL == knownv->kind && knownv->b;
  vxstn_val* calleropts = NULL;
  vxstn_val* taken = NULL;
  vxstn_val* options = vxstn_strip(auth, known, opts, placeholder, &calleropts, &taken);
  const char* rung =
      vxstn_rung_of(auth, vxstn_switched_off(opts), vxstn_is_str(resolve) ? resolve->str : NULL);
  vxstn_val* classed = vxstn_classify(auth, taken, options, placeholder, rung);
  vxstn_val* place = vxstn_place_of(auth, options, rung);
  vxstn_val* out = vxstn_map();

  vxstn_map_set(out, "calleropts", calleropts);
  vxstn_map_set(out, "dropped", vxstn_map_take(classed, "dropped"));
  vxstn_map_set(out, "hoisted", vxstn_map_take(classed, "hoisted"));
  vxstn_map_set(out, "kept", vxstn_map_take(classed, "kept"));
  vxstn_map_set(out, "options", options);
  vxstn_map_set(out, "place", NULL == place ? vxstn_bool(false) : place);
  vxstn_map_set(out, "rung", vxstn_str(rung));
  vxstn_val_free(classed);
  vxstn_val_free(taken);
  return out;
}
