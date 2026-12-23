// The station library core (design station.md, D1): fully functional
// in-process with no other component running, and attached to the local
// proxy (D2) when one answers (station-attach.md). A port of
// typescript/src/Station.ts, which is canonical.

import 'dart:convert' show base64, utf8;

import 'adapter.dart';
import 'allow.dart';
import 'attach.dart'
    show ATTACH_WAIT, after, appName, aside, carried, envelopeOf, placed, route;
import 'construct.dart';
import 'descriptor.dart';
import 'error.dart';
import 'events.dart';
import 'factory.dart' show Factory, FactoryEntry;
import 'factory.dart' as table;
import 'feature.dart';
import 'profile.dart';
import 'proxylink.dart' show ProxyLink;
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
  // One secret name per credential option, by position.
  final List<String> secretnames;
  final Place? place;
  PluginEntry(this.name, this.api, this.descriptor, this.rung, this.client,
      this.warnings, this.secretname,
      [this.secretnames = const <String>[], this.place]);
}

// One construction's handle (design station.md 3.6). It rides the station
// entry, and names the record of what that construction took out of the
// SDK's options, which the station keeps where the options cannot reach.
class Construction {
  final Station station;
  Construction(this.station);
}

class _Pending {
  final Map<String, dynamic> taken;
  final bool named;
  _Pending(this.taken, this.named);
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
  late final String _proxyMode;
  ProxyLink? _link;
  final Set<(String, String)> _warned = {};
  final Expando<_Pending> _pending = Expando();
  bool _closed = false;

  // Ambient instance (design station.md 10.2): open() is the idempotent
  // process-wide singleton; a second open() with conflicting options is
  // an error; `Station(opts)` stays isolated for tests and multi-tenant
  // hosts. open() is non-blocking: the proxy probe runs in the
  // background.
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

    final proxy = (_opts['proxy'] ?? 'auto').toString();
    _requireProxy = 'require' == proxy;
    _proxyMode = 'off' == proxy || 'require' == proxy ? proxy : 'auto';

    // The probe runs in the background (station.md 2.1); absence degrades
    // to solo with a warning naming the cause (14), and `require` fails
    // each operation instead.
    if ('off' != proxy) {
      final require = _requireProxy;
      _link = ProxyLink(proxy, (cause) {
        emit(<String, dynamic>{
          't': _now(),
          'kind': 'station',
          'meta': {
            'warn': require
                ? 'proxy not attached (' +
                    cause +
                    '); every operation fails station_no_proxy until it is'
                : 'proxy absent (' + cause + '); running solo',
          },
        });
      }, appName(_opts['folder'] is String ? _opts['folder'] as String : ''));
      _buffer.tap((ev) => _link?.queueEvent(
          ev, ev['plugin'] is String ? ev['plugin'] as String : null));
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
  // construction as connect: construction takes a resident credential out
  // of the options, and the registration hoists it.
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
    final client = ctor(_assemble(ref, ident, given, true));
    if (null == ref) {
      _warnUnapplied(client, given);
    }
    return client;
  }

  // What a construction path hands the SDK's constructor (design station.md
  // 3.6). The values it takes out wait for the registration that names them.
  // `as` and `instance` are station's own: they ride the feature entry,
  // never the SDK's options, which a generated SDK checks as closed.
  Map<String, dynamic> _assemble(String? ref, Map<String, dynamic> names,
      Map<String, dynamic> given, bool carry) {
    final merged = null == ref ? given : instanceOptions(_blockFor(ref), given);
    final sdkopts = _copy(merged)
      ..remove('as')
      ..remove('instance');
    final auth =
        null == ref ? null : table.factoryFor(refapi(ref))?.descriptor['auth'];
    final stripped = strip(auth, null != auth, sdkopts,
        null == ref ? '' : placeholderFor(ref));
    final handle = Construction(this);
    _pending[handle] = _Pending(stripped.taken, null != ref);

    final options = <String, dynamic>{...stripped.options};
    options['feature'] = _withStation(stripped.options['feature'], <String, dynamic>{
      'active': true,
      'station': handle,
      'calleropts': stripped.calleropts,
      ...names,
    });
    // The carried adapter rides extend for SDKs generated WITHOUT the
    // station feature; when the generated class exists the constructor uses
    // it and the extend copy is skipped by name (both delegate to
    // featureBinding, so behavior is identical).
    if (carry) {
      options['extend'] = <dynamic>[
        if (stripped.options['extend'] is List) ...(stripped.options['extend'] as List),
        adapterFeature(handle, stripped.calleropts),
      ];
    }
    return options;
  }

