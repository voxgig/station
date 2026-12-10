// voxgig_station - one control surface for outbound integrations.
//
// Dart port of the canonical TypeScript implementation
// (typescript/src/), in solo mode only: the proxy is a deferred
// amplifier.

export 'src/adapter.dart'
    show FeatureBinding, StationAdapterFeature, StationTransport,
        adapterAnchor, adapterFeature, featureBinding;
export 'src/descriptor.dart'
    show Normalized, canonicalSerialize, envtoken, normalizeDescriptor,
        secretnameDefault;
export 'src/error.dart' show CODES, ScrubbedError, StationError, isKnownCode;
export 'src/events.dart' show EventBuffer, TapFn;
export 'src/factory.dart' show Factory, FactoryEntry;
export 'src/feature.dart'
    show FeatureFault, Ordered, RESERVED_KEYS, checkfeatures, checkpin,
        composefeatures, faultMessages, featuremap, featuresources,
        mergefeatures, resolveorder;
export 'src/profile.dart'
    show MERGE_SENSITIVE, blockOf, findConfigFile, instanceOptions, loadConfig,
        parseConfig, refapi, resolveProfile, selectProfile;
export 'src/ref.dart'
    show NAME_RULE, TAG_RULE, checkInstanceName, checkInstanceTag, instanceRef,
        namedRef;
export 'src/secrets.dart'
    show SecretBroker, Substituted, encodeQueryValue, envkey, placeholderFor,
        substitute, validname;
export 'src/shape.dart'
    show BLOCK_DEFAULTS, PROFILE_DEFAULTS, configShape, normalizeConfig,
        validateConfig;
export 'src/station.dart' show PluginEntry, RegisterResult, Station, withoutUserinfo;
