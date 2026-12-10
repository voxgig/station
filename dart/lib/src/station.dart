// The station library core, solo mode (design station.md, D1): fully
// functional in-process with no other component running. The proxy (D2)
// is a deferred amplifier - `require` therefore fails on the operation
// path (station.md 2.1/14), and `auto` degrades to solo with one warning
// event.
//
// A port of typescript/src/Station.ts, which is canonical - over the
// env-only secret broker (no Dart sekreto port exists; station.md 2.2).

import 'adapter.dart';
import 'descriptor.dart';
import 'error.dart';
import 'events.dart';
import 'factory.dart' show Factory, FactoryEntry;
import 'factory.dart' as table;
import 'feature.dart';
import 'profile.dart';
import 'ref.dart';
import 'secrets.dart';
import 'shape.dart';

// One live instance (design station.md 6.1): the name it registered
// under, its api, and the client the binding was made for (3.2).
class PluginEntry {
  final String name;
  final String api;
  final Map<String, dynamic> descriptor;
  final String rung;
  final dynamic client;
  final List<String> warnings;
  final String? secretname;
  PluginEntry(this.name, this.api, this.descriptor, this.rung, this.client,
      this.warnings, this.secretname);
}

// What register() hands back to the adapter (design station.md 3 item 1).
class RegisterResult {
  final Map<String, dynamic> binding;
  final Map<String, dynamic>? profilePlugin;
  RegisterResult(this.binding, this.profilePlugin);
}

int _corrSeq = 0;

dynamic _mget(dynamic m, String k) => m is Map ? m[k] : null;

class Station {
  static Station? _ambient;
  static String? _ambientKey;

  final Map<String, dynamic> _opts;
  late final dynamic _raw;
  late final Map<String, dynamic> _profile;
  late final SecretBroker _broker;
  final EventBuffer _buffer = EventBuffer();
  final Map<String, PluginEntry> _registry = {};
  final Map<String, dynamic> _clients = {};
  // An auto-tagged ref, to the declared instance it was built from.
  final Map<String, String> _aliasOf = {};
  late final bool _requireProxy;
  bool _closed = false;

  // Ambient instance (design station.md 10.2): open() is the idempotent
  // process-wide singleton; a second open() with conflicting options is
  // an error; `Station(opts)` stays isolated for tests and multi-tenant
  // hosts. open() is non-blocking - solo involves no network, and the
  // deferred proxy probe must never change that.
  static Station open([Map<String, dynamic>? opts]) {
    final key = canonicalSerialize(opts ?? {});
    final ambient = _ambient;
    if (null != ambient) {
      if (key != _ambientKey) {
        throw StationError('station_open_conflict',
            'Station.open() was already called with different options');
      }
      return ambient;
    }
    final st = Station(opts);
    _ambient = st;
    _ambientKey = key;
    return st;
  }

  // The ambient instance, or null - never creates one. The generated
  // station feature binds through this when no explicit handle rides
  // its options (design station.md 3.1: binding is never implicit; only
  // open() creates the ambient instance).
  static Station? current() => _ambient;

  // Test seam: drop the ambient instance.
  static void reset() {
    _ambient = null;
    _ambientKey = null;
  }

  // --- the factory table (design station.md 6.2) ---

  static FactoryEntry provide(String api, Factory factory) =>
      table.provide(api, factory);

  static FactoryEntry? factoryFor(String api) => table.factoryFor(api);

  static List<String> provided() => table.provided();

  // Test seam: the factory table is process-global.
  static void resetFactories() => table.resetFactories();

  Station([Map<String, dynamic>? opts]) : _opts = opts ?? <String, dynamic>{} {
    final config = _opts.containsKey('config')
        ? _opts['config']
        : loadConfig(_opts['folder'] is String ? _opts['folder'] as String : null);

    if (null != config) {
      validateConfig(normalizeConfig(config));
    }
    _raw = config;

    _profile = resolveProfile(config, selectProfile(_opts['profile']));
    _broker = SecretBroker(_profile['providers'] is List
        ? List<dynamic>.from(_profile['providers'] as List)
        : null);

    final proxy = _opts['proxy'] ?? 'auto';
    _requireProxy = 'require' == proxy;

    if ('auto' == proxy) {
      // The probe is deferred with the proxy itself; absence degrades
      // to solo with a single warning event naming the cause
      // (station.md 14).
      emit(<String, dynamic>{
        't': _now(),
        'kind': 'station',
        'meta': {'warn': 'proxy absent (not found); running solo'},
      });
    }

    // Env-only honesty (station.md 2.2): a chain naming a store this
    // port cannot answer from is said at construction, not discovered
    // at first request.
    final unsupported = _broker.unsupportedKinds();
    if (unsupported.isNotEmpty) {
      emit(<String, dynamic>{
        't': _now(),
        'kind': 'station',
        'meta': {
          'warn': 'secrets are env-only: no dart sekreto port exists, so '
                  'these configured provider kinds cannot be served in '
                  'solo mode: ' +
              unsupported.join(', '),
        },
      });
    }

    _warnPackages();
  }

