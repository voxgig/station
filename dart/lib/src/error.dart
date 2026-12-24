// Error codes follow the SDKs' house grammar (design station.md 14):
// <subject>_<condition>, absence as no_<thing>, gates as _allow.
// The `errors` corpus section pins the exact strings.
//
// A port of typescript/src/error.ts, which is canonical. StationError
// implements Exception so the generated SDKs' `iserr` (which accepts any
// Error or Exception) treats a returned StationError as an error VALUE -
// the dart pipeline checks errors with iserr, it does not catch them.

const List<String> CODES = [
  'station_no_proxy',
  'station_secret_no_value',
  'station_secret_error',
  'station_secret_name',
  'station_host_allow',
  'station_blocked',
  'station_grant_expired',
  'station_wrap_order',
  'station_protocol',
  'station_no_plugin',
  'station_no_entity',
  'station_no_op',
  'station_agent_allow',
  'station_body_limit',
  'station_replay_lossy',
  'station_open_conflict',
  'station_bound_twice',

  // Declarative config (station-declarative-config.md 6.4). Stage 1
  // raises the first three; `station_feature_reserved` is the pure-data
  // half of 8.4/8.6, checkable before a feature module exists because
  // both rules are lexical - a `station` key in a feature map, a
  // `feature` key inside `options`.
  'station_config_invalid',
  'station_config_secret',
  'station_secret_collision',
  'station_feature_reserved',

  // Instances (design 6.4). `as` is a tag, not a free name: a full ref
  // whose name is not the SDK's api slug is this.
  'station_instance_api',
  'station_no_instance',
  'station_instance_inactive',
  'station_sdk_load',
  'station_no_factory',
  'station_factory_conflict',

  // Features (design 8.4, 8.5). The checker is derived from the SDK's
  // own declaration, so a feature typo is a CI failure rather than a
  // setting that quietly did nothing in production.
  'station_feature_unknown',
  'station_feature_option',
  'station_feature_order',

  // The allowlist (design 16): an operation, or a method, a policy does
  // not admit.
  'station_op_allow',
  'station_method_allow',
];

class StationError implements Exception {
  final String code;
  final String message;

  StationError(String code, String msg)
      : code = code,
        message = code + ': ' + msg;

  @override
  String toString() => message;
}

// A transport failure passed back with its text scrubbed, standing in for an
// error whose message cannot be changed in place.
class ScrubbedError implements Exception {
  final String message;

  ScrubbedError(this.message);

  @override
  String toString() => message;
}

// A forward through the proxy that failed as a direct send would have: cut
// short, or lost after the API was asked.
class TransportError implements Exception {
  final String message;

  TransportError(this.message);

  @override
  String toString() => message;
}

bool isKnownCode(dynamic code) => CODES.contains(code);
