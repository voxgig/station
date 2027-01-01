// VENDORED: voxgig/plugin (cpp/src/order.hpp)
// Source: https://github.com/voxgig/plugin, as the checkout vendor-check reads it
// License: MIT (c) voxgig - see repository LICENSE. Do not edit: run make vendor-refresh.
/* Ordering (§7) — constraints, then bands, then declaration position.
 * CONSTRAINTS BEAT BANDS so the correct tool wins when both are
 * present; a band chosen by trial and error to fix an ordering bug is a
 * bug wearing a number. See order.cpp. */

#ifndef VOXGIG_PLUGIN_ORDER_HPP
#define VOXGIG_PLUGIN_ORDER_HPP

#include "types.hpp"
#include "value.hpp"

namespace plugin {

/* [{ref, pos, order?}] plus an optional host pin -> [ref] */
V resolveorder(const V& bindings, const V& pin);

/* The band a value states: a number, and 0 for anything else. */
double orderband(const V& band);

/* NaN is no band: it has no place in a sort. */
double asband(double band);

}  // namespace plugin

#endif