  // --- binding forms (design station.md 3.1) ---

  // connect(SDK, opts): station constructs the SDK itself - pass the
  // generated constructor as a tear-off (`TaskpadSDK.new`) or any
  // factory taking the options map. The activation entry plus the
  // extend-supplied carried adapter ride the tolerance in the generated
  // constructor (sdkgen station.md 9.3 change).
  dynamic connect(dynamic sdk, [dynamic opts]) => _construct(sdk, opts);

  // adopt(SDK, opts): the retrofit path - construction-time sugar, not
  // post-hoc attachment (station.md 3.1). In dart it is the same
  // construction as connect; a resident options apikey is hoisted by
  // the adapter.
  dynamic adopt(dynamic sdk, [dynamic opts]) => _construct(sdk, opts);

  dynamic _construct(dynamic ctor, dynamic opts) {
    if (_closed) {
      throw StationError('station_no_plugin', 'station is closed');
    }
    final given = _copy(opts);
    final ident = _ident(given);
    final ref = namedRef(<String, dynamic>{
      ..._stationEntryOf(given['feature']),
      ...ident,
    });
    final calleropts = null == ref ? given : instanceOptions(_blockFor(ref), given);

    // `as` and `instance` are station's own: they ride the feature entry,
    // never the SDK's options, which a generated SDK checks as closed.
    final options = _withActivation(calleropts, ident)
      ..remove('as')
      ..remove('instance');

    final extend = <dynamic>[];
    if (calleropts['extend'] is List) {
      extend.addAll(calleropts['extend'] as List);
    }
    // The carried adapter rides extend for SDKs generated WITHOUT the
    // station feature; when the generated class exists the constructor
    // uses it and the extend copy is skipped by name (both delegate to
    // featureBinding, so behavior is identical).
    extend.add(adapterFeature(this, _keyless(calleropts)));
    options['extend'] = extend;
    final client = ctor(options);
    if (null == ref) {
      _warnUnapplied(client, options);
    }
    return client;
  }

  static Map<String, dynamic> _ident(Map<String, dynamic> opts) {
    return <String, dynamic>{
      if (null != opts['as']) 'as': opts['as'],
      if (null != opts['instance']) 'instance': opts['instance'],
    };
  }

  // An unnamed connect learns its api from the SDK's config during
  // construction: too late for the block's options to reach the SDK.
  void _warnUnapplied(dynamic client, Map<String, dynamic> options) {
    final entry = boundEntry(client);
    final declared = null == entry ? null : _mget(_blockFor(entry.name), 'options');
    if (null == entry || declared is! Map) {
      return;
    }
    final missed = declared.keys
        .map((k) => k.toString())
        .where((k) => !options.containsKey(k))
        .toList()
      ..sort();
    if (missed.isEmpty) {
      return;
    }
    emit(<String, dynamic>{
      't': _now(),
      'kind': 'station',
      'plugin': entry.name,
      'api': entry.api,
      'meta': {
        'warn': 'instance "' +
            entry.name +
            '" declares options [' +
            missed.join(', ') +
            '] that reach the SDK only when the instance is named before ' +
            'construction; pass { instance: "' +
            entry.name +
            '" }',
      },
    });
  }

  // Inverted binding (design station.md 3.1): the plain options map a
  // generated constructor already accepts. `options('name', extra)` names
  // the instance, which takes its block's options and base under the
  // caller's (3.5); an unnamed one gets its profile base at registration,
  // where the slug is known.
  Map<String, dynamic> options([dynamic a, dynamic b]) {
    final named = a is String;
    final given = _copy(named ? b : a);
    final names = <String, dynamic>{
      ..._ident(given),
      if (named) 'instance': a,
    };
    final ref = namedRef(<String, dynamic>{
      ..._stationEntryOf(given['feature']),
      ...names,
    });
    final calleropts = null == ref ? given : instanceOptions(_blockFor(ref), given);
    return _withActivation(calleropts, names)
      ..remove('as')
      ..remove('instance');
  }

  Map<String, dynamic> _copy(dynamic opts) {
    final out = <String, dynamic>{};
    if (opts is Map) {
      opts.forEach((k, v) => out[k.toString()] = v);
    }
    return out;
  }

  // The activation entry rides in the SDK's options, which an app may
  // print: it keeps no caller key.
  Map<String, dynamic> _keyless(Map<String, dynamic> calleropts) =>
      <String, dynamic>{...calleropts}..remove('apikey');

  Map<String, dynamic> _withActivation(Map<String, dynamic> calleropts,
      [Map<String, dynamic>? ident]) {
    final options = <String, dynamic>{...calleropts};
    options['feature'] = _withStation(options['feature'], <String, dynamic>{
      'active': true,
      'station': this,
      'calleropts': _keyless(calleropts),
      ...?ident,
    });
    return options;
  }

  // --- registration (design station.md 3 item 1, called by the adapter) ---

