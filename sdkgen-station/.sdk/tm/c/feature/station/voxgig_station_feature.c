/* voxgig/station - feature management (design station.md 8): the
 * three-level merge, the constraint-and-band resolver, and the
 * descriptor-derived checker.
 *
 * The resolver is written to voxgig/plugin's 7 semantics so plugin can
 * extract it - one of the pieces the joint plan means by "station
 * builds natively to plugin's semantics".
 *
 * Pure data in, data out: no station handle, no SDK, nothing to
 * construct. That is what lets the corpus pin it (the `feature`
 * section) rather than leaving it to the integration suites.
 *
 * A port of typescript/src/feature.ts, which is canonical.
 */

#if !defined(_POSIX_C_SOURCE) && !defined(_GNU_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "voxgig_station.h"

#include "voxgig_station_int.h"

#include "order.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Reserved on a feature entry: not options, and never passed through to
 * the SDK's own option map. */
const char* const VXSTN_RESERVED_KEYS[] = {"active", "order", NULL};

static bool reservedkey(const char* key) {
  size_t i;
  for (i = 0; NULL != VXSTN_RESERVED_KEYS[i]; i++) {
    if (0 == strcmp(VXSTN_RESERVED_KEYS[i], key)) {
      return true;
    }
  }
  return false;
}

/* =========================================================================
 * design 8.3 - the merge
 * =========================================================================*/

/* `feature` is the ONE key where design 3.3's shallow-per-key rule is
 * wrong: composition is the entire point, a fleet default plus a
 * per-instance tweak. So it is a TWO-LEVEL merge - per feature name,
 * then per option key - AND NO DEEPER. A map-valued option REPLACES
 * wholesale, which is what `{"$MERGE": {"deep": 2}}` states and what a
 * port defaulting to a deep merge would silently get wrong.
 *
 * NO DEFAULTS ARE SYNTHESIZED HERE - the caller passes RAW blocks. An
 * entry mentioned at one level with only a tuning key must NOT
 * synthesize `active` and switch on a feature a broader level turned
 * off. That is the design 3.3 defect one level down. Owned. */
vxstn_val* vxstn_merge_features(const vxstn_val* sources) {
  vxstn_val* out = vxstn_map();
  size_t s;

  if (!vxstn_is_list(sources)) {
    return out;
  }
  for (s = 0; s < sources->len; s++) {
    const vxstn_val* src = sources->items[s];
    size_t i;
    if (!vxstn_is_map(src)) {
      continue;
    }
    for (i = 0; i < src->mlen; i++) {
      const char* name = src->keys[i];
      const vxstn_val* entry = src->vals[i];
      vxstn_val* prior;
      vxstn_val* merged;
      size_t k;

      if (!vxstn_is_map(entry)) {
        vxstn_map_set(out, name, vxstn_clone(entry));
        continue;
      }

      /* Per option key, and NOT deeper. */
      prior = vxstn_map_get(out, name);
      merged = vxstn_is_map(prior) ? vxstn_clone(prior) : vxstn_map();
      for (k = 0; k < entry->mlen; k++) {
        vxstn_map_set(merged, entry->keys[k], vxstn_clone(entry->vals[k]));
      }
      vxstn_map_set(out, name, merged);
    }
  }
  return out;
}

/* The six sources for one instance, in design 3.3's order extended by
 * the profile level:
 *
 *   1 base.feature            4 overlay.feature
 *   2 base.api[<api>].feature 5 overlay.api[<api>].feature
 *   3 base.sdk[<ref>].feature 6 overlay.sdk[<ref>].feature
 *
 * PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and within a profile
 * the narrower block wins - the same principle as design 3.3, one level
 * down. Assembled here rather than at the call site so the order lives
 * in exactly one place. An absent level contributes an undef entry, so
 * the list is always six long and the provenance labels line up with
 * it. Owned. */
