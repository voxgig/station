/* voxgig/station - one control surface for outbound integrations (C port).
 *
 * See voxgig_station.h for the scope statement (tier C: solo only,
 * secrets through sekreto, config in code) and the copy discipline
 * (canonical source: voxgig/station c/src/; vendored copy: sdkgen-station
 * .sdk/tm/c/feature/station/ - byte-identical, edit HERE first).
 *
 * THIS FILE is the core: the value model and JSON, the canonical
 * serializer, identity, the descriptor normalizer, profile resolution,
 * the event ring, the secret broker, the instance registry, and the
 * declarative front door (design 6), which lives here because it reads
 * the station's own state. The config grammar (4), feature management
 * (8), the factory table with the ref grammar (6.1/6.2) and the secret
 * store the broker asks (5) are the other four sources beside it.
 *
 * Port of the canonical typescript/src sources. Behaviour must match,
 * case for case; the shared conformance corpus (spec/station.json, run
 * through voxgig/omni) pins the pure-contract half.
 */

#if !defined(_POSIX_C_SOURCE) && !defined(_GNU_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "voxgig_station.h"

#include "voxgig_station_int.h"

#include "config.h"

#include <errno.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* =========================================================================
 * Small helpers
 * =========================================================================*/

char* vxstn_sdup(const char* s) {
  size_t n;
  char* d;
  if (NULL == s) {
    s = "";
  }
  n = strlen(s);
  d = (char*)malloc(n + 1);
  memcpy(d, s, n + 1);
  return d;
}

void vxstn_sb_init(vxstn_sb* sb) {
  sb->cap = 64;
  sb->len = 0;
  sb->buf = (char*)malloc(sb->cap);
  sb->buf[0] = '\0';
}

static void vxstn_sb_need(vxstn_sb* sb, size_t extra) {
  if (sb->len + extra + 1 > sb->cap) {
    while (sb->len + extra + 1 > sb->cap) {
      sb->cap *= 2;
    }
    sb->buf = (char*)realloc(sb->buf, sb->cap);
  }
}

void vxstn_sb_putn(vxstn_sb* sb, const char* s, size_t n) {
  vxstn_sb_need(sb, n);
  memcpy(sb->buf + sb->len, s, n);
  sb->len += n;
  sb->buf[sb->len] = '\0';
}

void vxstn_sb_put(vxstn_sb* sb, const char* s) { vxstn_sb_putn(sb, s, strlen(s)); }

void vxstn_sb_putc(vxstn_sb* sb, char c) { vxstn_sb_putn(sb, &c, 1); }

void vxstn_sb_putf(vxstn_sb* sb, const char* fmt, ...) {
  va_list ap;
  va_list again;
  int n;
  va_start(ap, fmt);
  va_copy(again, ap);
  n = vsnprintf(NULL, 0, fmt, ap);
  va_end(ap);
  if (0 < n) {
    vxstn_sb_need(sb, (size_t)n);
    vsnprintf(sb->buf + sb->len, (size_t)n + 1, fmt, again);
    sb->len += (size_t)n;
  }
  va_end(again);
}

/* Literal (non-pattern) replace-all; owned result. */
static char* replaceall(const char* s, const char* find, const char* rep) {
  vxstn_sb sb;
  const char* p = s;
  size_t flen = strlen(find);
  if (0 == flen) {
    return vxstn_sdup(s);
  }
  vxstn_sb_init(&sb);
  for (;;) {
    const char* hit = strstr(p, find);
    if (NULL == hit) {
      vxstn_sb_put(&sb, p);
      break;
    }
    vxstn_sb_putn(&sb, p, (size_t)(hit - p));
    vxstn_sb_put(&sb, rep);
    p = hit + flen;
  }
  return sb.buf;
}

int64_t vxstn_now_ms(void) {
  struct timespec ts;
#if defined(CLOCK_REALTIME)
  if (0 == clock_gettime(CLOCK_REALTIME, &ts)) {
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
  }
#endif
  return (int64_t)time(NULL) * 1000;
}

/* =========================================================================
 * Errors
 * =========================================================================*/

static const char* const VXSTN_CODES[] = {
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

  /* Declarative config (design 6.4). Only the reference ports raise
     the config-validation codes so far (Stage 1); the catalog is
     repo-wide, so every port knows them. */
  "station_config_invalid",
  "station_config_secret",
  "station_secret_collision",
  "station_feature_reserved",

  /* Instances (design 6.4). `as` is a tag, not a free name. */
  "station_instance_api",

  /* The declarative front door (design 6.4). Availability errors are
     fatal at first use, not at open(). */
  "station_no_instance",
  "station_instance_inactive",
  "station_sdk_load",
  "station_no_factory",
  "station_factory_conflict",

  /* Features (design 8.4, 8.5). */
  "station_feature_unknown",
  "station_feature_option",
  "station_feature_order",

  /* The allowlist station enforces itself (design 16). */
  "station_op_allow",
  "station_method_allow",
};

bool vxstn_known_code(const char* code) {
  size_t i;
  if (NULL == code) {
    return false;
  }
  for (i = 0; i < sizeof(VXSTN_CODES) / sizeof(VXSTN_CODES[0]); i++) {
    if (0 == strcmp(VXSTN_CODES[i], code)) {
      return true;
    }
  }
  return false;
}

vxstn_error* vxstn_error_new(const char* code, const char* msg) {
  vxstn_error* err = (vxstn_error*)calloc(1, sizeof(vxstn_error));
  vxstn_sb sb;
  err->code = vxstn_sdup(code);
  vxstn_sb_init(&sb);
  vxstn_sb_put(&sb, NULL == code ? "" : code);
  vxstn_sb_put(&sb, ": ");
  vxstn_sb_put(&sb, NULL == msg ? "" : msg);
  err->message = sb.buf;
  return err;
}

void vxstn_error_free(vxstn_error* err) {
  if (NULL == err) {
    return;
  }
  free(err->code);
  free(err->message);
  free(err);
}

/* Set *out (when non-NULL) to a fresh error. */
void vxstn_seterr(vxstn_error** out, const char* code, const char* msg) {
  if (NULL != out) {
    *out = vxstn_error_new(code, msg);
  }
}

/* =========================================================================
 * Value model
 * =========================================================================*/

static vxstn_val* val_new(vxstn_kind kind) {
  vxstn_val* v = (vxstn_val*)calloc(1, sizeof(vxstn_val));
  v->kind = kind;
  return v;
}

vxstn_val* vxstn_undef(void) { return val_new(VXSTN_UNDEF); }
vxstn_val* vxstn_null(void) { return val_new(VXSTN_NULL); }

vxstn_val* vxstn_bool(bool b) {
  vxstn_val* v = val_new(VXSTN_BOOL);
  v->b = b;
  return v;
}

vxstn_val* vxstn_int(int64_t i) {
  vxstn_val* v = val_new(VXSTN_NUM);
  v->isint = true;
  v->i = i;
  v->num = (double)i;
  return v;
}

vxstn_val* vxstn_num(double n) {
  vxstn_val* v = val_new(VXSTN_NUM);
  v->num = n;
  /* An integral double within exact range keeps the integer rep, which
   * validation reads as an integer. */
  if (n == (double)(int64_t)n && -9007199254740992.0 < n && n < 9007199254740992.0) {
    v->isint = true;
    v->i = (int64_t)n;
  }
  return v;
}

vxstn_val* vxstn_str(const char* s) {
  vxstn_val* v = val_new(VXSTN_STR);
  v->str = vxstn_sdup(s);
  return v;
}

vxstn_val* vxstn_list(void) { return val_new(VXSTN_LIST); }
vxstn_val* vxstn_map(void) { return val_new(VXSTN_MAP); }

void vxstn_list_push(vxstn_val* list, vxstn_val* item) {
  if (NULL == list || VXSTN_LIST != list->kind || NULL == item) {
    vxstn_val_free(item);
    return;
  }
  if (list->len + 1 > list->cap) {
    list->cap = 0 == list->cap ? 8 : list->cap * 2;
    list->items = (vxstn_val**)realloc(list->items, list->cap * sizeof(vxstn_val*));
  }
  list->items[list->len++] = item;
}

void vxstn_map_set(vxstn_val* map, const char* key, vxstn_val* val) {
  size_t i;
  if (NULL == map || VXSTN_MAP != map->kind || NULL == key || NULL == val) {
    vxstn_val_free(val);
    return;
  }
  for (i = 0; i < map->mlen; i++) {
    if (0 == strcmp(map->keys[i], key)) {
      vxstn_val_free(map->vals[i]);
      map->vals[i] = val;
      return;
    }
  }
  if (map->mlen + 1 > map->mcap) {
    map->mcap = 0 == map->mcap ? 8 : map->mcap * 2;
    map->keys = (char**)realloc(map->keys, map->mcap * sizeof(char*));
    map->vals = (vxstn_val**)realloc(map->vals, map->mcap * sizeof(vxstn_val*));
  }
  map->keys[map->mlen] = vxstn_sdup(key);
  map->vals[map->mlen] = val;
  map->mlen++;
}

vxstn_val* vxstn_map_get(const vxstn_val* map, const char* key) {
  size_t i;
  if (NULL == map || VXSTN_MAP != map->kind || NULL == key) {
    return NULL;
  }
  for (i = 0; i < map->mlen; i++) {
    if (0 == strcmp(map->keys[i], key)) {
      return map->vals[i];
    }
  }
  return NULL;
}

vxstn_val* vxstn_list_get(const vxstn_val* list, size_t index) {
  if (NULL == list || VXSTN_LIST != list->kind || index >= list->len) {
    return NULL;
  }
  return list->items[index];
}

bool vxstn_is_map(const vxstn_val* v) { return NULL != v && VXSTN_MAP == v->kind; }
bool vxstn_is_list(const vxstn_val* v) { return NULL != v && VXSTN_LIST == v->kind; }
bool vxstn_is_str(const vxstn_val* v) { return NULL != v && VXSTN_STR == v->kind; }

bool vxstn_is_nil(const vxstn_val* v) {
  return NULL == v || VXSTN_UNDEF == v->kind || VXSTN_NULL == v->kind;
}

const char* vxstn_strval(const vxstn_val* v) {
  return vxstn_is_str(v) ? v->str : "";
}

vxstn_val* vxstn_clone(const vxstn_val* v) {
  size_t i;
  vxstn_val* out;
  if (NULL == v) {
    return vxstn_undef();
  }
  switch (v->kind) {
  case VXSTN_UNDEF:
    return vxstn_undef();
  case VXSTN_NULL:
    return vxstn_null();
  case VXSTN_BOOL:
    return vxstn_bool(v->b);
  case VXSTN_NUM:
    out = val_new(VXSTN_NUM);
    out->isint = v->isint;
    out->i = v->i;
    out->num = v->num;
    return out;
  case VXSTN_STR:
    return vxstn_str(v->str);
  case VXSTN_LIST:
    out = vxstn_list();
    for (i = 0; i < v->len; i++) {
      vxstn_list_push(out, vxstn_clone(v->items[i]));
    }
    return out;
  case VXSTN_MAP:
    out = vxstn_map();
    for (i = 0; i < v->mlen; i++) {
      vxstn_map_set(out, v->keys[i], vxstn_clone(v->vals[i]));
    }
    return out;
  }
  return vxstn_undef();
}

void vxstn_val_free(vxstn_val* v) {
  size_t i;
  if (NULL == v) {
    return;
  }
  free(v->str);
  for (i = 0; i < v->len; i++) {
    vxstn_val_free(v->items[i]);
  }
  free(v->items);
  for (i = 0; i < v->mlen; i++) {
    free(v->keys[i]);
    vxstn_val_free(v->vals[i]);
  }
  free(v->keys);
  free(v->vals);
  free(v);
}

/* Map read treating a present null as absent (the ts `null == v`
 * config-surface reads). Borrowed. */
vxstn_val* vxstn_getk(const vxstn_val* map, const char* key) {
  vxstn_val* v = vxstn_map_get(map, key);
  return vxstn_is_nil(v) ? NULL : v;
}

vxstn_val* vxstn_map_take(vxstn_val* map, const char* key) {
  vxstn_val* value;
  size_t i;
  if (NULL == map || VXSTN_MAP != map->kind || NULL == key) {
    return NULL;
  }
  for (i = 0; i < map->mlen; i++) {
    if (0 == strcmp(map->keys[i], key)) {
      value = map->vals[i];
      free(map->keys[i]);
      memmove(map->keys + i, map->keys + i + 1, (map->mlen - i - 1) * sizeof(char*));
      memmove(map->vals + i, map->vals + i + 1, (map->mlen - i - 1) * sizeof(vxstn_val*));
      map->mlen--;
      return value;
    }
  }
  return NULL;
}

void vxstn_lower(char* s) {
  for (; NULL != s && *s; s++) {
    if ('A' <= *s && *s <= 'Z') {
      *s = (char)(*s - 'A' + 'a');
    }
  }
}

void vxstn_upper(char* s) {
  for (; NULL != s && *s; s++) {
    if ('a' <= *s && *s <= 'z') {
      *s = (char)(*s - 'a' + 'A');
    }
  }
}

/* Sorted (byte order) copy of a map's key pointers; caller frees the
 * array, not the strings. */
static int cmp_keys(const void* a, const void* b) {
  return strcmp(*(const char* const*)a, *(const char* const*)b);
}

const char** vxstn_sortedkeys(const vxstn_val* map, size_t* n_out) {
  const char** keys;
  size_t i, n;
  n = vxstn_is_map(map) ? map->mlen : 0;
  keys = (const char**)malloc((0 == n ? 1 : n) * sizeof(char*));
  for (i = 0; i < n; i++) {
    keys[i] = map->keys[i];
  }
  qsort(keys, n, sizeof(char*), cmp_keys);
  *n_out = n;
  return keys;
}

static void digits_up(char* digits) {
  size_t n = strlen(digits);
  size_t i = n;
  while (0 < i && '9' == digits[i - 1]) {
    digits[--i] = '0';
  }
  if (0 == i) {
    memmove(digits + 1, digits, n + 1);
    digits[0] = '1';
  } else {
    digits[i - 1]++;
  }
}

/* The fewest digits that read back as the number, and where the point
 * falls among them: number = 0.digits x 10^point. */
static int shortest_digits(double num, char digits[24]) {
  char text[40];
  char probe[40];
  char up[24];
  int places;
  int scale = 0;
  for (places = 0; places <= 16; places++) {
    const char* e;
    const char* p;
    char* out = digits;
    double back;
    snprintf(text, sizeof(text), "%.*e", places, num);
    e = strchr(text, 'e');
    for (p = text; p < e; p++) {
      if ('0' <= *p && *p <= '9') {
        *out++ = *p;
      }
    }
    *out = '\0';
    scale = atoi(e + 1) - places;
    snprintf(probe, sizeof(probe), "%se%d", digits, scale);
    back = strtod(probe, NULL);
    /* A power of two has a narrower gap below it than above, so its
     * shortest digits can lie above it while the nearest lie below. */
    if (back < num) {
      memcpy(up, digits, strlen(digits) + 1);
      digits_up(up);
      snprintf(probe, sizeof(probe), "%se%d", up, scale);
      if (strtod(probe, NULL) == num) {
        memcpy(digits, up, strlen(up) + 1);
        back = num;
      }
    }
    if (back == num) {
      break;
    }
  }
  return (int)strlen(digits) + scale;
}

/* Number::toString's text of the number, which JSON.stringify writes for
 * a finite one. */
static void number_text(vxstn_sb* sb, double num) {
  char digits[24];
  int point;
  int k;
  int exp;
  int i;
  if (isnan(num)) {
    vxstn_sb_put(sb, "NaN");
    return;
  }
  if (num < 0) {
    vxstn_sb_putc(sb, '-');
    num = -num;
  }
  if (isinf(num)) {
    vxstn_sb_put(sb, "Infinity");
    return;
  }
  point = shortest_digits(num, digits);
  k = (int)strlen(digits);
  if (k <= point && point <= 21) {
    vxstn_sb_put(sb, digits);
    for (i = k; i < point; i++) {
      vxstn_sb_putc(sb, '0');
    }
  } else if (0 < point && point <= 21) {
    vxstn_sb_putn(sb, digits, (size_t)point);
    vxstn_sb_putc(sb, '.');
    vxstn_sb_put(sb, digits + point);
  } else if (-6 < point && point <= 0) {
    vxstn_sb_put(sb, "0.");
    for (i = point; i < 0; i++) {
      vxstn_sb_putc(sb, '0');
    }
    vxstn_sb_put(sb, digits);
  } else {
    exp = point - 1;
    vxstn_sb_putc(sb, digits[0]);
    if (1 < k) {
      vxstn_sb_putc(sb, '.');
      vxstn_sb_put(sb, digits + 1);
    }
    vxstn_sb_putf(sb, "e%c%d", 0 <= exp ? '+' : '-', 0 <= exp ? exp : -exp);
  }
}

/* What String(value) gives in JavaScript, "" for no value. Owned. */
char* vxstn_val_to_string(const vxstn_val* v) {
  vxstn_sb sb;
  size_t i;
  if (NULL == v || VXSTN_UNDEF == v->kind) {
    return vxstn_sdup("");
  }
  switch (v->kind) {
  case VXSTN_STR:
    return vxstn_sdup(v->str);
  case VXSTN_NULL:
    return vxstn_sdup("null");
  case VXSTN_BOOL:
    return vxstn_sdup(v->b ? "true" : "false");
  case VXSTN_NUM:
    vxstn_sb_init(&sb);
    number_text(&sb, v->num);
    return sb.buf;
  case VXSTN_LIST:
    vxstn_sb_init(&sb);
    for (i = 0; i < v->len; i++) {
      char* item = vxstn_val_to_string(vxstn_is_nil(v->items[i]) ? NULL : v->items[i]);
      if (0 < i) {
        vxstn_sb_putc(&sb, ',');
      }
      vxstn_sb_put(&sb, item);
      free(item);
    }
    return sb.buf;
  default:
    return vxstn_sdup("[object Object]");
  }
}

/* The text of a field for which 0 and false are none. Owned. */
static char* text_or_none(const vxstn_val* v) {
  bool none = NULL != v && ((VXSTN_BOOL == v->kind && !v->b) || (VXSTN_NUM == v->kind && 0 == v->num));
  return vxstn_val_to_string(none ? NULL : v);
}

/* =========================================================================
 * JSON parse (strict; null -> VXSTN_NULL)
 * =========================================================================*/

typedef struct {
  const char* text;
  size_t pos;
  size_t n;
  char* err;
} jparse;

static void jp_err(jparse* jp, const char* msg) {
  vxstn_sb sb;
  if (NULL != jp->err) {
    return;
  }
  vxstn_sb_init(&sb);
  vxstn_sb_putf(&sb, "station: invalid JSON at %lld: ", (long long)(jp->pos + 1));
  vxstn_sb_put(&sb, msg);
  jp->err = sb.buf;
}

static void jp_ws(jparse* jp) {
  while (jp->pos < jp->n) {
    char c = jp->text[jp->pos];
    if (' ' == c || '\t' == c || '\n' == c || '\r' == c) {
      jp->pos++;
    } else {
      break;
    }
  }
}