  // The registry entry whose client IS this object, or null. Used by
  // featureBinding for idempotency: connect/adopt activate the station
  // entry AND ride the carried adapter on extend, so on an SDK whose
  // generated config carries a real station feature class the same
  // construction reaches featureBinding twice - the second arrival must
  // no-op, while a genuinely second client of the same instance still
  // fails register's name check (station.md 10.2).
  PluginEntry? boundEntry(dynamic client) {
    for (final entry in _registry.values) {
      if (identical(entry.client, client)) {
        return entry;
      }
    }
    return null;
  }

  // The block that governs an instance, read by registration and the
  // transport alike: an auto-tagged instance keeps its declared one's.
  Map<String, dynamic>? _blockFor(String name) => blockOf(_profile, _declaredRef(name));

  String _declaredRef(String name) => _aliasOf[name] ?? name;

  RegisterResult register(dynamic client, dynamic config, dynamic options,
      dynamic calleropts, dynamic fopts) {
    final normalized = normalizeDescriptor(
        config, options is Map ? options['feature'] : null);
    final descriptor = normalized.descriptor;
    final warnings = normalized.warnings;
    final api = descriptor['slug'].toString();

    // Design 7.5: the instance named before construction rides the
    // feature options; a bare binding is the descriptor slug.
    final name = instanceRef(api, fopts);

    if (_registry.containsKey(name)) {
      throw StationError(
          'station_bound_twice',
          'instance "' +
              name +
              '" is already registered; binding one client twice is an ' +
              'error (§10.2)');
    }

    final profilePlugin = _blockFor(name);

    // Secret name precedence: the feature option (in-code, station.md 9
    // config.options.secret) beats the block, which beats the default
    // derived from the declared instance.
    final secretname = _firstNonEmpty([
          fopts is Map ? fopts['secret'] : null,
          null == profilePlugin ? null : profilePlugin['secret'],
        ]) ??
        secretnameDefault(_declaredRef(name));

    final authActive = true == descriptor['auth']['active'];
    final rung = authActive ? 'R1' : 'none';
    final binding = <String, dynamic>{
      'plugin': name,
      'instance': api,
      'placeholder': authActive ? placeholderFor(name) : null,
      'secretname': authActive ? secretname : null,
      'rung': rung,
    };

    _registry[name] = PluginEntry(name, api, descriptor, rung, client, warnings,
        authActive ? secretname : null);

    for (final w in warnings) {
      emit(<String, dynamic>{
        't': _now(),
        'kind': 'station',
        'plugin': name,
        'api': api,
        'meta': {'warn': w},
      });
    }
    emit(<String, dynamic>{
      't': _now(),
      'kind': 'construct',
      'plugin': name,
      'api': api,
      'meta': {
        'name': descriptor['name'],
        'version': descriptor['version'],
        'rung': rung,
      },
    });

    return RegisterResult(binding, profilePlugin);
  }

  void hoist(String name, String value) {
    _broker.hoist(name, value);
    emit(<String, dynamic>{
      't': _now(),
      'kind': 'station',
      'plugin': name,
      'api': refapi(name),
      'meta': {
        'warn': 'a resident credential was hoisted into the broker and '
            'replaced by the placeholder; prefer configuring the secret '
            'name and letting the environment (or, one day, a dart '
            'sekreto port) resolve it',
      },
    });
  }

  // --- the transport middleware (design station.md 3.3, 5.3) ---