vxstn_val* vxstn_feature_sources(const vxstn_val* base, const vxstn_val* overlay,
                                 const char* api, const char* ref) {
  vxstn_val* out = vxstn_list();
  const vxstn_val* levels[2];
  size_t i;
  levels[0] = base;
  levels[1] = overlay;

  for (i = 0; i < 2; i++) {
    const vxstn_val* lv = levels[i];
    const vxstn_val* f = vxstn_getk(lv, "feature");
    const vxstn_val* ablock = vxstn_getk(vxstn_getk(lv, "api"), NULL == api ? "" : api);
    const vxstn_val* sblock = vxstn_getk(vxstn_getk(lv, "sdk"), NULL == ref ? "" : ref);
    vxstn_list_push(out, NULL == f ? vxstn_undef() : vxstn_clone(f));
    vxstn_list_push(out, NULL == vxstn_getk(ablock, "feature")
                             ? vxstn_undef()
                             : vxstn_clone(vxstn_getk(ablock, "feature")));
    vxstn_list_push(out, NULL == vxstn_getk(sblock, "feature")
                             ? vxstn_undef()
                             : vxstn_clone(vxstn_getk(sblock, "feature")));
  }
  return out;
}

/* =========================================================================
 * design 8.4 - activation and order
 * =========================================================================*/

/* `test` substitutes the base transport, so it takes the innermost
 * band; `station` sits immediately outside it, pinned; everything else
 * is band 0, outside station.
 *
 * THE DEFAULT IS TODAY'S BEHAVIOUR EXPRESSED IN THE NEW MODEL rather
 * than as a special case: a project that writes no `order` anywhere
 * sees exactly today's nesting. HIGHER IS FURTHER IN. */
int vxstn_default_band(const char* name) {
  if (NULL == name) {
    return VXSTN_BAND_DEFAULT;
  }
  if (0 == strcmp("test", name)) {
    return VXSTN_BAND_TEST;
  }
  if (0 == strcmp("station", name)) {
    return VXSTN_BAND_STATION;
  }
  return VXSTN_BAND_DEFAULT;
}

/* A feature named in the config is one you are ASKING for, so an entry
 * with no `active` is active. Only an EXACT boolean false switches it
 * off - at the entry, or as the entry. */
bool vxstn_feature_active(const vxstn_val* entry) {
  const vxstn_val* activev;
  if (!vxstn_is_map(entry)) {
    return !(NULL != entry && VXSTN_BOOL == entry->kind && !entry->b);
  }
  activev = vxstn_map_get(entry, "active");
  return !(NULL != activev && VXSTN_BOOL == activev->kind && !activev->b);
}

/* `before`/`after` take a feature name or a list of them, stringified.
 * Calls `apply` with each. */
static void listof(const vxstn_val* v, void (*apply)(const char*, void*), void* ud) {
  size_t i;
  if (NULL == v || VXSTN_UNDEF == v->kind || VXSTN_NULL == v->kind) {
    return;
  }
  if (vxstn_is_list(v)) {
    for (i = 0; i < v->len; i++) {
      char* s = vxstn_val_to_string(v->items[i]);
      apply(s, ud);
      free(s);
    }
    return;
  }
  {
    char* s = vxstn_val_to_string(v);
    apply(s, ud);
    free(s);
  }
}

/* The places one `after` or `before` names, among the features asked
 * about. */
typedef struct {
  size_t* at;
  size_t n;
} places;

typedef struct {
  const char** names;
  size_t n;
  places* found;
} placectx;

/* A constraint naming an ABSENT feature is SATISFIED VACUOUSLY, never an
 * error - sdkgen's `__after__` behaviour kept rather than reinvented.
 * That is this loop finding no match and recording nothing. */
static void addplace(const char* other, void* ud) {
  placectx* ctx = (placectx*)ud;
  places* found = ctx->found;
  size_t i;
  for (i = 0; i < ctx->n; i++) {
    if (0 == strcmp(ctx->names[i], other)) {
      found->at = (size_t*)realloc(found->at, (found->n + 1) * sizeof(size_t));
      found->at[found->n++] = i;
      return;
    }
  }
}

static places placesof(const vxstn_val* named, const char** names, size_t n) {
  places found = {NULL, 0};
  placectx ctx;
  ctx.names = names;
  ctx.n = n;
  ctx.found = &found;
  listof(named, addplace, &ctx);
  return found;
}

/* An older plugin's band is an integer and station's is any number, so
 * each band goes as its place among the distinct bands, counted by
 * value. */
static size_t rankof(const double* band, size_t n, size_t at) {
  size_t below = 0, i, j;
  for (i = 0; i < n; i++) {
    bool first = true;
    for (j = 0; j < i; j++) {
      if (band[j] == band[i]) {
        first = false;
        break;
      }
    }
    if (first && band[i] < band[at]) {
      below++;
    }
  }
  return below;
}

