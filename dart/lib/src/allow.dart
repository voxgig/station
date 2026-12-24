// The allowlist, as station enforces it (design station.md 16, the `allow`
// corpus section): the keys a generated SDK checks against its own
// `allow.op`. A port of typescript/src/allow.ts, which is canonical.

import 'error.dart';

class OpRef {
  final String? entity;
  final String name;
  final String? action;
  OpRef(this.name, {this.entity, this.action});

  static OpRef? of(dynamic spec) {
    if (spec is! Map || spec['name'] is! String) {
      return null;
    }
    return OpRef(spec['name'] as String,
        entity: spec['entity'] is String ? spec['entity'] as String : null,
        action: spec['action'] is String ? spec['action'] as String : null);
  }
}

const List<String> _RAW = ['direct', 'graphql'];

String allowCheck(dynamic policy, OpRef? op, String? method) {
  if (policy is! Map) {
    return 'ok';
  }
  final ops = policy['op'];
  if (null != op && ops is List) {
    final admitted = _entries(ops);
    if (!opKeys(op).any((key) => admitted.contains(key.toUpperCase()))) {
      return 'station_op_allow';
    }
  }
  final methods = policy['method'];
  if (null != method && methods is List) {
    if (!_entries(methods).contains(method.toUpperCase())) {
      return 'station_method_allow';
    }
  }
  return 'ok';
}

// The keys an operation is admitted by, most specific first. Raw access is
// admitted by its own name alone.
List<String> opKeys(OpRef op) {
  if (null == op.entity && _RAW.contains(op.name)) {
    return [op.name];
  }
  final keys = <String>[];
  if (null != op.entity) {
    final base = op.entity! + '.' + op.name;
    if (null != op.action) {
      keys.add(base + ':' + op.action!);
    }
    keys.add(base);
  }
  return [...keys, op.name, '*'];
}

// The operation a context names, if it names one. A context without an
// operation, or a stand-in without its fields, names none.
OpRef? opOf(dynamic ctx) {
  dynamic op;
  try {
    op = ctx.op;
  } catch (_e) {
    return null;
  }
  final name = _field(op, (o) => o.name);
  if (!_named(name)) {
    return null;
  }
  final entity = _field(op, (o) => o.entity);
  final input = _field(op, (o) => o.input);
  final req = 'data' == input
      ? _field(ctx, (c) => c.reqdata)
      : _field(ctx, (c) => c.reqmatch);
  final action = req is Map ? req[r'$action'] : null;
  return OpRef(name as String,
      entity: _named(entity) ? entity as String : null,
      action: action is String && '' != action ? action : null);
}

StationError allowRefusal(String code, String plugin, OpRef? op, String? method) {
  return 'station_op_allow' == code
      ? StationError(
          code,
          'operation "' +
              opKeys(op!)[0] +
              '" denied by the allow.op policy of plugin "' +
              plugin +
              '"')
      : StationError(
          code,
          'method "' +
              '$method'.toUpperCase() +
              '" denied by the allow.method policy of plugin "' +
              plugin +
              '"');
}

Set<String> _entries(List list) => {
      for (final e in list)
        if (e is String && '' != e.trim()) e.trim().toUpperCase()
    };

dynamic _field(dynamic of, dynamic Function(dynamic) read) {
  if (null == of) {
    return null;
  }
  try {
    return read(of);
  } catch (_e) {
    return null;
  }
}

// An SDK names no entity as '' or, in older ones, '_'.
bool _named(dynamic v) => v is String && '' != v && '_' != v;