  Future<dynamic> transport(String name, dynamic inner, dynamic fctx,
      dynamic fullurl, dynamic fetchdef) async {
    // Fail-closed means traffic (station.md 2.1): with the proxy
    // deferred, `require` can never attach, so every operation fails
    // here - the operation path, never the constructor. The error is
    // RETURNED, not thrown: the generated pipeline checks transport
    // results with iserr.
    if (_requireProxy) {
      final err = StationError('station_no_proxy',
          'proxy: "require" is set and no proxy is attached');
      _emitErr(name, fctx, err);
      return err;
    }

    final entry = _registry[name];
    final placeholder = placeholderFor(name);
    final live = 'live' == _clientMode(fctx);
    final policy = _blockFor(name)?['policy'];

    // Policy mode (design station.md 16): `block` is the kill switch, and
    // record, replay and mock need the proxy solo mode lacks, so each
    // fails closed here as `require` does.
    final mode = (policy is Map ? policy['mode'] : null) ?? 'live';
    if ('live' != mode && live) {
      final err = 'block' == mode
          ? StationError(
              'station_blocked',
              'egress denied: plugin "' +
                  name +
                  '" is policy mode "block", the kill switch (§16)')
          : StationError(
              'station_no_proxy',
              'policy mode "' +
                  mode.toString() +
                  '" for plugin "' +
                  name +
                  '" needs an attached proxy, and none is attached');
      _emitErr(name, fctx, err);
      return err;
    }

    // Egress policy (design station.md 16), solo half: the hosts
    // allowlist is enforced at the seam every request crosses. When a
    // policy is present, redirects come back manual - a 3xx is a
    // response like any other, so a Location off the allowlist cannot
    // pull an automatic credentialed follow-up to an unapproved host
    // (station.md 8.2's rule, applied at the library seam).
    final hostsval = policy is Map ? policy['hosts'] : null;
    final hosts = hostsval is List ? hostsval : null;
    if (null != hosts && live) {
      final hostname = policyHostname(fullurl.toString());
      if (!hosts.contains(hostname)) {
        final err = StationError(
            'station_host_allow',
            'egress to "' +
                hostname +
                '" denied by the hosts policy of plugin "' +
                name +
                '"');
        _emitErr(name, fctx, err);
        return err;
      }
    }

    dynamic senddef = fetchdef;
    dynamic sendurl = fullurl;
    var placed = false;
    if (null != hosts && live) {
      senddef = _copyFetchdef(senddef);
      senddef['redirect'] = 'manual';
    }

    // Injection: at the last boundary, below every recording feature,
    // and never into mock transports (station.md 3.3) - in test/mock
    // modes the placeholder rides through untouched, so real credentials
    // never enter in-memory mock stores. Copy-on-inject: the object
    // graph reachable from ctx/spec/ctrl keeps the placeholder, ever
    // (station.md 5.3).
    if (live && null != entry && 'R1' == entry.rung) {
      String value;
      try {
        value = _broker.value(name, entry.secretname!);
      } catch (e) {
        _emitErr(name, fctx, e);
        return e;
      }

      senddef = _copyFetchdef(senddef);
      final sent =
          substitute(fullurl.toString(), senddef['headers'], placeholder, value);
      sendurl = sent.url;
      senddef['headers'] = sent.headers;
      placed = sendurl != fullurl;
      final defurl = senddef['url'];
      if (defurl is String) {
        senddef['url'] = substitute(defurl, null, placeholder, value).url;
        placed = placed || senddef['url'] != defurl;
      }
    }

    final corr = _corrOf(fctx);
    final started = _now();

    dynamic res;
    try {
      res = await Future.value(inner(fctx, sendurl, senddef));
    } catch (e, stack) {
      _emitHttp(name, corr, fullurl, senddef, 0, started, 0);
      _emitErr(name, fctx, e);
      final clean = _scrubbed(e, placed);
      if (identical(clean, e)) {
        rethrow;
      }
      Error.throwWithStackTrace(clean, stack);
    }

    if (res is Error || res is Exception) {
      _emitHttp(name, corr, fullurl, senddef, 0, started, 0);
      _emitErr(name, fctx, res);
      return _scrubbed(res, placed);
    }

    var bytes = 0;
    var status = 0;
    if (res is Map) {
      final s = res['status'];
      if (s is num) {
        status = s.toInt();
      }
      final rheaders = res['headers'];
      final cl = rheaders is Map ? rheaders['content-length'] : null;
      if (null != cl) {
        bytes = int.tryParse(cl.toString()) ?? 0;
      }
    }
    _emitHttp(name, corr, fullurl, senddef, status, started, bytes);

    return res;
  }

  Map<String, dynamic> _copyFetchdef(dynamic fetchdef) {
    final out = <String, dynamic>{};
    if (fetchdef is Map) {
      fetchdef.forEach((k, v) => out[k.toString()] = v);
    }
    return out;
  }

  // A transport error may quote its URL, which carries a query-placed value.
  // Dart errors expose no settable message, so a changed one comes back as
  // a ScrubbedError. Uri.parse's FormatException keeps the whole URL in
  // `source`, where its text shows a slice.
  dynamic _scrubbed(dynamic err, bool placed) {
    if (!placed) {
      return err;
    }
    final text = err.toString();
    final clean = redact(text);
    final source = err is FormatException ? err.source : null;
    final hidden = source is String && redact(source) != source;
    return clean == text && !hidden ? err : ScrubbedError(clean);
  }

  String _clientMode(dynamic fctx) {
    try {
      return (fctx.client.mode ?? '').toString();
    } catch (_e) {
      return '';
    }
  }

  String? _corrOf(dynamic fctx) {
    try {
      final st = fctx.out[r'station$'];
      if (st is Map && st['corr'] is String) {
        return st['corr'] as String;
      }
    } catch (_e) {
      // No out map on this context.
    }
    return null;
  }

  void _emitHttp(String name, String? corr, dynamic fullurl, dynamic fetchdef,
      int status, int started, int bytes) {
    var host = '';
    var path = '';
    final uri = Uri.tryParse(fullurl.toString());
    if (null != uri && uri.hasScheme && uri.host.isNotEmpty) {
      // Uri.host drops the brackets an IPv6 literal keeps in URL.host.
      final hostname = uri.host.contains(':') ? '[' + uri.host + ']' : uri.host;
      host = uri.hasPort ? hostname + ':' + uri.port.toString() : hostname;
      path = uri.path.isEmpty ? '/' : uri.path;
    } else {
      path = withoutUserinfo(fullurl.toString());
    }
    final method =
        (fetchdef is Map ? fetchdef['method'] : null) ?? 'GET';
    emit(<String, dynamic>{
      't': started,
      'kind': 'http',
      'plugin': name,
      'api': refapi(name),
      'corr': corr,
      'http': {
        'method': method.toString(),
        'host': host,
        'path': path,
        'status': status,
        'durationMs': _now() - started,
        'bytes': bytes,
      },
    });
  }