/* What plugin's sort is asked: each feature's rank, and the places it
 * goes after and before. No name is in it, so features named otherwise
 * and ordered alike ask the same question. */
typedef struct {
  size_t* rank;
  places* after;
  places* before;
  size_t n;
} question;

static void putplaces(vxstn_sb* sb, char mark, const places* named) {
  size_t i;
  vxstn_sb_putc(sb, mark);
  for (i = 0; i < named->n; i++) {
    vxstn_sb_putf(sb, "%lu,", (unsigned long)named->at[i]);
  }
}

static char* textof(const question* q) {
  vxstn_sb sb;
  size_t i;
  vxstn_sb_init(&sb);
  for (i = 0; i < q->n; i++) {
    vxstn_sb_putf(&sb, "%lu", (unsigned long)q->rank[i]);
    putplaces(&sb, 'a', &q->after[i]);
    putplaces(&sb, 'b', &q->before[i]);
  }
  return sb.buf;
}

/* What plugin answered: the order, the features a cycle holds, or any
 * other refusal in its own words. */
typedef struct {
  char* asked;
  size_t* at;
  size_t n;
  bool cycle;
  char* fault;
} answer;

/* Plugin's C host holds what a call allocates until the process ends,
 * so each question is asked once and its answer is kept as long. A
 * client built for each request then costs nothing after the first. */
static answer* ANSWERS = NULL;
static size_t NANSWERS = 0;
static size_t ASKED = 0;

size_t vxstn_order_asks(void) { return ASKED; }

void vxstn_order_forget(void) {
  size_t i;
  for (i = 0; i < NANSWERS; i++) {
    free(ANSWERS[i].asked);
    free(ANSWERS[i].at);
    free(ANSWERS[i].fault);
  }
  free(ANSWERS);
  ANSWERS = NULL;
  NANSWERS = 0;
}

static const answer* recall(const char* asked) {
  size_t i;
  for (i = 0; i < NANSWERS; i++) {
    if (0 == strcmp(ANSWERS[i].asked, asked)) {
      return &ANSWERS[i];
    }
  }
  return NULL;
}

/* Plugin raises with a longjmp, so the frame holds nothing of station's:
 * NULL is a raise, and plugin_caught() says which. */
static Value* tryorder(Value* bindings) {
  CatchFrame frame;
  if (0 == PLUGIN_TRY(&frame)) {
    Value* refs = resolveorder(bindings, vnull());
    PLUGIN_END(&frame);
    return refs;
  }
  return NULL;
}

static Value* refof(size_t at) {
  char ref[32];
  snprintf(ref, sizeof(ref), "f%lu", (unsigned long)at);
  return vstr(ref);
}

static size_t position(const Value* ref) {
  return (size_t)strtoul(vasstr(ref) + 1, NULL, 10);
}

static Value* refsof(const places* named) {
  Value* refs = vlist();
  size_t i;
  for (i = 0; i < named->n; i++) {
    vpush(refs, refof(named->at[i]));
  }
  return refs;
}

/* Asks plugin, and keeps what it says under `asked`, which it takes.
 * The sort orders refs, and a feature name need not be one, so each
 * feature goes as its position. */
static const answer* ask(char* asked, const question* q) {
  Value* bindings = vlist();
  Value* refs;
  answer* kept;
  size_t i;

  for (i = 0; i < q->n; i++) {
    Value* binding = vmap();
    Value* sent = vmap();
    vset(binding, "ref", refof(i));
    vset(binding, "pos", vnum((double)i));
    vset(sent, "band", vnum((double)q->rank[i]));
    vset(sent, "after", refsof(&q->after[i]));
    vset(sent, "before", refsof(&q->before[i]));
    vset(binding, "order", sent);
    vpush(bindings, binding);
  }
  refs = tryorder(bindings);
  ASKED++;

  ANSWERS = (answer*)realloc(ANSWERS, (NANSWERS + 1) * sizeof(answer));
  kept = &ANSWERS[NANSWERS++];
  memset(kept, 0, sizeof(*kept));
  kept->asked = asked;
  if (NULL == refs) {
    const PluginError* caught = plugin_caught();
    if (0 != strcmp("plugin_order_cycle", caught->code)) {
      kept->fault = vxstn_sdup(caught->message);
      return kept;
    }
    kept->cycle = true;
    refs = vget(caught->details, "cycle");
  }
  kept->n = vlen(refs);
  kept->at = (size_t*)malloc((0 == kept->n ? 1 : kept->n) * sizeof(size_t));
  for (i = 0; i < kept->n; i++) {
    kept->at[i] = position(vat(refs, i));
  }
  return kept;
}

