/* voxgig/station - the allowlist, as station enforces it (design
 * station.md 16, the `allow` corpus section; C port): the keys a
 * generated SDK checks against its own `allow.op`. */

#include "voxgig_station_int.h"

#include <stdlib.h>
#include <string.h>

static bool raw_access(const char* name) {
  return 0 == strcmp(name, "direct") || 0 == strcmp(name, "graphql");
}

static char* part(const vxstn_val* op, const char* key) {
  const vxstn_val* v = vxstn_map_get(op, key);
  return vxstn_is_nil(v) ? NULL : vxstn_val_to_string(v);
}

vxstn_val* vxstn_op_keys(const vxstn_val* op) {
  vxstn_val* keys = vxstn_list();
  char* entity = part(op, "entity");
  char* action = part(op, "action");
  const char* name = vxstn_strval(vxstn_map_get(op, "name"));

  if (NULL == entity && raw_access(name)) {
    vxstn_list_push(keys, vxstn_str(name));
    free(action);
    return keys;
  }
  if (NULL != entity) {
    vxstn_sb base;
    vxstn_sb_init(&base);
    vxstn_sb_put(&base, entity);
    vxstn_sb_putc(&base, '.');
    vxstn_sb_put(&base, name);
    if (NULL != action) {
      vxstn_sb with;
      vxstn_sb_init(&with);
      vxstn_sb_put(&with, base.buf);
      vxstn_sb_putc(&with, ':');
      vxstn_sb_put(&with, action);
      vxstn_list_push(keys, vxstn_str(with.buf));
      free(with.buf);
    }
    vxstn_list_push(keys, vxstn_str(base.buf));
    free(base.buf);
  }
  vxstn_list_push(keys, vxstn_str(name));
  vxstn_list_push(keys, vxstn_str("*"));
  free(entity);
  free(action);
  return keys;
}

/* The entry trimmed and upper-cased, owned; NULL for a non-string or an
 * empty one. */
static char* entry_of(const vxstn_val* v) {
  const char* s;
  size_t n;
  char* out;
  if (!vxstn_is_str(v)) {
    return NULL;
  }
  s = v->str;
  while (' ' == *s || ('\t' <= *s && *s <= '\r')) {
    s++;
  }
  n = strlen(s);
  while (0 < n && (' ' == s[n - 1] || ('\t' <= s[n - 1] && s[n - 1] <= '\r'))) {
    n--;
  }
  if (0 == n) {
    return NULL;
  }
  out = (char*)malloc(n + 1);
  memcpy(out, s, n);
  out[n] = '\0';
  vxstn_upper(out);
  return out;
}

static bool admitted(const vxstn_val* list, const char* key) {
  char* want = vxstn_sdup(key);
  bool found = false;
  size_t i;
  vxstn_upper(want);
  for (i = 0; i < list->len && !found; i++) {
    char* entry = entry_of(list->items[i]);
    found = NULL != entry && 0 == strcmp(entry, want);
    free(entry);
  }
  free(want);
  return found;
}

const char* vxstn_allow_check(const vxstn_val* policy, const vxstn_val* op,
                              const char* method) {
  const vxstn_val* oplist = vxstn_map_get(policy, "op");
  const vxstn_val* methods = vxstn_map_get(policy, "method");
  if (!vxstn_is_map(policy)) {
    return "ok";
  }
  if (!vxstn_is_nil(op) && vxstn_is_list(oplist)) {
    vxstn_val* keys = vxstn_op_keys(op);
    bool any = false;
    size_t i;
    for (i = 0; i < keys->len && !any; i++) {
      any = admitted(oplist, keys->items[i]->str);
    }
    vxstn_val_free(keys);
    if (!any) {
      return "station_op_allow";
    }
  }
  if (NULL != method && vxstn_is_list(methods) && !admitted(methods, method)) {
    return "station_method_allow";
  }
  return "ok";
}

/* An SDK names no entity as "" or, in older ones, "_". */
static bool named(const char* v) {
  return NULL != v && '\0' != v[0] && 0 != strcmp(v, "_");
}

vxstn_val* vxstn_op_ref(const char* entity, const char* name, const char* action) {
  vxstn_val* op;
  if (!named(name)) {
    return NULL;
  }
  op = vxstn_map();
  if (named(entity)) {
    vxstn_map_set(op, "entity", vxstn_str(entity));
  }
  vxstn_map_set(op, "name", vxstn_str(name));
  if (NULL != action && '\0' != action[0]) {
    vxstn_map_set(op, "action", vxstn_str(action));
  }
  return op;
}

vxstn_error* vxstn_allow_refusal(const char* code, const char* plugin, const vxstn_val* op,
                                 const char* method) {
  vxstn_sb msg;
  vxstn_error* err;
  vxstn_sb_init(&msg);
  if (0 == strcmp(code, "station_op_allow")) {
    vxstn_val* keys = vxstn_op_keys(op);
    vxstn_sb_put(&msg, "operation \"");
    vxstn_sb_put(&msg, vxstn_strval(vxstn_list_get(keys, 0)));
    vxstn_sb_put(&msg, "\" denied by the allow.op policy of plugin \"");
    vxstn_val_free(keys);
  } else {
    char* upper = vxstn_sdup(method);
    vxstn_upper(upper);
    vxstn_sb_put(&msg, "method \"");
    vxstn_sb_put(&msg, upper);
    vxstn_sb_put(&msg, "\" denied by the allow.method policy of plugin \"");
    free(upper);
  }
  vxstn_sb_put(&msg, NULL == plugin ? "" : plugin);
  vxstn_sb_putc(&msg, '"');
  err = vxstn_error_new(code, msg.buf);
  free(msg.buf);
  return err;
}