  static Map<String, dynamic> _ident(Map<String, dynamic> opts) {
    return <String, dynamic>{
      if (null != opts['as']) 'as': opts['as'],
      if (null != opts['instance']) 'instance': opts['instance'],
    };
  }

  // An unnamed connect learns its api from the SDK's config during
  // construction: too late for the block's options or base to reach the SDK.
  void _warnUnapplied(dynamic client, Map<String, dynamic> given) {
    final entry = boundEntry(client);
    final block = null == entry ? null : _blockFor(entry.name);
    if (null == entry || null == block) {
      return;
    }
    final declared = block['options'];
    final missed = <String>[
      if (declared is Map) ...declared.keys.map((k) => k.toString()),
      if (null != block['base']) 'base',
    ].where((k) => !given.containsKey(k)).toList()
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
  // caller's (3.5).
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
    return _assemble(ref, names, given, false);
  }

  Map<String, dynamic> _copy(dynamic opts) {
    final out = <String, dynamic>{};
    if (opts is Map) {
      opts.forEach((k, v) => out[k.toString()] = v);
    }
    return out;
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

  // Registration reads the SDK's options and writes nothing into them: an
  // SDK reads its options once, before any feature inits (design 3.6).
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
    final auth = descriptor['auth'];
    final rung = rungOf(auth, switchedOff(options), profilePlugin?['resolve']);
    final declared = _declaredRef(name);

    // Secret name precedence for the first credential: the feature option
    // (in-code, station.md 9 config.options.secret) beats the block, which
    // beats the default derived from the declared instance.
    final credential = auth is Map && auth['credential'] is List
        ? auth['credential'] as List
        : const [];
    final secretnames = 'none' == rung
        ? <String>[]
        : <String>[
            for (var i = 0; i < credential.length; i++)
              0 == i
                  ? _firstNonEmpty([
                        fopts is Map ? fopts['secret'] : null,
                        null == profilePlugin ? null : profilePlugin['secret'],
                      ]) ??
                      secretnameDefault(declared)
                  : secretnameDefault(declared, i)
          ];
    final secretname = secretnames.isEmpty ? null : secretnames.first;
    final binding = <String, dynamic>{
      'plugin': name,
      'instance': api,
      'placeholder': 'none' == rung ? null : placeholderFor(name),
      'secretname': secretname,
      'rung': rung,
    };

    _registry[name] = PluginEntry(name, api, descriptor, rung, client, warnings,
        secretname, secretnames, placeOf(auth, options, rung));
    _link?.bind(name, descriptor, declared);

    for (final w in warnings) {
      emit(<String, dynamic>{
        't': _now(),
        'kind': 'station',
        'plugin': name,
        'api': api,
        'meta': {'warn': w},
      });
    }
    _settleCredentials(name, api, auth, options, rung, fopts);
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

  // A credential held for an instance by position, as construction hoists
  // one; the scrub covers it from here on.
  void hoist(String name, String value, [int index = 0]) {
    _broker.hoist(name, value, index);
  }

  // What construction took out, now that the instance is known, and what the
  // SDK's options still hold: one warning for each (design 3.6).
  void _settleCredentials(String name, String api, dynamic auth,
      dynamic options, String rung, dynamic fopts) {
    final handle = fopts is Map ? fopts['station'] : null;
    final pending = handle is Construction ? _pending[handle] : null;
    final placeholder = placeholderFor(name);
    final classified = classify(auth, pending?.taken ?? <String, dynamic>{},
        options, placeholder, rung);
    final ids = credentialOptions(auth);
    void warn(String text) => emit(<String, dynamic>{
          't': _now(),
          'kind': 'station',
          'plugin': name,
          'api': api,
          'meta': {'warn': text},
        });

    final took = classified.hoisted.keys.toList();
    for (final option in took) {
      _broker.hoist(name, classified.hoisted[option]!, ids.indexOf(option));
    }
    if (took.isNotEmpty) {
      warn('a resident credential [' +
          took.join(', ') +
          '] was hoisted out of the SDK\'s options into the broker, for ' +
          'instance "' +
          name +
          '", which places it on each request; prefer configuring the ' +
          'secret name and letting sekreto resolve it');
    }

    for (final option in classified.kept) {
      _broker.hold('${optionValue(options, option)}');
    }
    final found = <String>[];
    if (classified.kept.isNotEmpty) {
      found.add('the SDK\'s options [' +
          classified.kept.join(', ') +
          '] hold a credential station did not put there, which the SDK ' +
          'places itself and station holds only to scrub' +
          (auth is Map && 'hmac' == auth['kind']
              ? ', since station does not hold an hmac key'
              : ''));
    }
    if (classified.dropped.isNotEmpty) {
      found.add('construction took [' +
          classified.dropped.join(', ') +
          '] out of the SDK\'s options, and instance "' +
          name +
          '" does not use them');
    }
    if (found.isEmpty) {
      return;
    }
    final fix = null == pending
        ? '; construct the SDK through station to have it hold the credential'
        : pending.named
            ? ''
            : '; pass { instance: "' +
                name +
                '" } to name the instance before construction';
    warn(found.join('; ') + fix);
  }

  // Design 16: an entity operation the allowlist does not admit, refused
  // before its request.
  StationError? refused(String name, dynamic opctx) {
    final policy = _mget(_mget(_blockFor(name), 'policy'), 'allow');
    final op = opOf(opctx);
    if (null == policy || null == op?.entity) {
      return null;
    }
    final code = allowCheck(policy, op, null);
    if ('ok' == code) {
      return null;
    }
    final err = allowRefusal(code, name, op, null);
    _emitErr(name, opctx, err);
    return err;
  }

  // A Basic credential is placed as one value, its second empty where no
  // store has it (design 5.3).
  Future<String> _credentialOf(String name, PluginEntry entry) async {
    final first = await _broker.value(name, entry.secretnames[0], 0);
    if ('basic' != _mget(entry.descriptor['auth'], 'kind')) {
      return first;
    }
    var second = '';
    if (1 < entry.secretnames.length) {
      try {
        second = await _broker.value(name, entry.secretnames[1], 1);
      } on StationError catch (e) {
        if ('station_secret_no_value' != e.code) {
          rethrow;
        }
      }
    }
    final composite = base64.encode(utf8.encode(first + ':' + second));
    _broker.hold(composite);
    return composite;
  }

  // A request whose SDK placed its own credential needs no value (design 3.6).
  bool _carries(String placeholder, String url, dynamic def) {
    final defurl = def is Map ? def['url'] : null;
    return holds(url, def is Map ? def['headers'] : null, placeholder) ||
        (defurl is String && holds(defurl, null, placeholder));
  }

  // Design 5.3: the placeholder where the SDK placed no credential, in the
  // copy.
  (String, dynamic) _filled(
      String name, PluginEntry? entry, String url, dynamic def) {
    if (null == entry || 'none' == entry.rung || null == entry.place) {
      return (url, def);
    }
    final defurl = def is Map && def['url'] is String ? def['url'] as String : null;
    final out = fill(entry.place, placeholderFor(name), url, defurl,
        def is Map ? def['headers'] : null);
    final copy = _copyFetchdef(def);
    copy['headers'] = out.headers;
    if (null != defurl) {
      copy['url'] = out.defurl;
    }
    return (out.url, copy);
  }

  // --- the transport middleware (design station.md 3.3, 5.3) ---

  // Errors come back as values, which the generated pipeline checks with
  // iserr; a send that fails as a direct one would throws, as that one does.
  Future<dynamic> transport(String name, dynamic inner, dynamic fctx,
      dynamic fullurl, dynamic fetchdef) async {
    final link = _link;
    final entry = _registry[name];
    final rung = entry?.rung ?? 'none';
    final live = 'live' == _clientMode(fctx);
    final policy = _blockFor(name)?['policy'];

    // Design 16: the allowlist, in every mode, before every other check.
    final allow = _mget(policy, 'allow');
    if (null != allow) {
      final op = opOf(fctx);
      final given = _mget(fetchdef, 'method');
      final method = null == given || '' == given || false == given ? 'GET' : '$given';
      final code = allowCheck(allow, op, method);
      if ('ok' != code) {
        final err = allowRefusal(code, name, op, method);
        _emitErr(name, fctx, err);
        return err;
      }
    }

    // Fail-closed means traffic (station.md 2.1): under `require` every
    // operation waits, bounded, for attachment - the operation path, never
    // the constructor.
    if (_requireProxy && (await _routed(rung, live)).containsKey('raise')) {
      return _noProxyRequire(name, fctx);
    }

    // Policy mode (design station.md 16): `block` is the kill switch, and
    // record, replay and mock need a proxy that serves them.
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
                  '" needs ' +
                  (null != link && link.isAttached()
                      ? 'a proxy that serves it, and the attached one does not'
                      : 'an attached proxy, and none is attached'));
      _emitErr(name, fctx, err);
      return err;
    }