static int cmpname(const void* a, const void* b) {
  return strcmp(*(const char* const*)a, *(const char* const*)b);
}

static void cycleerror(const char** names, const answer* said, vxstn_error** err) {
  const char** stuck = (const char**)malloc((0 == said->n ? 1 : said->n) * sizeof(char*));
  vxstn_sb sb;
  size_t i;

  for (i = 0; i < said->n; i++) {
    stuck[i] = names[said->at[i]];
  }
  qsort((void*)stuck, said->n, sizeof(char*), cmpname);
  vxstn_sb_init(&sb);
  vxstn_sb_put(&sb, "feature ordering constraints form a cycle among [");
  for (i = 0; i < said->n; i++) {
    if (0 < i) {
      vxstn_sb_put(&sb, ", ");
    }
    vxstn_sb_put(&sb, stuck[i]);
  }
  vxstn_sb_put(&sb, "]");
  vxstn_seterr(err, "station_feature_order", sb.buf);
  free(sb.buf);
  free((void*)stuck);
}

/* Resolve the activation order: constraints, then bands, then the
 * feature's position in the merged map.
 *
 * The sort is voxgig/plugin's: constraints beat bands; bands break ties
 * no constraint decides; remaining ties break by DECLARATION POSITION,
 * so the result is a stable topological sort with no alphabetical
 * accident in it - and it breaks the same way in every port.
 *
 * Returns OUTERMOST FIRST, which is the array form the constructor
 * takes and the direction plugin's chain composes in: a list of
 * { name, band, entry }. NULL + *err (station_feature_order) on a
 * cycle. Owned. */
vxstn_val* vxstn_resolve_order(const vxstn_val* merged, vxstn_error** err) {
  const char** names = NULL;
  double* band = NULL;
  question q;
  const answer* said;
  char* asked;
  size_t n = 0, i;
  vxstn_val* out;

  if (NULL != err) {
    *err = NULL;
  }
  out = vxstn_list();
  if (!vxstn_is_map(merged)) {
    return out;
  }

  names = (const char**)malloc((0 == merged->mlen ? 1 : merged->mlen) * sizeof(char*));
  for (i = 0; i < merged->mlen; i++) {
    if (vxstn_feature_active(merged->vals[i])) {
      names[n++] = merged->keys[i];
    }
  }
  if (0 == n) {
    free((void*)names);
    return out;
  }

  band = (double*)malloc(n * sizeof(double));
  for (i = 0; i < n; i++) {
    const vxstn_val* entry = vxstn_map_get(merged, names[i]);
    const vxstn_val* order = vxstn_is_map(entry) ? vxstn_getk(entry, "order") : NULL;
    const vxstn_val* bandv = vxstn_is_map(order) ? vxstn_getk(order, "band") : NULL;
    band[i] = (NULL != bandv && VXSTN_NUM == bandv->kind)
                  ? (bandv->isint ? (double)bandv->i : bandv->num)
                  : (double)vxstn_default_band(names[i]);
  }

  q.n = n;
  q.rank = (size_t*)malloc(n * sizeof(size_t));
  q.after = (places*)malloc(n * sizeof(places));
  q.before = (places*)malloc(n * sizeof(places));
  for (i = 0; i < n; i++) {
    const vxstn_val* entry = vxstn_map_get(merged, names[i]);
    const vxstn_val* order = vxstn_is_map(entry) ? vxstn_getk(entry, "order") : NULL;
    if (!vxstn_is_map(order)) {
      order = NULL;
    }
    q.rank[i] = rankof(band, n, i);
    q.after[i] = placesof(vxstn_getk(order, "after"), names, n);
    q.before[i] = placesof(vxstn_getk(order, "before"), names, n);
  }

  asked = textof(&q);
  said = recall(asked);
  if (NULL == said) {
    said = ask(asked, &q);
  } else {
    free(asked);
  }

  if (NULL != said->fault) {
    vxstn_seterr(err, "station_feature_order", said->fault);
    vxstn_val_free(out);
    out = NULL;
  } else if (said->cycle) {
    cycleerror(names, said, err);
    vxstn_val_free(out);
    out = NULL;
  } else {
    for (i = 0; i < said->n; i++) {
      size_t at = said->at[i];
      vxstn_val* row = vxstn_map();
      vxstn_map_set(row, "name", vxstn_str(names[at]));
      vxstn_map_set(row, "band", vxstn_num(band[at]));
      vxstn_map_set(row, "entry", vxstn_clone(vxstn_map_get(merged, names[at])));
      vxstn_list_push(out, row);
    }
  }

  for (i = 0; i < n; i++) {
    free(q.after[i].at);
    free(q.before[i].at);
  }
  free(q.rank);
  free(q.after);
  free(q.before);
  free((void*)names);
  free(band);
  return out;
}