  void _emitErr(String name, dynamic fctx, dynamic err) {
    String? code;
    try {
      final c = (err as dynamic).code;
      if (c is String) {
        code = c;
      }
    } catch (_e) {
      // Not every error carries a code.
    }
    emit(<String, dynamic>{
      't': _now(),
      'kind': 'error',
      'plugin': name,
      'api': refapi(name),
      'corr': _corrOf(fctx),
      'err': {
        'code': code,
        // The scrub keeps an upstream echo of a credential out of the
        // event stream (station.md 7 as revised: exact-value, no length
        // floor).
        'message': redact(_errMessage(err)),
      },
    });
  }

  // Op events from the hook bridge (design station.md 3 item 3).
  // PrePoint opens the operation; its first terminal stage alone emits.
  void opEvent(String name, dynamic ctx, String outcome) {
    dynamic st;
    try {
      st = ctx.out[r'station$'];
    } catch (_e) {
      st = null;
    }
    if (st is! Map || true == st['closed']) {
      return;
    }
    st['closed'] = true;
    final start = st['start'] is int ? st['start'] as int : null;
    emit(<String, dynamic>{
      't': _now(),
      'kind': 'op',
      'plugin': name,
      'api': refapi(name),
      'corr': st['corr'],
      // ctx.op is the SDK's resolved Operation: name + entity, in the
      // descriptor's lowercase spelling.
      'op': {
        'entity': _opEntity(ctx),
        'op': _opName(ctx),
        'outcome': outcome,
        'durationMs': null != start ? _now() - start : 0,
      },
    });
  }

  String _opEntity(dynamic ctx) {
    try {
      final op = ctx.op;
      if (null != op && null != op.entity) {
        return op.entity.toString();
      }
    } catch (_e) {
      // Fall through to the entity itself.
    }
    try {
      final entity = ctx.entity;
      if (null != entity && null != entity.name) {
        return entity.name.toString();
      }
    } catch (_e) {
      // No entity on this context.
    }
    return '';
  }

  String _opName(dynamic ctx) {
    try {
      final op = ctx.op;
      if (null != op && null != op.name) {
        return op.name.toString();
      }
    } catch (_e) {
      // No op on this context.
    }
    return '';
  }

  // A per-operation correlation id for the hook bridge.
  String nextCorr() => 'c' + (++_corrSeq).toString();

  // --- construction from the config (design station.md 6.4) ---

  // The client for a declared instance, constructed on first ask and
  // cached by name.
  dynamic sdk(String name) {
    final cached = _clients[name];
    if (null != cached) {
      return cached;
    }
    final client = _build(name, null, null);
    _clients[name] = client;
    return client;
  }

  // A fresh, uncached client for a declared instance, registered under
  // the lowest free integer tag of its api. `overrides` are the per-call
  // options, `feature` among them.
  dynamic create(String name, [dynamic overrides]) =>
      _build(name, _autotag(name), overrides);

  // A declared ref reserves its name whether or not it has been built,
  // so a tag a profile declares is never assigned to another client.
  String _autotag(String name) {
    final api = refapi(name);
    final declared = _declared();
    for (var n = 1;; n++) {
      final ref = api + r'$' + n.toString();
      if (!_registry.containsKey(ref) && !declared.containsKey(ref)) {
        return ref;
      }
    }
  }

  Map<String, dynamic> _declared() {
    final sdk = _profile['sdk'];
    return sdk is Map<String, dynamic> ? sdk : <String, dynamic>{};
  }

  dynamic _build(String name, String? as, dynamic overrides) {
    if (_closed) {
      throw StationError('station_no_plugin', 'station is closed');
    }

    final declared = _declared();
    final block = declared[name];
    if (block is! Map) {
      throw StationError(
          'station_no_instance',
          'no declared instance "' +
              name +
              '"; declared: [' +
              (declared.keys.toList()..sort()).join(', ') +
              ']');
    }
    if (false == block['active']) {
      throw StationError(
          'station_instance_inactive',
          'instance "' +
              name +
              '" is declared with `active: false`, which bars it from ' +
              'running while keeping it visible in instances()');
    }

    final entry = _resolveFactory(refapi(name));

    // Every construction passes the checker, so an unknown option fails
    // here rather than configuring nothing.
    final merged = featuresOf(name)['merged'] as Map<String, dynamic>;
    final faults = checkfeatures(merged, entry.descriptor);
    if (faults.isNotEmpty) {
      throw StationError(faults[0].code, faultMessages(faults));
    }

    // Per-call features join the merge last (design 3.3 step 9), and the
    // result reaches the constructor in sdkgen's list form, init order.
    // Station's own entry is placed by options(), so no config can switch
    // off its reader; a caller's per-call entry rides on it.
    final extra = featuremap(_mget(overrides, 'feature'));
    final own = extra.remove('station');
    final feature = composefeatures(resolveorder(mergefeatures([merged, extra]))
        .where((o) => 'station' != o.name)
        .toList());
    if (own is Map) {
      feature.add(<String, dynamic>{..._copy(own), 'name': 'station'});
    }

    final opts = instanceOptions(block, overrides)..['feature'] = feature;

    if (null != as && as != name) {
      _aliasOf[as] = name;
    }

    final withAdapter = <String, dynamic>{
      ...opts,
      'extend': <dynamic>[
        if (opts['extend'] is List) ...(opts['extend'] as List),
        adapterFeature(this, _keyless(opts)),
      ],
    };

    // The instance name reaches the adapter as on the imperative path
    // (design 7.5).
    return entry.construct(options(as ?? name, withAdapter));
  }

