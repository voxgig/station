/* voxgig/station - internal helpers shared by the library's translation
 * units (C port). NOT part of the public API: nothing here is
 * documented for consumers, and everything is prefixed `vxstn_` only
 * because a library vendored into a generated SDK must not export bare
 * names like `sdup` into that SDK's link.
 *
 * The library is seven translation units - the core (voxgig_station.c),
 * the config shape (voxgig_station_shape.c), feature management
 * (voxgig_station_feature.c), the factory table plus the ref grammar
 * (voxgig_station_factory.c), the secret store the broker asks
 * (voxgig_station_secrets.c), construction (voxgig_station_construct.c)
 * and the allowlist (voxgig_station_allow.c). They share the small
 * string/value helpers below rather than each carrying a copy.
 *
 * The helpers are defined in voxgig_station.c, which is the file every
 * other one already links beside.
 */

#ifndef VOXGIG_STATION_INT_H
#define VOXGIG_STATION_INT_H

#ifndef VXSTN_SDK_SEKRETO
#define VXSTN_ENV_ONLY 1
#endif

#include "voxgig_station.h"

/* strdup, which C99 does not have. NULL is "". Owned. */
char* vxstn_sdup(const char* s);

/* A growable string builder. `buf` is owned by the caller once built -
 * free(sb.buf) - and there is no destructor for exactly that reason. */
typedef struct {
  char* buf;
  size_t len;
  size_t cap;
} vxstn_sb;

void vxstn_sb_init(vxstn_sb* sb);
void vxstn_sb_putn(vxstn_sb* sb, const char* s, size_t n);
void vxstn_sb_put(vxstn_sb* sb, const char* s);
void vxstn_sb_putc(vxstn_sb* sb, char c);
void vxstn_sb_putf(vxstn_sb* sb, const char* fmt, ...);

/* Map read treating a present null as absent (the ts `null == v`
 * config-surface reads). Borrowed. */
vxstn_val* vxstn_getk(const vxstn_val* map, const char* key);

/* Removes `key` from the map and returns its value, owned; NULL when
 * the key is absent. */
vxstn_val* vxstn_map_take(vxstn_val* map, const char* key);

/* ASCII lower and upper case, in place. */
void vxstn_lower(char* s);
void vxstn_upper(char* s);

/* Sorted (byte order) copy of a map's key pointers; caller frees the
 * array, not the strings. */
const char** vxstn_sortedkeys(const vxstn_val* map, size_t* n_out);

/* JSON.stringify's text, a map's names in the order they were written. Owned. */
char* vxstn_json_text(const vxstn_val* v);

/* String() of a scalar config value. Owned. */
char* vxstn_val_to_string(const vxstn_val* v);

/* Set *out (when non-NULL) to a fresh error. */
void vxstn_seterr(vxstn_error** out, const char* code, const char* msg);

/* The store the secret broker asks, defined in voxgig_station_secrets.c:
 * sekreto's chain, or its env stores alone in a VXSTN_ENV_ONLY build. */
typedef struct vxstn_store vxstn_store;

/* NULL + *err (station_secret_error, sekreto's message intact) for a chain
 * sekreto will not build. */
vxstn_store* vxstn_store_new(const vxstn_val* providers, void* const* plugins,
                             size_t nplugins, vxstn_error** err);

/* true with *out the value, or NULL for a miss, borrowed until the next
 * call; false + *err when a store could not answer. */
bool vxstn_store_get(vxstn_store* s, const char* name, const char** out,
                     vxstn_error** err);
void vxstn_store_refresh(vxstn_store* s);
void vxstn_store_free(vxstn_store* s);

/* The faults of a config's `api` and `sdk` keys (3.1), joined as
 * vxstn_validate_config reports them. Owned, or NULL for none. */
char* vxstn_key_faults(const vxstn_val* cfg);

/* What voxgig/plugin's option ladder is told of a block: each key that
 * holds a map, with `{"$MERGE": "replace"}`. Owned. */
vxstn_val* vxstn_block_shape(void);

/* How often voxgig/plugin's sort has been asked. Its C host holds what a
 * call allocates until the process ends, so the feature order asks each
 * question once; a test reads this to see that it does. */
size_t vxstn_order_asks(void);

/* Drops every answer kept, so each question is asked again. */
void vxstn_order_forget(void);

/* Construction (voxgig_station_construct.c, design 3.6). */

/* The credential option ids an active auth names. An owned list. */
vxstn_val* vxstn_credential_ids(const vxstn_val* auth);

/* Auth is switched off where the options' `auth` is null or not active. */
bool vxstn_switched_off(const vxstn_val* opts);

/* The options without the credential options and, for a known API key or
 * bearer token, the placeholder at each id. *calleropts is the options
 * without `key` too, and *taken every option taken out, whatever its
 * value. All three owned. */
vxstn_val* vxstn_strip(const vxstn_val* auth, bool known, const vxstn_val* opts,
                       const char* placeholder, vxstn_val** calleropts,
                       vxstn_val** taken);

/* "none", "R1" or "R2". Static. */
const char* vxstn_rung_of(const vxstn_val* auth, bool switched, const char* resolve);

/* What became of the values construction took out, once the instance's
 * auth is known: { hoisted, dropped, kept }. Owned. */
vxstn_val* vxstn_classify(const vxstn_val* auth, const vxstn_val* taken,
                          const vxstn_val* options, const char* placeholder,
                          const char* rung);

/* Where the transport puts the placeholder the SDK did not:
 * { in, name, prefix }, or NULL. Owned. */
vxstn_val* vxstn_place_of(const vxstn_val* auth, const vxstn_val* opts, const char* rung);

/* The value at a dotted option id, or NULL. Borrowed. */
const vxstn_val* vxstn_option_at(const vxstn_val* options, const char* id);

/* The allowlist (voxgig_station_allow.c, design 16): the error an
 * allow_check code is refused with. Owned. */
vxstn_error* vxstn_allow_refusal(const char* code, const char* plugin,
                                 const vxstn_val* op, const char* method);

/* The joint ref grammar's rules, as every refusal words them (6.1). */
#define VXSTN_NAME_RULE \
  "a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024"
#define VXSTN_TAG_RULE "a tag uses `[a-zA-Z0-9.~_-]`, max 1024"

#endif /* VOXGIG_STATION_INT_H */