/* Station's own position is PINNED and not orderable (design 8.4): an
 * order that moves `station` away from immediately-outside-the-base is
 * REJECTED, not honoured.
 *
 * THE PIN IS INNERMOST, and the spelling matters. The chain composes
 * with the FIRST binding OUTERMOST, so a pin written in sort terms -
 * "station first" - would place every other wrapper between the adapter
 * and the base: the exact inversion of the invariant, and one that
 * would leave station's wire-truth events observing the wrong boundary
 * while still looking ordered. Returns an owned error, or NULL. */
vxstn_error* vxstn_check_pin(const vxstn_val* ordered) {
  size_t i;
  long at = -1;
  long base = -1;
  long want;
  vxstn_error* err = NULL;

  if (!vxstn_is_list(ordered)) {
    return NULL;
  }
  for (i = 0; i < ordered->len; i++) {
    const char* name = vxstn_strval(vxstn_map_get(ordered->items[i], "name"));
    if (0 == strcmp("station", name) && -1 == at) {
      at = (long)i;
    }
    if (0 == strcmp("test", name) && -1 == base) {
      base = (long)i;
    }
  }
  if (-1 == at) {
    return NULL;
  }

  /* station must be the innermost wrapper: last, or immediately outside
   * the base-transport feature when one is active. */
  want = -1 == base ? (long)ordered->len - 1 : base - 1;
  if (at != want) {
    vxstn_seterr(&err, "station_feature_order",
                 "an ordering would move `station` away from immediately "
                 "outside the base transport; its position is pinned "
                 "innermost and is not orderable (§8.4)");
  }
  return err;
}

/* Compose the resolved order into the ARRAY FORM the generated
 * constructor takes: { name, active: true, ...entry minus the reserved
 * keys }. Reserved keys are not options and are never passed through to
 * the SDK's own option map. The resolver runs outermost first; the array
 * is init order, innermost first, because each wrapper wraps what the
 * earlier ones left. Owned. */
vxstn_val* vxstn_compose_features(const vxstn_val* ordered) {
  vxstn_val* out = vxstn_list();
  size_t i;
  if (!vxstn_is_list(ordered)) {
    return out;
  }
  for (i = ordered->len; i-- > 0;) {
    const vxstn_val* row = ordered->items[i];
    const vxstn_val* entry = vxstn_map_get(row, "entry");
    vxstn_val* item = vxstn_map();
    size_t k;
    vxstn_map_set(item, "name", vxstn_str(vxstn_strval(vxstn_map_get(row, "name"))));
    vxstn_map_set(item, "active", vxstn_bool(true));
    for (k = 0; vxstn_is_map(entry) && k < entry->mlen; k++) {
      if (reservedkey(entry->keys[k])) {
        continue;
      }
      vxstn_map_set(item, entry->keys[k], vxstn_clone(entry->vals[k]));
    }
    vxstn_list_push(out, item);
  }
  return out;
}

/* =========================================================================
 * design 8.5 - the checker, derived from the descriptor
 * =========================================================================*/

/* The FEATURE kindof: `null`/absent -> "null", list -> "list", any
 * number -> "number", map -> "map", else the type name. NOT the shape
 * kindof of voxgig_station_shape.c ("object"/"integer" there), and
 * unifying the two would make one of the two sets of messages wrong. */