  FactoryEntry _resolveFactory(String api) {
    final entry = table.factoryFor(api);
    if (null != entry) {
      return entry;
    }
    throw StationError(
        'station_no_factory',
        'no factory for api "' +
            api +
            '"; call Station.provide("' +
            api +
            '", Factory(config, construct)) with the generated package\'s ' +
            'embedded config and constructor. `package` is not honoured in ' +
            'the Dart port: Dart has no import by name at run time, and no ' +
            'module-init hook for a package to self-register from (§6.3)');
  }

  // `package` stays in the grammar, so one config serves a polyglot
  // fleet, and this port says once per api at open that it ignores it.
  void _warnPackages() {
    final blocks = <String, dynamic>{
      ..._mapOf(_profile['api']),
      ..._declared(),
    };
    final seen = <String>{};
    for (final ref in blocks.keys.toList()..sort()) {
      final pkg = _mget(blocks[ref], 'package');
      final api = refapi(ref);
      if (pkg is! String || '' == pkg || !seen.add(api)) {
        continue;
      }
      emit(<String, dynamic>{
        't': _now(),
        'kind': 'station',
        'plugin': api,
        'api': api,
        'meta': {
          'warn': '`package` is not honoured in the Dart port: Dart has no ' +
              'import by name at run time. api "' +
              api +
              '" must arrive by Station.provide (§6.3); everything else in ' +
              'this config still applies',
        },
      });
    }
  }

  // --- features (design station.md 8.7) ---

  static const List<String> _levels = ['feature', 'api', 'sdk'];

  // The merged, ordered feature set of one instance, with the config
  // level that set each option.
  Map<String, dynamic> featuresOf(String name) {
    final api = refapi(name);
    final pname = _profile['name'].toString();
    final profiles = _mget(_raw, 'profiles');
    final base = _mget(profiles, 'default') ?? const {};
    final overlay =
        'default' == pname ? const {} : (_mget(profiles, pname) ?? const {});

    final levels = [
      for (final at in _levels) 'default.' + at,
      for (final at in _levels) pname + '.' + at,
    ];
    final sources = featuresources(base, overlay, api, name);

    final from = <String, Map<String, String>>{};
    for (var at = 0; at < sources.length; at++) {
      final src = sources[at];
      if (src is! Map) {
        continue;
      }
      src.forEach((fname, entry) {
        if (entry is! Map) {
          return;
        }
        final into = from.putIfAbsent(fname.toString(), () => <String, String>{});
        for (final key in entry.keys) {
          into[key.toString()] = levels[at];
        }
      });
    }

    var merged = mergefeatures(sources);

    // A block's budget is the SDK's ratelimit feature, configured by
    // station: an SDK without one fails as an unknown feature.
    final budget = _mget(_mget(_blockFor(name), 'policy'), 'budget');
    if (budget is Map) {
      final prior = merged['ratelimit'];
      final entry = <String, dynamic>{
        if (prior is Map) ..._copy(prior),
        'active': true,
      };
      final into = from.putIfAbsent('ratelimit', () => <String, String>{});
      into['active'] = 'policy.budget';
      if (null != budget['rps']) {
        entry['rate'] = budget['rps'];
        into['rate'] = 'policy.budget';
      }
      if (null != budget['concurrency']) {
        entry['burst'] = budget['concurrency'];
        into['burst'] = 'policy.budget';
      }
      merged = <String, dynamic>{...merged, 'ratelimit': entry};
    }

    // station is never in the merge, as feature.station is reserved, but
    // it joins the order so its pinned place is checked and reported.
    final ordered = resolveorder(<String, dynamic>{
      ...merged,
      'station': <String, dynamic>{'active': true},
    });
    checkpin(ordered);
    return <String, dynamic>{
      'ordered': ordered.map((o) => o.name).toList(),
      'merged': merged,
      'from': from,
    };
  }

