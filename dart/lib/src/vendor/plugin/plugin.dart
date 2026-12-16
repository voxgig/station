// VENDORED: voxgig/plugin (dart/lib/plugin.dart)
// Source: https://github.com/voxgig/plugin, as the checkout vendor-check reads it
// License: MIT (c) voxgig - see repository LICENSE. Do not edit: run make vendor-refresh.
/// The canonical surface `make parity` checks (AGENTS.md section 4). Small
/// on purpose (section 19): everything else is methods on the host and
/// instance types, because a library that grows a second public entry point
/// per feature is a library twenty ports pay for twice.
library;

export 'types.dart';
export 'ref.dart';
export 'version.dart';
export 'capability.dart';
export 'resolve.dart';
export 'export.dart';
export 'order.dart';
export 'point.dart';
export 'config.dart';
export 'env.dart';
export 'graph.dart';
export 'depend.dart';
export 'catalog.dart';
export 'host.dart';