static const char* feature_kindof(const vxstn_val* v) {
  if (NULL == v || VXSTN_UNDEF == v->kind || VXSTN_NULL == v->kind) {
    return "null";
  }
  switch (v->kind) {
  case VXSTN_LIST:
    return "list";
  case VXSTN_NUM:
    return "number";
  case VXSTN_MAP:
    return "map";
  case VXSTN_BOOL:
    return "boolean";
  case VXSTN_STR:
    return "string";
  default:
    return "null";
  }
}

static void sb_joinkeys(vxstn_sb* sb, const char** keys, size_t n) {
  size_t i;
  for (i = 0; i < n; i++) {
    if (0 < i) {
      vxstn_sb_put(sb, ", ");
    }
    vxstn_sb_put(sb, keys[i]);
  }
}

/* The kinds an `optspec` type admits, in order of first mention; `any`
 * when it admits every kind. */
typedef struct {
  const char* kind[8];
  size_t n;
  bool any;
} speckinds;

static void kinds_add(speckinds* kinds, const char* kind) {
  size_t i;
  for (i = 0; i < kinds->n; i++) {
    if (0 == strcmp(kinds->kind[i], kind)) {
      return;
    }
  }
  if (kinds->n < sizeof(kinds->kind) / sizeof(kinds->kind[0])) {
    kinds->kind[kinds->n++] = kind;
  }
}

static bool kinds_has(const speckinds* kinds, const char* kind) {
  size_t i;
  for (i = 0; i < kinds->n; i++) {
    if (0 == strcmp(kinds->kind[i], kind)) {
      return true;
    }
  }
  return false;
}

static const char* const TOKEN_KIND[][2] = {
    {"`$MAP`", "map"},         {"`$LIST`", "list"},       {"`$ARRAY`", "list"},
    {"`$STRING`", "string"},   {"`$NUMBER`", "number"},   {"`$INTEGER`", "number"},
    {"`$DECIMAL`", "number"},  {"`$BOOLEAN`", "boolean"}, {"`$FUNCTION`", "function"},
    {"`$NULL`", "null"},       {"`$NIL`", "null"},
};

static bool istoken(const char* text) {
  size_t n = strlen(text), i;
  if (n < 4 || '`' != text[0] || '$' != text[1] || '`' != text[n - 1]) {
    return false;
  }
  for (i = 2; i < n - 1; i++) {
    if (text[i] < 'A' || 'Z' < text[i]) {
      return false;
    }
  }
  return true;
}

/* The fewest alternatives a `$NOF` count requires to admit a value. */
static double spec_least(const vxstn_val* count) {
  if (vxstn_is_map(count)) {
    count = vxstn_map_get(count, "min");
  }
  if (NULL == count || VXSTN_NUM != count->kind) {
    return 0;
  }
  return count->isint ? (double)count->i : count->num;
}

static void spec_kinds(const vxstn_val* spec, speckinds* kinds) {
  size_t i;
  if (NULL != spec && VXSTN_STR == spec->kind && istoken(spec->str)) {
    for (i = 0; i < sizeof(TOKEN_KIND) / sizeof(TOKEN_KIND[0]); i++) {
      if (0 == strcmp(TOKEN_KIND[i][0], spec->str)) {
        kinds_add(kinds, TOKEN_KIND[i][1]);
        return;
      }
    }
    kinds->any = true;
    return;
  }
  if (vxstn_is_list(spec) && 0 < spec->len && VXSTN_STR == spec->items[0]->kind) {
    const char* head = spec->items[0]->str;
    /* A value has one kind, so the alternatives bound it only when at
     * least one of them has to admit it. */
    if (0 == strcmp("`$NOF`", head)) {
      if (spec_least(vxstn_list_get(spec, 1)) < 1) {
        kinds->any = true;
        return;
      }
      for (i = 2; i < spec->len; i++) {
        spec_kinds(spec->items[i], kinds);
      }
      return;
    }
    if (0 == strcmp("`$EXACT`", head)) {
      for (i = 1; i < spec->len; i++) {
        kinds_add(kinds, feature_kindof(spec->items[i]));
      }
      return;
    }
  }
  kinds_add(kinds, feature_kindof(spec));
}