    // Egress policy (design station.md 16): the hosts allowlist is enforced
    // at the seam every request crosses. When a policy is present, redirects
    // come back manual - a 3xx is a response like any other, so a Location
    // off the allowlist cannot pull an automatic credentialed follow-up to
    // an unapproved host (station.md 8.2's rule, applied at the library
    // seam).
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
    if (null != hosts && live) {
      senddef = _copyFetchdef(senddef);
      senddef['redirect'] = 'manual';
    }

    final next = await _routed(rung, live);
    if (next.containsKey('raise')) {
      return _requireProxy
          ? _noProxyRequire(name, fctx)
          : _noProxyR2(name, fctx);
    }
    if ('forward' == next['then'] && null != link) {
      return _viaProxy(
          link, name, entry, inner, fctx, fullurl.toString(), senddef);
    }
    return _direct(name, entry, inner, fctx, fullurl, senddef);
  }

  // A lost proxy is probed again first (station-attach.md 6), and an
  // operation that must wait for the probe waits once.
  Future<Map<String, dynamic>> _routed(String rung, bool live) async {
    final link = _link;
    if (null == link) {
      return route(_proxyMode, 'off', rung, live);
    }
    link.poke();
    final first = route(_proxyMode, link.linkState(), rung, live);
    if ('wait' != first['then']) {
      return first;
    }
    await link.attached(ATTACH_WAIT);
    return route(_proxyMode, link.linkState(true), rung, live);
  }

  StationError _noProxyRequire(String name, dynamic fctx) {
    final err = StationError('station_no_proxy',
        'proxy: "require" is set and no proxy is attached' + _causeOf());
    _emitErr(name, fctx, err);
    return err;
  }

  // Station.md 14: an R2 instance never falls back to the library's own
  // chain.
  StationError _noProxyR2(String name, dynamic fctx) {
    final err = StationError(
        'station_no_proxy',
        'instance "' +
            name +
            '" resolves its secret through the proxy (resolve: proxy), and ' +
            'no proxy is attached' +
            _causeOf());
    _emitErr(name, fctx, err);
    return err;
  }

  String _causeOf() {
    final cause = _link?.cause ?? '';
    return '' == cause ? '' : ' (' + cause + ')';
  }

  Future<dynamic> _direct(String name, PluginEntry? entry, dynamic inner,
      dynamic fctx, dynamic fullurl, dynamic senddef) async {
    final live = 'live' == _clientMode(fctx);
    if (live && 'R2' == entry?.rung) {
      return _noProxyR2(name, fctx);
    }
    final placeholder = placeholderFor(name);
    final filled = _filled(name, entry, fullurl.toString(), senddef);
    dynamic sendurl = filled.$1;
    senddef = filled.$2;
    var injected = false;

    // Injection: at the last boundary, below every recording feature, and
    // never into mock transports (station.md 3.3) - in test/mock modes the
    // placeholder rides through untouched, so real credentials never enter
    // in-memory mock stores. Copy-on-inject: the object graph reachable
    // from ctx/spec/ctrl keeps what the SDK put there (station.md 5.3).
    if (live &&
        null != entry &&
        'R1' == entry.rung &&
        _carries(placeholder, sendurl.toString(), senddef)) {
      String value;
      try {
        value = await _credentialOf(name, entry);
      } catch (e) {
        _emitErr(name, fctx, e);
        return e;
      }

      senddef = _copyFetchdef(senddef);
      final sent = substitute(
          sendurl.toString(), senddef['headers'], placeholder, value);
      senddef['headers'] = sent.headers;
      final defurl = senddef['url'];
      if (defurl is String) {
        senddef['url'] = substitute(defurl, null, placeholder, value).url;
      }
      injected = sent.url != sendurl || senddef['url'] != defurl;
      sendurl = sent.url;
    }

    final corr = _corrOf(fctx);
    final started = _now();

    dynamic res;
    try {
      res = await Future.value(inner(fctx, sendurl, senddef));
    } catch (e, stack) {
      _emitHttp(name, corr, fullurl, senddef, 0, started, 0);
      _emitErr(name, fctx, e);
      final clean = _scrubbed(e, injected);
      if (identical(clean, e)) {
        rethrow;
      }
      Error.throwWithStackTrace(clean, stack);
    }

    if (res is Error || res is Exception) {
      _emitHttp(name, corr, fullurl, senddef, 0, started, 0);
      _emitErr(name, fctx, res);
      return _scrubbed(res, injected);
    }

    return _responded(name, fctx, corr, fullurl, senddef, res, started, null);
  }

  // Bytes are the declared Content-Length, else what the link read. A
  // direct response arrives read whole, so only live text counts: the test
  // mock answers with a body no response carried.
  dynamic _responded(String name, dynamic fctx, String? corr, dynamic fullurl,
      dynamic senddef, dynamic res, int started, int? read) {
    var status = 0;
    var bytes = 0;
    if (res is Map) {
      final s = res['status'];
      if (s is num) {
        status = s.toInt();
      }
      final declared = _headerOf(res['headers'], 'content-length');
      final body = res['body'];
      if (null != declared) {
        bytes = int.tryParse(declared, radix: 10) ?? 0;
      } else if (null != read) {
        bytes = read;
      } else if (body is String && 'live' == _clientMode(fctx)) {
        bytes = utf8.encode(body).length;
      }
    }
    _emitHttp(name, corr, fullurl, senddef, status, started, bytes);
    return res;
  }

  // The envelope (design 8.2, station-attach.md 4). A gap the wire cannot
  // carry goes direct with a warning, or refuses where that would leak.
  Future<dynamic> _viaProxy(ProxyLink link, String name, PluginEntry? entry,
      dynamic inner, dynamic fctx, String fullurl, dynamic senddef) async {
    final rung = entry?.rung ?? 'none';
    final r2 = 'R2' == rung;
    final filled = _filled(name, entry, fullurl, senddef);
    fullurl = filled.$1;
    senddef = filled.$2;

    Future<dynamic> sideways(String why) async {
      if (aside(_proxyMode, rung).containsKey('raise')) {
        final err = StationError('station_no_proxy', why);
        _emitErr(name, fctx, err);
        return err;
      }
      _warnOnce(name, why + '; it goes directly instead');
      return _direct(name, entry, inner, fctx, fullurl, senddef);
    }

    final registered = await link.session(name);
    if (null == registered) {
      return sideways('instance "' +
          name +
          '" is not registered with the proxy' +
          _causeOf());
    }
    var session = registered;

    var value = '';
    if ('R1' == rung && _carries(placeholderFor(name), fullurl, senddef)) {
      try {
        value = await _credentialOf(name, entry!);
      } catch (e) {
        _emitErr(name, fctx, e);
        return e;
      }
    }

    final method = senddef is Map ? senddef['method'] : null;
    final given = senddef is Map && senddef['headers'] is Map
        ? senddef['headers'] as Map
        : const <String, dynamic>{};
    final body = senddef is Map ? senddef['body'] : null;
    final corr = _corrOf(fctx);
    final started = _now();

    // A grant comes only with a registration, so an approval given since
    // the last one shows up only on the next.
    if (r2 && null == session.binding['grant']) {
      session = await link.renew(name) ?? session;
    }

    for (var attempt = 0;; attempt++) {
      if (r2 && link.ageing(session)) {
        session = await link.renew(name) ?? session;
      }

      // What a forward can carry is the binding's to say, and a renewal may
      // change it.
      final carries = session.binding['carries'];
      final put = placed(
          rung, fullurl, {...given}, placeholderFor(name), value, carries);
      if (put.containsKey('gap')) {
        return sideways('the credential of "' +
            name +
            '" goes in the URL, where the proxy ' +
            (r2 ? 'cannot place it' : 'would capture it') +
            ' (station-attach.md §7)');
      }
      // httpFetch types a body its headers leave untyped.
      var headers = put['headers'] as Map;
      if (null != body &&
          !headers.keys.any((h) => 'content-type' == h.toString().toLowerCase())) {
        headers = {...headers, 'content-type': 'application/json'};
      }
      final env = envelopeOf(fullurl, method, headers, body, carries);
      if (null == env) {
        return sideways('the request body of "' +
            name +
            '" is ' +
            (carried(carries, 'body') ? 'neither text nor bytes' : 'not text') +
            ', which the proxy cannot carry (station-attach.md §7)');
      }
      final redacted = List<String>.from(put['redact'] as List);
      final credential = put['credential'] as String?;
      final secret = redacted.isNotEmpty || null != credential;

      final grant = session.binding['grant'];
      if (r2 && null == grant) {
        final state = session.binding['state'];
        final err = StationError(
            'station_no_proxy',
            'the proxy holds no grant for "' +
                name +
                '": it reports state "' +
                state.toString() +
                '" and resolve "' +
                (session.binding['resolve'] ?? 'library').toString() +
                '"' +
                ('pending' == state
                    ? '; approve it with `voxgig-station approve ' + name + '`'
                    : ''));
        _emitErr(name, fctx, err);
        return err;
      }

      final out = await link.forward(session, corr, env,
          grant: r2 ? grant.toString() : null,
          redact: redacted,
          credential: credential);

      if (out.containsKey('response')) {
        return _responded(name, fctx, corr, fullurl, senddef, out['response'],
            started, out['bytes'] as int);
      }
      // The upstream answered, and its body was cut short, as a direct read
      // may be.
      if (out.containsKey('failed')) {
        _emitHttp(name, corr, fullurl, senddef, 0, started, 0);
        _emitErr(name, fctx, out['failed']);
        throw _scrubbed(out['failed'], secret);
      }

      var next = after(_proxyMode, rung, attempt, out);
      if ('renew' == next['then']) {
        final fresh = await link.renew(name);
        if (null != fresh) {
          session = fresh;
          continue;
        }
        next = after(_proxyMode, rung, attempt + 1, out);
      }
      if (true == next['detach']) {
        link.lose(out.containsKey('lost')
            ? 'lost: ' + out['message'].toString()
            : 'refused: ' + out['refused'].toString());
      }
      if ('direct' == next['then']) {
        return _direct(name, entry, inner, fctx, fullurl, senddef);
      }

      if (out.containsKey('lost')) {
        _emitHttp(name, corr, fullurl, senddef, 0, started, 0);
        if (next.containsKey('raise')) {
          final err = StationError(
              'station_no_proxy',
              'the proxy was lost during the operation (' +
                  out['message'].toString() +
                  ')');
          _emitErr(name, fctx, err);
          return err;
        }
        final err = TransportError(
            'proxy lost during the operation: ' + out['message'].toString());
        _emitErr(name, fctx, err);
        throw _scrubbed(err, secret);
      }

      final message = redact(out['message']);
      if (!next.containsKey('raise')) {
        _emitHttp(name, corr, fullurl, senddef, 0, started, 0);
        final err = TransportError(message);
        _emitErr(name, fctx, err);
        throw err;
      }
      final raise = next['raise'] as String;
      final err = StationError(
          raise,
          true == next['detach']
              ? 'the proxy refused the operation (' +
                  out['refused'].toString() +
                  ': ' +
                  message +
                  ')'
              : raise == out['refused']
                  ? message
                  : 'the proxy refused a request this library built: ' +
                      message);
      _emitErr(name, fctx, err);
      return err;
    }
  }

  void _warnOnce(String name, String warn) {
    if (!_warned.add((name, warn))) {
      return;
    }
    emit(<String, dynamic>{
      't': _now(),
      'kind': 'station',
      'plugin': name,
      'api': refapi(name),
      'meta': {'warn': warn},
    });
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
    final resolved = featuresOf(name)['merged'] as Map<String, dynamic>;

    // Per-call features join the merge last (design 3.3 step 9), and the
    // result reaches the constructor in sdkgen's list form, init order.
    // Station's own entry is placed by options(), so no config can switch
    // off its reader; a caller's per-call entry rides on it.
    final extra = featuremap(_mget(overrides, 'feature'));
    final own = extra.remove('station');
    final merged = mergefeatures([resolved, extra]);

    // Every construction passes the checker, the call's own features with
    // the rest, so an unknown option fails here rather than configuring
    // nothing.
    final faults = checkfeatures(merged, entry.descriptor);
    if (faults.isNotEmpty) {
      throw StationError(faults[0].code, faultMessages(faults));
    }

    final feature = composefeatures(
        _orderPinned(merged).where((o) => 'station' != o.name).toList());
    if (own is Map) {
      feature.add(<String, dynamic>{..._copy(own), 'name': 'station'});
    }

    final opts = instanceOptions(block, overrides)..['feature'] = feature;

    if (null != as && as != name) {
      _aliasOf[as] = name;
    }

    // The instance name reaches the adapter as on the imperative path
    // (design 7.5).
    final names = <String, dynamic>{'instance': as ?? name};
    final ref = namedRef(<String, dynamic>{..._stationEntryOf(feature), ...names});
    return entry.construct(_assemble(ref, names, opts, true));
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
    final ref = _declaredRef(name);
    final api = refapi(ref);
    final pname = _profile['name'].toString();
    final profiles = _mget(_raw, 'profiles');
    final base = _mget(profiles, 'default') ?? const {};
    final overlay =
        'default' == pname ? const {} : (_mget(profiles, pname) ?? const {});

    final levels = [
      for (final at in _levels) 'default.' + at,
      for (final at in _levels) pname + '.' + at,
    ];
    final sources = featuresources(base, overlay, api, ref);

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

    final ordered = _orderPinned(merged);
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
  Future<Map<String, dynamic>> warm([List<String>? names]) async {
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
      // R2 runs no chain here: warm means the proxy holds a grant for it.
      if ('R2' == entry?.rung || 'proxy' == _mget(_blockFor(name), 'resolve')) {
        final link = _link;
        final s = null != link &&
                null != entry &&
                await link.attached(ATTACH_WAIT)
            ? await link.session(name)
            : null;
        (null != s?.binding['grant'] ? warmed : missed).add(name);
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

    for (final MapEntry(key: secretname, value: group) in bysecret.entries) {
      var resolved = true;
      try {
        await _broker.value(group[0], secretname);
      } catch (_e) {
        resolved = false;
      }
      (resolved ? warmed : missed).addAll(group);
    }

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
    final link = _link;
    return <String, dynamic>{
      'mode': null != link && link.isAttached() ? 'attached' : 'solo',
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
      if (null != link) 'proxy': link.status(),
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

  // close() warns of what validation cannot see: a typo'd key silently
  // configuring nothing is the worst outcome for a secrets-and-policy file.
  // Solo work happens at once; the future covers ending the proxy sessions.
  Future<void> close() {
    if (_closed) {
      return Future.value();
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
    return _link?.close() ?? Future.value();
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

// station is never in the merge, as feature.station is reserved, but it
// joins the order so a constraint against it meets its pin.
List<Ordered> _orderPinned(Map<String, dynamic> merged) {
  final ordered = resolveorder(<String, dynamic>{
    ...merged,
    'station': <String, dynamic>{'active': true},
  });
  checkpin(ordered);
  return ordered;
}

String? _headerOf(dynamic headers, String name) {
  if (headers is Map) {
    for (final e in headers.entries) {
      if (name == e.key.toString().toLowerCase() && null != e.value) {
        return e.value.toString();
      }
    }
  }
  return null;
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
