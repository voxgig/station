// The factory table (station design 6.2). Swift links a dependency and
// has no module-init hook, so Station.provide() is the whole bootstrap.
// Ports typescript/src/factory.ts.

import Foundation

/// A constructor plus the SDK's embedded config. A class, for identity:
/// the same Factory twice is a no-op, any other for its api a conflict.
public final class Factory {
  public let config: Json
  public let construct: ([String: Any?]) throws -> AnyObject

  public init(_ config: Json, _ construct: @escaping ([String: Any?]) throws -> AnyObject) {
    self.config = config
    self.construct = construct
  }
}

/// A registered api, with its descriptor normalized at provide().
public final class FactoryEntry {
  public let api: String
  public let factory: Factory
  public let descriptor: Json
  public let warnings: [String]

  init(_ api: String, _ factory: Factory, _ descriptor: Json, _ warnings: [String]) {
    self.api = api
    self.factory = factory
    self.descriptor = descriptor
    self.warnings = warnings
  }
}

enum FactoryTable {
  private static var table: [String: FactoryEntry] = [:]
  private static let gate = NSLock()

  static func provide(_ api: String, _ factory: Factory) throws -> FactoryEntry {
    gate.lock()
    defer { gate.unlock() }

    if let prior = table[api] {
      if prior.factory === factory {
        return prior
      }
      throw StationError(
        "station_factory_conflict",
        "two different factories registered for api \"" + api + "\"; a process "
          + "has one build of an SDK, and picking between two silently is not a "
          + "thing to do quietly")
    }

    // No per-instance features: the entry is shared by every instance.
    let (descriptor, warnings) = Descriptor.normalizeDescriptor(factory.config, .null)
    let entry = FactoryEntry(api, factory, descriptor, warnings)
    table[api] = entry
    return entry
  }

  static func factoryFor(_ api: String) -> FactoryEntry? {
    gate.lock()
    defer { gate.unlock() }
    return table[api]
  }

  static func provided() -> [String] {
    gate.lock()
    defer { gate.unlock() }
    return table.keys.sorted(by: Descriptor.utf8Less)
  }

  static func reset() {
    gate.lock()
    defer { gate.unlock() }
    table = [:]
  }
}