  // The fleet feature view (design 8.7): one row per declared instance.
  // A String filter matches an instance name or an api; a Map filter
  // takes `instance` (a name or an api), `api` and `feature`.
  List<Map<String, dynamic>> features([dynamic filter]) {
    final loose = filter is String;
    final instance = loose ? filter : _mget(filter, 'instance');
    final api = loose ? filter : _mget(filter, 'api');

    final rows = <Map<String, dynamic>>[];
    for (final row in instances()) {
      final name = row['name'];
      final rowapi = row['api'];
      if (null != instance && name != instance && rowapi != instance) {
        continue;
      }
      if (!loose && null != api && rowapi != api) {
        continue;
      }
      rows.add(<String, dynamic>{
        'instance': name,
        'api': rowapi,
        ...featuresOf(name as String),
      });
    }

    // A `feature` filter narrows the ROWS and their contents, so the view
    // answers where a feature is on, and with what.
    final want = loose ? null : _mget(filter, 'feature');
    if (null == want) {
      return rows;
    }
    return [
      for (final row in rows)
        if (null != (row['merged'] as Map)[want])
          <String, dynamic>{
            'instance': row['instance'],
            'api': row['api'],
            'ordered': (row['ordered'] as List).where((n) => want == n).toList(),
            'merged': <String, dynamic>{want: (row['merged'] as Map)[want]},
            'from': <String, dynamic>{
              want: (row['from'] as Map)[want] ?? <String, String>{},
            },
          }
    ];
  }

  // --- the fleet (design station.md 6.6) ---

  // Every DECLARED instance, sorted by name: a different question from
  // plugins(), as an active instance is not live until it is built.
  // `active: false` bars an instance from running and keeps it listed.
  List<Map<String, dynamic>> instances() {
    final declared = _declared();
    return [
      for (final name in declared.keys.toList()..sort())
        <String, dynamic>{
          'name': name,
          'api': refapi(name),
          'active': false != _mget(declared[name], 'active'),
          'live': _registry.containsKey(name),
          'rung': _registry[name]?.rung ?? 'none',
          'block': declared[name],
        }
    ];
  }

  // Resolve and construct every active declared instance, turning the
  // availability errors first use would raise into one report.
  Map<String, dynamic> check() {
    final ok = <String>[];
    final failed = <Map<String, dynamic>>[];
    for (final row in instances()) {
      if (true != row['active']) {
        continue;
      }
      final name = row['name'] as String;
      try {
        final entry = table.factoryFor(row['api'] as String);
        if (null != entry) {
          final faults = checkfeatures(
              featuresOf(name)['merged'] as Map<String, dynamic>, entry.descriptor);
          if (faults.isNotEmpty) {
            failed.add(<String, dynamic>{
              'name': name,
              'code': faults[0].code,
              'message': faultMessages(faults),
            });
            continue;
          }
        }
        sdk(name);
        ok.add(name);
      } catch (e) {
        failed.add(<String, dynamic>{
          'name': name,
          if (e is StationError) 'code': e.code,
          'message': _errMessage(e),
        });
      }
    }
    return <String, dynamic>{'ok': ok, 'failed': failed};
  }

  // Resolve the secrets of the named instances, or of every active
  // declared one, once per distinct secret name. A name nobody declared
  // or registered is a miss, never a lookup.
  Map<String, dynamic> warm([List<String>? names]) {
    final wanted = names ??
        [
          for (final row in instances())
            if (true == row['active']) row['name'] as String
        ];

    final warmed = <String>[];
    final missed = <String>[];
    final bysecret = <String, List<String>>{};
    final declared = _declared();
    for (final name in wanted) {
      final entry = _registry[name];
      if (null == entry && !declared.containsKey(name)) {
        missed.add(name);
        continue;
      }
      // A hoisted credential answers for its own instance alone, so it
      // stays out of the lookup a secret name shares.
      if (_broker.hoisted(name)) {
        warmed.add(name);
        continue;
      }
      final secretname = entry?.secretname ??
          _firstNonEmpty([_mget(_blockFor(name), 'secret')]) ??
          secretnameDefault(_declaredRef(name));
      bysecret.putIfAbsent(secretname, () => <String>[]).add(name);
    }

    bysecret.forEach((secretname, group) {
      var resolved = true;
      try {
        _broker.value(group[0], secretname);
      } catch (_e) {
        resolved = false;
      }
      (resolved ? warmed : missed).addAll(group);
    });

    warmed.sort();
    missed.sort();
    return <String, dynamic>{'warmed': warmed, 'missed': missed};
  }

  // --- the query/observe surface (design station.md 3.2, 6) ---

  // One row per LIVE instance, exhaustive: `slug` is retained as the
  // api, which is what it always meant here.
  List<Map<String, dynamic>> plugins() {
    return _registry.values
        .map((e) => <String, dynamic>{
              'name': e.name,
              'api': e.api,
              'slug': e.api,
              'descriptor': e.descriptor,
              'rung': e.rung,
              if (null != e.secretname) 'secretname': e.secretname,
              'warnings': List<String>.from(e.warnings),
            })
        .toList();
  }

  // Takes an INSTANCE name and returns its api's descriptor (7.4).
  Map<String, dynamic> descriptorOf(String name) {
    final entry = _registry[name];
    if (null == entry) {
      throw StationError(
          'station_no_plugin',
          'unknown plugin "' +
              name +
              '"; known: [' +
              _registry.keys.join(', ') +
              ']');
    }
    return entry.descriptor;
  }

  String canonicalDescriptor(String name) {
    return canonicalSerialize(descriptorOf(name));
  }

  List<Map<String, dynamic>> events() => _buffer.events();

  void Function() tap(TapFn fn) => _buffer.tap(fn);

