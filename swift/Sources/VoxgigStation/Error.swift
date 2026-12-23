// Error codes follow the SDKs' house grammar (station design 14):
// <subject>_<condition>, absence as no_<thing>, gates as _allow.
// The `errors` corpus section pins the exact strings.
//
// A port of typescript/src/error.ts, which is canonical.

import Foundation

public final class StationError: Error, CustomStringConvertible {
  private static let codes: Set<String> = [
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

    // Declarative config (design 6.4). Only the reference ports raise
    // the config-validation codes so far; the catalog is repo-wide, so
    // every port knows them.
    "station_config_invalid",
    "station_config_secret",
    "station_secret_collision",
    "station_feature_reserved",

    // Instances (design 6.4). `as` is a tag, not a free name: a full
    // ref whose name is not the SDK's api slug is this.
    "station_instance_api",

    // The declarative front door (design 6.4). Availability errors are
    // fatal at first use, not at open().
    "station_no_instance",
    "station_instance_inactive",
    "station_sdk_load",
    "station_no_factory",
    "station_factory_conflict",

    // Features (design 8.4, 8.5).
    "station_feature_unknown",
    "station_feature_option",
    "station_feature_order",

    "station_op_allow",
    "station_method_allow",
  ]

  public let code: String
  public let message: String

  public init(_ code: String, _ message: String) {
    self.code = code
    self.message = code + ": " + message
  }

  public var description: String { return message }

  public static func isKnownCode(_ code: String?) -> Bool {
    guard let code = code else { return false }
    return codes.contains(code)
  }
}

/// A transport failure passed back with its text scrubbed: a Swift error
/// cannot change its own description.
public struct ScrubbedError: Error, CustomStringConvertible {
  public let message: String

  public init(_ message: String) {
    self.message = message
  }

  public var description: String { return message }
}

/// A malformed-JSON failure from the in-tree parser. A station.json
/// that is found but does not parse never lets this escape open():
/// loadConfig catches it and rethrows as
/// StationError("station_config_invalid", ...).
public struct JsonError: Error, CustomStringConvertible {
  public let message: String

  public init(_ message: String) {
    self.message = message
  }

  public var description: String { return message }
}

/// A forward through the proxy that failed as a direct send would have:
/// cancelled, cut short, or lost after the API was asked.
public struct TransportError: Error, CustomStringConvertible {
  public let message: String

  public init(_ message: String) {
    self.message = message
  }

  public var description: String { return message }
}
