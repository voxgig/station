// VENDORED: voxgig/plugin (c/src/order.h)
// Source: https://github.com/voxgig/plugin, as the checkout vendor-check reads it
// License: MIT (c) voxgig - see repository LICENSE. Do not edit: run make vendor-refresh.
/* Ordering (§7) — constraints, then bands, then declaration position.
 * CONSTRAINTS BEAT BANDS so the correct tool wins when both are
 * present; a band chosen by trial and error to fix an ordering bug is a
 * bug wearing a number. See order.c. */

#ifndef VOXGIG_PLUGIN_ORDER_H
#define VOXGIG_PLUGIN_ORDER_H

#include "types.h"
#include "value.h"

/* [{ref, pos, order?}] plus an optional host pin -> [ref] */
Value *resolveorder(Value *bindings, Value *pin);

/* The band a value states: a number, and 0 for anything else. */
double orderband(Value *band);

/* NaN is no band: it has no place in a sort. */
double asband(double band);

#endif
