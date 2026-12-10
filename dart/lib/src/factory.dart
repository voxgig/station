// The factory table (design 6.2): one build of an SDK per api, process
// wide. Dart has no import by name and no module init, so Station.provide
// is the whole bootstrap. A port of typescript/src/factory.ts.

import 'descriptor.dart';
import 'error.dart';

// A constructor taking the SDK's options map, such as a constructor
// tear-off, plus the SDK's embedded config.
class Factory {
  final dynamic Function(Map<String, dynamic> options) construct;
  final dynamic config;
  Factory(this.config, this.construct);
}

class FactoryEntry {
  final String api;
  final Factory factory;
  final Map<String, dynamic> descriptor;
  final List<String> warnings;
  FactoryEntry(this.api, this.factory, this.descriptor, this.warnings);

  dynamic Function(Map<String, dynamic> options) get construct => factory.construct;
  dynamic get config => factory.config;
}

final Map<String, FactoryEntry> _table = {};

// The same constructor and config again is a no-op; anything else for the
// api is a conflict.
FactoryEntry provide(String api, Factory factory) {
  final prior = _table[api];
  if (null != prior) {
    if (prior.factory.construct == factory.construct &&
        identical(prior.factory.config, factory.config)) {
      return prior;
    }
    throw StationError(
        'station_factory_conflict',
        'two different factories registered for api "' +
            api +
            '"; a process has one build of an SDK, and picking between two '
                'silently is not a thing to do quietly');
  }

  // No per-instance features: the entry is shared by every instance.
  final normalized = normalizeDescriptor(factory.config, null);
  final entry = FactoryEntry(api, factory, normalized.descriptor, normalized.warnings);
  _table[api] = entry;
  return entry;
}

FactoryEntry? factoryFor(String api) => _table[api];

List<String> provided() => _table.keys.toList()..sort();

void resetFactories() => _table.clear();