static void jp_utf8(vxstn_sb* sb, long cp) {
  char b[4];
  if (cp < 0x80) {
    b[0] = (char)cp;
    vxstn_sb_putn(sb, b, 1);
  } else if (cp < 0x800) {
    b[0] = (char)(0xC0 | (cp >> 6));
    b[1] = (char)(0x80 | (cp & 0x3F));
    vxstn_sb_putn(sb, b, 2);
  } else if (cp < 0x10000) {
    b[0] = (char)(0xE0 | (cp >> 12));
    b[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
    b[2] = (char)(0x80 | (cp & 0x3F));
    vxstn_sb_putn(sb, b, 3);
  } else {
    b[0] = (char)(0xF0 | (cp >> 18));
    b[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
    b[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
    b[3] = (char)(0x80 | (cp & 0x3F));
    vxstn_sb_putn(sb, b, 4);
  }
}

static int jp_hex4(jparse* jp, long* out) {
  long v = 0;
  int i;
  for (i = 0; i < 4; i++) {
    char c;
    if (jp->pos >= jp->n) {
      return 0;
    }
    c = jp->text[jp->pos];
    v <<= 4;
    if ('0' <= c && c <= '9') {
      v |= c - '0';
    } else if ('a' <= c && c <= 'f') {
      v |= c - 'a' + 10;
    } else if ('A' <= c && c <= 'F') {
      v |= c - 'A' + 10;
    } else {
      return 0;
    }
    jp->pos++;
  }
  *out = v;
  return 1;
}

static char* jp_string(jparse* jp) {
  vxstn_sb sb;
  jp->pos++; /* opening quote */
  vxstn_sb_init(&sb);
  for (;;) {
    char c;
    if (jp->pos >= jp->n) {
      jp_err(jp, "unterminated string");
      free(sb.buf);
      return NULL;
    }
    c = jp->text[jp->pos];
    if ('"' == c) {
      jp->pos++;
      return sb.buf;
    }
    if ('\\' == c) {
      char e;
      jp->pos++;
      if (jp->pos >= jp->n) {
        jp_err(jp, "bad escape");
        free(sb.buf);
        return NULL;
      }
      e = jp->text[jp->pos];
      jp->pos++;
      if ('u' == e) {
        long cp;
        if (!jp_hex4(jp, &cp)) {
          jp_err(jp, "bad \\u escape");
          free(sb.buf);
          return NULL;
        }
        if (0xD800 <= cp && cp <= 0xDBFF && jp->pos + 1 < jp->n &&
            '\\' == jp->text[jp->pos] && 'u' == jp->text[jp->pos + 1]) {
          size_t save = jp->pos;
          long lo;
          jp->pos += 2;
          if (jp_hex4(jp, &lo) && 0xDC00 <= lo && lo <= 0xDFFF) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
          } else {
            jp->pos = save;
          }
        }
        if (0 == cp) {
          jp_err(jp, "\\u0000, which a C string cannot hold");
          free(sb.buf);
          return NULL;
        }
        jp_utf8(&sb, cp);
      } else if ('"' == e || '\\' == e || '/' == e) {
        vxstn_sb_putc(&sb, e);
      } else if ('b' == e) {
        vxstn_sb_putc(&sb, '\b');
      } else if ('f' == e) {
        vxstn_sb_putc(&sb, '\f');
      } else if ('n' == e) {
        vxstn_sb_putc(&sb, '\n');
      } else if ('r' == e) {
        vxstn_sb_putc(&sb, '\r');
      } else if ('t' == e) {
        vxstn_sb_putc(&sb, '\t');
      } else {
        jp_err(jp, "bad escape");
        free(sb.buf);
        return NULL;
      }
    } else if ((unsigned char)c < 0x20) {
      jp_err(jp, "control character in string");
      free(sb.buf);
      return NULL;
    } else {
      vxstn_sb_putc(&sb, c);
      jp->pos++;
    }
  }
}

static vxstn_val* jp_value(jparse* jp);

/* Past any double, with room in a long for a fraction's length. */
#define EXPONENT_MAX 1000000000L

static size_t jp_digits(jparse* jp) {
  size_t start = jp->pos;
  while ('0' <= jp->text[jp->pos] && jp->text[jp->pos] <= '9') {
    jp->pos++;
  }
  return jp->pos - start;
}

/* strtod reads a point by the locale, so it is given the digits with none
 * and an exponent that makes up for it. */
static vxstn_val* jp_number(jparse* jp) {
  const char* text = jp->text + jp->pos;
  const char* digits;
  size_t whole;
  size_t part = 0;
  long exp = 0;
  bool isint = true;
  bool ok;
  vxstn_sb sb;
  vxstn_val* out;
  if ('-' == *text) {
    jp->pos++;
  }
  digits = jp->text + jp->pos;
  whole = jp_digits(jp);
  ok = 1 == whole || (1 < whole && '0' != *digits);
  if (ok && '.' == jp->text[jp->pos]) {
    isint = false;
    jp->pos++;
    part = jp_digits(jp);
    ok = 0 < part;
  }
  if (ok && ('e' == jp->text[jp->pos] || 'E' == jp->text[jp->pos])) {
    bool less;
    isint = false;
    jp->pos++;
    less = '-' == jp->text[jp->pos];
    if (less || '+' == jp->text[jp->pos]) {
      jp->pos++;
    }
    exp = strtol(jp->text + jp->pos, NULL, 10);
    exp = EXPONENT_MAX < exp ? EXPONENT_MAX : exp;
    exp = less ? -exp : exp;
    ok = 0 < jp_digits(jp);
  }
  if (!ok) {
    jp_err(jp, "bad number");
    return NULL;
  }
  if (isint) {
    long long i;
    errno = 0;
    i = strtoll(text, NULL, 10);
    if (0 == errno) {
      return vxstn_int((int64_t)i);
    }
  }
  vxstn_sb_init(&sb);
  vxstn_sb_putn(&sb, text, (size_t)(digits - text) + whole);
  vxstn_sb_putn(&sb, digits + whole + 1, part);
  vxstn_sb_putf(&sb, "e%ld", exp - (long)part);
  out = vxstn_num(strtod(sb.buf, NULL));
  free(sb.buf);
  return out;
}

static vxstn_val* jp_value(jparse* jp) {
  char c;
  jp_ws(jp);
  if (jp->pos >= jp->n) {
    jp_err(jp, "unexpected end");
    return NULL;
  }
  c = jp->text[jp->pos];
  if ('{' == c) {
    vxstn_val* out = vxstn_map();
    jp->pos++;
    jp_ws(jp);
    if (jp->pos < jp->n && '}' == jp->text[jp->pos]) {
      jp->pos++;
      return out;
    }
    for (;;) {
      char* key;
      vxstn_val* v;
      jp_ws(jp);
      if (jp->pos >= jp->n || '"' != jp->text[jp->pos]) {
        jp_err(jp, "expected key");
        vxstn_val_free(out);
        return NULL;
      }
      key = jp_string(jp);
      if (NULL == key) {
        vxstn_val_free(out);
        return NULL;
      }
      jp_ws(jp);
      if (jp->pos >= jp->n || ':' != jp->text[jp->pos]) {
        jp_err(jp, "expected :");
        free(key);
        vxstn_val_free(out);
        return NULL;
      }
      jp->pos++;
      v = jp_value(jp);
      if (NULL == v) {
        free(key);
        vxstn_val_free(out);
        return NULL;
      }
      vxstn_map_set(out, key, v);
      free(key);
      jp_ws(jp);
      if (jp->pos < jp->n && ',' == jp->text[jp->pos]) {
        jp->pos++;
      } else if (jp->pos < jp->n && '}' == jp->text[jp->pos]) {
        jp->pos++;
        return out;
      } else {
        jp_err(jp, "expected , or }");
        vxstn_val_free(out);
        return NULL;
      }
    }
  }
  if ('[' == c) {
    vxstn_val* out = vxstn_list();
    jp->pos++;
    jp_ws(jp);
    if (jp->pos < jp->n && ']' == jp->text[jp->pos]) {
      jp->pos++;
      return out;
    }
    for (;;) {
      vxstn_val* v = jp_value(jp);
      if (NULL == v) {
        vxstn_val_free(out);
        return NULL;
      }
      vxstn_list_push(out, v);
      jp_ws(jp);
      if (jp->pos < jp->n && ',' == jp->text[jp->pos]) {
        jp->pos++;
      } else if (jp->pos < jp->n && ']' == jp->text[jp->pos]) {
        jp->pos++;
        return out;
      } else {
        jp_err(jp, "expected , or ]");
        vxstn_val_free(out);
        return NULL;
      }
    }
  }
  if ('"' == c) {
    char* s = jp_string(jp);
    vxstn_val* out;
    if (NULL == s) {
      return NULL;
    }
    out = val_new(VXSTN_STR);
    out->str = s;
    return out;
  }
  if (jp->pos + 4 <= jp->n && 0 == strncmp(jp->text + jp->pos, "true", 4)) {
    jp->pos += 4;
    return vxstn_bool(true);
  }
  if (jp->pos + 5 <= jp->n && 0 == strncmp(jp->text + jp->pos, "false", 5)) {
    jp->pos += 5;
    return vxstn_bool(false);
  }
  if (jp->pos + 4 <= jp->n && 0 == strncmp(jp->text + jp->pos, "null", 4)) {
    jp->pos += 4;
    return vxstn_null();
  }
  return jp_number(jp);
}

vxstn_val* vxstn_parse_json(const char* text, char** errmsg) {
  jparse jp;
  vxstn_val* out;
  if (NULL != errmsg) {
    *errmsg = NULL;
  }
  jp.text = NULL == text ? "" : text;
  jp.pos = 0;
  jp.n = strlen(jp.text);
  jp.err = NULL;
  out = jp_value(&jp);
  if (NULL != out) {
    jp_ws(&jp);
    if (jp.pos < jp.n) {
      jp_err(&jp, "trailing content");
      vxstn_val_free(out);
      out = NULL;
    }
  }
  if (NULL == out) {
    if (NULL != errmsg) {
      *errmsg = NULL != jp.err ? jp.err : vxstn_sdup("station: invalid JSON");
    } else {
      free(jp.err);
    }
    return NULL;
  }
  free(jp.err);
  return out;
}

static long config_escape(const char* text, size_t n, size_t at) {
  long unit = 0;
  size_t k;
  if (at + 6 > n || '\\' != text[at] || 'u' != text[at + 1]) {
    return -1;
  }
  for (k = at + 2; k < at + 6; k++) {
    char c = text[k];
    unit *= 16;
    if ('0' <= c && c <= '9') {
      unit += c - '0';
    } else if ('a' <= c && c <= 'f') {
      unit += c - 'a' + 10;
    } else if ('A' <= c && c <= 'F') {
      unit += c - 'A' + 10;
    } else {
      return -1;
    }
  }
  return unit;
}

static bool high_surrogate(long unit) {
  return 0xD800 <= unit && unit <= 0xDBFF;
}

static bool low_surrogate(long unit) {
  return 0xDC00 <= unit && unit <= 0xDFFF;
}

/* The first closed string literal holding a \u escape for a surrogate
   that is not half of an escaped pair: its offset, quotes included, with
   its length in *len, or -1. Read by byte: no byte of a multibyte
   character is a quote or a backslash. */
static long unpaired_surrogate(const char* text, size_t n, size_t* len) {
  long start = -1;
  bool unpaired = false;
  size_t i;
  for (i = 0; i < n; i++) {
    char c = text[i];
    if (-1 == start) {
      if ('"' == c) {
        start = (long)i;
        unpaired = false;
      }
    } else if ('"' == c) {
      if (unpaired) {
        *len = i + 1 - (size_t)start;
        return start;
      }
      start = -1;
    } else if ('\\' == c) {
      long unit = config_escape(text, n, i);
      if (high_surrogate(unit) && low_surrogate(config_escape(text, n, i + 6))) {
        i += 11;
      } else if (high_surrogate(unit) || low_surrogate(unit)) {
        unpaired = true;
        i += 5;
      } else {
        i++;
      }
    }
  }
  return -1;
}

/* The bytes of the character `p` starts with, or 0. UTF-8 is read strictly,
   as RFC 8259 8.1 asks: no overlong form, no surrogate, nothing past
   U+10FFFF. The NUL that ends the text ends a character cut short. */
static size_t utf8_char(const char* p) {
  static const uint32_t least[] = {0, 0x80, 0x800, 0x10000};
  unsigned char lead = (unsigned char)*p;
  size_t more = lead < 0x80 ? 0 : 0xC0 == (lead & 0xE0) ? 1 : 0xE0 == (lead & 0xF0) ? 2
              : 0xF0 == (lead & 0xF8) ? 3 : 4;
  uint32_t cp;
  size_t k;
  if (4 == more) {
    return 0;
  }
  cp = 0 == more ? lead : (uint32_t)(lead & (0x3F >> more));
  for (k = 1; k <= more; k++) {
    unsigned char next = (unsigned char)p[k];
    if (0x80 != (next & 0xC0)) {
      return 0;
    }
    cp = (cp << 6) | (next & 0x3F);
  }
  if (cp < least[more] || (0xD800 <= cp && 0xDFFF >= cp) || 0x10FFFF < cp) {
    return 0;
  }
  return more + 1;
}

static bool valid_utf8(const char* text) {
  size_t took;
  for (; *text; text += took) {
    if (0 == (took = utf8_char(text))) {
      return false;
    }
  }
  return true;
}

vxstn_val* vxstn_parse_config(const char* text, vxstn_error** err) {
  const char* src = NULL == text ? "" : text;
  size_t n = strlen(src);
  size_t len = 0;
  long at = unpaired_surrogate(src, n, &len);
  vxstn_val* config = NULL;
  char* jerr = NULL;
  vxstn_sb msg;

  if (NULL != err) {
    *err = NULL;
  }
  vxstn_sb_init(&msg);
  /* A byte order mark is valid UTF-8 and stays in the text, where the
     JSON parse refuses it. */
  if (!valid_utf8(src)) {
    vxstn_seterr(err, "station_config_invalid", "station.json is not UTF-8");
  } else if (-1 != at) {
    vxstn_sb_put(&msg, "station.json has an unpaired surrogate escape in ");
    vxstn_sb_putn(&msg, src + at, len);
    vxstn_seterr(err, "station_config_invalid", msg.buf);
  } else {
    config = vxstn_parse_json(src, &jerr);
    if (NULL == config) {
      vxstn_sb_put(&msg, "station.json is not valid JSON: ");
      vxstn_sb_put(&msg, NULL == jerr ? "parse failed" : jerr);
      vxstn_seterr(err, "station_config_invalid", msg.buf);
      free(jerr);
    }
  }
  free(msg.buf);
  return config;
}

/* =========================================================================
 * Canonical serialization
 * =========================================================================*/

static void canon_escape(vxstn_sb* sb, const char* s) {
  const unsigned char* p = (const unsigned char*)s;
  for (; *p; p++) {
    unsigned char c = *p;
    switch (c) {
    case '"':
      vxstn_sb_put(sb, "\\\"");
      break;
    case '\\':
      vxstn_sb_put(sb, "\\\\");
      break;
    case '\b':
      vxstn_sb_put(sb, "\\b");
      break;
    case '\f':
      vxstn_sb_put(sb, "\\f");
      break;
    case '\n':
      vxstn_sb_put(sb, "\\n");
      break;
    case '\r':
      vxstn_sb_put(sb, "\\r");
      break;
    case '\t':
      vxstn_sb_put(sb, "\\t");
      break;
    default:
      if (c < 0x20) {
        vxstn_sb_putf(sb, "\\u%04x", (unsigned)c);
      } else {
        /* A byte of no character is U+FFFD, as a reader would have it. */
        size_t took = utf8_char((const char*)p);
        vxstn_sb_putn(sb, 0 == took ? "\xEF\xBF\xBD" : (const char*)p, 0 == took ? 3 : took);
        p += 0 == took ? 0 : took - 1;
      }
    }
  }
}

static void canon_number(vxstn_sb* sb, const vxstn_val* v) {
  if (isfinite(v->num)) {
    number_text(sb, v->num);
  } else {
    vxstn_sb_put(sb, "null");
  }
}

static void json_val(vxstn_sb* sb, const vxstn_val* v, bool sorted) {
  size_t i;
  if (NULL == v || VXSTN_UNDEF == v->kind || VXSTN_NULL == v->kind) {
    vxstn_sb_put(sb, "null");
    return;
  }
  switch (v->kind) {
  case VXSTN_BOOL:
    vxstn_sb_put(sb, v->b ? "true" : "false");
    return;
  case VXSTN_NUM:
    canon_number(sb, v);
    return;
  case VXSTN_STR:
    vxstn_sb_putc(sb, '"');
    canon_escape(sb, v->str);
    vxstn_sb_putc(sb, '"');
    return;
  case VXSTN_LIST:
    vxstn_sb_putc(sb, '[');
    for (i = 0; i < v->len; i++) {
      if (0 < i) {
        vxstn_sb_putc(sb, ',');
      }
      json_val(sb, v->items[i], sorted);
    }
    vxstn_sb_putc(sb, ']');
    return;
  case VXSTN_MAP: {
    size_t n = v->mlen;
    const char** ordered = sorted ? vxstn_sortedkeys(v, &n) : NULL;
    bool first = true;
    vxstn_sb_putc(sb, '{');
    for (i = 0; i < n; i++) {
      /* An UNDEF value means "absent": the key is skipped, matching
       * the ts serializer's undefined filter. */
      const char* key = sorted ? ordered[i] : v->keys[i];
      vxstn_val* item = vxstn_map_get(v, key);
      if (NULL != item && VXSTN_UNDEF == item->kind) {
        continue;
      }
      if (!first) {
        vxstn_sb_putc(sb, ',');
      }
      first = false;
      vxstn_sb_putc(sb, '"');
      canon_escape(sb, key);
      vxstn_sb_put(sb, "\":");
      json_val(sb, item, sorted);
    }
    free(ordered);
    vxstn_sb_putc(sb, '}');
    return;
  }
  default:
    vxstn_sb_put(sb, "null");
  }
}

char* vxstn_canonical(const vxstn_val* v) {
  vxstn_sb sb;
  vxstn_sb_init(&sb);
  json_val(&sb, v, true);
  return sb.buf;
}

char* vxstn_json_text(const vxstn_val* v) {
  vxstn_sb sb;
  vxstn_sb_init(&sb);
  json_val(&sb, v, false);
  return sb.buf;
}

/* =========================================================================
 * Identity: envtoken / secret names
 * =========================================================================*/

char* vxstn_envtoken(const char* name) {
  vxstn_sb sb;
  const unsigned char* p;
  bool pending = false; /* a pending '_' between alnum runs */
  bool any = false;
  vxstn_sb_init(&sb);
  if (NULL == name) {
    name = "";
  }
  for (p = (const unsigned char*)name; *p; p++) {
    unsigned char c = *p;
    if ('a' <= c && c <= 'z') {
      c = (unsigned char)(c - 'a' + 'A');
    }
    if (('A' <= c && c <= 'Z') || ('0' <= c && c <= '9')) {
      if (pending && any) {
        vxstn_sb_putc(&sb, '_');
      }
      pending = false;
      any = true;
      vxstn_sb_putc(&sb, (char)c);
    } else {
      pending = true; /* runs of non-alnum collapse; edges trim */
    }
  }
  return sb.buf;
}

char* vxstn_secretname_default(const char* slug) {
  return vxstn_secretname_default_at(slug, 0);
}

char* vxstn_secretname_default_at(const char* slug, size_t index) {
  char* token = vxstn_envtoken(slug);
  vxstn_sb sb;
  vxstn_lower(token);
  vxstn_sb_init(&sb);
  vxstn_sb_put(&sb, token);
  vxstn_sb_put(&sb, 1 == index ? ".secret" : ".apikey");
  free(token);
  return sb.buf;
}

bool vxstn_validname(const char* name) {
  const char* p;
  bool seg = false; /* the current segment has at least one char */
  if (NULL == name || '\0' == name[0]) {
    return false;
  }
  for (p = name; *p; p++) {
    char c = *p;
    if ('.' == c) {
      if (!seg) {
        return false;
      }
      seg = false;
    } else if (('a' <= c && c <= 'z') || ('0' <= c && c <= '9') || '_' == c) {
      seg = true;
    } else {
      return false;
    }
  }
  return seg;
}

char* vxstn_envkey(const char* name, vxstn_error** err) {
  vxstn_sb sb;
  const char* p;
  if (NULL != err) {
    *err = NULL;
  }
  if (!vxstn_validname(name)) {
    vxstn_sb msg;
    vxstn_sb_init(&msg);
    vxstn_sb_put(&msg, "invalid secret name: ");
    vxstn_sb_put(&msg, NULL == name ? "" : name);
    vxstn_seterr(err, "station_secret_error", msg.buf);
    free(msg.buf);
    return NULL;
  }
  vxstn_sb_init(&sb);
  for (p = name; *p; p++) {
    char c = *p;
    if ('.' == c) {
      vxstn_sb_putc(&sb, '_');
    } else if ('a' <= c && c <= 'z') {
      vxstn_sb_putc(&sb, (char)(c - 'a' + 'A'));
    } else {
      vxstn_sb_putc(&sb, c);
    }
  }
  return sb.buf;
}

/* A block's `secret` names credentials by position; a string is a list
   of one. Borrowed, or NULL where the position keeps its derived name. */
static const char* written_secret(const vxstn_val* secret, size_t index) {
  const vxstn_val* name = vxstn_is_list(secret) ? vxstn_list_get(secret, index)
                          : 0 == index          ? secret
                                                : NULL;
  return vxstn_is_str(name) && '\0' != name->str[0] ? name->str : NULL;
}

static const char* const SECRET_ORDINALS[] = {"first", "second"};
#define SECRET_POSITIONS (sizeof(SECRET_ORDINALS) / sizeof(SECRET_ORDINALS[0]))

static bool secret_name_ok(const vxstn_val* name, const char* where, const char* ordinal,
                           vxstn_error** err) {
  vxstn_sb msg;
  char* shown;
  if (vxstn_is_str(name) && vxstn_validname(name->str)) {
    return true;
  }
  shown = vxstn_json_text(name);
  vxstn_sb_init(&msg);
  vxstn_sb_put(&msg, where);
  if (NULL != ordinal) {
    vxstn_sb_put(&msg, ordinal);
    vxstn_sb_putc(&msg, ' ');
  }
  vxstn_sb_put(&msg, "secret name rejected by sekreto: ");
  vxstn_sb_put(&msg, shown);
  vxstn_seterr(err, "station_secret_name", msg.buf);
  free(msg.buf);
  free(shown);
  return false;
}

/* A profile's `secret` and the station feature's option are checked
   alike: one name, or a list of at most two, each a name sekreto
   accepts. */
static bool check_secret(const vxstn_val* secret, const char* where, vxstn_error** err) {
  size_t i;
  if (!vxstn_is_list(secret)) {
    return secret_name_ok(secret, where, NULL, err);
  }
  if (SECRET_POSITIONS < secret->len) {
    vxstn_sb msg;
    vxstn_sb_init(&msg);
    vxstn_sb_put(&msg, where);
    vxstn_sb_putf(&msg, "secret lists %lu secret names", (unsigned long)secret->len);
    vxstn_sb_put(&msg, ", but an instance has at most two credentials (§5.1)");
    vxstn_seterr(err, "station_config_invalid", msg.buf);
    free(msg.buf);
    return false;
  }
  for (i = 0; i < secret->len; i++) {
    if (!secret_name_ok(secret->items[i], where, SECRET_ORDINALS[i], err)) {
      return false;
    }
  }
  return true;
}

/* The station feature's own `secret` option: unset when null or '', its
   default, and otherwise checked, since the SDK passes any value
   through. *out is the option, or NULL while it is unset. */
static bool secret_option(const char* ref, const vxstn_val* option, const vxstn_val** out,
                          vxstn_error** err) {
  vxstn_sb where;
  bool ok;
  *out = NULL;
  if (vxstn_is_nil(option) || (vxstn_is_str(option) && '\0' == option->str[0])) {
    return true;
  }
  vxstn_sb_init(&where);
  vxstn_sb_put(&where, "instance \"");
  vxstn_sb_put(&where, NULL == ref ? "" : ref);
  vxstn_sb_put(&where, "\" feature \"station\" option \"secret\": ");
  ok = check_secret(option, where.buf, err);
  free(where.buf);
  if (ok) {
    *out = option;
  }
  return ok;
}

/* The option replaces the block's whole wherever it is set. */
char* vxstn_secretname_of(const char* ref, size_t index, const vxstn_val* secret,
                          const vxstn_val* option, vxstn_error** err) {
  const vxstn_val* governing;
  const char* written;
  if (NULL != err) {
    *err = NULL;
  }
  if (!secret_option(ref, option, &governing, err)) {
    return NULL;
  }
  written = written_secret(NULL == governing ? secret : governing, index);
  return NULL != written ? vxstn_sdup(written) : vxstn_secretname_default_at(ref, index);
}

char* vxstn_placeholder(const char* slug) {
  vxstn_sb sb;
  vxstn_sb_init(&sb);
  vxstn_sb_put(&sb, "[station:");
  vxstn_sb_put(&sb, NULL == slug ? "" : slug);
  vxstn_sb_putc(&sb, ']');
  return sb.buf;
}

static char* base64(const char* text) {
  static const char ALPHABET[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  const unsigned char* in = (const unsigned char*)text;
  size_t n = strlen(text);
  char* out = (char*)malloc(4 * ((n + 2) / 3) + 1);
  size_t i, o = 0;
  for (i = 0; i + 2 < n; i += 3) {
    out[o++] = ALPHABET[in[i] >> 2];
    out[o++] = ALPHABET[((in[i] & 3) << 4) | (in[i + 1] >> 4)];
    out[o++] = ALPHABET[((in[i + 1] & 15) << 2) | (in[i + 2] >> 6)];
    out[o++] = ALPHABET[in[i + 2] & 63];
  }
  if (i < n) {
    out[o++] = ALPHABET[in[i] >> 2];
    if (i + 1 < n) {
      out[o++] = ALPHABET[((in[i] & 3) << 4) | (in[i + 1] >> 4)];
      out[o++] = ALPHABET[(in[i + 1] & 15) << 2];
    } else {
      out[o++] = ALPHABET[(in[i] & 3) << 4];
      out[o++] = '=';
    }
    out[o++] = '=';
  }
  out[o] = '\0';
  return out;
}

/* A Basic credential's one value: the Base64 of the first, a colon and the
   second. Owned. */
static char* basic_composite(const char* first, const char* second) {
  vxstn_sb sb;
  char* composite;
  vxstn_sb_init(&sb);
  vxstn_sb_put(&sb, first);
  vxstn_sb_putc(&sb, ':');
  vxstn_sb_put(&sb, second);
  composite = base64(sb.buf);
  free(sb.buf);
  return composite;
}

static bool unreserved(unsigned char c) {
  return ('A' <= c && c <= 'Z') || ('a' <= c && c <= 'z') || ('0' <= c && c <= '9') ||
         '-' == c || '.' == c || '_' == c || '~' == c;
}

char* vxstn_encode_query_value(const char* value) {
  static const char HEX[] = "0123456789ABCDEF";
  vxstn_sb sb;
  const unsigned char* p;
  vxstn_sb_init(&sb);
  for (p = (const unsigned char*)(NULL == value ? "" : value); *p; p++) {
    if (unreserved(*p)) {
      vxstn_sb_putc(&sb, (char)*p);
    } else {
      vxstn_sb_putc(&sb, '%');
      vxstn_sb_putc(&sb, HEX[*p >> 4]);
      vxstn_sb_putc(&sb, HEX[*p & 0x0F]);
    }
  }
  return sb.buf;
}

static int hexdigit(char c) {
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

/* The length of the placeholder's match at url[at], each character
 * literal or a %XX escape of it, within url[..end); 0 for no match. */
static size_t query_match(const char* url, size_t at, size_t end, const char* placeholder) {
  size_t i = at;
  const char* ch;
  for (ch = placeholder; *ch; ch++) {
    if (i < end && url[i] == *ch) {
      i++;
    } else if (i + 3 <= end && '%' == url[i] && 0 <= hexdigit(url[i + 1]) &&
               0 <= hexdigit(url[i + 2]) &&
               hexdigit(url[i + 1]) * 16 + hexdigit(url[i + 2]) == (unsigned char)*ch) {
      i += 3;
    } else {
      return 0;
    }
  }
  return i - at;
}

static char* substitute_query(const char* url, const char* placeholder, const char* value) {
  const char* q = strchr(url, '?');
  const char* hash = strchr(url, '#');
  size_t end;
  size_t i;
  char* encoded;
  vxstn_sb sb;

  if (NULL == q || (NULL != hash && hash < q)) {
    return vxstn_sdup(url);
  }
  end = NULL == hash ? strlen(url) : (size_t)(hash - url);
  encoded = vxstn_encode_query_value(value);
  vxstn_sb_init(&sb);
  vxstn_sb_putn(&sb, url, (size_t)(q - url) + 1);
  for (i = (size_t)(q - url) + 1; i < end;) {
    size_t n = query_match(url, i, end, placeholder);
    if (0 < n) {
      vxstn_sb_put(&sb, encoded);
      i += n;
    } else {
      vxstn_sb_putc(&sb, url[i]);
      i++;
    }
  }
  vxstn_sb_put(&sb, url + end);
  free(encoded);
  return sb.buf;
}

vxstn_val* vxstn_substitute(const char* url, const vxstn_val* headers,
                            const char* placeholder, const char* value) {
  vxstn_val* out = vxstn_map();
  vxstn_val* copy = vxstn_map();
  vxstn_val* sent = val_new(VXSTN_STR);
  bool active = NULL != placeholder && '\0' != placeholder[0];
  size_t i;

  if (NULL == url) {
    url = "";
  }
  if (NULL == value) {
    value = "";
  }
  if (vxstn_is_map(headers)) {
    for (i = 0; i < headers->mlen; i++) {
      const vxstn_val* hv = headers->vals[i];
      if (active && vxstn_is_str(hv) && NULL != strstr(hv->str, placeholder)) {
        vxstn_val* swapped = val_new(VXSTN_STR);
        swapped->str = replaceall(hv->str, placeholder, value);
        vxstn_map_set(copy, headers->keys[i], swapped);
      } else {
        vxstn_map_set(copy, headers->keys[i], vxstn_clone(hv));
      }
    }
  }

  sent->str = active ? substitute_query(url, placeholder, value) : vxstn_sdup(url);
  vxstn_map_set(out, "url", sent);
  vxstn_map_set(out, "headers", copy);
  return out;
}

bool vxstn_holds(const char* url, const vxstn_val* headers, const char* placeholder) {
  const char* q;
  const char* hash;
  size_t i, end;
  if (NULL == placeholder || '\0' == placeholder[0]) {
    return false;
  }
  for (i = 0; vxstn_is_map(headers) && i < headers->mlen; i++) {
    if (vxstn_is_str(headers->vals[i]) && NULL != strstr(headers->vals[i]->str, placeholder)) {
      return true;
    }
  }
  if (NULL == url) {
    return false;
  }
  q = strchr(url, '?');
  hash = strchr(url, '#');
  if (NULL == q || (NULL != hash && hash < q)) {
    return false;
  }
  end = NULL == hash ? strlen(url) : (size_t)(hash - url);
  for (i = (size_t)(q - url) + 1; i < end; i++) {
    if (0 < query_match(url, i, end, placeholder)) {
      return true;
    }
  }
  return false;
}

/* As decodeURIComponent after `+` becomes a space; NULL where it would
   throw. Owned. */
static char* form_decode(const char* text, size_t n) {
  char* out = (char*)malloc(n + 1);
  size_t i, o = 0, took;
  for (i = 0; i < n; i++) {
    if ('%' == text[i]) {
      if (i + 2 >= n || 0 > hexdigit(text[i + 1]) || 0 > hexdigit(text[i + 2])) {
        free(out);
        return NULL;
      }
      out[o++] = (char)(hexdigit(text[i + 1]) * 16 + hexdigit(text[i + 2]));
      i += 2;
    } else {
      out[o++] = '+' == text[i] ? ' ' : text[i];
    }
  }
  out[o] = '\0';
  for (i = 0; i < o; i += took) {
    if (0 == (took = utf8_char(out + i))) {
      free(out);
      return NULL;
    }
  }
  return out;
}

/* The query parameter `name`, holding the placeholder, appended where
   the query names no such parameter. Owned. */
static char* fill_query(const char* url, const char* name, const char* placeholder) {
  const char* hash = strchr(url, '#');
  size_t end = NULL == hash ? strlen(url) : (size_t)(hash - url);
  const char* q = memchr(url, '?', end);
  char* encname;
  char* encph;
  vxstn_sb sb;
  if (NULL != q) {
    const char* pair = q + 1;
    const char* stop = url + end;
    while (pair <= stop) {
      const char* amp = memchr(pair, '&', (size_t)(stop - pair));
      const char* pend = NULL == amp ? stop : amp;
      const char* cut = memchr(pair, '=', (size_t)(pend - pair));
      char* key = form_decode(pair, (size_t)((NULL == cut ? pend : cut) - pair));
      bool same = NULL != key && 0 == strcmp(key, name);
      free(key);
      if (same) {
        return vxstn_sdup(url);
      }
      if (NULL == amp) {
        break;
      }
      pair = amp + 1;
    }
  }
  encname = vxstn_encode_query_value(name);
  encph = vxstn_encode_query_value(placeholder);
  vxstn_sb_init(&sb);
  vxstn_sb_putn(&sb, url, end);
  vxstn_sb_put(&sb, NULL == q ? "?" : (size_t)(q - url) == end - 1 ? "" : "&");
  vxstn_sb_put(&sb, encname);
  vxstn_sb_putc(&sb, '=');
  vxstn_sb_put(&sb, encph);
  vxstn_sb_put(&sb, url + end);
  free(encname);
  free(encph);
  return sb.buf;
}

static bool cookie_named(const char* jar, const char* name) {
  const char* at = jar;
  size_t want = strlen(name);
  while (NULL != at) {
    const char* semi = strchr(at, ';');
    const char* stop = NULL == semi ? at + strlen(at) : semi;
    const char* eq;
    while (at < stop && (' ' == *at || ('\t' <= *at && *at <= '\r'))) {
      at++;
    }
    while (stop > at && (' ' == stop[-1] || ('\t' <= stop[-1] && stop[-1] <= '\r'))) {
      stop--;
    }
    eq = memchr(at, '=', (size_t)(stop - at));
    if ((size_t)((NULL == eq ? stop : eq) - at) == want && 0 == strncmp(at, name, want)) {
      return true;
    }
    at = NULL == semi ? NULL : semi + 1;
  }
  return false;
}

static bool same_header(const char* key, const char* lowered) {
  char* k = vxstn_sdup(key);
  bool same;
  vxstn_lower(k);
  same = 0 == strcmp(k, lowered);
  free(k);
  return same;
}

vxstn_val* vxstn_fill(const vxstn_val* place, const char* placeholder, const char* url,
                      const char* defurl, const vxstn_val* headers) {
  vxstn_val* out = vxstn_map();
  vxstn_val* copy = vxstn_is_map(headers) ? vxstn_clone(headers) : vxstn_map();
  const char* in = vxstn_strval(vxstn_map_get(place, "in"));
  const char* pname = vxstn_strval(vxstn_map_get(place, "name"));
  size_t i;

  if (NULL == url) {
    url = "";
  }
  if (NULL == placeholder) {
    placeholder = "";
  }
  if (!vxstn_is_map(place) || vxstn_holds(url, copy, placeholder) ||
      (NULL != defurl && vxstn_holds(defurl, NULL, placeholder))) {
    vxstn_map_set(out, "url", vxstn_str(url));
  } else if (0 == strcmp(in, "query")) {
    vxstn_val* filled = val_new(VXSTN_STR);
    filled->str = fill_query(url, pname, placeholder);
    vxstn_map_set(out, "url", filled);
    if (NULL != defurl) {
      vxstn_val* fdef = val_new(VXSTN_STR);
      fdef->str = fill_query(defurl, pname, placeholder);
      vxstn_map_set(out, "defurl", fdef);
    }
  } else if (0 == strcmp(in, "cookie")) {
    const char* at = NULL;
    vxstn_sb pair;
    vxstn_map_set(out, "url", vxstn_str(url));
    vxstn_sb_init(&pair);
    vxstn_sb_put(&pair, pname);
    vxstn_sb_putc(&pair, '=');
    vxstn_sb_put(&pair, placeholder);
    for (i = 0; NULL == at && i < copy->mlen; i++) {
      at = same_header(copy->keys[i], "cookie") ? copy->keys[i] : NULL;
    }
    if (NULL == at) {
      vxstn_map_set(copy, "cookie", vxstn_str(pair.buf));
    } else {
      const vxstn_val* jarv = vxstn_map_get(copy, at);
      const char* jar = vxstn_is_str(jarv) ? jarv->str : "";
      if (!cookie_named(jar, pname)) {
        vxstn_sb both;
        vxstn_sb_init(&both);
        vxstn_sb_put(&both, jar);
        vxstn_sb_put(&both, '\0' == jar[0] ? "" : "; ");
        vxstn_sb_put(&both, pair.buf);
        vxstn_map_set(copy, at, vxstn_str(both.buf));
        free(both.buf);
      }
    }
    free(pair.buf);
  } else {
    char* lowered = vxstn_sdup(pname);
    const char* prefix = vxstn_strval(vxstn_map_get(place, "prefix"));
    bool held = false;
    vxstn_map_set(out, "url", vxstn_str(url));
    vxstn_lower(lowered);
    for (i = 0; !held && i < copy->mlen; i++) {
      held = same_header(copy->keys[i], lowered) && vxstn_is_str(copy->vals[i]) &&
             '\0' != copy->vals[i]->str[0];
    }
    if (!held) {
      vxstn_sb value;
      i = 0;
      while (i < copy->mlen) {
        if (same_header(copy->keys[i], lowered)) {
          vxstn_val_free(vxstn_map_take(copy, copy->keys[i]));
        } else {
          i++;
        }
      }
      vxstn_sb_init(&value);
      vxstn_sb_put(&value, prefix);
      vxstn_sb_put(&value, '\0' == prefix[0] ? "" : " ");
      vxstn_sb_put(&value, placeholder);
      vxstn_map_set(copy, lowered, vxstn_str(value.buf));
      free(value.buf);
    }
    free(lowered);
  }
  if (NULL != defurl && NULL == vxstn_map_get(out, "defurl")) {
    vxstn_map_set(out, "defurl", vxstn_str(defurl));
  }
  vxstn_map_set(out, "headers", copy);
  return out;
}

/* =========================================================================
 * Descriptor
 * =========================================================================*/

/* Best-effort slug from a camel name, for SDKs whose embedded config
 * predates main.slug (design station.md 4 legacy sentinels). The hyphen
 * caveat is real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT
 * 'voxgig-solardemo' - callers surface a warning event when this path
 * is taken. */
static char* legacy_slug(const char* name) {
  char* out = vxstn_sdup(name);
  char* p;
  for (p = out; *p; p++) {
    if ('A' <= *p && *p <= 'Z') {
      *p = (char)(*p - 'A' + 'a');
    }
  }
  return out;
}

static bool nonempty_str(const vxstn_val* v) {
  return vxstn_is_str(v) && '\0' != v->str[0];
}

static char* sdup_n(const char* s, size_t n) {
  char* d = (char*)malloc(n + 1);
  memcpy(d, s, n);
  d[n] = '\0';
  return d;
}

/* A path parameter is written `:name`, or `{name}` as sdkgen writes it. */
static char* param_of(const vxstn_val* part) {
  size_t n;
  if (!vxstn_is_str(part)) {
    return NULL;
  }
  n = strlen(part->str);
  if (':' == part->str[0]) {
    return vxstn_sdup(part->str + 1);
  }
  if (2 <= n && '{' == part->str[0] && '}' == part->str[n - 1]) {
    return sdup_n(part->str + 1, n - 2);
  }
  return NULL;
}

/* A type is a backticked struct sentinel, or a `$ONE` list of them. */
static char* kind_of(const vxstn_val* type) {
  if (vxstn_is_str(type)) {
    size_t n = strlen(type->str);
    if (3 <= n && 0 == strncmp(type->str, "`$", 2) && '`' == type->str[n - 1]) {
      return sdup_n(type->str + 2, n - 3);
    }
    return vxstn_sdup(type->str);
  }
  if (vxstn_is_list(type) && 2 == type->len && vxstn_is_str(type->items[0]) &&
      0 == strcmp("`$ONE`", type->items[0]->str) && vxstn_is_list(type->items[1])) {
    const vxstn_val* members = type->items[1];
    vxstn_sb sb;
    size_t mi;
    vxstn_sb_init(&sb);
    for (mi = 0; mi < members->len; mi++) {
      char* member = kind_of(members->items[mi]);
      if (0 < mi) {
        vxstn_sb_putc(&sb, '|');
      }
      vxstn_sb_put(&sb, member);
      free(member);
    }
    return sb.buf;
  }
  return vxstn_sdup("");
}

/* The scheme whose `needs` are the config's, else the first. Borrowed. */
static const vxstn_val* primary_scheme(const vxstn_val* config) {
  const vxstn_val* schemes = vxstn_map_get(config, "schemes");
  const vxstn_val* needs = vxstn_map_get(config, "needs");
  const vxstn_val* first = NULL;
  char* want = vxstn_is_list(needs) ? vxstn_canonical(needs) : NULL;
  size_t i;
  for (i = 0; vxstn_is_list(schemes) && i < schemes->len; i++) {
    const vxstn_val* scheme = schemes->items[i];
    const vxstn_val* sneeds = vxstn_map_get(scheme, "needs");
    if (!vxstn_is_map(scheme)) {
      continue;
    }
    if (NULL == first) {
      first = scheme;
    }
    if (NULL != want && vxstn_is_list(sneeds)) {
      char* have = vxstn_canonical(sneeds);
      bool same = 0 == strcmp(have, want);
      free(have);
      if (same) {
        free(want);
        return scheme;
      }
    }
  }
  free(want);
  return first;
}

/* apikey, bearer, basic or hmac: the scheme's declared kind where it is
   one, else what sdkgen 4's options say. */
static const char* credential_kind(const vxstn_val* declared, const vxstn_val* opts,
                                   const vxstn_val* where) {
  static const char* const KINDS[] = {"apikey", "bearer", "basic", "hmac"};
  const vxstn_val* basic = vxstn_map_get(opts, "basic");
  const vxstn_val* prefix = vxstn_map_get(opts, "prefix");
  size_t i;
  for (i = 0; vxstn_is_str(declared) && i < 4; i++) {
    if (0 == strcmp(declared->str, KINDS[i])) {
      return KINDS[i];
    }
  }
  if (NULL != basic && VXSTN_BOOL == basic->kind && basic->b) {
    return "basic";
  }
  if (vxstn_is_str(prefix)) {
    char* lower = vxstn_sdup(prefix->str);
    bool bearer;
    vxstn_lower(lower);
    bearer = 0 == strcmp(lower, "bearer") &&
             (vxstn_is_nil(where) || (vxstn_is_str(where) && 0 == strcmp(where->str, "header")));
    free(lower);
    if (bearer) {
      return "bearer";
    }
  }
  return "apikey";
}

/* The descriptor's auth (design 4): the SDK's options say whether it is
   active and how it is placed, its primary scheme what it is. */
static vxstn_val* auth_of(const vxstn_val* config, const vxstn_val* options, const char* slug) {
  const vxstn_val* opts = vxstn_map_get(options, "auth");
  const vxstn_val* activev = vxstn_map_get(opts, "active");
  bool active = !vxstn_is_nil(opts) && !(NULL != activev && VXSTN_BOOL == activev->kind &&
                                          !activev->b);
  vxstn_val* auth = vxstn_map();
  vxstn_val* credential = vxstn_list();
  const vxstn_val* primary;
  const vxstn_val* where;
  const vxstn_val* needs;
  const char* kind;
  size_t i;

  vxstn_map_set(auth, "active", vxstn_bool(active));
  {
    vxstn_val* pv = val_new(VXSTN_STR);
    pv->str = text_or_none(vxstn_getk(opts, "prefix"));
    vxstn_map_set(auth, "prefix", pv);
  }
  {
    vxstn_val* sv = val_new(VXSTN_STR);
    sv->str = vxstn_secretname_default(slug);
    vxstn_map_set(auth, "secretname", sv);
  }
  if (!active) {
    vxstn_map_set(auth, "credential", credential);
    return auth;
  }

  primary = primary_scheme(config);
  if (nonempty_str(vxstn_map_get(opts, "name"))) {
    vxstn_map_set(auth, "name", vxstn_str(vxstn_map_get(opts, "name")->str));
  }
  where = nonempty_str(vxstn_map_get(opts, "in"))
              ? vxstn_map_get(opts, "in")
              : vxstn_map_get(vxstn_map_get(primary, "auth"), "in");
  if (nonempty_str(where)) {
    vxstn_map_set(auth, "in", vxstn_str(where->str));
  }
  kind = credential_kind(vxstn_map_get(primary, "kind"), opts, where);
  vxstn_map_set(auth, "kind", vxstn_str(kind));

  needs = vxstn_map_get(config, "needs");
  if (vxstn_is_list(needs) && 0 < needs->len) {
    for (i = 0; i < needs->len && i < 2; i++) {
      vxstn_val* c = vxstn_map();
      vxstn_val* ov = val_new(VXSTN_STR);
      vxstn_val* sv = val_new(VXSTN_STR);
      ov->str = vxstn_val_to_string(needs->items[i]);
      sv->str = vxstn_secretname_default_at(slug, i);
      vxstn_map_set(c, "option", ov);
      vxstn_map_set(c, "secretname", sv);
      vxstn_list_push(credential, c);
    }
  } else {
    static const char* const BASIC[] = {"apikey", "secret"};
    size_t n = 0 == strcmp(kind, "basic") ? 2 : 1;
    for (i = 0; i < n; i++) {
      vxstn_val* c = vxstn_map();
      vxstn_val* sv = val_new(VXSTN_STR);
      sv->str = vxstn_secretname_default_at(slug, i);
      vxstn_map_set(c, "option", vxstn_str(BASIC[i]));
      vxstn_map_set(c, "secretname", sv);
      vxstn_list_push(credential, c);
    }
  }
  vxstn_map_set(auth, "credential", credential);
  return auth;
}

vxstn_val* vxstn_normalize_descriptor(const vxstn_val* config,
                                      const vxstn_val* active_features,
                                      vxstn_val** warnings_out) {
  vxstn_val* warnings = vxstn_list();
  const vxstn_val* main_ = vxstn_getk(config, "main");
  const vxstn_val* options = vxstn_getk(config, "options");
  const vxstn_val* entdefs;
  const vxstn_val* fdefs;
  char* name;
  char* slug;
  char* version;
  char* target;
  char* envtoken;
  vxstn_val* descriptor;
  vxstn_val* server;
  vxstn_val* auth;
  vxstn_val* entities;
  vxstn_val* features;
  const char** keys;
  size_t nkeys, i;

  name = text_or_none(vxstn_getk(main_, "name"));

  slug = vxstn_val_to_string(vxstn_getk(main_, "slug"));
  if ('\0' == slug[0]) {
    vxstn_sb warn;
    free(slug);
    slug = legacy_slug(name);
    vxstn_sb_init(&warn);
    vxstn_sb_put(&warn, "descriptor: legacy config has no main.slug; derived \"");
    vxstn_sb_put(&warn, slug);
    vxstn_sb_put(&warn, "\" from the camel name - hyphens in the original name are lost");
    {
      vxstn_val* w = val_new(VXSTN_STR);
      w->str = warn.buf;
      vxstn_list_push(warnings, w);
    }
  }

  version = NULL == vxstn_getk(main_, "version") ? vxstn_sdup("0.0.0")
                                           : vxstn_val_to_string(vxstn_getk(main_, "version"));
  target = NULL == vxstn_getk(main_, "target") ? vxstn_sdup("unknown")
                                         : vxstn_val_to_string(vxstn_getk(main_, "target"));

  server = vxstn_list();
  {
    const vxstn_val* svr = vxstn_getk(options, "server");
    if (vxstn_is_map(vxstn_getk(svr, "variable"))) {
      svr = vxstn_getk(svr, "variable");
    }
    keys = vxstn_sortedkeys(svr, &nkeys);
    for (i = 0; i < nkeys; i++) {
      vxstn_val* entry = vxstn_map();
      char* value = vxstn_val_to_string(vxstn_map_get(svr, keys[i]));
      vxstn_map_set(entry, "name", vxstn_str(keys[i]));
      {
        vxstn_val* vv = val_new(VXSTN_STR);
        vv->str = value;
        vxstn_map_set(entry, "value", vv);
      }
      vxstn_list_push(server, entry);
    }
    free(keys);
  }

  auth = auth_of(config, options, slug);

  entities = vxstn_map();
  entdefs = vxstn_getk(config, "entity");
  keys = vxstn_sortedkeys(entdefs, &nkeys);
  for (i = 0; i < nkeys; i++) {
    const char* ename = keys[i];
    const vxstn_val* e = vxstn_getk(entdefs, ename);
    vxstn_val* fields = vxstn_map();
    vxstn_val* ops = vxstn_map();
    vxstn_val* ent = vxstn_map();
    const vxstn_val* flist = vxstn_getk(e, "fields");
    const vxstn_val* opdefs = vxstn_getk(e, "op");
    const char** opkeys;
    size_t nops, j;

    if (vxstn_is_list(flist)) {
      size_t fi;
      for (fi = 0; fi < flist->len; fi++) {
        const vxstn_val* f = flist->items[fi];
        const vxstn_val* fname = vxstn_getk(f, "name");
        if (NULL != fname) {
          vxstn_val* fd = vxstn_map();
          const vxstn_val* kind = vxstn_getk(f, "kind");
          const vxstn_val* req = vxstn_getk(f, "req");
          {
            vxstn_val* kv = val_new(VXSTN_STR);
            kv->str = nonempty_str(kind) ? vxstn_sdup(kind->str)
                                         : kind_of(vxstn_getk(f, "type"));
            vxstn_map_set(fd, "kind", kv);
          }
          if (NULL != req && VXSTN_BOOL == req->kind && req->b) {
            vxstn_map_set(fd, "req", vxstn_bool(true));
          }
          {
            char* fn = vxstn_val_to_string(fname);
            vxstn_map_set(fields, fn, fd);
            free(fn);
          }
        }
      }
    }

    opkeys = vxstn_sortedkeys(opdefs, &nops);
    for (j = 0; j < nops; j++) {
      const vxstn_val* op = vxstn_getk(opdefs, opkeys[j]);
      const vxstn_val* pdefs = vxstn_getk(op, "points");
      vxstn_val* points = vxstn_list();
      vxstn_val* opout = vxstn_map();
      if (vxstn_is_list(pdefs)) {
        size_t pi;
        for (pi = 0; pi < pdefs->len; pi++) {
          const vxstn_val* p = pdefs->items[pi];
          vxstn_val* point;
          vxstn_val* params;
          const vxstn_val* parts;
          const vxstn_val* sel;
          if (vxstn_is_nil(p)) {
            continue;
          }
          point = vxstn_map();
          params = vxstn_list();
          parts = vxstn_getk(p, "parts");
          if (vxstn_is_list(parts)) {
            size_t qi;
            for (qi = 0; qi < parts->len; qi++) {
              char* param = param_of(parts->items[qi]);
              if (NULL != param) {
                vxstn_val* pv = val_new(VXSTN_STR);
                pv->str = param;
                vxstn_list_push(params, pv);
              }
            }
          }
          {
            char* ms = text_or_none(vxstn_getk(p, "method"));
            vxstn_val* mv = val_new(VXSTN_STR);
            mv->str = ms;
            vxstn_map_set(point, "method", mv);
          }
          {
            vxstn_val* pv = val_new(VXSTN_STR);
            pv->str = text_or_none(vxstn_getk(p, "orig"));
            if ('\0' == pv->str[0]) {
              free(pv->str);
              pv->str = text_or_none(vxstn_getk(p, "path"));
            }
            vxstn_map_set(point, "path", pv);
          }
          vxstn_map_set(point, "params", params);
          sel = vxstn_map_get((vxstn_val*)p, "select");
          if (NULL != sel && VXSTN_UNDEF != sel->kind && VXSTN_NULL != sel->kind) {
            vxstn_map_set(point, "select", vxstn_clone(sel));
          }
          vxstn_list_push(points, point);
        }
      }
      vxstn_map_set(opout, "points", points);
      vxstn_map_set(ops, opkeys[j], opout);
    }
    free(opkeys);

    vxstn_map_set(ent, "fields", fields);
    vxstn_map_set(ent, "ops", ops);
    vxstn_map_set(entities, ename, ent);
  }
  free(keys);

  features = vxstn_list();
  fdefs = vxstn_getk(config, "feature");
  keys = vxstn_sortedkeys(fdefs, &nkeys);
  for (i = 0; i < nkeys; i++) {
    vxstn_val* entry = vxstn_map();
    const vxstn_val* fopts = vxstn_getk(active_features, keys[i]);
    const vxstn_val* activev = vxstn_getk(fopts, "active");
    const vxstn_val* fdef = vxstn_getk(fdefs, keys[i]);
    const vxstn_val* declared = vxstn_getk(fdef, "options");
    const vxstn_val* optspec = vxstn_getk(fdef, "optspec");
    const vxstn_val* strict = vxstn_getk(fdef, "strict");
    const vxstn_val* transport = vxstn_getk(fdef, "transport");
    bool active = NULL != activev && VXSTN_BOOL == activev->kind && activev->b;
    vxstn_map_set(entry, "name", vxstn_str(keys[i]));
    vxstn_map_set(entry, "active", vxstn_bool(active));

    /* design 7.4: the row carries the feature's declared schema
       (`options`, `optspec`, `strict`) and its `transport` role, which
       is carried rather than inferred. */
    if (vxstn_is_map(declared)) {
      vxstn_map_set(entry, "options", vxstn_clone(declared));
    }
    if (vxstn_is_map(optspec)) {
      vxstn_map_set(entry, "optspec", vxstn_clone(optspec));
    }
    if (NULL != strict && VXSTN_BOOL == strict->kind) {
      vxstn_map_set(entry, "strict", vxstn_bool(strict->b));
    }
    if (NULL != transport) {
      char* role = vxstn_val_to_string(transport);
      if ('\0' != role[0]) {
        vxstn_map_set(entry, "transport", vxstn_str(role));
      }
      free(role);
    }
    vxstn_list_push(features, entry);
  }
  free(keys);

  envtoken = vxstn_envtoken(slug);

  descriptor = vxstn_map();
  vxstn_map_set(descriptor, "station", vxstn_int(1));
  {
    vxstn_val* nv = val_new(VXSTN_STR);
    nv->str = name;
    vxstn_map_set(descriptor, "name", nv);
  }
  {
    vxstn_val* sv = val_new(VXSTN_STR);
    sv->str = vxstn_sdup(slug);
    vxstn_map_set(descriptor, "slug", sv);
  }
  {
    vxstn_val* ev = val_new(VXSTN_STR);
    ev->str = envtoken;
    vxstn_map_set(descriptor, "envtoken", ev);
  }
  {
    vxstn_val* vv = val_new(VXSTN_STR);
    vv->str = version;
    vxstn_map_set(descriptor, "version", vv);
  }
  {
    vxstn_val* tv = val_new(VXSTN_STR);
    tv->str = target;
    vxstn_map_set(descriptor, "target", tv);
  }
  {
    vxstn_val* bv = val_new(VXSTN_STR);
    bv->str = text_or_none(vxstn_getk(options, "base"));
    vxstn_map_set(descriptor, "base", bv);
  }
  vxstn_map_set(descriptor, "server", server);
  vxstn_map_set(descriptor, "auth", auth);
  vxstn_map_set(descriptor, "entities", entities);
  vxstn_map_set(descriptor, "features", features);

  free(slug);

  if (NULL != warnings_out) {
    *warnings_out = warnings;
  } else {
    vxstn_val_free(warnings);
  }
  return descriptor;
}

/* =========================================================================
 * Profiles
 * =========================================================================*/

char* vxstn_select_profile(const char* opt_profile) {
  const char* env;
  if (NULL != opt_profile && '\0' != opt_profile[0]) {
    return vxstn_sdup(opt_profile);
  }
  env = getenv("VOXGIG_STATION_PROFILE");
  if (NULL != env && '\0' != env[0]) {
    return vxstn_sdup(env);
  }
  return vxstn_sdup("default");
}

/* The api half of a ref is the substring before the first `$`, and an
   untagged ref IS an api slug (design 3.4). LEXICAL, and that is the
   point: under the old free-form identity which api an instance used was
   itself a merged value, so a port that got the phasing wrong silently
   picked another api's defaults. Caller frees. */
char* vxstn_refapi(const char* ref) {
  const char* at;
  size_t n;
  char* out;
  if (NULL == ref) {
    ref = "";
  }
  at = strchr(ref, '$');
  n = (NULL == at) ? strlen(ref) : (size_t)(at - ref);
  out = (char*)malloc(n + 1);
  memcpy(out, ref, n);
  out[n] = '\0';
  return out;
}

/* The block keys that hold a map. Each REPLACES whole between levels: an
   overlay's `policy` takes the base's place entirely rather than merging
   `hosts` into it; an allowlist that widens because two precedence
   levels merged is the failure this rule prevents. NULL-terminated. */
static const char* const BLOCK_REPLACES[] = {"options", "policy", "agent", "feature", NULL};

/* What voxgig/plugin's ladder is told of a block: every key above with
   `{"$MERGE": "replace"}`. Owned. */
vxstn_val* vxstn_block_shape(void) {
  vxstn_val* out = vxstn_map();
  size_t i;
  for (i = 0; NULL != BLOCK_REPLACES[i]; i++) {
    vxstn_val* rule = vxstn_map();
    vxstn_map_set(rule, "$MERGE", vxstn_str("replace"));
    vxstn_map_set(out, BLOCK_REPLACES[i], rule);
  }
  return out;
}

static Value* shapesent(void) {
  Value* out = vmap();
  size_t i;
  for (i = 0; NULL != BLOCK_REPLACES[i]; i++) {
    Value* rule = vmap();
    vset(rule, "$MERGE", vstr("replace"));
    vset(out, BLOCK_REPLACES[i], rule);
  }
  return out;
}

/* The two documents plugin's ladder reads: `api` reports the api level
   and so holds no instance block, `sdk` holds all four levels.

   A LEAF NEVER ENTERS PLUGIN'S VALUE MODEL, which keeps a number as a
   double alone and would hand a large integer back changed. Plugin
   merges maps and replaces everything else whole, so each value that is
   not a map goes as its index in `leaves` and comes back as itself. */
typedef struct {
  Value* api;
  Value* sdk;
  const vxstn_val** leaves;
  size_t n;
  size_t cap;
} ladder;

#define LADDER_OVERLAY "overlay"

static Value* sent(ladder* lad, const vxstn_val* v) {
  size_t i;
  if (vxstn_is_map(v)) {
    Value* out = vmap();
    for (i = 0; i < v->mlen; i++) {
      vset(out, v->keys[i], sent(lad, v->vals[i]));
    }
    return out;
  }
  if (lad->n == lad->cap) {
    lad->cap = 0 == lad->cap ? 32 : lad->cap * 2;
    lad->leaves = (const vxstn_val**)realloc((void*)lad->leaves,
                                             lad->cap * sizeof(vxstn_val*));
  }
  lad->leaves[lad->n] = v;
  return vnum((double)lad->n++);
}

static vxstn_val* taken(const ladder* lad, const Value* v) {
  const VEntry* entry;
  vxstn_val* out;
  if (!vismap(v)) {
    return vxstn_clone(lad->leaves[(size_t)vasnum(v)]);
  }
  out = vxstn_map();
  for (entry = v->first; NULL != entry; entry = entry->next) {
    vxstn_map_set(out, entry->key, taken(lad, entry->val));
  }
  return out;
}

/* Each block of `src`, as the options of the entry its key names. A
   block that is not a map contributes nothing. */
static Value* blocks(ladder* lad, const vxstn_val* src) {
  Value* out = vmap();
  size_t i;
  if (!vxstn_is_map(src)) {
    return out;
  }
  for (i = 0; i < src->mlen; i++) {
    if (vxstn_is_map(src->vals[i])) {
      Value* entry = vmap();
      vset(entry, "options", sent(lad, src->vals[i]));
      vset(out, src->keys[i], entry);
    }
  }
  return out;
}

static Value* ladderinput(Value* base_api, Value* base_sdk, Value* over_api,
                          Value* over_sdk) {
  Value* input = vmap();
  Value* doc = vmap();
  Value* profile = vmap();
  Value* overlay = vmap();
  vset(overlay, "default", over_api);
  vset(overlay, "instance", over_sdk);
  vset(profile, LADDER_OVERLAY, overlay);
  vset(doc, "default", base_api);
  vset(doc, "instance", base_sdk);
  vset(doc, "profile", profile);
  vset(input, "shape", shapesent());
  vset(input, "doc", doc);
  vset(input, "profile", vstr(LADDER_OVERLAY));
  return input;
}

static void ladder_init(ladder* lad, const vxstn_val* base_api,
                        const vxstn_val* base_sdk, const vxstn_val* over_api,
                        const vxstn_val* over_sdk) {
  Value* base;
  Value* over;
  lad->leaves = NULL;
  lad->n = 0;
  lad->cap = 0;
  base = blocks(lad, base_api);
  over = blocks(lad, over_api);
  lad->api = ladderinput(base, vmap(), over, vmap());
  lad->sdk = ladderinput(base, blocks(lad, base_sdk), over, blocks(lad, over_sdk));
}

/* Plugin raises with a longjmp, so the frame holds nothing of station's:
   NULL is a raise, and plugin_caught() says which. */
static Value* tryoptions(Value* input) {
  CatchFrame frame;
  if (0 == PLUGIN_TRY(&frame)) {
    Value* block = resolveoptions(input);
    PLUGIN_END(&frame);
    return block;
  }
  return NULL;
}

/* The block `ref` resolves to in `input`. Owned, or NULL + *err with
   plugin's own message. */
static vxstn_val* ladder_block(const ladder* lad, Value* input, const char* ref,
                               vxstn_error** err) {
  Value* block;
  vset(input, "ref", vstr(ref));
  block = tryoptions(input);
  if (NULL == block) {
    vxstn_seterr(err, "station_instance_api", plugin_caught()->message);
    return NULL;
  }
  return taken(lad, block);
}

/* Defaults are applied ONCE, to the fully merged instance (3.3, 4.2).
   Had the overlay block carried a synthesized `active` into the merge, a
   one-key environment override would silently re-enable an integration
   the base declared inactive.

   THE SAME TABLE vxstn_validate_config applies BEFORE the shape run
   (voxgig_station_shape.c): one table, two callers, two moments. The
   timing is the rule, so reading the table from both places is what
   keeps the two from drifting apart. */
static void apply_block_defaults(vxstn_val* merged) {
  vxstn_val* defaults = vxstn_block_defaults();
  size_t i;
  for (i = 0; i < defaults->mlen; i++) {
    if (NULL == vxstn_map_get(merged, defaults->keys[i])) {
      vxstn_map_set(merged, defaults->keys[i], vxstn_clone(defaults->vals[i]));
    }
  }
  vxstn_val_free(defaults);
}

/* Collect the sorted union of two maps' keys. Caller frees the array and
   each entry. */
static char** merged_keys(const vxstn_val* a, const vxstn_val* b,
                          size_t* count_out) {
  char** keys = NULL;
  size_t n = 0, i, j;
  const vxstn_val* srcs[2];
  srcs[0] = a;
  srcs[1] = b;
  for (j = 0; j < 2; j++) {
    const vxstn_val* m = srcs[j];
    if (!vxstn_is_map(m)) {
      continue;
    }
    for (i = 0; i < m->mlen; i++) {
      size_t k;
      int seen = 0;
      for (k = 0; k < n; k++) {
        if (0 == strcmp(keys[k], m->keys[i])) {
          seen = 1;
          break;
        }
      }
      if (!seen) {
        keys = (char**)realloc(keys, (n + 1) * sizeof(char*));
        keys[n] = vxstn_sdup(m->keys[i]);
        n++;
      }
    }
  }
  /* Insertion sort: the counts here are instance counts, not data. */
  for (i = 1; i < n; i++) {
    char* cur = keys[i];
    size_t k = i;
    while (0 < k && 0 < strcmp(keys[k - 1], cur)) {
      keys[k] = keys[k - 1];
      k--;
    }
    keys[k] = cur;
  }
  *count_out = n;
  return keys;
}

static void free_keys(char** keys, size_t n) {
  size_t i;
  for (i = 0; i < n; i++) {
    free(keys[i]);
  }
  free(keys);
}

typedef struct {
  char* name;
  const char* ref;
  size_t index;
  bool derived;
} seen_secret;

static void put_credential(vxstn_sb* sb, const seen_secret* at) {
  vxstn_sb_putc(sb, '"');
  vxstn_sb_put(sb, at->ref);
  vxstn_sb_put(sb, 0 == at->index ? "\"" : "\" (second credential)");
}

static void collision(const char* profile_name, const seen_secret* prior,
                      const seen_secret* at, vxstn_error** err) {
  vxstn_sb msg;
  vxstn_sb_init(&msg);
  vxstn_sb_put(&msg, "profile \"");
  vxstn_sb_put(&msg, profile_name);
  if (0 == strcmp(prior->ref, at->ref)) {
    vxstn_sb_put(&msg, "\": instance \"");
    vxstn_sb_put(&msg, at->ref);
    vxstn_sb_put(&msg, "\" resolves both its credentials to secret name \"");
    vxstn_sb_put(&msg, at->name);
    vxstn_sb_put(&msg, "\", so they would be one value; name the second explicitly "
                       "too, as a list (§5.1)");
  } else {
    vxstn_sb_put(&msg, "\": instances ");
    put_credential(&msg, prior);
    vxstn_sb_put(&msg, " and ");
    put_credential(&msg, at);
    vxstn_sb_put(&msg, " both resolve to secret name \"");
    vxstn_sb_put(&msg, at->name);
    vxstn_sb_put(&msg, "\", so they would share one credential; name it explicitly "
                       "on each, or at the api level to share it deliberately (§5.1)");
  }
  vxstn_seterr(err, "station_secret_collision", msg.buf);
  free(msg.buf);
}

/* A configured secret name sekreto would reject is caught at profile
   load, not first request (14 station_secret_name) - and then the DERIVED
   names are checked for uniqueness, because envtoken is LOSSY: it
   collapses any run of non-alphanumerics to `_`, so `stripe$test` and an
   untagged instance of a `stripe-test` api both derive
   `stripe_test.apikey` and would silently share one credential.

   Two instances that EXPLICITLY name one secret are not a collision -
   that is the shared-key case the api-level `secret` exists for. */
static int checksecrets(const vxstn_val* sdk, const char* profile_name,
                        vxstn_error** err) {
  size_t i, index, k, nseen = 0;
  seen_secret* seen;
  int ok = 1;

  for (i = 0; i < sdk->mlen; i++) {
    const vxstn_val* secret = vxstn_getk(sdk->vals[i], "secret");
    if (NULL != secret) {
      vxstn_sb where;
      bool fine;
      vxstn_sb_init(&where);
      vxstn_sb_put(&where, "profile \"");
      vxstn_sb_put(&where, profile_name);
      vxstn_sb_put(&where, "\" sdk \"");
      vxstn_sb_put(&where, sdk->keys[i]);
      vxstn_sb_put(&where, "\": ");
      fine = check_secret(secret, where.buf, err);
      free(where.buf);
      if (!fine) {
        return 0;
      }
    }
  }

  /* Every first name before any second, so a collision of first names
     reads the same whatever the second names hold. */
  seen = (seen_secret*)calloc(SECRET_POSITIONS * (sdk->mlen ? sdk->mlen : 1),
                              sizeof(seen_secret));
  for (index = 0; ok && index < SECRET_POSITIONS; index++) {
    for (i = 0; ok && i < sdk->mlen; i++) {
      const char* written = written_secret(vxstn_getk(sdk->vals[i], "secret"), index);
      seen_secret at;
      const seen_secret* prior = NULL;
      at.name = NULL != written ? vxstn_sdup(written)
                                : vxstn_secretname_default_at(sdk->keys[i], index);
      at.ref = sdk->keys[i];
      at.index = index;
      at.derived = NULL == written;
      for (k = 0; NULL == prior && k < nseen; k++) {
        if (0 == strcmp(seen[k].name, at.name)) {
          prior = &seen[k];
        }
      }
      if (NULL == prior) {
        seen[nseen++] = at;
        continue;
      }
      if (at.derived || prior->derived) {
        collision(profile_name, prior, &at, err);
        ok = 0;
      }
      free(at.name);
    }
  }

  for (k = 0; k < nseen; k++) {
    free(seen[k].name);
  }
  free(seen);
  return ok;
}

/* sekreto's memory store takes text. A null is no value, and stays one. */
static void textvalues(vxstn_val* provider) {
  vxstn_val* held = vxstn_map_get(provider, "values");
  size_t i;
  for (i = 0; vxstn_is_map(held) && i < held->mlen; i++) {
    if (VXSTN_NULL != held->vals[i]->kind) {
      char* text = vxstn_val_to_string(held->vals[i]);
      vxstn_val_free(held->vals[i]);
      held->vals[i] = vxstn_str(text);
      free(text);
    }
  }
}

/* Merge the base profile ('default') with the selected overlay.

   Design 3.3's total order for the two block levels, lowest first:

     base.api[<api>] + base.sdk[<ref>] + overlay.api[<api>] + overlay.sdk[<ref>]

   PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE FLAT
   LEFT-TO-RIGHT MERGE, which is voxgig/plugin's ladder: its `default`
   and `instance` levels, then the same two of the one profile it is
   given. It must not be reorganized into "collapse each namespace, then
   put instance over api" - that lets every instance value beat every
   api value, so a production `api.stripe.policy` would fail to override
   a default profile's `sdk.stripe$test.policy`, silently keeping the
   wider allowlist in production. */
vxstn_val* vxstn_resolve_profile(const vxstn_val* config,
                                 const char* profile_name,
                                 vxstn_error** err) {
  const vxstn_val* profiles = vxstn_getk(config, "profiles");
  const vxstn_val* base;
  const vxstn_val* overlay = NULL;
  const vxstn_val* providers;
  const vxstn_val *base_api, *over_api, *base_sdk, *over_sdk;
  vxstn_val* api;
  vxstn_val* sdk;
  vxstn_val* out;
  char** keys;
  char* faults;
  size_t nkeys, i;
  ladder lad;
  bool ok = true;

  if (NULL != err) {
    *err = NULL;
  }
  if (NULL == profile_name) {
    profile_name = "default";
  }

  /* Plugin raises its own error on a key outside the ref grammar, and a
     profile resolved without validation must still refuse it as
     station. */
  faults = vxstn_key_faults(config);
  if (NULL != faults) {
    vxstn_seterr(err, "station_instance_api", faults);
    free(faults);
    return NULL;
  }

  base = vxstn_getk(profiles, "default");
  if (0 != strcmp("default", profile_name)) {
    overlay = vxstn_getk(profiles, profile_name);
  }

  /* secrets.providers replaces WHOLESALE, never merges by position
   * (design 3.5, 5.2): chain order decides which store wins, so a
   * positional merge would be actively dangerous. */
  providers = vxstn_getk(vxstn_getk(overlay, "secrets"), "providers");
  if (NULL == providers) {
    providers = vxstn_getk(vxstn_getk(base, "secrets"), "providers");
  }

  base_api = vxstn_getk(base, "api");
  over_api = vxstn_getk(overlay, "api");
  base_sdk = vxstn_getk(base, "sdk");
  over_sdk = vxstn_getk(overlay, "sdk");

  ladder_init(&lad, base_api, base_sdk, over_api, over_sdk);

  /* The api-level defaults in effect for this profile. A REPORT, not an
     input to the instance merge below. */
  api = vxstn_map();
  keys = merged_keys(base_api, over_api, &nkeys);
  for (i = 0; ok && i < nkeys; i++) {
    vxstn_val* merged = ladder_block(&lad, lad.api, keys[i], err);
    ok = NULL != merged;
    if (ok) {
      vxstn_map_set(api, keys[i], merged);
    }
  }
  free_keys(keys, nkeys);

  /* An api block declares no instance of its own (3.1), so the ref set
     comes from the two `sdk` maps alone. */
  sdk = vxstn_map();
  keys = merged_keys(base_sdk, over_sdk, &nkeys);
  for (i = 0; ok && i < nkeys; i++) {
    vxstn_val* merged = ladder_block(&lad, lad.sdk, keys[i], err);
    ok = NULL != merged;
    if (ok) {
      apply_block_defaults(merged);
      vxstn_map_set(sdk, keys[i], merged);
    }
  }
  free_keys(keys, nkeys);
  free((void*)lad.leaves);

  if (!ok || !checksecrets(sdk, profile_name, err)) {
    vxstn_val_free(api);
    vxstn_val_free(sdk);
    return NULL;
  }

  out = vxstn_map();
  vxstn_map_set(out, "name", vxstn_str(profile_name));
  if (NULL != providers) {
    vxstn_val* chain = vxstn_clone(providers);
    for (i = 0; vxstn_is_list(chain) && i < chain->len; i++) {
      textvalues(chain->items[i]);
    }
    vxstn_map_set(out, "providers", chain);
  } else {
    vxstn_val* defaults = vxstn_list();
    vxstn_val* env_provider = vxstn_map();
    vxstn_map_set(env_provider, "kind", vxstn_str("env"));
    vxstn_list_push(defaults, env_provider);
    vxstn_map_set(out, "providers", defaults);
  }
  vxstn_map_set(out, "api", api);
  vxstn_map_set(out, "sdk", sdk);
  return out;
}

/* =========================================================================
 * URL parsing ( host-with-port, hostname, path ) - mirrors ts URL
 * semantics: host keeps a non-default port, hostname strips it, an
 * empty path reads as '/'.
 * =========================================================================*/

static void parse_url(const char* fullurl, char** host_out, char** hostname_out,
                      char** path_out) {
  const char* p = NULL == fullurl ? "" : fullurl;
  const char* scheme_end = strstr(p, "://");
  const char* authority;
  const char* auth_end;
  const char* at;
  const char* colon;
  const char* path;
  size_t alen;
  char scheme[16] = {0};
  char* hostname;
  char* host;
  char* pathstr;

  if (NULL == scheme_end) {
    *host_out = vxstn_sdup("");
    *hostname_out = vxstn_sdup("");
    *path_out = vxstn_sdup(p);
    return;
  }

  {
    size_t sn = (size_t)(scheme_end - p);
    size_t i;
    if (sn >= sizeof(scheme)) {
      sn = sizeof(scheme) - 1;
    }
    for (i = 0; i < sn; i++) {
      char c = p[i];
      scheme[i] = ('A' <= c && c <= 'Z') ? (char)(c - 'A' + 'a') : c;
    }
  }

  authority = scheme_end + 3;
  auth_end = authority;
  while (*auth_end && '/' != *auth_end && '?' != *auth_end && '#' != *auth_end) {
    auth_end++;
  }
  /* The host follows the LAST '@', so a raw '@' in a password stays out. */
  for (at = auth_end; authority < at; at--) {
    if ('@' == at[-1]) {
      authority = at;
      break;
    }
  }
  alen = (size_t)(auth_end - authority);

  /* The last ':' with only digits after it, or none, is a port separator;
   * a ']' first means an ipv6 literal with no port. */
  colon = NULL;
  {
    size_t i;
    for (i = alen; 0 < i; i--) {
      char c = authority[i - 1];
      if (':' == c) {
        bool digits = true;
        size_t j;
        for (j = i; j < alen; j++) {
          if (authority[j] < '0' || '9' < authority[j]) {
            digits = false;
            break;
          }
        }
        if (digits) {
          colon = authority + i - 1;
        }
        break;
      }
      if (']' == c) {
        break;
      }
    }
  }

  /* As in URL.host: an ASCII host lower-cased, the port read as a number,
   * and an empty or default port dropped. */
  {
    size_t hn = NULL == colon ? alen : (size_t)(colon - authority);
    const char* port = NULL == colon ? "" : colon + 1;
    size_t plen = NULL == colon ? 0 : alen - hn - 1;
    const char* dflt = 0 == strcmp(scheme, "http")
                           ? "80"
                           : (0 == strcmp(scheme, "https") ? "443" : "");
    size_t i;
    while (1 < plen && '0' == *port) {
      port++;
      plen--;
    }
    hostname = (char*)malloc(hn + 1);
    for (i = 0; i < hn; i++) {
      char c = authority[i];
      hostname[i] = ('A' <= c && c <= 'Z') ? (char)(c - 'A' + 'a') : c;
    }
    hostname[hn] = '\0';
    if (0 == plen || (strlen(dflt) == plen && 0 == strncmp(port, dflt, plen))) {
      host = vxstn_sdup(hostname);
    } else {
      host = (char*)malloc(hn + plen + 2);
      memcpy(host, hostname, hn);
      host[hn] = ':';
      memcpy(host + hn + 1, port, plen);
      host[hn + plen + 1] = '\0';
    }
  }

  path = auth_end;
  {
    const char* path_end = path;
    while (*path_end && '?' != *path_end && '#' != *path_end) {
      path_end++;
    }
    if (path_end == path) {
      pathstr = vxstn_sdup("/");
    } else {
      size_t pn = (size_t)(path_end - path);
      pathstr = (char*)malloc(pn + 1);
      memcpy(pathstr, path, pn);
      pathstr[pn] = '\0';
    }
  }

  *host_out = host;
  *hostname_out = hostname;
  *path_out = pathstr;
}

/* =========================================================================
 * Events: a bounded ring buffer plus a live tap (design station.md 6).
 * Events never fail an operation; overflow drops oldest and the drop
 * count is visible in status().
 * =========================================================================*/

typedef struct {
  vxstn_tap_fn fn;
  void* ud;
  int id;
} vxstn_tap_entry;

typedef struct {
  vxstn_val** ring;
  size_t len;
  size_t cap;
  size_t max;
  int64_t drops;
  vxstn_tap_entry* taps;
  size_t ntaps;
  size_t captaps;
  int tapseq;
} vxstn_events_buf;

static void events_init(vxstn_events_buf* eb, size_t max) {
  memset(eb, 0, sizeof(*eb));
  eb->max = 0 == max ? 1000 : max;
}

static void events_emit(vxstn_events_buf* eb, vxstn_val* ev) {
  size_t i;
  if (eb->len + 1 > eb->cap) {
    eb->cap = 0 == eb->cap ? 16 : eb->cap * 2;
    eb->ring = (vxstn_val**)realloc(eb->ring, eb->cap * sizeof(vxstn_val*));
  }
  eb->ring[eb->len++] = ev;
  if (eb->len > eb->max) {
    vxstn_val_free(eb->ring[0]);
    memmove(eb->ring, eb->ring + 1, (eb->len - 1) * sizeof(vxstn_val*));
    eb->len--;
    eb->drops++;
  }
  /* Serialized; a tap must not longjmp (C has no catch to keep a
   * misbehaving tap from failing the operation). */
  for (i = 0; i < eb->ntaps; i++) {
    eb->taps[i].fn(eb->taps[i].ud, ev);
  }
}

static void events_destroy(vxstn_events_buf* eb) {
  size_t i;
  for (i = 0; i < eb->len; i++) {
    vxstn_val_free(eb->ring[i]);
  }
  free(eb->ring);
  free(eb->taps);
}

/* =========================================================================
 * Secrets: the broker holds resolved values privately - they never
 * enter options, events, or captures; the SDK sees only the
 * placeholder. What it holds comes from the store in
 * voxgig_station_secrets.c: sekreto's chain, or its env stores alone in
 * a VXSTN_ENV_ONLY build.
 * =========================================================================*/

typedef struct {
  char* slug;
  char* value;
} vxstn_kv;

/* An instance's hoisted credentials, by position (design 3.6). */
typedef struct {
  char* slug;
  char* value[2];
} vxstn_override;

typedef struct {
  vxstn_override* overrides;
  size_t noverrides;
  vxstn_kv* cache;
  size_t ncache;
  char** held; /* every value ever held, for the exact-value scrub */
  size_t nheld;
  vxstn_store* store;
} vxstn_broker;

static const char* kv_get(vxstn_kv* kvs, size_t n, const char* slug) {
  size_t i;
  for (i = 0; i < n; i++) {
    if (0 == strcmp(kvs[i].slug, slug)) {
      return kvs[i].value;
    }
  }
  return NULL;
}

static void kv_set(vxstn_kv** kvs, size_t* n, const char* slug, const char* value) {
  size_t i;
  for (i = 0; i < *n; i++) {
    if (0 == strcmp((*kvs)[i].slug, slug)) {
      free((*kvs)[i].value);
      (*kvs)[i].value = vxstn_sdup(value);
      return;
    }
  }
  *kvs = (vxstn_kv*)realloc(*kvs, (*n + 1) * sizeof(vxstn_kv));
  (*kvs)[*n].slug = vxstn_sdup(slug);
  (*kvs)[*n].value = vxstn_sdup(value);
  (*n)++;
}

/* A value the scrub keeps out of events and errors, never placed. */
static void broker_hold(vxstn_broker* b, const char* value) {
  size_t i;
  if (NULL == value || '\0' == value[0]) {
    return;
  }
  for (i = 0; i < b->nheld; i++) {
    if (0 == strcmp(b->held[i], value)) {
      return;
    }
  }
  b->held = (char**)realloc(b->held, (b->nheld + 1) * sizeof(char*));
  b->held[b->nheld++] = vxstn_sdup(value);
}

static vxstn_override* override_of(vxstn_broker* b, const char* slug) {
  size_t i;
  for (i = 0; i < b->noverrides; i++) {
    if (0 == strcmp(b->overrides[i].slug, slug)) {
      return &b->overrides[i];
    }
  }
  return NULL;
}

static void broker_hoist(vxstn_broker* b, const char* slug, const char* value, size_t index) {
  vxstn_override* held = override_of(b, slug);
  if (1 < index) {
    return;
  }
  if (NULL == held) {
    b->overrides = (vxstn_override*)realloc(b->overrides,
                                            (b->noverrides + 1) * sizeof(vxstn_override));
    held = &b->overrides[b->noverrides++];
    memset(held, 0, sizeof(*held));
    held->slug = vxstn_sdup(slug);
  }
  free(held->value[index]);
  held->value[index] = vxstn_sdup(value);
  broker_hold(b, value);
}

static bool broker_hoisted(vxstn_broker* b, const char* slug, size_t index) {
  vxstn_override* held = override_of(b, slug);
  return NULL != held && index < 2 && NULL != held->value[index];
}

/* Resolve the value for a plugin's secret name, keeping sekreto's
 * miss-vs-error distinction (design 5.2): a miss is
 * station_secret_no_value, a store that could not answer is the
 * station_secret_error the store raised. */
static const char* broker_value(vxstn_broker* b, const char* slug,
                                const char* name, size_t index, vxstn_error** err) {
  const char* override_;
  const char* cached;
  const char* found;

  if (NULL != err) {
    *err = NULL;
  }

  /* design 5.3's two keyings, and they are different on purpose. A
     HOISTED override belongs to the one client it was resident in, so
     it is keyed by INSTANCE. A RESOLVED VALUE belongs to the name it
     was resolved for, so the cache is keyed by SECRET NAME: several
     instances sharing one api-level `secret` then cost one lookup, and
     at 26 instances over 20 apis keying the cache by instance would
     turn one store round-trip into 26. */
  override_ = broker_hoisted(b, slug, index) ? override_of(b, slug)->value[index] : NULL;
  if (NULL != override_) {
    return override_;
  }
  cached = kv_get(b->cache, b->ncache, name);
  if (NULL != cached) {
    return cached;
  }

  if (!vxstn_store_get(b->store, name, &found, err)) {
    return NULL;
  }
  if (NULL == found) {
    vxstn_sb msg;
    vxstn_sb_init(&msg);
    vxstn_sb_put(&msg, "no store had \"");
    vxstn_sb_put(&msg, name);
    vxstn_sb_put(&msg, "\" for plugin \"");
    vxstn_sb_put(&msg, slug);
    vxstn_sb_putc(&msg, '"');
    vxstn_seterr(err, "station_secret_no_value", msg.buf);
    free(msg.buf);
    return NULL;
  }

  kv_set(&b->cache, &b->ncache, name, found);
  broker_hold(b, found);
  return kv_get(b->cache, b->ncache, name);
}

/* The furthest end of any form matching at text[at], or `at` for none. */
static size_t scrub_reach(const char* text, size_t at, char** forms, size_t nforms) {
  size_t end = at;
  size_t k;
  for (k = 0; k < nforms; k++) {
    size_t len = strlen(forms[k]);
    if (at + len > end && 0 == strncmp(text + at, forms[k], len)) {
      end = at + len;
    }
  }
  return end;
}

/* Exact-value scrub, deliberately WITHOUT sekreto's four-character
 * readability floor (design 7 as revised): on boundaries where the
 * promise is absolute, every held value is scrubbed whatever its
 * length, as is the form a query placement sends. Every form is matched
 * against the original text and the union of the matches redacted, so no
 * replacement can hide another form. Owned result. */
static char* broker_scrub(vxstn_broker* b, const char* text) {
  char** forms = (char**)malloc((2 * b->nheld + 1) * sizeof(char*));
  size_t nforms = 0;
  size_t size = strlen(text);
  size_t i;
  vxstn_sb sb;

  for (i = 0; i < b->nheld; i++) {
    if ('\0' != b->held[i][0]) {
      forms[nforms++] = vxstn_sdup(b->held[i]);
      forms[nforms++] = vxstn_encode_query_value(b->held[i]);
    }
  }

  vxstn_sb_init(&sb);
  for (i = 0; i < size;) {
    size_t stop = scrub_reach(text, i, forms, nforms);
    size_t j;
    if (stop == i) {
      vxstn_sb_putc(&sb, text[i]);
      i++;
      continue;
    }
    for (j = i + 1; j < stop; j++) {
      size_t end = scrub_reach(text, j, forms, nforms);
      if (end > stop) {
        stop = end;
      }
    }
    vxstn_sb_put(&sb, "[redacted]");
    i = stop;
  }

  for (i = 0; i < nforms; i++) {
    free(forms[i]);
  }
  free(forms);
  return sb.buf;
}

static void broker_refresh(vxstn_broker* b) {
  size_t i;
  for (i = 0; i < b->ncache; i++) {
    free(b->cache[i].slug);
    free(b->cache[i].value);
  }
  free(b->cache);
  b->cache = NULL;
  b->ncache = 0;
  vxstn_store_refresh(b->store);
}

static void broker_destroy(vxstn_broker* b) {
  size_t i;
  broker_refresh(b);
  for (i = 0; i < b->noverrides; i++) {
    free(b->overrides[i].slug);
    free(b->overrides[i].value[0]);
    free(b->overrides[i].value[1]);
  }
  free(b->overrides);
  for (i = 0; i < b->nheld; i++) {
    free(b->held[i]);
  }
  free(b->held);
  vxstn_store_free(b->store);
}

/* =========================================================================
 * The Station
 * =========================================================================*/

/* THE REGISTRY IS KEYED BY INSTANCE NAME, not api slug (design 6.1,
   7.5). Two clients of one api is the NORMAL case now - `stripe` and
   `stripe$test` - while two bindings of ONE instance is still
   station_bound_twice. Everything downstream keys on the instance: the
   placeholder (two live instances of one api must have distinct
   placeholders or the injection seam cannot tell which credential a
   header wants), the transport wrap, and every event. `api` is what
   groups an instance with its siblings, and both ride every event. */
typedef struct {
  char* name; /* the instance ref: "stripe" or "stripe$test" */
  char* api;  /* the api slug - the descriptor's own, shared by siblings */
  vxstn_val* descriptor;
  char* rung; /* "R1" | "R2" | "none" */
  void* client;
  vxstn_val* warnings; /* list of strings */
  /* Per credential, the first's fopt > profile block > default; none at
     "none". */
  char* secretname[2];
  vxstn_val* place; /* where the transport fills the placeholder, or NULL */
} vxstn_plugin_entry;

/* The `vxstn_sdk` cache: one client per instance name. `create` is
   deliberately NOT cached and does not appear here. */
typedef struct {
  char* name;
  void* client;
} vxstn_client_entry;

/* An auto-assigned tag to the DECLARED instance it stands for (design
   5.3). Kept beside the registry rather than inside it, because the
   mapping exists BEFORE construction and vxstn_block_for needs it
   during registration. */
typedef struct {
  char* tag;
  char* declared;
} vxstn_alias_entry;

/* design 7.4: the per-API descriptor cache. THE DESCRIPTOR IS SHARED
   because it describes the API rather than any use of it - at 26
   instances over 20 apis that is 20 normalizations, not 26. */
typedef struct {
  char* api;
  vxstn_val* descriptor;
  vxstn_val* warnings;
} vxstn_desc_entry;

struct vxstn_station {
  vxstn_val* profile; /* { name, providers, api, sdk } */
  /* The RAW config, kept for design 8.7's provenance: the resolved
     profile has already collapsed the levels provenance has to name.
     resolveProfile reads this, never the normalized form. */
  vxstn_val* raw;
  vxstn_broker broker;
  vxstn_events_buf events;
  vxstn_plugin_entry* plugins;
  size_t nplugins;
  vxstn_client_entry* clients;
  size_t nclients;
  vxstn_alias_entry* aliases;
  size_t naliases;
  vxstn_desc_entry* descriptors;
  size_t ndescriptors;
  bool repo_scoped;
  bool require_proxy;
  bool closed;
  int64_t corr_seq;
  /* Operations PrePoint opened and no terminal stage has closed yet. */
  int64_t* open_ops;
  size_t nopen;
  size_t capopen;
  unsigned long long serial;
};

static vxstn_station* AMBIENT = NULL;
static char* AMBIENT_OPTS = NULL;

/* The live stations, so a construction token names its station for as
   long as the station lives, after registration consumed its record. */
static vxstn_station** LIVE = NULL;
static size_t NLIVE = 0;
static unsigned long long LIVE_SEQ = 0;

static void pending_sweep(vxstn_station* st);

/* One key for open() conflict detection: the canonical bytes of the
 * observable opts. */
static char* opts_key(const vxstn_open_opts* opts) {
  vxstn_val* m = vxstn_map();
  char* out;
  if (NULL != opts) {
    if (NULL != opts->profile) {
      vxstn_map_set(m, "profile", vxstn_str(opts->profile));
    }
    if (NULL != opts->proxy) {
      vxstn_map_set(m, "proxy", vxstn_str(opts->proxy));
    }
    if (NULL != opts->config_json) {
      vxstn_map_set(m, "config", vxstn_str(opts->config_json));
    }
    if (0 != opts->event_max) {
      vxstn_map_set(m, "event_max", vxstn_int(opts->event_max));
    }
    if (0 != opts->repo_scoped) {
      vxstn_map_set(m, "repo_scoped", vxstn_int(opts->repo_scoped));
    }
    if (opts->no_load) {
      vxstn_map_set(m, "no_load", vxstn_bool(true));
    }
    if (0 < opts->plugincount && NULL != opts->plugins) {
      vxstn_val* plugins = vxstn_list();
      size_t i;
      for (i = 0; i < opts->plugincount; i++) {
        char addr[32];
        snprintf(addr, sizeof(addr), "%p", opts->plugins[i]);
        vxstn_list_push(plugins, vxstn_str(addr));
      }
      vxstn_map_set(m, "plugins", plugins);
    }
  }
  out = vxstn_canonical(m);
  vxstn_val_free(m);
  return out;
}

static void station_emit(vxstn_station* st, vxstn_val* ev) {
  events_emit(&st->events, ev);
}

void vxstn_emit_warn(vxstn_station* st, const char* name, const char* warn) {
  vxstn_val* ev;
  vxstn_val* meta;
  if (NULL == st) {
    return;
  }
  ev = vxstn_map();
  vxstn_map_set(ev, "t", vxstn_int(vxstn_now_ms()));
  vxstn_map_set(ev, "kind", vxstn_str("station"));
  if (NULL != name && '\0' != name[0]) {
    char* api = vxstn_refapi(name);
    vxstn_map_set(ev, "plugin", vxstn_str(name));
    vxstn_map_set(ev, "api", vxstn_str(api));
    free(api);
  }
  meta = vxstn_map();
  vxstn_map_set(meta, "warn", vxstn_str(warn));
  vxstn_map_set(ev, "meta", meta);
  station_emit(st, ev);
}

vxstn_station* vxstn_station_new(const vxstn_open_opts* opts, vxstn_error** err) {
  vxstn_station* st;
  vxstn_val* config = NULL;
  char* profile_name;
  const char* proxy;
  vxstn_error* perr = NULL;

  if (NULL != err) {
    *err = NULL;
  }

  if (NULL != opts && NULL != opts->config_json) {
    config = vxstn_parse_config(opts->config_json, err);
    if (NULL == config) {
      return NULL;
    }

    /* Normalize, then validate (design 4.2). A malformed config fails
       open() with EVERY error at once - an eighteen-instance config
       must not die because the eighteenth has a typo'd package name.

       vxstn_resolve_profile then reads the RAW config, NOT the
       normalized one: the normalized form is an input to validation and
       to nothing else, and block defaults synthesized before the
       profile merge would let a one-key overlay overwrite the base's
       `active: false` and silently re-enable a barred integration
       (design 3.3, 4.2). */
    {
      vxstn_val* normalized = vxstn_normalize_config(config);
      vxstn_error* cerr = NULL;
      vxstn_val* validated = vxstn_validate_config(normalized, &cerr);
      vxstn_val_free(normalized);
      if (NULL == validated) {
        vxstn_val_free(config);
        if (NULL != err) {
          *err = cerr;
        } else {
          vxstn_error_free(cerr);
        }
        return NULL;
      }
      vxstn_val_free(validated);
    }
  }

  profile_name = vxstn_select_profile(NULL == opts ? NULL : opts->profile);

  st = (vxstn_station*)calloc(1, sizeof(vxstn_station));
  st->profile = vxstn_resolve_profile(config, profile_name, &perr);
  st->raw = config;
  free(profile_name);
  if (NULL != st->profile) {
    st->broker.store = vxstn_store_new(vxstn_map_get(st->profile, "providers"),
                                       NULL == opts ? NULL : opts->plugins,
                                       NULL == opts ? 0 : opts->plugincount, &perr);
  }
  if (NULL == st->profile || NULL == st->broker.store) {
    vxstn_val_free(st->profile);
    vxstn_val_free(st->raw);
    free(st);
    if (NULL != err) {
      *err = perr;
    } else {
      vxstn_error_free(perr);
    }
    return NULL;
  }

  events_init(&st->events, NULL == opts ? 0 : (size_t)(0 > opts->event_max ? 0 : opts->event_max));
  st->serial = ++LIVE_SEQ;
  LIVE = (vxstn_station**)realloc(LIVE, (NLIVE + 1) * sizeof(vxstn_station*));
  LIVE[NLIVE++] = st;

  proxy = (NULL != opts && NULL != opts->proxy) ? opts->proxy : "auto";
  st->require_proxy = 0 == strcmp("require", proxy);

  if (0 == strcmp("auto", proxy)) {
    /* The probe is deferred with the proxy itself; absence degrades to
     * solo with a single warning event naming the cause (design 14). */
    vxstn_emit_warn(st, NULL, "proxy absent (not found); running solo");
  }

  /* Env-only honesty (design 2.2): a chain naming stores this port
   * cannot reach gets said out loud, once, rather than silently
   * resolving from a weaker store than the profile asked for. */
#ifdef VXSTN_ENV_ONLY
  {
    const vxstn_val* providers = vxstn_map_get(st->profile, "providers");
    vxstn_sb missing;
    const char* seen[32];
    size_t nseen = 0;
    bool any = false;
    size_t i;
    vxstn_sb_init(&missing);
    if (vxstn_is_list(providers)) {
      for (i = 0; i < providers->len; i++) {
        const vxstn_val* kindv = vxstn_getk(providers->items[i], "kind");
        const char* kind = vxstn_is_str(kindv) ? kindv->str : "?";
        bool dup = false;
        size_t j;
        for (j = 0; j < nseen; j++) {
          if (0 == strcmp(seen[j], kind)) {
            dup = true;
            break;
          }
        }
        if (0 != strcmp("env", kind) && !dup) {
          if (nseen < sizeof(seen) / sizeof(seen[0])) {
            seen[nseen++] = kind;
          }
          if (any) {
            vxstn_sb_put(&missing, ", ");
          }
          vxstn_sb_put(&missing, kind);
          any = true;
        }
      }
    }
    if (any) {
      vxstn_sb warn;
      vxstn_sb_init(&warn);
      vxstn_sb_put(&warn, "sekreto is not compiled in: provider kind(s) [");
      vxstn_sb_put(&warn, missing.buf);
      vxstn_sb_put(&warn, "] are unavailable in solo mode - secrets are env-only (§2.2), "
                    "and resolution reaching such a provider fails rather than falling "
                    "through. A generated SDK compiles sekreto with its `secrets` feature");
      vxstn_emit_warn(st, NULL, warn.buf);
      free(warn.buf);
    }
    free(missing.buf);
  }
#endif

  /* design 6.3: an in-code config is repo-scoped by construction - the
     application wrote it - and this tier has NO station.json file
     lookup, so there is no user-level file to distrust and no
     configScope to compute. THE EXPLICIT OPTION IS READ FIRST anyway:
     inferring before reading it is a real precedence bug, and it makes
     `repo_scoped = -1` unsettable for exactly the caller that passes a
     config in code, which is every test of the rule. */
  st->repo_scoped = (NULL != opts && 0 != opts->repo_scoped) ? (0 < opts->repo_scoped)
                                                             : true;

  /* design 5.4 item 2: `package` STAYS IN THE GRAMMAR - the corpus
     validates configs carrying it and one config file serves a polyglot
     fleet - but C has no loader, so it is not honoured here. One
     warning event per declared api, at open, once, rather than an error
     that would refuse a config another port loads happily. */
  {
    const vxstn_val* api = vxstn_map_get(st->profile, "api");
    const vxstn_val* sdk = vxstn_map_get(st->profile, "sdk");
    const vxstn_val* levels[2];
    const char* seen[64];
    size_t nseen = 0;
    size_t lv;
    levels[0] = api;
    levels[1] = sdk;
    for (lv = 0; lv < 2; lv++) {
      size_t i;
      for (i = 0; NULL != levels[lv] && i < levels[lv]->mlen; i++) {
        const vxstn_val* pkg = vxstn_getk(levels[lv]->vals[i], "package");
        char* slug;
        size_t j;
        bool dup = false;
        if (!vxstn_is_str(pkg) || '\0' == pkg->str[0]) {
          continue;
        }
        slug = vxstn_refapi(levels[lv]->keys[i]);
        for (j = 0; j < nseen; j++) {
          if (0 == strcmp(seen[j], slug)) {
            dup = true;
            break;
          }
        }
        if (dup || nseen >= sizeof(seen) / sizeof(seen[0])) {
          free(slug);
          continue;
        }
        {
          vxstn_val* ev = vxstn_map();
          vxstn_val* meta = vxstn_map();
          vxstn_sb warn;
          vxstn_sb_init(&warn);
          vxstn_sb_put(&warn, "`package` is not honoured in the c port: it has no "
                              "runtime module loading, so api \"");
          vxstn_sb_put(&warn, slug);
          vxstn_sb_put(&warn, "\" must arrive through vxstn_provide() before the "
                              "first vxstn_sdk(); everything else in this config "
                              "still applies (§6.3)");
          vxstn_map_set(ev, "t", vxstn_int(vxstn_now_ms()));
          vxstn_map_set(ev, "kind", vxstn_str("station"));
          vxstn_map_set(ev, "plugin", vxstn_str(slug));
          vxstn_map_set(ev, "api", vxstn_str(slug));
          vxstn_map_set(meta, "warn", vxstn_str(warn.buf));
          vxstn_map_set(ev, "meta", meta);
          free(warn.buf);
          station_emit(st, ev);
        }
        /* One event per API, not per declaring block: `seen` holds the
           api halves already warned about and is freed below. */
        seen[nseen++] = slug;
      }
    }
    {
      size_t j;
      for (j = 0; j < nseen; j++) {
        free((void*)seen[j]);
      }
    }
  }

  return st;
}

vxstn_station* vxstn_open(const vxstn_open_opts* opts, vxstn_error** err) {
  char* key;
  vxstn_station* st;
  if (NULL != err) {
    *err = NULL;
  }
  key = opts_key(opts);
  if (NULL != AMBIENT) {
    if (0 != strcmp(key, AMBIENT_OPTS)) {
      vxstn_seterr(err, "station_open_conflict",
             "vxstn_open() was already called with different options");
      free(key);
      return NULL;
    }
    free(key);
    return AMBIENT;
  }
  st = vxstn_station_new(opts, err);
  if (NULL == st) {
    free(key);
    return NULL;
  }
  AMBIENT = st;
  AMBIENT_OPTS = key;
  return st;
}

vxstn_station* vxstn_current(void) { return AMBIENT; }

void vxstn_reset(void) {
  AMBIENT = NULL;
  free(AMBIENT_OPTS);
  AMBIENT_OPTS = NULL;
}

void vxstn_station_free(vxstn_station* st) {
  size_t i;
  if (NULL == st) {
    return;
  }
  if (AMBIENT == st) {
    vxstn_reset();
  }
  vxstn_val_free(st->profile);
  vxstn_val_free(st->raw);
  broker_destroy(&st->broker);
  events_destroy(&st->events);
  for (i = 0; i < st->nplugins; i++) {
    /* `descriptor` and `warnings` are BORROWED from the per-api cache
       below, which owns them: one descriptor, many instances. */
    free(st->plugins[i].name);
    free(st->plugins[i].api);
    free(st->plugins[i].rung);
    free(st->plugins[i].secretname[0]);
    free(st->plugins[i].secretname[1]);
    vxstn_val_free(st->plugins[i].place);
  }
  free(st->plugins);
  pending_sweep(st);
  for (i = 0; i < NLIVE; i++) {
    if (LIVE[i] == st) {
      LIVE[i] = LIVE[--NLIVE];
      break;
    }
  }
  if (0 == NLIVE) {
    free(LIVE);
    LIVE = NULL;
  }
  for (i = 0; i < st->nclients; i++) {
    free(st->clients[i].name);
  }
  free(st->clients);
  for (i = 0; i < st->naliases; i++) {
    free(st->aliases[i].tag);
    free(st->aliases[i].declared);
  }
  free(st->aliases);
  for (i = 0; i < st->ndescriptors; i++) {
    free(st->descriptors[i].api);
    vxstn_val_free(st->descriptors[i].descriptor);
    vxstn_val_free(st->descriptors[i].warnings);
  }
  free(st->descriptors);
  free(st->open_ops);
  free(st);
}

static bool built(vxstn_station* st, const char* ref) {
  size_t i;
  for (i = 0; i < st->nplugins; i++) {
    if (0 == strcmp(vxstn_declared_ref(st, st->plugins[i].name), ref)) {
      return true;
    }
  }
  return false;
}

static bool api_used(const vxstn_station* st, const vxstn_val* sdk, const char* slug) {
  size_t i, n = 0;
  bool used = false;
  const char** refs = vxstn_sortedkeys(sdk, &n);
  for (i = 0; !used && i < st->nplugins + n; i++) {
    char* api = vxstn_refapi(i < st->nplugins ? st->plugins[i].name : refs[i - st->nplugins]);
    used = 0 == strcmp(api, slug);
    free(api);
  }
  free(refs);
  return used;
}

static void warn_of(vxstn_station* st, const char* head, const char* key, const char* tail) {
  vxstn_sb warn;
  vxstn_sb_init(&warn);
  vxstn_sb_put(&warn, head);
  vxstn_sb_put(&warn, key);
  vxstn_sb_put(&warn, tail);
  vxstn_emit_warn(st, NULL, warn.buf);
  free(warn.buf);
}

void vxstn_close(vxstn_station* st) {
  const vxstn_val* sdk;
  size_t n = 0, i;
  const char** keys;
  if (NULL == st || st->closed) {
    return;
  }
  /* A typo'd key silently configuring nothing is the worst outcome for a
   * secrets-and-policy file, and validation cannot see it. */
  sdk = vxstn_map_get(st->profile, "sdk");
  keys = vxstn_sortedkeys(sdk, &n);
  for (i = 0; i < n; i++) {
    const vxstn_val* activev = vxstn_map_get(vxstn_map_get(sdk, keys[i]), "active");
    if (!built(st, keys[i])
        && !(NULL != activev && VXSTN_BOOL == activev->kind && !activev->b)) {
      warn_of(st, "declared instance \"", keys[i], "\" was never built");
    }
  }
  free(keys);
  keys = vxstn_sortedkeys(vxstn_map_get(st->profile, "api"), &n);
  for (i = 0; i < n; i++) {
    if (!api_used(st, sdk, keys[i])) {
      warn_of(st, "api block \"", keys[i], "\" is referenced by no instance");
    }
  }
  free(keys);
  st->closed = true;
  if (AMBIENT == st) {
    vxstn_reset();
  }
}

/* --- registration --- */

/* By INSTANCE NAME (design 6.1): "stripe" and "stripe$test" are two
   entries of one api, and every seam below asks by the name the binding
   returned. */
static vxstn_plugin_entry* find_plugin(vxstn_station* st, const char* name) {
  size_t i;
  if (NULL == name) {
    return NULL;
  }
  for (i = 0; i < st->nplugins; i++) {
    if (0 == strcmp(st->plugins[i].name, name)) {
      return &st->plugins[i];
    }
  }
  return NULL;
}

/* The DECLARED instance an assigned tag stands for, or the name itself.
   `vxstn_create("stripe$prod")` registers under `stripe$1`, and every
   question about that client's configuration - its secret, its base,
   its egress policy - is a question about `stripe$prod`. Borrowed. */
const char* vxstn_declared_ref(vxstn_station* st, const char* name) {
  size_t i;
  if (NULL == st || NULL == name) {
    return name;
  }
  for (i = 0; i < st->naliases; i++) {
    if (0 == strcmp(st->aliases[i].tag, name)) {
      return st->aliases[i].declared;
    }
  }
  return name;
}

/* The profile block that governs an instance - its own if the profile
   declares it, otherwise its API's.

   vxstn_resolve_profile builds `profile.sdk` from the DECLARED refs
   alone ("an api block declares no instance, so the ref set comes from
   the two `sdk` maps"). That is right for a declared instance and
   leaves an IMPERATIVE one - registered with `as: "test"`, named but
   never written into config - with no block at all, so the api-level
   `secret`, `base` and most seriously `policy.hosts` did not reach it,
   and a profile that denied egress everywhere denied nothing for a
   tagged client.

   ONE RULE, ONE PLACE: registration and the transport seam both ask
   here, because their disagreeing is how the credential and the
   allowlist came apart in the first place. Borrowed; NULL when neither
   level declares anything. */
const vxstn_val* vxstn_block_for(vxstn_station* st, const char* name) {
  if (NULL == st) {
    return NULL;
  }
  return vxstn_block_of(st->profile, vxstn_declared_ref(st, name));
}

const vxstn_val* vxstn_block_of(const vxstn_val* profile, const char* ref) {
  const vxstn_val* block = vxstn_getk(vxstn_map_get(profile, "sdk"), ref);
  char* api;
  if (NULL != block) {
    return block;
  }
  api = vxstn_refapi(ref);
  block = vxstn_getk(vxstn_map_get(profile, "api"), api);
  free(api);
  return block;
}

vxstn_val* vxstn_instance_options(const vxstn_val* block, const vxstn_val* opts) {
  vxstn_val* out = vxstn_map();
  const vxstn_val* blockopts = vxstn_getk(block, "options");
  const vxstn_val* base = vxstn_getk(block, "base");
  size_t k;
  for (k = 0; vxstn_is_map(blockopts) && k < blockopts->mlen; k++) {
    vxstn_map_set(out, blockopts->keys[k], vxstn_clone(blockopts->vals[k]));
  }
  if (NULL != base) {
    vxstn_map_set(out, "base", vxstn_clone(base));
  }
  for (k = 0; vxstn_is_map(opts) && k < opts->mlen; k++) {
    vxstn_map_set(out, opts->keys[k], vxstn_clone(opts->vals[k]));
  }
  return out;
}

bool vxstn_bound(vxstn_station* st, void* client) {
  size_t i;
  if (NULL == st || NULL == client) {
    return false;
  }
  for (i = 0; i < st->nplugins; i++) {
    if (st->plugins[i].client == client) {
      return true;
    }
  }
  return false;
}

void vxstn_binding_free(vxstn_binding* b) {
  if (NULL == b) {
    return;
  }
  free(b->plugin);
  free(b->api);
  free(b->placeholder);
  free(b->secretname);
  free(b->rung);
  free(b);
}

/* design 7.4: THE DESCRIPTOR IS SHARED, because it describes the api
   rather than any use of it. It is normalized ONCE PER API and every
   instance of that api holds the same value - at 26 instances over 20
   apis that is 20 normalizations, not 26, and the canonical
   serialization the proxy dedupes registrations by is computed once per
   api too.

   Normalized with NO per-instance features, so the shared value holds
   only api-stable metadata - which is what the factory table already
   does at provide time. Per-instance activation is
   vxstn_features_of()'s answer; a cache keyed by slug but built from
   the first instance's feature map would make vxstn_descriptor_of
   construction-order-dependent. Borrowed - the station owns it. */
static const vxstn_desc_entry* describe(vxstn_station* st, const vxstn_val* config) {
  char* slug = vxstn_val_to_string(vxstn_getk(vxstn_getk(config, "main"), "slug"));
  vxstn_desc_entry* entry;
  vxstn_val* warnings = NULL;
  size_t i;

  for (i = 0; i < st->ndescriptors; i++) {
    if ('\0' != slug[0] && 0 == strcmp(st->descriptors[i].api, slug)) {
      free(slug);
      return &st->descriptors[i];
    }
  }
  free(slug);

  st->descriptors = (vxstn_desc_entry*)realloc(
      st->descriptors, (st->ndescriptors + 1) * sizeof(vxstn_desc_entry));
  entry = &st->descriptors[st->ndescriptors++];
  memset(entry, 0, sizeof(*entry));
  entry->descriptor = vxstn_normalize_descriptor(config, NULL, &warnings);
  entry->warnings = warnings;
  entry->api = vxstn_sdup(vxstn_strval(vxstn_map_get(entry->descriptor, "slug")));
  return entry;
}

/* One event, both identities. design 7.5: events carry BOTH `plugin`
   (the instance) and `api` (what groups its siblings) on EVERY kind -
   construction events carrying both while runtime events carried only
   one is grouping that works exactly until it is used. */
static void station_event(vxstn_station* st, const char* kind, const char* name,
                          vxstn_val* meta) {
  vxstn_val* ev = vxstn_map();
  char* api = vxstn_refapi(name);
  vxstn_map_set(ev, "t", vxstn_int(vxstn_now_ms()));
  vxstn_map_set(ev, "kind", vxstn_str(kind));
  if (NULL != name && '\0' != name[0]) {
    vxstn_map_set(ev, "plugin", vxstn_str(name));
    vxstn_map_set(ev, "api", vxstn_str(api));
  }
  free(api);
  if (NULL != meta) {
    vxstn_map_set(ev, "meta", meta);
  }
  station_emit(st, ev);
}

/* What one construction took out of the options it handed an SDK,
   kept until the registration its token names (design 3.6). C is
   single-threaded, so the table is process-wide, as the factory
   table is. */
typedef struct {
  char* token;
  vxstn_station* st;
  vxstn_val* taken;
  bool named;
} vxstn_pending;

static vxstn_pending* PENDING = NULL;
static size_t NPENDING = 0;
static unsigned long long PENDING_SEQ = 0;

static char* pending_add(vxstn_station* st, vxstn_val* taken, bool named) {
  vxstn_sb sb;
  vxstn_pending* rec;
  vxstn_sb_init(&sb);
  vxstn_sb_putf(&sb, "vxstn:%llu:%llu", st->serial, ++PENDING_SEQ);
  PENDING = (vxstn_pending*)realloc(PENDING, (NPENDING + 1) * sizeof(vxstn_pending));
  rec = &PENDING[NPENDING++];
  rec->token = vxstn_sdup(sb.buf);
  rec->st = st;
  rec->taken = taken;
  rec->named = named;
  return sb.buf;
}

static vxstn_pending* pending_find(const char* token) {
  size_t i;
  for (i = 0; NULL != token && i < NPENDING; i++) {
    if (0 == strcmp(PENDING[i].token, token)) {
      return &PENDING[i];
    }
  }
  return NULL;
}

static void pending_drop(vxstn_pending* rec) {
  size_t at = (size_t)(rec - PENDING);
  free(rec->token);
  vxstn_val_free(rec->taken);
  PENDING[at] = PENDING[--NPENDING];
  if (0 == NPENDING) {
    free(PENDING);
    PENDING = NULL;
  }
}

static void pending_sweep(vxstn_station* st) {
  size_t i = 0;
  while (i < NPENDING) {
    if (PENDING[i].st == st) {
      pending_drop(&PENDING[i]);
    } else {
      i++;
    }
  }
}

vxstn_station* vxstn_token_station(const char* token) {
  char* end = NULL;
  unsigned long long serial;
  size_t i;
  if (NULL == token || 0 != strncmp("vxstn:", token, 6)) {
    return NULL;
  }
  serial = strtoull(token + 6, &end, 10);
  if (end == token + 6 || ':' != *end) {
    return NULL;
  }
  for (i = 0; i < NLIVE; i++) {
    if (LIVE[i]->serial == serial) {
      return LIVE[i];
    }
  }
  return NULL;
}

static char* joined(const vxstn_val* names) {
  vxstn_sb sb;
  size_t i;
  vxstn_sb_init(&sb);
  vxstn_sb_putc(&sb, '[');
  for (i = 0; i < names->len; i++) {
    vxstn_sb_put(&sb, 0 == i ? "" : ", ");
    vxstn_sb_put(&sb, vxstn_strval(names->items[i]));
  }
  vxstn_sb_putc(&sb, ']');
  return sb.buf;
}

/* design 3.6: what construction took out is hoisted or dropped now the
   instance's auth is known, and a credential the SDK's options still
   hold is held for the scrub. One warning each for what was hoisted and
   what was found. */
static void settle_credentials(vxstn_station* st, const char* name, const vxstn_val* auth,
                               const vxstn_val* options, const char* rung,
                               const vxstn_val* fopts) {
  vxstn_pending* pending =
      pending_find(vxstn_strval(vxstn_getk(fopts, "station")));
  char* placeholder = vxstn_placeholder(name);
  vxstn_val* empty = vxstn_map();
  vxstn_val* classed = vxstn_classify(auth, NULL == pending ? empty : pending->taken,
                                      options, placeholder, rung);
  vxstn_val* ids = vxstn_credential_ids(auth);
  const vxstn_val* hoisted = vxstn_map_get(classed, "hoisted");
  const vxstn_val* dropped = vxstn_map_get(classed, "dropped");
  const vxstn_val* kept = vxstn_map_get(classed, "kept");
  vxstn_sb found;
  size_t i, k;

  if (0 < hoisted->mlen) {
    vxstn_val* took = vxstn_list();
    char* list;
    vxstn_sb warn;
    for (i = 0; i < hoisted->mlen; i++) {
      for (k = 0; k < ids->len; k++) {
        if (0 == strcmp(ids->items[k]->str, hoisted->keys[i])) {
          broker_hoist(&st->broker, name, hoisted->vals[i]->str, k);
        }
      }
      vxstn_list_push(took, vxstn_str(hoisted->keys[i]));
    }
    list = joined(took);
    vxstn_sb_init(&warn);
    vxstn_sb_putf(&warn,
                  "a resident credential %s was hoisted out of the SDK's options into the "
                  "broker, for instance \"%s\", which places it on each request; prefer "
                  "configuring the secret name and letting sekreto resolve it",
                  list, name);
    vxstn_emit_warn(st, name, warn.buf);
    free(warn.buf);
    free(list);
    vxstn_val_free(took);
  }

  for (i = 0; i < kept->len; i++) {
    char* text = vxstn_val_to_string(vxstn_option_at(options, kept->items[i]->str));
    broker_hold(&st->broker, text);
    free(text);
  }
  /* The SDK sends a Basic pair it keeps as one value, which neither half matches. */
  if (0 == strcmp("basic", vxstn_strval(vxstn_map_get(auth, "kind")))) {
    char* pair[2] = {NULL, NULL};
    for (k = 0; k < 2 && k < ids->len; k++) {
      for (i = 0; i < kept->len; i++) {
        if (0 == strcmp(kept->items[i]->str, ids->items[k]->str)) {
          pair[k] = vxstn_val_to_string(vxstn_option_at(options, ids->items[k]->str));
        }
      }
    }
    if (NULL != pair[0]) {
      char* composite = basic_composite(pair[0], NULL == pair[1] ? "" : pair[1]);
      broker_hold(&st->broker, composite);
      free(composite);
    }
    free(pair[0]);
    free(pair[1]);
  }
  vxstn_sb_init(&found);
  if (0 < kept->len) {
    char* list = joined(kept);
    vxstn_sb_putf(&found,
                  "the SDK's options %s hold a credential station did not put there, which "
                  "the SDK places itself and station holds only to scrub%s",
                  list,
                  0 == strcmp("hmac", vxstn_strval(vxstn_map_get(auth, "kind")))
                      ? ", since station does not hold an hmac key"
                      : "");
    free(list);
  }
  if (0 < dropped->len) {
    char* list = joined(dropped);
    vxstn_sb_putf(&found, "%sconstruction took %s out of the SDK's options, and instance "
                          "\"%s\" does not use them",
                  0 < kept->len ? "; " : "", list, name);
    free(list);
  }
  if (0 < kept->len || 0 < dropped->len) {
    if (NULL == pending) {
      vxstn_sb_put(&found, "; construct the SDK through station to have it hold the credential");
    } else if (!pending->named) {
      vxstn_sb_putf(&found, "; pass { instance: \"%s\" } to name the instance before construction",
                    name);
    }
    vxstn_emit_warn(st, name, found.buf);
  }
  free(found.buf);
  if (NULL != pending) {
    pending_drop(pending);
  }
  vxstn_val_free(ids);
  vxstn_val_free(classed);
  vxstn_val_free(empty);
  free(placeholder);
}

static vxstn_val* parse_or_empty(const char* json) {
  vxstn_val* v = NULL == json ? NULL : vxstn_parse_json(json, NULL);
  if (!vxstn_is_map(v)) {
    vxstn_val_free(v);
    v = vxstn_map();
  }
  return v;
}

vxstn_binding* vxstn_register(vxstn_station* st, void* client,
                              const char* config_json,
                              const char* options_json,
                              const char* fopts_json,
                              vxstn_error** err) {
  vxstn_val* config;
  vxstn_val* options;
  vxstn_val* fopts;
  const vxstn_desc_entry* shared;
  const vxstn_val* descriptor;
  const vxstn_val* auth;
  const vxstn_val* block;
  const vxstn_val* credential;
  const vxstn_val* option;
  const char* api;
  const char* rung;
  const char* declared;
  char* name;
  vxstn_plugin_entry* entry;
  vxstn_binding* binding;
  char* jerr = NULL;
  vxstn_error* referr = NULL;
  size_t i;

  if (NULL != err) {
    *err = NULL;
  }
  if (NULL == st) {
    vxstn_seterr(err, "station_no_plugin", "no station");
    return NULL;
  }
  if (st->closed) {
    vxstn_seterr(err, "station_no_plugin", "station is closed");
    return NULL;
  }

  config = vxstn_parse_json(NULL == config_json ? "{}" : config_json, &jerr);
  if (NULL == config) {
    vxstn_seterr(err, "station_protocol", NULL == jerr ? "invalid config JSON" : jerr);
    free(jerr);
    return NULL;
  }

  shared = describe(st, config);
  descriptor = shared->descriptor;
  vxstn_val_free(config);

  api = vxstn_strval(vxstn_map_get(descriptor, "slug"));

  /* design 7.5: station knows the instance name before construction
     begins and passes it through the feature options - `as` is a TAG
     resolved against the api here, because the api comes from the SDK
     and is not knowable at the call site. A bare registration with no
     name falls back to the descriptor slug. */
  fopts = parse_or_empty(fopts_json);
  name = vxstn_instance_ref(api, fopts, &referr);
  if (NULL == name) {
    vxstn_val_free(fopts);
    if (NULL != err) {
      *err = referr;
    } else {
      vxstn_error_free(referr);
    }
    return NULL;
  }

  if (NULL != find_plugin(st, name)) {
    vxstn_sb msg;
    vxstn_sb_init(&msg);
    vxstn_sb_put(&msg, "instance \"");
    vxstn_sb_put(&msg, name);
    vxstn_sb_put(&msg, "\" is already registered; binding one client twice is an "
                       "error (§10.2)");
    vxstn_seterr(err, "station_bound_twice", msg.buf);
    free(msg.buf);
    free(name);
    vxstn_val_free(fopts);
    return NULL;
  }

  options = parse_or_empty(options_json);
  auth = vxstn_map_get(descriptor, "auth");
  block = vxstn_block_for(st, name);
  {
    const vxstn_val* resolve = vxstn_getk(block, "resolve");
    rung = vxstn_rung_of(auth, vxstn_switched_off(options),
                         vxstn_is_str(resolve) ? resolve->str : NULL);
  }
  declared = vxstn_declared_ref(st, name);
  if (!secret_option(declared, vxstn_map_get(fopts, "secret"), &option, err)) {
    vxstn_val_free(options);
    vxstn_val_free(fopts);
    free(name);
    return NULL;
  }

  st->plugins = (vxstn_plugin_entry*)realloc(
      st->plugins, (st->nplugins + 1) * sizeof(vxstn_plugin_entry));
  entry = &st->plugins[st->nplugins++];
  memset(entry, 0, sizeof(*entry));
  entry->name = vxstn_sdup(name);
  entry->api = vxstn_sdup(api);
  /* Borrowed: the per-api cache owns the descriptor and its warnings. */
  entry->descriptor = (vxstn_val*)descriptor;
  entry->rung = vxstn_sdup(rung);
  entry->client = client;
  entry->warnings = shared->warnings;

  /* design 5.1: the defaults take the DECLARED instance name rather than
     an assigned tag, so every per-request client of one instance shares
     one broker cache entry (5.3). Stored on the entry and read from there
     at the transport seam, with no fallback. */
  credential = vxstn_map_get(auth, "credential");
  for (i = 0; 0 != strcmp(rung, "none") && vxstn_is_list(credential) && i < credential->len &&
              i < SECRET_POSITIONS;
       i++) {
    entry->secretname[i] =
        vxstn_secretname_of(declared, i, vxstn_getk(block, "secret"), option, NULL);
  }
  entry->place = vxstn_place_of(auth, options, rung);

  for (i = 0; NULL != entry->warnings && i < entry->warnings->len; i++) {
    vxstn_val* meta = vxstn_map();
    vxstn_map_set(meta, "warn", vxstn_str(vxstn_strval(entry->warnings->items[i])));
    station_event(st, "station", name, meta);
  }
  settle_credentials(st, name, auth, options, rung, fopts);
  {
    vxstn_val* meta = vxstn_map();
    vxstn_map_set(meta, "name",
                  vxstn_str(vxstn_strval(vxstn_map_get(descriptor, "name"))));
    vxstn_map_set(meta, "version",
                  vxstn_str(vxstn_strval(vxstn_map_get(descriptor, "version"))));
    vxstn_map_set(meta, "rung", vxstn_str(rung));
    station_event(st, "construct", name, meta);
  }

  binding = (vxstn_binding*)calloc(1, sizeof(vxstn_binding));
  binding->plugin = vxstn_sdup(name);
  binding->api = vxstn_sdup(api);
  /* design 7.2: two live instances of one api MUST have distinct
     placeholders, or the injection seam cannot tell which credential a
     header wants. */
  binding->placeholder = 0 == strcmp(rung, "none") ? NULL : vxstn_placeholder(name);
  binding->secretname = NULL == entry->secretname[0] ? NULL : vxstn_sdup(entry->secretname[0]);
  binding->rung = vxstn_sdup(rung);

  vxstn_val_free(options);
  vxstn_val_free(fopts);
  free(name);
  return binding;
}

/* --- middleware seams --- */

bool vxstn_require_proxy(vxstn_station* st) {
  return NULL != st && st->require_proxy;
}

const vxstn_val* vxstn_profile_sdk(vxstn_station* st, const char* name) {
  if (NULL == st || NULL == name) {
    return NULL;
  }
  return vxstn_getk(vxstn_map_get(st->profile, "sdk"), name);
}

const char* vxstn_mode_refusal(vxstn_station* st, const char* name, char** msg) {
  const vxstn_val* mode =
      vxstn_getk(vxstn_getk(vxstn_block_for(st, name), "policy"), "mode");
  const char* text;
  const char* code;
  vxstn_sb sb;

  if (NULL != msg) {
    *msg = NULL;
  }
  if (NULL == mode || VXSTN_NULL == mode->kind || VXSTN_UNDEF == mode->kind) {
    return NULL;
  }
  text = vxstn_is_str(mode) ? mode->str : "";
  if (vxstn_is_str(mode) && 0 == strcmp(text, "live")) {
    return NULL;
  }
  vxstn_sb_init(&sb);
  if (0 == strcmp(text, "block")) {
    code = "station_blocked";
    vxstn_sb_put(&sb, "egress denied: plugin \"");
    vxstn_sb_put(&sb, NULL == name ? "" : name);
    vxstn_sb_put(&sb, "\" is policy mode \"block\", the kill switch (§16)");
  } else {
    code = "station_no_proxy";
    vxstn_sb_put(&sb, "policy mode \"");
    vxstn_sb_put(&sb, text);
    vxstn_sb_put(&sb, "\" for plugin \"");
    vxstn_sb_put(&sb, NULL == name ? "" : name);
    vxstn_sb_put(&sb, "\" needs an attached proxy, and none is attached");
  }
  if (NULL != msg) {
    *msg = sb.buf;
  } else {
    free(sb.buf);
  }
  return code;
}

bool vxstn_host_allowed(vxstn_station* st, const char* name,
                        const char* fullurl, bool* has_policy) {
  /* THROUGH vxstn_block_for, not the sdk map directly: an imperative
     instance - named with `as` but never written into config - has no
     block of its own, and reading only `profile.sdk` left it with no
     `policy.hosts` at all, so a profile that denied egress everywhere
     denied nothing for a tagged client. */
  const vxstn_val* pp = vxstn_block_for(st, name);
  const vxstn_val* hosts = vxstn_getk(vxstn_getk(pp, "policy"), "hosts");
  char* host;
  char* hostname;
  char* path;
  bool allowed = false;
  size_t i;

  if (NULL != has_policy) {
    *has_policy = false;
  }
  if (!vxstn_is_list(hosts)) {
    return true;
  }
  if (NULL != has_policy) {
    *has_policy = true;
  }

  parse_url(fullurl, &host, &hostname, &path);
  for (i = 0; i < hosts->len; i++) {
    if (vxstn_is_str(hosts->items[i]) && 0 == strcmp(hosts->items[i]->str, hostname)) {
      allowed = true;
      break;
    }
  }
  free(host);
  free(hostname);
  free(path);
  return allowed;
}

/* The first credential's secret name where registration recorded none:
   the block's, else the default. Owned. */
static char* warm_secretname(vxstn_station* st, const char* name) {
  return vxstn_secretname_of(vxstn_declared_ref(st, name), 0,
                             vxstn_getk(vxstn_block_for(st, name), "secret"), NULL, NULL);
}

static bool at_rung(vxstn_station* st, const char* name, const char* want) {
  const char* rung = vxstn_rung(st, name);
  return NULL != rung && 0 == strcmp(rung, want);
}

/* The block's `policy.allow`, or NULL. Borrowed. */
static const vxstn_val* allow_policy(vxstn_station* st, const char* name) {
  return vxstn_getk(vxstn_getk(vxstn_block_for(st, name), "policy"), "allow");
}

vxstn_error* vxstn_refused(vxstn_station* st, const char* name, const char* corr,
                           const vxstn_val* op) {
  const vxstn_val* policy;
  const char* code;
  vxstn_error* err;
  if (NULL == st || NULL == name) {
    return NULL;
  }
  policy = allow_policy(st, name);
  if (NULL == policy || vxstn_is_nil(vxstn_map_get(op, "entity"))) {
    return NULL;
  }
  code = vxstn_allow_check(policy, op, NULL);
  if (0 == strcmp("ok", code)) {
    return NULL;
  }
  err = vxstn_allow_refusal(code, name, op, NULL);
  vxstn_emit_err(st, name, corr, err->code, err->message);
  return err;
}

vxstn_error* vxstn_solo_refusal(vxstn_station* st, const char* name, bool live,
                                const char* fullurl, const vxstn_val* op,
                                const char* method, bool* has_policy) {
  const vxstn_val* policy = NULL == st ? NULL : allow_policy(st, name);
  const char* code;
  char* msg = NULL;
  vxstn_error* err;
  vxstn_sb sb;

  if (NULL != has_policy) {
    *has_policy = false;
  }
  if (NULL != policy) {
    const char* verb = NULL == method || '\0' == method[0] ? "GET" : method;
    code = vxstn_allow_check(policy, op, verb);
    if (0 != strcmp("ok", code)) {
      return vxstn_allow_refusal(code, name, op, verb);
    }
  }
  if (vxstn_require_proxy(st)) {
    return vxstn_error_new("station_no_proxy",
                           "proxy: \"require\" is set and no proxy is attached");
  }
  if (!live) {
    return NULL;
  }
  code = vxstn_mode_refusal(st, name, &msg);
  if (NULL != code) {
    err = vxstn_error_new(code, msg);
    free(msg);
    return err;
  }
  if (!vxstn_host_allowed(st, name, fullurl, has_policy)) {
    char* host;
    char* hostname;
    char* path;
    parse_url(fullurl, &host, &hostname, &path);
    vxstn_sb_init(&sb);
    vxstn_sb_put(&sb, "egress to \"");
    vxstn_sb_put(&sb, hostname);
    vxstn_sb_put(&sb, "\" denied by the hosts policy of plugin \"");
    vxstn_sb_put(&sb, NULL == name ? "" : name);
    vxstn_sb_put(&sb, "\"");
    err = vxstn_error_new("station_host_allow", sb.buf);
    free(sb.buf);
    free(host);
    free(hostname);
    free(path);
    return err;
  }
  if (at_rung(st, name, "R2")) {
    vxstn_sb_init(&sb);
    vxstn_sb_put(&sb, "instance \"");
    vxstn_sb_put(&sb, NULL == name ? "" : name);
    vxstn_sb_put(&sb, "\" resolves its secret through the proxy (resolve: proxy), "
                      "and no proxy is attached");
    err = vxstn_error_new("station_no_proxy", sb.buf);
    free(sb.buf);
    return err;
  }
  return NULL;
}

const char* vxstn_rung(vxstn_station* st, const char* slug) {
  vxstn_plugin_entry* entry = NULL == st ? NULL : find_plugin(st, slug);
  return NULL == entry ? NULL : entry->rung;
}

const char* vxstn_secret_value(vxstn_station* st, const char* name,
                               vxstn_error** err) {
  vxstn_plugin_entry* entry;
  char* fallback;
  const char* value;
  if (NULL != err) {
    *err = NULL;
  }
  entry = NULL == st ? NULL : find_plugin(st, name);
  if (NULL == entry) {
    vxstn_seterr(err, "station_no_plugin", "unknown instance");
    return NULL;
  }
  /* The name is READ FROM THE REGISTRY ENTRY: re-deriving it here is how
     a tagged instance with no explicit `secret` reads `stripe.apikey`
     where registration recorded `stripe_test.apikey`. An instance at
     "none" recorded none, and is read as vxstn_warm reads it. */
  if (NULL != entry->secretname[0]) {
    return broker_value(&st->broker, name, entry->secretname[0], 0, err);
  }
  fallback = warm_secretname(st, name);
  value = broker_value(&st->broker, name, fallback, 0, err);
  free(fallback);
  return value;
}

void vxstn_hoist(vxstn_station* st, const char* name, const char* value) {
  vxstn_hoist_at(st, name, value, 0);
}

void vxstn_hoist_at(vxstn_station* st, const char* name, const char* value, size_t index) {
  if (NULL == st || NULL == name || NULL == value) {
    return;
  }
  broker_hoist(&st->broker, name, value, index);
}

/* The value the transport places: the first credential, or, for Basic,
   one composite of both, its second empty where no store has it (5.3).
   Owned, or NULL + *err. */
static char* credential_of(vxstn_station* st, vxstn_plugin_entry* entry, vxstn_error** err) {
  const char* first = broker_value(&st->broker, entry->name, entry->secretname[0], 0, err);
  const char* second = "";
  char* pair;
  char* composite;
  if (NULL == first) {
    return NULL;
  }
  if (0 != strcmp("basic", vxstn_strval(vxstn_map_get(vxstn_map_get(entry->descriptor, "auth"),
                                                      "kind")))) {
    return vxstn_sdup(first);
  }
  pair = vxstn_sdup(first);
  if (NULL != entry->secretname[1]) {
    vxstn_error* serr = NULL;
    const char* got = broker_value(&st->broker, entry->name, entry->secretname[1], 1, &serr);
    if (NULL != got) {
      second = got;
    } else if (0 != strcmp("station_secret_no_value", serr->code)) {
      free(pair);
      if (NULL != err) {
        *err = serr;
      } else {
        vxstn_error_free(serr);
      }
      return NULL;
    }
    vxstn_error_free(serr);
  }
  composite = basic_composite(pair, second);
  free(pair);
  broker_hold(&st->broker, composite);
  return composite;
}

vxstn_val* vxstn_inject(vxstn_station* st, const char* name, bool live,
                        const char* url, const vxstn_val* headers,
                        const char* defurl, vxstn_error** err) {
  vxstn_plugin_entry* entry = NULL == st || NULL == name ? NULL : find_plugin(st, name);
  char* placeholder;
  vxstn_val* plan;
  const char* sendurl;
  const char* senddef;

  if (NULL != err) {
    *err = NULL;
  }
  if (NULL == entry || 0 == strcmp(entry->rung, "none")) {
    return NULL;
  }
  if (NULL == url) {
    url = "";
  }
  placeholder = vxstn_placeholder(name);
  plan = NULL == entry->place ? NULL
                              : vxstn_fill(entry->place, placeholder, url, defurl, headers);
  if (NULL == plan) {
    plan = vxstn_map();
    vxstn_map_set(plan, "url", vxstn_str(url));
    vxstn_map_set(plan, "headers", vxstn_is_map(headers) ? vxstn_clone(headers) : vxstn_map());
    if (NULL != defurl) {
      vxstn_map_set(plan, "defurl", vxstn_str(defurl));
    }
  }
  sendurl = vxstn_strval(vxstn_map_get(plan, "url"));
  senddef = NULL == defurl ? NULL : vxstn_strval(vxstn_map_get(plan, "defurl"));

  if (live && 0 == strcmp(entry->rung, "R1") &&
      (vxstn_holds(sendurl, vxstn_map_get(plan, "headers"), placeholder) ||
       (NULL != senddef && vxstn_holds(senddef, NULL, placeholder)))) {
    char* value = credential_of(st, entry, err);
    vxstn_val* sent;
    bool placed;
    if (NULL == value) {
      if (NULL != err && NULL == *err) {
        vxstn_seterr(err, "station_secret_error", "the broker gave no value");
      }
      vxstn_val_free(plan);
      free(placeholder);
      return NULL;
    }
    sent = vxstn_substitute(sendurl, vxstn_map_get(plan, "headers"), placeholder, value);
    placed = 0 != strcmp(vxstn_strval(vxstn_map_get(sent, "url")), sendurl);
    if (NULL != senddef) {
      vxstn_val* sentdef = vxstn_substitute(senddef, NULL, placeholder, value);
      const char* placeddef = vxstn_strval(vxstn_map_get(sentdef, "url"));
      placed = placed || 0 != strcmp(placeddef, senddef);
      vxstn_map_set(sent, "defurl", vxstn_str(placeddef));
      vxstn_val_free(sentdef);
    }
    vxstn_map_set(sent, "placed", vxstn_bool(placed));
    vxstn_val_free(plan);
    free(value);
    free(placeholder);
    return sent;
  }
  vxstn_map_set(plan, "placed", vxstn_bool(false));
  free(placeholder);
  return plan;
}

char* vxstn_next_corr(vxstn_station* st) {
  vxstn_sb sb;
  vxstn_sb_init(&sb);
  vxstn_sb_putf(&sb, "c%lld", (long long)(NULL == st ? 0 : ++st->corr_seq));
  if (NULL != st) {
    if (st->nopen == st->capopen) {
      st->capopen = 0 == st->capopen ? 8 : 2 * st->capopen;
      st->open_ops = (int64_t*)realloc(st->open_ops, st->capopen * sizeof(int64_t));
    }
    st->open_ops[st->nopen++] = st->corr_seq;
  }
  return sb.buf;
}

/* True once for a correlation vxstn_next_corr opened, which it closes. */
static bool op_close(vxstn_station* st, const char* corr) {
  char* end = NULL;
  long long seq;
  size_t i;
  if (NULL == corr || 'c' != corr[0]) {
    return false;
  }
  seq = strtoll(corr + 1, &end, 10);
  if (end == corr + 1 || '\0' != *end) {
    return false;
  }
  for (i = 0; i < st->nopen; i++) {
    if (st->open_ops[i] == seq) {
      st->open_ops[i] = st->open_ops[--st->nopen];
      return true;
    }
  }
  return false;
}

const char* vxstn_outcome(bool has_result, bool has_err, bool ok) {
  if (!has_result) {
    return "unknown";
  }
  if (has_err || !ok) {
    return "err";
  }
  return "ok";
}

vxstn_error* vxstn_wrap_order_check(const char* const* names, size_t n) {
  /* Strays named "base" are excluded: the generated C make_feature
   * FALLS BACK to an inert base feature for unknown names, and a base
   * feature has a no-op init - it can never wrap or record the
   * transport - so the guard keeps its actual meaning: nothing that
   * could wrap sits between the base transport and station. */
  long self_at = -1;
  long test_at = -1;
  long expected;
  long at = 0;
  size_t i;

  for (i = 0; i < n; i++) {
    const char* name = NULL == names[i] ? "" : names[i];
    if (0 == strcmp("base", name)) {
      continue;
    }
    if (0 > self_at && 0 == strcmp("station", name)) {
      self_at = at;
    }
    if (0 > test_at && 0 == strcmp("test", name)) {
      test_at = at;
    }
    at++;
  }

  expected = 0 > test_at ? 0 : test_at + 1;
  if (self_at != expected) {
    vxstn_sb msg;
    vxstn_error* err;
    vxstn_sb_init(&msg);
    vxstn_sb_put(&msg, "station must init immediately after the base transport; "
                 "feature order is [");
    for (i = 0; i < n; i++) {
      if (0 < i) {
        vxstn_sb_put(&msg, ", ");
      }
      vxstn_sb_put(&msg, NULL == names[i] ? "" : names[i]);
    }
    vxstn_sb_putc(&msg, ']');
    err = vxstn_error_new("station_wrap_order", msg.buf);
    free(msg.buf);
    return err;
  }
  return NULL;
}

/* --- event emission --- */

/* design 7.5: BOTH identities on EVERY kind - `plugin` is the instance
   the event came from and `api` is what groups it with its siblings.
   Construction events carrying both while runtime events carried only
   one is grouping that works exactly until it is used. */
static void ev_common(vxstn_val* ev, int64_t t, const char* kind,
                      const char* name, const char* corr) {
  vxstn_map_set(ev, "t", vxstn_int(t));
  vxstn_map_set(ev, "kind", vxstn_str(kind));
  if (NULL != name && '\0' != name[0]) {
    char* api = vxstn_refapi(name);
    vxstn_map_set(ev, "plugin", vxstn_str(name));
    vxstn_map_set(ev, "api", vxstn_str(api));
    free(api);
  }
  if (NULL != corr && '\0' != corr[0]) {
    vxstn_map_set(ev, "corr", vxstn_str(corr));
  }
}

void vxstn_emit_http(vxstn_station* st, const char* slug, const char* corr,
                     const char* method, const char* fullurl,
                     int64_t status, int64_t started_ms, int64_t bytes) {
  vxstn_val* ev;
  vxstn_val* http;
  char* host;
  char* hostname;
  char* path;
  if (NULL == st) {
    return;
  }
  parse_url(fullurl, &host, &hostname, &path);
  ev = vxstn_map();
  ev_common(ev, started_ms, "http", slug, corr);
  http = vxstn_map();
  vxstn_map_set(http, "method",
                vxstn_str(NULL == method || '\0' == method[0] ? "GET" : method));
  {
    vxstn_val* hv = val_new(VXSTN_STR);
    hv->str = host;
    vxstn_map_set(http, "host", hv);
  }
  {
    vxstn_val* pv = val_new(VXSTN_STR);
    pv->str = path;
    vxstn_map_set(http, "path", pv);
  }
  vxstn_map_set(http, "status", vxstn_int(status));
  vxstn_map_set(http, "durationMs", vxstn_int(vxstn_now_ms() - started_ms));
  vxstn_map_set(http, "bytes", vxstn_int(bytes));
  vxstn_map_set(ev, "http", http);
  free(hostname);
  station_emit(st, ev);
}

void vxstn_emit_err(vxstn_station* st, const char* slug, const char* corr,
                    const char* code, const char* message) {
  vxstn_val* ev;
  vxstn_val* errv;
  char* scrubbed;
  if (NULL == st) {
    return;
  }
  ev = vxstn_map();
  ev_common(ev, vxstn_now_ms(), "error", slug, corr);
  errv = vxstn_map();
  if (NULL != code && '\0' != code[0]) {
    vxstn_map_set(errv, "code", vxstn_str(code));
  }
  /* The scrub keeps an upstream echo of a credential out of the event
   * stream (design 7 as revised: exact-value, no length floor). */
  scrubbed = broker_scrub(&st->broker, NULL == message ? "" : message);
  {
    vxstn_val* mv = val_new(VXSTN_STR);
    mv->str = scrubbed;
    vxstn_map_set(errv, "message", mv);
  }
  vxstn_map_set(ev, "err", errv);
  station_emit(st, ev);
}

void vxstn_emit_op(vxstn_station* st, const char* slug, const char* corr,
                   const char* entity, const char* op, const char* outcome,
                   int64_t duration_ms) {
  vxstn_val* ev;
  vxstn_val* opv;
  if (NULL == st || !op_close(st, corr)) {
    return;
  }
  ev = vxstn_map();
  ev_common(ev, vxstn_now_ms(), "op", slug, corr);
  opv = vxstn_map();
  vxstn_map_set(opv, "entity", vxstn_str(NULL == entity ? "" : entity));
  vxstn_map_set(opv, "op", vxstn_str(NULL == op ? "" : op));
  vxstn_map_set(opv, "outcome", vxstn_str(NULL == outcome ? "" : outcome));
  vxstn_map_set(opv, "durationMs", vxstn_int(duration_ms));
  vxstn_map_set(ev, "op", opv);
  station_emit(st, ev);
}

/* --- the query/observe surface --- */

vxstn_val* vxstn_events(vxstn_station* st) {
  vxstn_val* out = vxstn_list();
  size_t i;
  if (NULL == st) {
    return out;
  }
  for (i = 0; i < st->events.len; i++) {
    vxstn_list_push(out, vxstn_clone(st->events.ring[i]));
  }
  return out;
}

int vxstn_tap(vxstn_station* st, vxstn_tap_fn fn, void* ud) {
  vxstn_events_buf* eb;
  if (NULL == st || NULL == fn) {
    return -1;
  }
  eb = &st->events;
  if (eb->ntaps + 1 > eb->captaps) {
    eb->captaps = 0 == eb->captaps ? 4 : eb->captaps * 2;
    eb->taps = (vxstn_tap_entry*)realloc(eb->taps,
                                         eb->captaps * sizeof(vxstn_tap_entry));
  }
  eb->taps[eb->ntaps].fn = fn;
  eb->taps[eb->ntaps].ud = ud;
  eb->taps[eb->ntaps].id = ++eb->tapseq;
  eb->ntaps++;
  return eb->tapseq;
}

void vxstn_untap(vxstn_station* st, int tap_id) {
  vxstn_events_buf* eb;
  size_t i;
  if (NULL == st) {
    return;
  }
  eb = &st->events;
  for (i = 0; i < eb->ntaps; i++) {
    if (eb->taps[i].id == tap_id) {
      memmove(eb->taps + i, eb->taps + i + 1,
              (eb->ntaps - i - 1) * sizeof(vxstn_tap_entry));
      eb->ntaps--;
      return;
    }
  }
}

vxstn_val* vxstn_status(vxstn_station* st) {
  vxstn_val* out = vxstn_map();
  vxstn_val* plugins = vxstn_list();
  vxstn_val* events = vxstn_map();
  size_t i;
  vxstn_map_set(out, "mode", vxstn_str("solo"));
  vxstn_map_set(out, "profile",
                vxstn_str(NULL == st
                              ? ""
                              : vxstn_strval(vxstn_map_get(st->profile, "name"))));
  if (NULL != st) {
    for (i = 0; i < st->nplugins; i++) {
      vxstn_val* p = vxstn_map();
      /* Truncation is a PRESENTATION decision and it belongs here, in
         status(): name, api, the retained `slug` (equal to the api, and
         what `slug` always meant on this row), and the rung. */
      vxstn_map_set(p, "name", vxstn_str(st->plugins[i].name));
      vxstn_map_set(p, "api", vxstn_str(st->plugins[i].api));
      vxstn_map_set(p, "slug", vxstn_str(st->plugins[i].api));
      vxstn_map_set(p, "rung", vxstn_str(st->plugins[i].rung));
      vxstn_list_push(plugins, p);
    }
  }
  vxstn_map_set(out, "plugins", plugins);
  vxstn_map_set(events, "buffered", vxstn_int(NULL == st ? 0 : (int64_t)st->events.len));
  vxstn_map_set(events, "dropped", vxstn_int(NULL == st ? 0 : st->events.drops));
  vxstn_map_set(out, "events", events);
#ifdef VXSTN_ENV_ONLY
  /* Env-only, stated where an operator will read it (design 2.2). */
  vxstn_map_set(out, "secrets", vxstn_str("env-only"));
#endif
  return out;
}

vxstn_val* vxstn_plugins(vxstn_station* st) {
  vxstn_val* out = vxstn_list();
  size_t i;
  if (NULL == st) {
    return out;
  }
  /* One entry per LIVE INSTANCE, and EXHAUSTIVE: auto-tagged entries
     are NOT collapsed here, because inspection, health reporting and
     cleanup all need to enumerate the clients vxstn_create produced,
     which is exactly when you most want them. */
  for (i = 0; i < st->nplugins; i++) {
    vxstn_val* p = vxstn_map();
    vxstn_map_set(p, "name", vxstn_str(st->plugins[i].name));
    vxstn_map_set(p, "api", vxstn_str(st->plugins[i].api));
    /* Retained: it is the api, which is what `slug` always meant here,
       and dropping it would break every consumer for no gain while the
       two are equal for untagged instances. */
    vxstn_map_set(p, "slug", vxstn_str(st->plugins[i].api));
    vxstn_map_set(p, "descriptor", vxstn_clone(st->plugins[i].descriptor));
    vxstn_map_set(p, "rung", vxstn_str(st->plugins[i].rung));
    if (NULL != st->plugins[i].secretname[0]) {
      vxstn_map_set(p, "secretname", vxstn_str(st->plugins[i].secretname[0]));
    }
    vxstn_map_set(p, "warnings", vxstn_clone(st->plugins[i].warnings));
    vxstn_list_push(out, p);
  }
  return out;
}

vxstn_val* vxstn_descriptor_of(vxstn_station* st, const char* slug,
                               vxstn_error** err) {
  vxstn_plugin_entry* entry;
  if (NULL != err) {
    *err = NULL;
  }
  entry = NULL == st ? NULL : find_plugin(st, slug);
  if (NULL == entry) {
    vxstn_sb msg;
    size_t i;
    vxstn_sb_init(&msg);
    vxstn_sb_put(&msg, "unknown plugin \"");
    vxstn_sb_put(&msg, NULL == slug ? "" : slug);
    vxstn_sb_put(&msg, "\"; known: [");
    if (NULL != st) {
      for (i = 0; i < st->nplugins; i++) {
        if (0 < i) {
          vxstn_sb_put(&msg, ", ");
        }
        vxstn_sb_put(&msg, st->plugins[i].name);
      }
    }
    vxstn_sb_putc(&msg, ']');
    vxstn_seterr(err, "station_no_plugin", msg.buf);
    free(msg.buf);
    return NULL;
  }
  return vxstn_clone(entry->descriptor);
}

char* vxstn_canonical_descriptor(vxstn_station* st, const char* slug,
                                 vxstn_error** err) {
  vxstn_val* d = vxstn_descriptor_of(st, slug, err);
  char* out;
  if (NULL == d) {
    return NULL;
  }
  out = vxstn_canonical(d);
  vxstn_val_free(d);
  return out;
}

char* vxstn_redact(vxstn_station* st, const char* text) {
  if (NULL == st) {
    return vxstn_sdup(text);
  }
  return broker_scrub(&st->broker, NULL == text ? "" : text);
}

void vxstn_refresh_secrets(vxstn_station* st) {
  if (NULL != st) {
    broker_refresh(&st->broker);
  }
}

/* =========================================================================
 * The declarative front door (design station.md 6)
 *
 * "Write it once in station.json, get it where you need it." The
 * instance table comes from the resolved profile, the CONSTRUCTOR comes
 * from the factory table (voxgig_station_factory.c), and everything
 * between them - the feature merge, the order, the design 8.5 check,
 * the options - is composed here.
 *
 * THE C DIVERGENCE, stated once: there is no loader (design 5.4). An
 * api reaches the table through vxstn_provide and nothing else, and
 * `package` is warned about at open rather than imported. Everything
 * else in design 6 is here.
 * =========================================================================*/

static void alias_set(vxstn_station* st, const char* tag, const char* declared) {
  size_t i;
  for (i = 0; i < st->naliases; i++) {
    if (0 == strcmp(st->aliases[i].tag, tag)) {
      free(st->aliases[i].declared);
      st->aliases[i].declared = vxstn_sdup(declared);
      return;
    }
  }
  st->aliases = (vxstn_alias_entry*)realloc(
      st->aliases, (st->naliases + 1) * sizeof(vxstn_alias_entry));
  st->aliases[st->naliases].tag = vxstn_sdup(tag);
  st->aliases[st->naliases].declared = vxstn_sdup(declared);
  st->naliases++;
}

static void* client_get(vxstn_station* st, const char* name) {
  size_t i;
  for (i = 0; i < st->nclients; i++) {
    if (0 == strcmp(st->clients[i].name, name)) {
      return st->clients[i].client;
    }
  }
  return NULL;
}

static void client_set(vxstn_station* st, const char* name, void* client) {
  st->clients = (vxstn_client_entry*)realloc(
      st->clients, (st->nclients + 1) * sizeof(vxstn_client_entry));
  st->clients[st->nclients].name = vxstn_sdup(name);
  st->clients[st->nclients].client = client;
  st->nclients++;
}

/* Inverted binding (design 3.1): the plain options map a generated
   constructor already accepts, carrying the activation entry and the
   instance name station resolved before construction began.
   `instance` is OPTIONAL AND LEADING, so an existing
   vxstn_options(st, NULL, extra) call is unchanged.

   The station HANDLE does not ride the map, because a C value tree
   holds JSON and not pointers: the generated station feature binds to
   the ambient instance (vxstn_current) or to a handle the host gave it,
   which is what design 3.1 already says about C. Owned. */
/* The ref a caller names before construction: an explicit instance, or
   an `as` that is a full ref. A bare tag needs the SDK's api, and an
   invalid name is left for registration to refuse. Owned, or NULL. */
static char* named_ref(const char* instance, const vxstn_val* extra, const vxstn_val* entry) {
  const char* top = vxstn_strval(vxstn_getk(extra, "instance"));
  const char* given = vxstn_strval(vxstn_getk(entry, "instance"));
  const char* as = vxstn_strval(vxstn_getk(extra, "as"));
  const char* name = NULL;
  vxstn_error* err = NULL;
  char* ref;
  if ('\0' == as[0]) {
    as = vxstn_strval(vxstn_getk(entry, "as"));
  }
  if (NULL != instance && '\0' != instance[0]) {
    name = instance;
  } else if ('\0' != top[0]) {
    name = top;
  } else if ('\0' != given[0]) {
    name = given;
  } else if (NULL != strchr(as, '$')) {
    name = as;
  }
  if (NULL == name) {
    return NULL;
  }
  ref = vxstn_check_ref(name, &err);
  vxstn_error_free(err);
  return ref;
}

/* An entry of sdkgen's ordered list form of options.feature, by name. */
static bool feature_named(const vxstn_val* item, const char* name) {
  return vxstn_is_map(item) && 0 == strcmp(name, vxstn_strval(vxstn_map_get(item, "name")));
}

/* The caller's station entry, from either form of options.feature.
   Borrowed. */
static const vxstn_val* station_entry_of(const vxstn_val* feature) {
  size_t i;
  for (i = 0; vxstn_is_list(feature) && i < feature->len; i++) {
    if (feature_named(feature->items[i], "station")) {
      return feature->items[i];
    }
  }
  return vxstn_is_map(feature) ? vxstn_getk(feature, "station") : NULL;
}

/* sdkgen's ordered list form of options.feature, or a map, as a map
   without the entry named `skip`. Owned. */
static vxstn_val* feature_map_without(const vxstn_val* feature, const char* skip) {
  vxstn_val* out = vxstn_map();
  size_t i, k;
  for (k = 0; vxstn_is_map(feature) && k < feature->mlen; k++) {
    if (0 != strcmp(skip, feature->keys[k])) {
      vxstn_map_set(out, feature->keys[k], vxstn_clone(feature->vals[k]));
    }
  }
  for (i = 0; vxstn_is_list(feature) && i < feature->len; i++) {
    const vxstn_val* item = feature->items[i];
    const char* name = vxstn_strval(vxstn_map_get(item, "name"));
    vxstn_val* entry;
    if (!vxstn_is_map(item) || '\0' == name[0] || 0 == strcmp(skip, name)) {
      continue;
    }
    entry = vxstn_map();
    for (k = 0; k < item->mlen; k++) {
      if (0 != strcmp("name", item->keys[k])) {
        vxstn_map_set(entry, item->keys[k], vxstn_clone(item->vals[k]));
      }
    }
    vxstn_map_set(out, name, entry);
  }
  return out;
}

/* A list is init order as given, so station takes its pinned place
   itself: right after test, or first. Takes entry; owned. */
static vxstn_val* with_station(const vxstn_val* feature, vxstn_val* entry) {
  vxstn_val* out;
  vxstn_val* named;
  size_t i, k, seen = 0, at = 0;

  if (!vxstn_is_list(feature)) {
    out = vxstn_is_map(feature) ? vxstn_clone(feature) : vxstn_map();
    vxstn_map_set(out, "station", entry);
    return out;
  }
  for (i = 0; 0 == at && i < feature->len; i++) {
    if (!feature_named(feature->items[i], "station")) {
      seen++;
      at = feature_named(feature->items[i], "test") ? seen : 0;
    }
  }
  named = vxstn_map();
  vxstn_map_set(named, "name", vxstn_str("station"));
  for (k = 0; k < entry->mlen; k++) {
    if (0 != strcmp("name", entry->keys[k])) {
      vxstn_map_set(named, entry->keys[k], vxstn_clone(entry->vals[k]));
    }
  }
  vxstn_val_free(entry);

  out = vxstn_list();
  if (0 == at) {
    vxstn_list_push(out, named);
  }
  for (i = 0, seen = 0; i < feature->len; i++) {
    if (!feature_named(feature->items[i], "station")) {
      vxstn_list_push(out, vxstn_clone(feature->items[i]));
      if (++seen == at) {
        vxstn_list_push(out, named);
      }
    }
  }
  return out;
}

vxstn_val* vxstn_options(vxstn_station* st, const char* instance,
                         const vxstn_val* extra) {
  const vxstn_val* infeature = vxstn_getk(extra, "feature");
  const vxstn_val* prior = station_entry_of(infeature);
  char* ref = NULL == st ? NULL : named_ref(instance, extra, prior);
  vxstn_val* given = vxstn_map();
  vxstn_val* merged;
  vxstn_val* out;
  vxstn_val* entry = vxstn_is_map(prior) ? vxstn_clone(prior) : vxstn_map();
  size_t k;

  for (k = 0; vxstn_is_map(extra) && k < extra->mlen; k++) {
    if (0 == strcmp("as", extra->keys[k]) || 0 == strcmp("instance", extra->keys[k])) {
      vxstn_map_set(entry, extra->keys[k], vxstn_clone(extra->vals[k]));
    } else {
      vxstn_map_set(given, extra->keys[k], vxstn_clone(extra->vals[k]));
    }
  }
  merged = NULL != ref ? vxstn_instance_options(vxstn_block_for(st, ref), given) : vxstn_clone(given);
  vxstn_val_free(given);

  /* design 3.6: the credentials come out here, and wait for the
     registration the token names. */
  {
    char* api = NULL == ref ? NULL : vxstn_refapi(ref);
    const vxstn_factory* factory = NULL == api ? NULL : vxstn_factory_for(api);
    const vxstn_val* auth = NULL == factory ? NULL : vxstn_map_get(factory->descriptor, "auth");
    char* placeholder = NULL == ref ? vxstn_sdup("") : vxstn_placeholder(ref);
    vxstn_val* taken = NULL;
    out = vxstn_strip(auth, NULL != auth, merged, placeholder, NULL, &taken);
    if (NULL != st) {
      char* token = pending_add(st, taken, NULL != ref);
      vxstn_map_set(entry, "station", vxstn_str(token));
      free(token);
    } else {
      vxstn_val_free(taken);
    }
    free(placeholder);
    free(api);
  }
  vxstn_val_free(merged);
  free(ref);

  vxstn_map_set(entry, "active", vxstn_bool(true));
  if (NULL != instance && '\0' != instance[0]) {
    vxstn_map_set(entry, "instance", vxstn_str(instance));
  }
  vxstn_map_set(out, "feature", with_station(infeature, entry));
  return out;
}

/* Every DECLARED instance (design 6.1), sorted by name - a different
   question from vxstn_plugins(), and the answers differ routinely: a
   lazily-started instance is active and not yet live. Owned. */
vxstn_val* vxstn_instances(vxstn_station* st) {
  vxstn_val* out = vxstn_list();
  const vxstn_val* sdk;
  const char** names;
  size_t n, i;

  if (NULL == st) {
    return out;
  }
  sdk = vxstn_map_get(st->profile, "sdk");
  names = vxstn_sortedkeys(sdk, &n);
  for (i = 0; i < n; i++) {
    const vxstn_val* block = vxstn_map_get(sdk, names[i]);
    const vxstn_val* activev = vxstn_map_get(block, "active");
    const vxstn_plugin_entry* live = find_plugin(st, names[i]);
    char* api = vxstn_refapi(names[i]);
    vxstn_val* row = vxstn_map();
    vxstn_map_set(row, "name", vxstn_str(names[i]));
    vxstn_map_set(row, "api", vxstn_str(api));
    /* `active: false` means BARRED FROM RUNNING - a declaration that
       stays in the file and here while being refused a client. */
    vxstn_map_set(row, "active",
                  vxstn_bool(!(NULL != activev && VXSTN_BOOL == activev->kind &&
                               !activev->b)));
    vxstn_map_set(row, "live", vxstn_bool(NULL != live));
    vxstn_map_set(row, "rung", vxstn_str(NULL == live ? "none" : live->rung));
    vxstn_map_set(row, "block", vxstn_clone(block));
    vxstn_list_push(out, row);
    free(api);
  }
  free(names);
  return out;
}

/* THE IMPLICIT STATION ENTRY, added for ORDERING ONLY. `station` is
   never in `merged` - feature.station is reserved and rejected at
   validation (8.4) - so without it vxstn_check_pin finds no station row
   and is a PERMANENT NO-OP: a constraint like
   `retry.order.after: "station"` would be treated as vacuous rather than
   rejected. `merged` itself stays the user's own merge result. */
static vxstn_val* order_pinned(const vxstn_val* merged, vxstn_error** err) {
  vxstn_val* fororder = vxstn_clone(merged);
  vxstn_val* stationentry = vxstn_map();
  vxstn_val* ordered;
  vxstn_error* perr;

  vxstn_map_set(stationentry, "active", vxstn_bool(true));
  vxstn_map_set(fororder, "station", stationentry);
  ordered = vxstn_resolve_order(fororder, err);
  vxstn_val_free(fororder);
  if (NULL == ordered) {
    return NULL;
  }
  perr = vxstn_check_pin(ordered);
  if (NULL != perr) {
    if (NULL != err) {
      *err = perr;
    } else {
      vxstn_error_free(perr);
    }
    vxstn_val_free(ordered);
    return NULL;
  }
  return ordered;
}

/* The merged, ordered feature set for one instance, WITH PROVENANCE
   (design 8.7): which config level set each value. Provenance is the
   half that makes a fleet view usable rather than merely correct - at
   26 instances "why is retry off here" is the question, and a merged
   map alone cannot answer it.

   Returns { ordered: [name...], merged, from }, owned, or NULL + *err
   (station_feature_order) when the order cannot be resolved. */
vxstn_val* vxstn_features_of(vxstn_station* st, const char* name, vxstn_error** err) {
  const char* ref;
  char* api;
  const vxstn_val* profiles;
  const vxstn_val* base;
  const vxstn_val* overlay = NULL;
  const char* pname;
  vxstn_val* sources;
  vxstn_val* from = vxstn_map();
  vxstn_val* merged;
  const vxstn_val* budget;
  vxstn_val* ordered;
  vxstn_val* names;
  vxstn_val* out;
  char* levels[6];
  size_t i, j, k;

  if (NULL != err) {
    *err = NULL;
  }
  ref = vxstn_declared_ref(st, name);
  api = vxstn_refapi(ref);
  pname = NULL == st ? "default" : vxstn_strval(vxstn_map_get(st->profile, "name"));
  profiles = NULL == st ? NULL : vxstn_getk(st->raw, "profiles");
  base = vxstn_getk(profiles, "default");
  if (0 != strcmp("default", pname)) {
    overlay = vxstn_getk(profiles, pname);
  }

  /* One label per source, in design 3.3's order. */
  levels[0] = vxstn_sdup("default.feature");
  levels[1] = vxstn_sdup("default.api");
  levels[2] = vxstn_sdup("default.sdk");
  for (i = 0; i < 3; i++) {
    static const char* const TAIL[3] = {".feature", ".api", ".sdk"};
    vxstn_sb sb;
    vxstn_sb_init(&sb);
    vxstn_sb_put(&sb, pname);
    vxstn_sb_put(&sb, TAIL[i]);
    levels[3 + i] = sb.buf;
  }

  sources = vxstn_feature_sources(base, overlay, api, ref);

  /* LAST WRITER PER (feature, key) WINS, and the level that wrote it is
     what `from` records. */
  for (i = 0; i < sources->len && i < 6; i++) {
    const vxstn_val* src = sources->items[i];
    if (!vxstn_is_map(src)) {
      continue;
    }
    for (j = 0; j < src->mlen; j++) {
      const vxstn_val* entry = src->vals[j];
      vxstn_val* keys;
      if (!vxstn_is_map(entry)) {
        continue;
      }
      keys = vxstn_map_get(from, src->keys[j]);
      if (!vxstn_is_map(keys)) {
        keys = vxstn_map();
        vxstn_map_set(from, src->keys[j], keys);
      }
      for (k = 0; k < entry->mlen; k++) {
        vxstn_map_set(keys, entry->keys[k], vxstn_str(levels[i]));
      }
    }
  }

  merged = vxstn_merge_features(sources);
  vxstn_val_free(sources);
  for (i = 0; i < 6; i++) {
    free(levels[i]);
  }

  /* design 16's policy budget: rps/concurrency ceilings ride "the SDK
     `ratelimit` feature, configured by station". Composed HERE, into
     the merged map every consumer reads, rather than patched in at
     construction alone - so vxstn_build orders it with the ordinary
     constraint-and-band rules, vxstn_check's 8.5 pass catches a budget
     on an SDK with no ratelimit feature as station_feature_unknown
     rather than a setting that quietly did nothing, and the fleet view
     answers "is ratelimit on?" truthfully.

     `rps` maps to the token bucket's refill `rate` (per second - the
     same unit); `concurrency` to its capacity `burst`, the number of
     requests that can be in flight from a full bucket. POLICY WINS over
     a `feature.ratelimit` config entry on the keys it sets - it is
     enforcement, not a default - and other tuning keys survive beside
     it. */
  budget = vxstn_getk(vxstn_getk(vxstn_block_for(st, name), "policy"), "budget");
  if (vxstn_is_map(budget)) {
    const vxstn_val* prior = vxstn_map_get(merged, "ratelimit");
    vxstn_val* entry = vxstn_is_map(prior) ? vxstn_clone(prior) : vxstn_map();
    vxstn_val* keys = vxstn_map_get(from, "ratelimit");
    const vxstn_val* rps = vxstn_getk(budget, "rps");
    const vxstn_val* concurrency = vxstn_getk(budget, "concurrency");
    if (!vxstn_is_map(keys)) {
      keys = vxstn_map();
      vxstn_map_set(from, "ratelimit", keys);
    }
    vxstn_map_set(entry, "active", vxstn_bool(true));
    vxstn_map_set(keys, "active", vxstn_str("policy.budget"));
    if (NULL != rps) {
      vxstn_map_set(entry, "rate", vxstn_clone(rps));
      vxstn_map_set(keys, "rate", vxstn_str("policy.budget"));
    }
    if (NULL != concurrency) {
      vxstn_map_set(entry, "burst", vxstn_clone(concurrency));
      vxstn_map_set(keys, "burst", vxstn_str("policy.budget"));
    }
    vxstn_map_set(merged, "ratelimit", entry);
  }

  ordered = order_pinned(merged, err);
  free(api);
  if (NULL == ordered) {
    vxstn_val_free(merged);
    vxstn_val_free(from);
    return NULL;
  }

  names = vxstn_list();
  for (i = 0; i < ordered->len; i++) {
    vxstn_list_push(names,
                    vxstn_str(vxstn_strval(vxstn_map_get(ordered->items[i], "name"))));
  }
  vxstn_val_free(ordered);

  out = vxstn_map();
  vxstn_map_set(out, "ordered", names);
  vxstn_map_set(out, "merged", merged);
  vxstn_map_set(out, "from", from);
  return out;
}

/* The fleet feature view: instance x feature, effective options, and
   which config level set each (design 8.7).

   The filter is either a STRING - shorthand for "this instance or this
   api", loose - or a map { instance?, api?, feature? }. Only the map
   form can express the question the view exists for: {feature:
   "debug"}, "is debug on anywhere?", the one that is twenty greps
   today. Owned. */
vxstn_val* vxstn_features(vxstn_station* st, const vxstn_val* filter) {
  vxstn_val* out = vxstn_list();
  vxstn_val* rows;
  const char* want_instance = NULL;
  const char* want_api = NULL;
  const char* want_feature = NULL;
  bool loose = false;
  size_t i;

  if (NULL == st) {
    return out;
  }
  if (vxstn_is_str(filter)) {
    want_instance = filter->str;
    want_api = filter->str;
    loose = true;
  } else if (vxstn_is_map(filter)) {
    const vxstn_val* v = vxstn_getk(filter, "instance");
    want_instance = vxstn_is_str(v) ? v->str : NULL;
    v = vxstn_getk(filter, "api");
    want_api = vxstn_is_str(v) ? v->str : NULL;
    v = vxstn_getk(filter, "feature");
    want_feature = vxstn_is_str(v) ? v->str : NULL;
  }

  rows = vxstn_instances(st);
  for (i = 0; i < rows->len; i++) {
    const char* name = vxstn_strval(vxstn_map_get(rows->items[i], "name"));
    const char* api = vxstn_strval(vxstn_map_get(rows->items[i], "api"));
    vxstn_val* resolved;
    vxstn_val* row;

    if (loose) {
      if (NULL != want_instance && 0 != strcmp(name, want_instance) &&
          0 != strcmp(api, want_api)) {
        continue;
      }
    } else {
      if (NULL != want_instance && 0 != strcmp(name, want_instance) &&
          0 != strcmp(api, want_instance)) {
        continue;
      }
      if (NULL != want_api && 0 != strcmp(api, want_api)) {
        continue;
      }
    }

    resolved = vxstn_features_of(st, name, NULL);
    if (NULL == resolved) {
      continue;
    }

    /* `feature` filters the ROWS, not the instances: an instance that
       does not carry the named feature is not part of the answer, and
       the rows that remain are narrowed to it, so the view answers
       "where is debug on, and with what" rather than "here is
       everything, go and look". */
    if (NULL != want_feature) {
      const vxstn_val* merged = vxstn_map_get(resolved, "merged");
      const vxstn_val* hit = vxstn_map_get(merged, want_feature);
      vxstn_val* narrowed;
      vxstn_val* onemerged;
      vxstn_val* onefrom;
      const vxstn_val* ordered;
      const vxstn_val* fromall;
      size_t j;
      if (NULL == hit) {
        vxstn_val_free(resolved);
        continue;
      }
      narrowed = vxstn_list();
      ordered = vxstn_map_get(resolved, "ordered");
      for (j = 0; NULL != ordered && j < ordered->len; j++) {
        if (0 == strcmp(want_feature, vxstn_strval(ordered->items[j]))) {
          vxstn_list_push(narrowed, vxstn_str(want_feature));
        }
      }
      onemerged = vxstn_map();
      vxstn_map_set(onemerged, want_feature, vxstn_clone(hit));
      onefrom = vxstn_map();
      fromall = vxstn_map_get(vxstn_map_get(resolved, "from"), want_feature);
      vxstn_map_set(onefrom, want_feature,
                    vxstn_is_map(fromall) ? vxstn_clone(fromall) : vxstn_map());
      vxstn_val_free(resolved);
      resolved = vxstn_map();
      vxstn_map_set(resolved, "ordered", narrowed);
      vxstn_map_set(resolved, "merged", onemerged);
      vxstn_map_set(resolved, "from", onefrom);
    }

    row = vxstn_map();
    vxstn_map_set(row, "instance", vxstn_str(name));
    vxstn_map_set(row, "api", vxstn_str(api));
    vxstn_map_set(row, "ordered", vxstn_clone(vxstn_map_get(resolved, "ordered")));
    vxstn_map_set(row, "merged", vxstn_clone(vxstn_map_get(resolved, "merged")));
    vxstn_map_set(row, "from", vxstn_clone(vxstn_map_get(resolved, "from")));
    vxstn_val_free(resolved);
    vxstn_list_push(out, row);
  }
  vxstn_val_free(rows);
  return out;
}

/* The lowest positive integer tag not already taken, by a LIVE instance
   or a DECLARED one.

   THE REGISTRY ALONE IS NOT ENOUGH: a profile may declare `stripe$1`,
   and until something constructs it the registry says false - so
   vxstn_create("stripe$prod") would take that identity, vxstn_instances
   would report the declared `stripe$1` as live with the wrong client,
   and a later vxstn_sdk("stripe$1") would fail station_bound_twice
   against a binding that was never its own. Declaration reserves the
   name whether or not it has been built. Owned. */
char* vxstn_autotag(vxstn_station* st, const char* name) {
  char* api = vxstn_refapi(name);
  const vxstn_val* sdk = NULL == st ? NULL : vxstn_map_get(st->profile, "sdk");
  long n;
  for (n = 1;; n++) {
    vxstn_sb sb;
    vxstn_sb_init(&sb);
    vxstn_sb_put(&sb, api);
    vxstn_sb_putc(&sb, '$');
    vxstn_sb_putf(&sb, "%ld", n);
    if (NULL == find_plugin(st, sb.buf) && NULL == vxstn_map_get(sdk, sb.buf)) {
      free(api);
      return sb.buf;
    }
    free(sb.buf);
  }
}

/* design 6.2's paths, in order of preference - and in C there are TWO,
   not three: the registered factory, then the error. THE MESSAGE NAMES
   ONLY THE REMEDIES THIS PORT OFFERS, and says that `package` is not
   honoured here: a message telling a C user to set `api.<slug>.package`
   is a message that sends them down a road with no end. Borrowed, or
   NULL + *err. */
const vxstn_factory* vxstn_resolve_factory(vxstn_station* st, const char* api,
                                           const vxstn_val* block,
                                           vxstn_error** err) {
  const vxstn_factory* direct = vxstn_factory_for(api);
  vxstn_sb msg;
  (void)st;
  (void)block;

  if (NULL != err) {
    *err = NULL;
  }
  if (NULL != direct) {
    return direct;
  }

  vxstn_sb_init(&msg);
  vxstn_sb_put(&msg, "no factory for api \"");
  vxstn_sb_put(&msg, NULL == api ? "" : api);
  vxstn_sb_put(&msg, "\"; link the generated package and call vxstn_provide(\"");
  vxstn_sb_put(&msg, NULL == api ? "" : api);
  vxstn_sb_put(&msg, "\", ...) before the first vxstn_sdk() - the c port has no "
                     "runtime module loading, so `api.");
  vxstn_sb_put(&msg, NULL == api ? "" : api);
  vxstn_sb_put(&msg, ".package` is not honoured here (§6.3)");
  vxstn_seterr(err, "station_no_factory", msg.buf);
  free(msg.buf);
  return NULL;
}

/* The shared construction path behind vxstn_sdk and vxstn_create.
   `as` is the ASSIGNED tag (vxstn_create's) or NULL. */
static void* build(vxstn_station* st, const char* name, const char* as,
                   const vxstn_val* overrides, vxstn_error** err) {
  const vxstn_val* sdk;
  const vxstn_val* block;
  const vxstn_val* activev;
  const vxstn_factory* entry;
  vxstn_val* resolved;
  vxstn_val* merged;
  vxstn_val* faults;
  vxstn_val* ordered;
  vxstn_val* composed;
  vxstn_val* feature;
  vxstn_val* opts;
  vxstn_val* options;
  const vxstn_val* given;
  char* api;
  void* client;
  size_t i;

  if (NULL != err) {
    *err = NULL;
  }
  if (NULL == st || st->closed) {
    vxstn_seterr(err, "station_no_plugin", "station is closed");
    return NULL;
  }

  sdk = vxstn_map_get(st->profile, "sdk");
  block = vxstn_map_get(sdk, name);
  if (NULL == block) {
    const char** declared;
    size_t n;
    vxstn_sb msg;
    declared = vxstn_sortedkeys(sdk, &n);
    vxstn_sb_init(&msg);
    vxstn_sb_put(&msg, "no declared instance \"");
    vxstn_sb_put(&msg, NULL == name ? "" : name);
    vxstn_sb_put(&msg, "\"; declared: [");
    for (i = 0; i < n; i++) {
      vxstn_sb_put(&msg, 0 == i ? "" : ", ");
      vxstn_sb_put(&msg, declared[i]);
    }
    vxstn_sb_put(&msg, "]");
    vxstn_seterr(err, "station_no_instance", msg.buf);
    free(msg.buf);
    free(declared);
    return NULL;
  }

  activev = vxstn_map_get(block, "active");
  if (NULL != activev && VXSTN_BOOL == activev->kind && !activev->b) {
    vxstn_sb msg;
    vxstn_sb_init(&msg);
    vxstn_sb_put(&msg, "instance \"");
    vxstn_sb_put(&msg, name);
    vxstn_sb_put(&msg, "\" is declared with `active: false`, which bars it from "
                       "running while keeping it visible in instances()");
    vxstn_seterr(err, "station_instance_inactive", msg.buf);
    free(msg.buf);
    return NULL;
  }

  api = vxstn_refapi(name);
  entry = vxstn_resolve_factory(st, api, block, err);
  free(api);
  if (NULL == entry) {
    return NULL;
  }

  resolved = vxstn_features_of(st, name, err);
  if (NULL == resolved) {
    return NULL;
  }

  /* design 8.5 VALIDATES HERE, not only in vxstn_check: the schema
     arrives with the factory, and EVERY path to a constructor comes
     through this line. Per-call features are the last source of the
     8.3 merge (3.3 step 9), so they are checked with the rest. */
  given = vxstn_getk(overrides, "feature");
  {
    vxstn_val* sources = vxstn_list();
    vxstn_list_push(sources, vxstn_clone(vxstn_map_get(resolved, "merged")));
    vxstn_list_push(sources, feature_map_without(given, "station"));
    merged = vxstn_merge_features(sources);
    vxstn_val_free(sources);
  }
  faults = vxstn_check_features(merged, entry->descriptor);
  if (0 < faults->len) {
    vxstn_sb msg;
    vxstn_sb_init(&msg);
    for (i = 0; i < faults->len; i++) {
      vxstn_sb_put(&msg, 0 == i ? "" : "; ");
      vxstn_sb_put(&msg, vxstn_strval(vxstn_map_get(faults->items[i], "message")));
    }
    vxstn_seterr(err, vxstn_strval(vxstn_map_get(faults->items[0], "code")), msg.buf);
    free(msg.buf);
    vxstn_val_free(faults);
    vxstn_val_free(merged);
    vxstn_val_free(resolved);
    return NULL;
  }
  vxstn_val_free(faults);

  /* design 8.4: compose the merged features into the ORDERED ARRAY FORM
     and hand it to the constructor; a generated make_options sorts a map
     by name, so the resolver orders the call's features with the rest.
     Station's own entry is composed AFTER the user merge and always
     wins, which is why `station` is dropped here and re-added by
     vxstn_options: a config file that can switch off the component
     reading it is not a surface, it is a trap. A caller's own per-call
     entry rides through. */
  ordered = order_pinned(merged, err);
  vxstn_val_free(merged);
  if (NULL == ordered) {
    vxstn_val_free(resolved);
    return NULL;
  }
  composed = vxstn_compose_features(ordered);
  vxstn_val_free(ordered);

  feature = vxstn_list();
  for (i = 0; i < composed->len; i++) {
    if (!feature_named(composed->items[i], "station")) {
      vxstn_list_push(feature, vxstn_clone(composed->items[i]));
    }
  }
  vxstn_val_free(composed);
  if (vxstn_is_map(station_entry_of(given))) {
    vxstn_val* own = vxstn_clone(station_entry_of(given));
    vxstn_map_set(own, "name", vxstn_str("station"));
    vxstn_list_push(feature, own);
  }

  opts = vxstn_instance_options(block, overrides);
  vxstn_map_set(opts, "feature", feature);

  /* THE ALIAS IS RECORDED, NOT THE FIELDS (design 5.3). Carrying the
     declared `secret` through the feature options and stopping there
     leaves `policy`, `base` and everything else behind, so an
     auto-tagged client silently loses its declared instance's HOSTS
     ALLOWLIST and falls back to the wider api-level one. Recording what
     the tag STANDS FOR is one rule that every lookup already goes
     through. Only when the tag was ASSIGNED: a caller naming its own is
     naming an instance, not aliasing one. */
  if (NULL != as && 0 != strcmp(as, name)) {
    alias_set(st, as, name);
  }

  /* NO `extend` SEAM IN C. The dynamic ports carry the adapter on
     `extend` so that an SDK generated BEFORE the station feature still
     gets bound; a C SDK has no runtime composition to carry it with, so
     the declarative path requires a regenerated SDK that carries
     feature/station.c - which is the same requirement the imperative
     path already has here. The activation entry below is what that
     feature reads. */
  options = vxstn_options(st, NULL == as ? name : as, opts);
  vxstn_val_free(opts);
  vxstn_val_free(resolved);

  /* The instance name reaches the adapter the same way it does on the
     imperative path, so registration has one spelling (design 7.5). */
  client = entry->construct(options, entry->ud);
  vxstn_val_free(options);
  return client;
}

/* The instance, constructed on first call and CACHED: same name, same
   object. That caching is what makes "get it where you need it" a real
   instruction - call it in a request handler, in a worker, in a test,
   and the first call pays construction while the rest are a lookup.
   SYNCHRONOUS, like every other seam in this port. */
void* vxstn_sdk(vxstn_station* st, const char* name, vxstn_error** err) {
  void* cached;
  void* client;
  if (NULL != err) {
    *err = NULL;
  }
  if (NULL == st || NULL == name) {
    vxstn_seterr(err, "station_no_plugin", "no station");
    return NULL;
  }
  cached = client_get(st, name);
  if (NULL != cached) {
    return cached;
  }
  client = build(st, name, NULL, NULL, err);
  if (NULL == client) {
    return NULL;
  }
  client_set(st, name, client);
  return client;
}

/* An UNCACHED client from the same resolved config plus overrides, for
   the case that genuinely wants a distinct one - a per-request
   credential scope, a test double. Deliberately the longer name.

   It registers under an AUTO-ASSIGNED TAG, because registration is per
   instance and station_bound_twice fires on a second binding of one
   name: a second vxstn_create("stripe") would otherwise fail, which is
   exactly the per-request case this exists for. The SECRET NAME does
   not follow the assigned tag - it resolves from the DECLARED instance
   the tag was assigned under, so every client of one instance shares
   one broker cache entry (design 5.3). */
void* vxstn_create(vxstn_station* st, const char* name, const vxstn_val* overrides,
                   vxstn_error** err) {
  char* as;
  void* client;
  if (NULL != err) {
    *err = NULL;
  }
  if (NULL == st || NULL == name) {
    vxstn_seterr(err, "station_no_plugin", "no station");
    return NULL;
  }
  as = vxstn_autotag(st, name);
  client = build(st, name, as, overrides, err);
  free(as);
  return client;
}

/* Eagerly validate and construct every ACTIVE declared instance - for
   CI (design 6.6). The point is to turn availability errors, which are
   deliberately deferred to first use, into ONE failure at a moment
   somebody is watching. Returns { ok: [name...], failed: [{name, code,
   message}] }, owned. */
vxstn_val* vxstn_check(vxstn_station* st) {
  vxstn_val* out = vxstn_map();
  vxstn_val* ok = vxstn_list();
  vxstn_val* failed = vxstn_list();
  vxstn_val* rows;
  size_t i;

  if (NULL == st) {
    vxstn_map_set(out, "ok", ok);
    vxstn_map_set(out, "failed", failed);
    return out;
  }

  rows = vxstn_instances(st);
  for (i = 0; i < rows->len; i++) {
    const char* name = vxstn_strval(vxstn_map_get(rows->items[i], "name"));
    const char* api = vxstn_strval(vxstn_map_get(rows->items[i], "api"));
    const vxstn_val* activev = vxstn_map_get(rows->items[i], "active");
    const vxstn_factory* entry;
    vxstn_error* err = NULL;
    vxstn_val* resolved;

    if (NULL != activev && VXSTN_BOOL == activev->kind && !activev->b) {
      continue;
    }

    /* design 8.5 runs FIRST and needs no construction: the schema
       arrives with the factory, not with a live client, so a feature
       typo is a CI failure rather than a setting that quietly did
       nothing in production. */
    entry = vxstn_factory_for(api);
    resolved = vxstn_features_of(st, name, &err);
    if (NULL == resolved) {
      vxstn_val* row = vxstn_map();
      vxstn_map_set(row, "name", vxstn_str(name));
      vxstn_map_set(row, "code", vxstn_str(NULL == err ? "" : err->code));
      vxstn_map_set(row, "message", vxstn_str(NULL == err ? "" : err->message));
      vxstn_list_push(failed, row);
      vxstn_error_free(err);
      continue;
    }
    if (NULL != entry) {
      vxstn_val* faults =
          vxstn_check_features(vxstn_map_get(resolved, "merged"), entry->descriptor);
      if (0 < faults->len) {
        vxstn_sb msg;
        vxstn_val* row = vxstn_map();
        size_t j;
        vxstn_sb_init(&msg);
        for (j = 0; j < faults->len; j++) {
          vxstn_sb_put(&msg, 0 == j ? "" : "; ");
          vxstn_sb_put(&msg, vxstn_strval(vxstn_map_get(faults->items[j], "message")));
        }
        vxstn_map_set(row, "name", vxstn_str(name));
        vxstn_map_set(row, "code",
                      vxstn_str(vxstn_strval(vxstn_map_get(faults->items[0], "code"))));
        vxstn_map_set(row, "message", vxstn_str(msg.buf));
        free(msg.buf);
        vxstn_list_push(failed, row);
        vxstn_val_free(faults);
        vxstn_val_free(resolved);
        continue;
      }
      vxstn_val_free(faults);
    }
    vxstn_val_free(resolved);

    if (NULL == vxstn_sdk(st, name, &err)) {
      vxstn_val* row = vxstn_map();
      vxstn_map_set(row, "name", vxstn_str(name));
      vxstn_map_set(row, "code", vxstn_str(NULL == err ? "" : err->code));
      vxstn_map_set(row, "message", vxstn_str(NULL == err ? "" : err->message));
      vxstn_list_push(failed, row);
      vxstn_error_free(err);
      continue;
    }
    vxstn_list_push(ok, vxstn_str(name));
  }
  vxstn_val_free(rows);

  vxstn_map_set(out, "ok", ok);
  vxstn_map_set(out, "failed", failed);
  return out;
}

/* Batch-resolve secrets (design 5.5). With no argument it warms the
   ACTIVE declared instances only, because reaching for a credential
   belonging to a disabled integration is the wrong default;
   vxstn_warm(st, names) warms exactly what it is given, inactive
   included, because an explicit name is an explicit request.

   NO ASYNC IDIOM IN C, so this resolves SERIALLY over the DEDUPLICATED
   secret names rather than concurrently - the deduplication is the half
   that matters here, since the broker's cache is keyed by secret name
   and several instances sharing one api-level `secret` must cost one
   read, not several. README.md says so.

   THE REGISTRY IS THE AUTHORITY: a name nobody declared or registered
   is a MISS, not a lookup - a wider fallback would let a typo like
   `stripe$prodd` derive a secret name, call the provider, and report a
   nonexistent instance `warmed` off a shared api-level credential.
   Returns { warmed, missed }, both sorted. Owned. */
vxstn_val* vxstn_warm(vxstn_station* st, const vxstn_val* names) {
  vxstn_val* out = vxstn_map();
  vxstn_val* warmed = vxstn_list();
  vxstn_val* missed = vxstn_list();
  vxstn_val* wanted = vxstn_list();
  vxstn_val* plan = vxstn_map(); /* secret name -> [instance name...] */
  size_t i, j;

  if (NULL == st) {
    vxstn_map_set(out, "warmed", warmed);
    vxstn_map_set(out, "missed", missed);
    vxstn_val_free(wanted);
    vxstn_val_free(plan);
    return out;
  }

  if (vxstn_is_list(names)) {
    for (i = 0; i < names->len; i++) {
      vxstn_list_push(wanted, vxstn_clone(names->items[i]));
    }
  } else {
    vxstn_val* rows = vxstn_instances(st);
    for (i = 0; i < rows->len; i++) {
      const vxstn_val* activev = vxstn_map_get(rows->items[i], "active");
      if (NULL != activev && VXSTN_BOOL == activev->kind && !activev->b) {
        continue;
      }
      vxstn_list_push(wanted,
                      vxstn_str(vxstn_strval(vxstn_map_get(rows->items[i], "name"))));
    }
    vxstn_val_free(rows);
  }

  for (i = 0; i < wanted->len; i++) {
    const char* name = vxstn_strval(wanted->items[i]);
    const vxstn_plugin_entry* live = find_plugin(st, name);
    const vxstn_val* block = vxstn_getk(vxstn_map_get(st->profile, "sdk"), name);
    char* secretname;
    vxstn_val* group;

    if (NULL == live && NULL == block) {
      vxstn_list_push(missed, vxstn_str(name));
      continue;
    }
    /* R2 runs no chain here, and solo has no proxy to hold its grant. */
    {
      const vxstn_val* resolve = vxstn_getk(vxstn_block_for(st, name), "resolve");
      if ((NULL != live && 0 == strcmp(live->rung, "R2")) ||
          (vxstn_is_str(resolve) && 0 == strcmp(resolve->str, "proxy"))) {
        vxstn_list_push(missed, vxstn_str(name));
        continue;
      }
    }
    /* A hoisted credential answers for its own instance alone, so it
       stays out of the lookup a secret name shares. */
    if (broker_hoisted(&st->broker, name, 0)) {
      vxstn_list_push(warmed, vxstn_str(name));
      continue;
    }
    secretname = NULL != live && NULL != live->secretname[0] ? vxstn_sdup(live->secretname[0])
                                                             : warm_secretname(st, name);
    group = vxstn_map_get(plan, secretname);
    if (!vxstn_is_list(group)) {
      group = vxstn_list();
      vxstn_map_set(plan, secretname, group);
    }
    vxstn_list_push(group, vxstn_str(name));
    free(secretname);
  }

  /* One resolution per DISTINCT secret name; the per-instance results
     are mapped back afterwards so the reported shape is unchanged. */
  for (i = 0; i < plan->mlen; i++) {
    const vxstn_val* group = plan->vals[i];
    const char* first = vxstn_strval(group->items[0]);
    vxstn_error* err = NULL;
    bool got = NULL != broker_value(&st->broker, first, plan->keys[i], 0, &err);
    vxstn_error_free(err);
    for (j = 0; j < group->len; j++) {
      vxstn_list_push(got ? warmed : missed, vxstn_clone(group->items[j]));
    }
  }
  vxstn_val_free(wanted);
  vxstn_val_free(plan);

  /* Both sorted: a stable answer is what a fleet report needs. */
  {
    vxstn_val* lists[2];
    lists[0] = warmed;
    lists[1] = missed;
    for (i = 0; i < 2; i++) {
      size_t a;
      for (a = 1; a < lists[i]->len; a++) {
        vxstn_val* cur = lists[i]->items[a];
        size_t k = a;
        while (0 < k && 0 < strcmp(vxstn_strval(lists[i]->items[k - 1]),
                                   vxstn_strval(cur))) {
          lists[i]->items[k] = lists[i]->items[k - 1];
          k--;
        }
        lists[i]->items[k] = cur;
      }
    }
  }

  vxstn_map_set(out, "warmed", warmed);
  vxstn_map_set(out, "missed", missed);
  return out;
}

bool vxstn_repo_scoped(vxstn_station* st) { return NULL != st && st->repo_scoped; }