  Map<String, dynamic> status() {
    return <String, dynamic>{
      'mode': 'solo',
      'profile': _profile['name'],
      'plugins': _registry.values
          .map((e) => <String, dynamic>{
                'name': e.name,
                'api': e.api,
                'slug': e.api,
                'rung': e.rung,
              })
          .toList(),
      'events': _buffer.status(),
    };
  }

  String redact(dynamic text) => _broker.scrub(text);

  void refreshSecrets() => _broker.refresh();

  // A declared instance nothing built, and an api block whose free-form
  // key no instance shares.
  List<String> _unused() {
    final out = <String>[];
    final built = <String>{for (final name in _registry.keys) _declaredRef(name)};
    final apis = <String>{for (final name in _registry.keys) refapi(name)};
    final declared = _declared();
    for (final ref in declared.keys.toList()..sort()) {
      apis.add(refapi(ref));
      if (!built.contains(ref) && false != _mget(declared[ref], 'active')) {
        out.add('declared instance "' + ref + '" was never built');
      }
    }
    final api = _mapOf(_profile['api']);
    for (final slug in api.keys.toList()..sort()) {
      if (!apis.contains(slug)) {
        out.add('api block "' + slug + '" is referenced by no instance');
      }
    }
    return out;
  }

  bool get closed => _closed;

  // close(): flush (solo: nothing in flight), then warn of what
  // validation cannot see. A typo'd key silently configuring nothing is
  // the worst outcome for a secrets-and-policy file.
  void close() {
    if (_closed) {
      return;
    }
    for (final warn in _unused()) {
      emit(<String, dynamic>{
        't': _now(),
        'kind': 'station',
        'meta': {'warn': warn},
      });
    }
    _closed = true;
    if (identical(_ambient, this)) {
      reset();
    }
  }

  void emit(Map<String, dynamic> ev) => _buffer.emit(ev);

  int _now() => DateTime.now().millisecondsSinceEpoch;

  String? _firstNonEmpty(List<dynamic> vals) {
    for (final v in vals) {
      if (v is String && '' != v) {
        return v;
      }
    }
    return null;
  }
}

Map<String, dynamic> _mapOf(dynamic m) {
  final out = <String, dynamic>{};
  if (m is Map) {
    m.forEach((k, v) => out[k.toString()] = v);
  }
  return out;
}

String _errMessage(dynamic err) {
  try {
    final m = (err as dynamic).message;
    return m is String && '' != m ? m : err.toString();
  } catch (_e) {
    return err.toString();
  }
}

final RegExp _authority = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://[^/?#]*');

// A URL reported whole loses its userinfo first: a value the broker never
// held, so no scrub can find it in the event.
String withoutUserinfo(String text) {
  final head = _authority.firstMatch(text);
  final at = null == head ? -1 : head.group(0)!.lastIndexOf('@');
  if (-1 == at) {
    return text;
  }
  return text.substring(0, text.indexOf('://') + 3) + text.substring(at + 1);
}

// The hosts policy's key, as URL.hostname reads it: the host after the
// userinfo's last `@` (Uri refuses a raw one), lower-cased, an IPv6 host
// with its brackets, and no port.
String policyHostname(String url) {
  final head = _authority.firstMatch(url);
  if (null == head) {
    return '';
  }
  final whole = head.group(0)!;
  final authority = whole.substring(whole.indexOf('://') + 3);
  final host = authority.substring(authority.lastIndexOf('@') + 1).toLowerCase();
  if (host.startsWith('[')) {
    final end = host.indexOf(']');
    return -1 == end ? '' : host.substring(0, end + 1);
  }
  final colon = host.indexOf(':');
  return -1 == colon ? host : host.substring(0, colon);
}

// The caller's own station options, from a feature map or sdkgen's
// ordered list.
Map<String, dynamic> _stationEntryOf(dynamic feature) {
  final out = <String, dynamic>{};
  if (feature is List) {
    for (final own in feature) {
      if (own is Map && 'station' == own['name']) {
        own.forEach((k, v) => out[k.toString()] = v);
        break;
      }
    }
    out.remove('name');
    return out;
  }
  final own = feature is Map ? feature['station'] : null;
  if (own is Map) {
    own.forEach((k, v) => out[k.toString()] = v);
  }
  return out;
}

// A list is init order as given, so station takes its pinned place
// itself: straight after `test`, else first.
dynamic _withStation(dynamic feature, Map<String, dynamic> own) {
  final entry = <String, dynamic>{..._stationEntryOf(feature), ...own};
  if (feature is! List) {
    final fmap = <String, dynamic>{};
    if (feature is Map) {
      feature.forEach((k, v) => fmap[k.toString()] = v);
    }
    fmap['station'] = entry;
    return fmap;
  }
  final rest = <dynamic>[
    for (final f in feature)
      if (!(f is Map && 'station' == f['name'])) f
  ];
  final at = rest.indexWhere((f) => f is Map && 'test' == f['name']) + 1;
  rest.insert(at, <String, dynamic>{'name': 'station', ...entry});
  return rest;
}