/* Check a merged feature map against the SDK'S OWN DECLARATION.
 *
 * The schema arrives with the FACTORY rather than with a live client
 * (design 6.2), so this needs no construction and no network - which is
 * what lets `check()` run it for every instance in CI.
 *
 * Derived from the descriptor, NEVER hand-written, so it cannot drift:
 * when a feature gains an option, the next regeneration teaches station
 * about it with no station change.
 *
 * SCALARS AGREE BY CONSTRUCTION; COMPOUND OPTIONS ARE KIND-CHECKED
 * ONLY, and that limit is real and deliberate: an empty list default
 * says nothing reliable about its element type and a nested map default
 * says nothing about its value shapes.
 *
 * COLLECTS, never raises - the callers own the error. Returns an owned
 * list of { code, feature, key?, message }, iterating feature names and
 * option keys in SORTED order so two ports report the same first
 * fault. */
vxstn_val* vxstn_check_features(const vxstn_val* merged, const vxstn_val* descriptor) {
  vxstn_val* faults = vxstn_list();
  const vxstn_val* declared = vxstn_getk(descriptor, "features");
  const char** dnames;
  const vxstn_val** drows;
  size_t ndeclared = 0;
  const char** mnames;
  size_t nmerged = 0;
  size_t i, j;

  ndeclared = vxstn_is_list(declared) ? declared->len : 0;
  dnames = (const char**)malloc((0 == ndeclared ? 1 : ndeclared) * sizeof(char*));
  drows = (const vxstn_val**)malloc((0 == ndeclared ? 1 : ndeclared) * sizeof(vxstn_val*));
  for (i = 0; i < ndeclared; i++) {
    dnames[i] = vxstn_strval(vxstn_map_get(declared->items[i], "name"));
    drows[i] = declared->items[i];
  }
  /* Sorted for the "it declares [...]" list; the index below is a
   * linear scan because a feature list is a handful of rows. */
  for (i = 1; i < ndeclared; i++) {
    const char* cur = dnames[i];
    size_t k = i;
    while (0 < k && 0 < strcmp(dnames[k - 1], cur)) {
      dnames[k] = dnames[k - 1];
      k--;
    }
    dnames[k] = cur;
  }

  mnames = vxstn_sortedkeys(merged, &nmerged);

  for (i = 0; i < nmerged; i++) {
    const char* name = mnames[i];
    const vxstn_val* spec = NULL;
    const vxstn_val* entry;
    const vxstn_val* defaults;
    const vxstn_val* typed;
    const vxstn_val* strictv;
    bool strict;
    const char** okeys;
    size_t nokeys, k;

    for (j = 0; j < ndeclared; j++) {
      if (0 == strcmp(vxstn_strval(vxstn_map_get(drows[j], "name")), name)) {
        spec = drows[j];
        break;
      }
    }
    if (NULL == spec) {
      vxstn_sb sb;
      vxstn_val* fault = vxstn_map();
      vxstn_sb_init(&sb);
      vxstn_sb_put(&sb, "the SDK has no feature \"");
      vxstn_sb_put(&sb, name);
      vxstn_sb_put(&sb, "\"; it declares [");
      sb_joinkeys(&sb, dnames, ndeclared);
      vxstn_sb_put(&sb, "]");
      vxstn_map_set(fault, "code", vxstn_str("station_feature_unknown"));
      vxstn_map_set(fault, "feature", vxstn_str(name));
      vxstn_map_set(fault, "message", vxstn_str(sb.buf));
      free(sb.buf);
      vxstn_list_push(faults, fault);
      continue;
    }

    entry = vxstn_map_get(merged, name);
    if (!vxstn_is_map(entry)) {
      continue;
    }
    defaults = vxstn_getk(spec, "options");
    if (!vxstn_is_map(defaults)) {
      defaults = NULL;
    }
    typed = vxstn_getk(spec, "optspec");
    if (!vxstn_is_map(typed)) {
      typed = NULL;
    }
    strictv = vxstn_getk(spec, "strict");
    strict = NULL != strictv && VXSTN_BOOL == strictv->kind && strictv->b;

    okeys = vxstn_sortedkeys(entry, &nokeys);
    for (k = 0; k < nokeys; k++) {
      const char* key = okeys[k];
      const vxstn_val* want;
      const vxstn_val* wanttype;
      const vxstn_val* got;
      speckinds kinds = {{NULL}, 0, false};
      vxstn_val* fault;
      vxstn_sb sb;
      size_t w;

      if (reservedkey(key)) {
        continue;
      }
      want = NULL == defaults ? NULL : vxstn_map_get(defaults, key);
      wanttype = NULL == typed ? NULL : vxstn_map_get(typed, key);
      got = vxstn_map_get(entry, key);

      if (NULL == want && NULL == wanttype) {
        const char** dkeys;
        const char** tkeys;
        const char** all;
        size_t ndkeys, ntkeys, nall = 0, d;
        /* A feature the SDK does not close is $OPEN in its own option
         * spec, so refusing the key would be stricter than the SDK. */
        if (!strict) {
          continue;
        }
        dkeys = vxstn_sortedkeys(defaults, &ndkeys);
        tkeys = vxstn_sortedkeys(typed, &ntkeys);
        all = (const char**)malloc((1 + ndkeys + ntkeys) * sizeof(char*));
        for (d = 0; d < ndkeys + ntkeys; d++) {
          const char* one = d < ndkeys ? dkeys[d] : tkeys[d - ndkeys];
          size_t at = nall;
          bool dup = false;
          for (w = 0; w < nall; w++) {
            dup = dup || 0 == strcmp(all[w], one);
          }
          if (dup) {
            continue;
          }
          while (0 < at && 0 < strcmp(all[at - 1], one)) {
            all[at] = all[at - 1];
            at--;
          }
          all[at] = one;
          nall++;
        }
        vxstn_sb_init(&sb);
        vxstn_sb_put(&sb, "feature \"");
        vxstn_sb_put(&sb, name);
        vxstn_sb_put(&sb, "\" declares no option \"");
        vxstn_sb_put(&sb, key);
        vxstn_sb_put(&sb, "\"; it declares [");
        sb_joinkeys(&sb, all, nall);
        vxstn_sb_put(&sb, "]");
        free((void*)all);
        free(dkeys);
        free(tkeys);
        fault = vxstn_map();
        vxstn_map_set(fault, "code", vxstn_str("station_feature_option"));
        vxstn_map_set(fault, "feature", vxstn_str(name));
        vxstn_map_set(fault, "key", vxstn_str(key));
        vxstn_map_set(fault, "message", vxstn_str(sb.buf));
        free(sb.buf);
        vxstn_list_push(faults, fault);
        continue;
      }

      /* sdkgen widens every declared option to admit null, and a null
       * default constrains nothing. */
      if (vxstn_is_nil(got)) {
        continue;
      }

      /* The type outranks the default: sdkgen's option spec does too. */
      if (NULL != wanttype) {
        spec_kinds(wanttype, &kinds);
      } else if (vxstn_is_nil(want)) {
        kinds.any = true;
      } else {
        kinds_add(&kinds, feature_kindof(want));
      }

      if (!kinds.any && !kinds_has(&kinds, feature_kindof(got))) {
        char* shown = vxstn_json_text(got);
        vxstn_sb_init(&sb);
        vxstn_sb_put(&sb, "feature \"");
        vxstn_sb_put(&sb, name);
        vxstn_sb_put(&sb, "\" option \"");
        vxstn_sb_put(&sb, key);
        vxstn_sb_put(&sb, "\" expects ");
        for (w = 0; w < kinds.n; w++) {
          if (0 < w) {
            vxstn_sb_put(&sb, " or ");
          }
          vxstn_sb_put(&sb, kinds.kind[w]);
        }
        vxstn_sb_put(&sb, ", but found ");
        vxstn_sb_put(&sb, feature_kindof(got));
        vxstn_sb_put(&sb, ": ");
        vxstn_sb_put(&sb, shown);
        free(shown);
        fault = vxstn_map();
        vxstn_map_set(fault, "code", vxstn_str("station_feature_option"));
        vxstn_map_set(fault, "feature", vxstn_str(name));
        vxstn_map_set(fault, "key", vxstn_str(key));
        vxstn_map_set(fault, "message", vxstn_str(sb.buf));
        free(sb.buf);
        vxstn_list_push(faults, fault);
      }
    }
    free(okeys);
  }

  free(mnames);
  free((void*)dnames);
  free((void*)drows);
  return faults;
}
