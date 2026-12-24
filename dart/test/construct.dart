// A port of typescript/test/construct.test.ts, which is canonical, with the
// allowlist cases of typescript/test/policy.test.ts.

import 'dart:async';
import 'dart:convert';

import '../lib/voxgig_station.dart';
import 'station.dart'
    show FakeCtx, FakeFeature, FakeOp, FakeUtility, bindCtx, check, eq, makeCtx;

const VALUE = 'sk-live 1';
const ENCODED = 'sk-live%201';

class Wire {
  final String url;
  final Map<String, dynamic> headers;
  Wire(this.url, this.headers);
}

typedef Placing = Map<String, dynamic> Function(Map<String, dynamic> table);

Map<String, dynamic>? stationEntry(dynamic feature) {
  if (feature is Map && feature['station'] is Map) {
    return Map<String, dynamic>.from(feature['station'] as Map);
  }
  if (feature is List) {
    for (final item in feature) {
      if (item is Map && 'station' == item['name']) {
        return Map<String, dynamic>.from(item);
      }
    }
  }
  return null;
}

// An SDK that reads its options once, when it is constructed (design
// station.md 3.6), so a feature that writes them later reaches nothing. Its
// auth step places what it read, as `auth` says.
class TableSDK {
  String mode = 'live';
  final List<dynamic> features = [FakeFeature('station')];
  final FakeUtility utility = FakeUtility();
  final Placing auth;
  final List<Wire> wire;
  late final Map<String, dynamic> table;
  late final FakeCtx ctx;

  TableSDK(Map<String, dynamic> options, Map<String, dynamic> config, this.auth,
      this.wire) {
    final feature = options['feature'];
    final extend =
        options['extend'] is List ? options['extend'] as List : const [];
    final rest = <String, dynamic>{...options}
      ..remove('feature')
      ..remove('extend');
    table = jsonDecode(jsonEncode(rest)) as Map<String, dynamic>;
    utility.fetcher = (dynamic fctx, dynamic url, dynamic def) async {
      wire.add(Wire('$url', Map<String, dynamic>.from(def['headers'] as Map)));
      return <String, dynamic>{'status': 200, 'headers': <String, dynamic>{}};
    };
    ctx = FakeCtx(
        client: this,
        utility: utility,
        options: <String, dynamic>{...rest, 'feature': feature},
        config: config);
    for (final f in extend) {
      if ('station' == f.name) {
        f.init(ctx, stationEntry(feature) ?? <String, dynamic>{});
        break;
      }
    }
  }

  Future<dynamic> call([dynamic op]) async {
    final placed = auth(table);
    final query = placed['query'];
    final url =
        'https://api.example.com/v1/notes' + (null == query ? '' : '?$query');
    final fctx = FakeCtx(client: this)..op = op;
    return utility.fetcher(fctx, url, <String, dynamic>{
      'method': 'GET',
      'url': url,
      'headers': <String, dynamic>{
        'accept': 'application/json',
        ...(placed['headers'] is Map ? placed['headers'] as Map : const {}),
      },
    });
  }
}

Map<String, dynamic> tableConfig(String slug, [Map<String, dynamic>? extra]) =>
    <String, dynamic>{
      'main': {'slug': slug, 'name': slug, 'version': '1.0.0'},
      'options': {
        'auth': {'prefix': 'Bearer'},
        'server': <String, dynamic>{},
      },
      'entity': <String, dynamic>{},
      ...?extra,
    };

Map<String, dynamic> bearer(Map<String, dynamic> table) => null == table['apikey']
    ? <String, dynamic>{}
    : <String, dynamic>{
        'headers': {'authorization': 'Bearer ${table['apikey']}'}
      };

List<String> warns(Station st, String plugin) => [
      for (final ev in st.events())
        if ('station' == ev['kind'] &&
            plugin == ev['plugin'] &&
            ev['meta'] is Map &&
            ev['meta']['warn'] is String)
          ev['meta']['warn'] as String
    ];

String basic(String user, String pass) =>
    'Basic ' + base64.encode(utf8.encode(user + ':' + pass));

Map<String, dynamic> lobConfig() => tableConfig('lob', {
      'needs': ['username', 'password'],
      'options': {
        'auth': {'prefix': 'Basic'},
        'server': <String, dynamic>{},
      },
      'schemes': [
        {
          'kind': 'basic',
          'name': 'BasicAuth',
          'needs': ['username', 'password'],
          'auth': {'prefix': 'Basic'},
        }
      ],
    });

Map<String, dynamic> placeBasic(Map<String, dynamic> table) =>
    null == table['username']
        ? <String, dynamic>{}
        : <String, dynamic>{
            'headers': {
              'authorization': basic(table['username'], table['password'])
            }
          };

Station allowStation(Map<String, dynamic> allow) => Station({
      'proxy': 'off',
      'config': {
        'station': 1,
        'profiles': {
          'default': {
            'sdk': {
              'gnarly-pets': {
                'policy': {'allow': allow}
              }
            }
          }
        }
      },
    });

void constructCases(void Function(String, FutureOr<void> Function()) testcase) {
  void cons(String name, FutureOr<void> Function() body) {
    testcase('construct: ' + name, () async {
      Station.reset();
      Station.resetFactories();
      try {
        await body();
      } finally {
        Station.reset();
        Station.resetFactories();
      }
    });
  }

  cons('a known instance gets the placeholder at construction, and its resident key is hoisted',
      () async {
    final wire = <Wire>[];
    final config = tableConfig('notes');
    TableSDK make(Map<String, dynamic> o) => TableSDK(o, config, bearer, wire);
    Station.provide('notes', Factory(config, make));
    final st = Station({'config': null, 'proxy': 'off'});

    final client = st.connect(make, {'instance': 'notes', 'apikey': VALUE});
    eq(client.table['apikey'], '[station:notes]', 'the placeholder');
    final before = canonicalSerialize(client.ctx.options['apikey']);
    await client.call();
    eq(canonicalSerialize(client.ctx.options['apikey']), before,
        'nothing is written into the options');

    eq(wire.map((w) => w.headers['authorization']).join('|'), 'Bearer ' + VALUE,
        'the wire');
    check(
        warns(st, 'notes')
            .any((w) => w.contains('[apikey]') && w.contains('hoisted')),
        warns(st, 'notes').join(' | '));
    check(!jsonEncode(st.events()).contains(VALUE), 'events hold no value');
    await st.close();
  });

  cons('an unnamed connect takes the key out, and the transport places it',
      () async {
    final wire = <Wire>[];
    final config = tableConfig('notes');
    final st = Station({'config': null, 'proxy': 'off'});

    final client = st.connect(
        (Map<String, dynamic> o) => TableSDK(o, config, bearer, wire),
        {'apikey': VALUE});
    check(!client.table.containsKey('apikey'), 'the SDK never holds the key');
    await client.call();
    eq(wire.map((w) => w.headers['authorization']).join('|'), 'Bearer ' + VALUE,
        'the wire');
    await st.close();
  });

  cons('sdk() and options() hand the constructor no credential of the caller\'s',
      () async {
    final wire = <Wire>[];
    final config = tableConfig('notes');
    Station.provide('notes',
        Factory(config, (Map<String, dynamic> o) => TableSDK(o, config, bearer, wire)));
    final st = Station({
      'proxy': 'off',
      'config': {
        'station': 1,
        'profiles': {
          'default': {
            'secrets': {
              'providers': [
                {
                  'kind': 'memory',
                  'values': {'NOTES_APIKEY': VALUE}
                }
              ]
            },
            'sdk': {
              'notes': {'base': 'https://eu.example.com'}
            },
          }
        }
      },
    });

    final built = st.sdk('notes');
    eq(built.table['apikey'], '[station:notes]', 'the placeholder');
    eq(built.table['base'], 'https://eu.example.com',
        'the profile base reaches the constructor');
    await built.call();

    final options =
        st.options(r'notes$spare', {'token': 'stray', 'apikey': 'resident'});
    eq(options['apikey'], r'[station:notes$spare]', 'the instance placeholder');
    check(!options.containsKey('token'), 'the stray token is out');
    check(!stationEntry(options['feature'])!['calleropts'].containsKey('apikey'),
        'the entry holds no key');

    eq(wire.map((w) => w.headers['authorization']).join('|'), 'Bearer ' + VALUE,
        'the wire');
    await st.close();
  });

  cons('sdkgen 5.0.0: a query scheme is filled where the SDK placed nothing',
      () async {
    final wire = <Wire>[];
    final config = tableConfig('orbit', {
      'needs': ['apikey'],
      'options': {
        'auth': {'name': 'key', 'prefix': ''},
        'server': <String, dynamic>{},
      },
      'schemes': [
        {
          'kind': 'apikey',
          'name': 'KeyQuery',
          'needs': ['apikey'],
          'auth': {'in': 'query', 'name': 'key', 'prefix': ''},
        }
      ],
    });
    final st = Station({'config': null, 'proxy': 'off'});

    final client = st.connect(
        (Map<String, dynamic> o) =>
            TableSDK(o, config, (_) => <String, dynamic>{}, wire),
        {'apikey': VALUE});
    await client.call();
    eq(wire[0].url, 'https://api.example.com/v1/notes?key=' + ENCODED, 'the query');
    check(!wire[0].headers.containsKey('authorization'), 'no header');
    await st.close();
  });

  cons('sdkgen 5.0.0 Basic: both values hoisted, placed as one composite',
      () async {
    final wire = <Wire>[];
    final config = tableConfig('lob', {
      'needs': ['username', 'password'],
      'options': {
        'auth': {'prefix': 'Basic'},
        'server': <String, dynamic>{},
      },
      'schemes': [
        {
          'kind': 'basic',
          'name': 'BasicAuth',
          'needs': ['username', 'password'],
          'auth': {'prefix': 'Basic'},
        }
      ],
    });
    Map<String, dynamic> placing(Map<String, dynamic> table) =>
        null == table['username']
            ? <String, dynamic>{}
            : <String, dynamic>{
                'headers': {
                  'authorization': basic(table['username'], table['password'])
                }
              };
    TableSDK make(Map<String, dynamic> o) => TableSDK(o, config, placing, wire);
    Station.provide('lob', Factory(config, make));
    final st = Station({'config': null, 'proxy': 'off'});

    final client = st.connect(make,
        {'instance': 'lob', 'username': 'alice', 'password': 'open sesame'});
    check(
        !client.table.containsKey('username') &&
            !client.table.containsKey('password'),
        'the SDK holds neither');
    await client.call();
    eq(wire[0].headers['authorization'], basic('alice', 'open sesame'),
        'one composite');
    eq(st.plugins()[0]['secretname'], 'lob.apikey', 'the first secret name');
    await st.close();
  });

  cons('Basic: the profile names both credentials by position, and the feature option replaces them whole',
      () async {
    Future<String> sent(dynamic secret, [dynamic opts]) async {
      Station.reset();
      Station.resetFactories();
      final wire = <Wire>[];
      TableSDK make(Map<String, dynamic> o) =>
          TableSDK(o, lobConfig(), placeBasic, wire);
      Station.provide('lob', Factory(lobConfig(), make));
      final st = Station({
        'proxy': 'off',
        'config': {
          'station': 1,
          'profiles': {
            'default': {
              'secrets': {
                'providers': [
                  {
                    'kind': 'memory',
                    'values': {
                      'LOB_USER': 'alice',
                      'LOB_PASS': 'open sesame',
                      'LOB_ADMIN': 'root',
                      'LOB_SECRET': 'derived',
                    },
                  }
                ]
              },
              'sdk': {
                'lob': {'secret': secret}
              },
            }
          }
        },
      });
      final client = null == opts ? st.sdk('lob') : st.connect(make, opts);
      await client.call();
      final first = st.plugins()[0]['secretname'];
      await st.close();
      return '$first ${wire[0].headers['authorization']}';
    }

    dynamic option(dynamic secret) => {
          'instance': 'lob',
          'feature': {
            'station': {'secret': secret}
          },
        };
    eq(await sent(['lob.user', 'lob.pass']),
        'lob.user ' + basic('alice', 'open sesame'), 'both written');
    eq(await sent(['lob.user']), 'lob.user ' + basic('alice', 'derived'),
        'a list of one derives the second');
    eq(await sent('lob.user'), 'lob.user ' + basic('alice', 'derived'),
        'a string is a list of one');
    eq(await sent(['lob.user', 'lob.pass'], option('lob.admin')),
        'lob.admin ' + basic('root', 'derived'), 'the option replaces the list');
    eq(await sent(['lob.user', 'lob.pass'], option('')),
        'lob.user ' + basic('alice', 'open sesame'), "'' is unset");
    eq(await sent('lob.user', option(['lob.admin', 'lob.pass'])),
        'lob.admin ' + basic('root', 'open sesame'), 'a list given as the option');
  });

  cons('a station secret option that is not a name or a list of names fails construction',
      () async {
    TableSDK make(Map<String, dynamic> o) =>
        TableSDK(o, lobConfig(), placeBasic, <Wire>[]);
    Station.provide('lob', Factory(lobConfig(), make));
    final st = Station({'config': null, 'proxy': 'off'});
    const where = 'instance "lob" feature "station" option "secret": ';
    for (final (secret, message) in [
      (3, 'station_secret_name: ' + where + 'secret name rejected by sekreto: 3'),
      (
        ['lob.user', 7],
        'station_secret_name: ' + where + 'second secret name rejected by sekreto: 7'
      ),
      (
        ['a.b', 'c.d', 'e.f'],
        'station_config_invalid: ' + where + 'secret lists 3 secret names'
      ),
    ]) {
      try {
        st.connect(make, {
          'instance': 'lob',
          'feature': {
            'station': {'secret': secret}
          },
        });
      } on StationError catch (e) {
        check(e.message.startsWith(message), e.message);
        continue;
      }
      throw StateError('construction took ' + jsonEncode(secret));
    }
    await st.close();
  });

  cons('hmac is the SDK\'s: its key stays, and station places nothing',
      () async {
    final wire = <Wire>[];
    final config = tableConfig('vault', {
      'needs': ['key.id', 'key.secret'],
      'options': {
        'auth': {'prefix': ''},
        'server': <String, dynamic>{},
      },
      'schemes': [
        {
          'kind': 'hmac',
          'name': 'Signed',
          'needs': ['key.id', 'key.secret'],
        }
      ],
    });
    Map<String, dynamic> placing(Map<String, dynamic> table) => <String, dynamic>{
          'headers': {
            'x-signature': 'signed:${table['key'] is Map ? table['key']['id'] : null}'
          }
        };
    TableSDK make(Map<String, dynamic> o) => TableSDK(o, config, placing, wire);
    Station.provide('vault', Factory(config, make));
    final st = Station({'config': null, 'proxy': 'off'});

    final client = st.connect(make, {
      'instance': 'vault',
      'key': {'id': 'kid', 'secret': 'ks'},
    });
    eq(canonicalSerialize(client.table['key']),
        canonicalSerialize({'id': 'kid', 'secret': 'ks'}), 'the key stays');
    await client.call();
    eq(
        canonicalSerialize(wire[0].headers),
        canonicalSerialize(
            {'accept': 'application/json', 'x-signature': 'signed:kid'}),
        'nothing placed');
    eq(st.plugins()[0]['rung'], 'none', 'unmanaged');
    check(
        warns(st, 'vault').any(
            (w) => w.contains('[key.id, key.secret]') && w.contains('hmac')),
        warns(st, 'vault').join(' | '));
    eq(st.redact('kid:ks'), '[redacted]:[redacted]', 'the scrub holds a kept key');
    await st.close();
  });

  cons('an unnamed connect keeps a name sdkgen derives, and says how to fix it',
      () async {
    final wire = <Wire>[];
    final config = tableConfig('partner', {
      'needs': ['partnerkey'],
      'options': {
        'auth': {'name': 'X-Partner-Key', 'prefix': ''},
        'server': <String, dynamic>{},
      },
      'schemes': [
        {
          'kind': 'apikey',
          'name': 'Partner',
          'needs': ['partnerkey'],
          'auth': {'name': 'X-Partner-Key', 'prefix': ''},
        }
      ],
    });
    final st = Station({'config': null, 'proxy': 'off'});

    final client = st.connect(
        (Map<String, dynamic> o) => TableSDK(
            o,
            config,
            (table) => <String, dynamic>{
                  'headers': {'x-partner-key': table['partnerkey']}
                },
            wire),
        {'partnerkey': VALUE, 'username': 'u'});
    eq(client.table['partnerkey'], VALUE, 'the SDK keeps a name it derives');
    await client.call();
    eq(wire[0].headers['x-partner-key'], VALUE, 'the SDK places what it holds');
    final said = warns(st, 'partner').join(' | ');
    check(
        said.contains('[partnerkey]') &&
            said.contains('[username]') &&
            said.contains('pass { instance: "partner" }'),
        said);
    await st.close();
  });

  cons('auth switched off places nothing', () async {
    final wire = <Wire>[];
    final config = tableConfig('notes');
    final st = Station({'config': null, 'proxy': 'off'});

    final client = st.connect(
        (Map<String, dynamic> o) => TableSDK(o, config, bearer, wire), {
      'auth': {'active': false}
    });
    await client.call();
    eq(canonicalSerialize(wire[0].headers),
        canonicalSerialize({'accept': 'application/json'}), 'nothing placed');
    eq(st.plugins()[0]['rung'], 'none', 'no rung');
    await st.close();
  });

  cons('an unmodifiable options map binds: registration writes nothing', () async {
    final config = tableConfig('notes');
    final st = Station({'config': null, 'proxy': 'off'});
    final ctx = FakeCtx(
        client: _Bare(),
        utility: FakeUtility()
          ..fetcher = (dynamic f, dynamic u, dynamic d) async =>
              <String, dynamic>{'status': 200},
        options: Map<String, dynamic>.unmodifiable({
          'apikey': 'resident',
          'feature': Map<String, dynamic>.unmodifiable({}),
        }),
        config: config);
    featureBinding(ctx, {'station': st});
    eq(st.plugins()[0]['name'], 'notes', 'registered');
    check(
        warns(st, 'notes')
            .any((w) => w.contains('[apikey]') && w.contains('through station')),
        warns(st, 'notes').join(' | '));
    await st.close();
  });

  // The allowlist (design station.md 16).

  cons('an entity op the allowlist does not admit is refused at PrePoint', () async {
    final st = allowStation({
      'op': ['load', 'pet.list']
    });
    final binding = bindCtx(st, makeCtx())!;

    FakeCtx opctx(String entity, String name, [dynamic reqmatch]) =>
        FakeCtx()
          ..op = FakeOp(entity, name)
          ..reqmatch = reqmatch ?? <String, dynamic>{};

    final refused = opctx('pet', 'create');
    binding.prePoint(refused);
    final point = refused.out['point'];
    check(point is StationError, 'a refusal');
    eq((point as StationError).code, 'station_op_allow', 'code');
    eq(
        point.message,
        'station_op_allow: operation "pet.create" denied by the allow.op '
        'policy of plugin "gnarly-pets"',
        'message');

    for (final name in ['load', 'list']) {
      final admitted = opctx('pet', name);
      binding.prePoint(admitted);
      check(!admitted.out.containsKey('point'), 'pet.' + name);
    }

    final acted = opctx('pet', 'create', <String, dynamic>{r'$action': 'adopt'});
    binding.prePoint(acted);
    eq(
        (acted.out['point'] as StationError).message,
        'station_op_allow: operation "pet.create:adopt" denied by the allow.op '
        'policy of plugin "gnarly-pets"',
        'an action is the most specific key');

    final raw = FakeCtx()..op = FakeOp('', 'direct');
    binding.prePoint(raw);
    check(!raw.out.containsKey('point'), 'raw access waits for the transport');

    eq(
        [
          for (final ev in st.events())
            if ('error' == ev['kind']) ev['err']['code']
        ].join(','),
        'station_op_allow,station_op_allow',
        'one error event each');
    await st.close();
  });

  cons('each request meets the allowlist in the transport, in test mode too',
      () async {
    final st = allowStation({
      'op': ['pet.load', 'direct'],
      'method': ['get'],
    });
    var sent = 0;
    final ctx = makeCtx(inner: (dynamic f, dynamic u, dynamic d) async {
      sent++;
      return <String, dynamic>{'status': 200, 'headers': <String, dynamic>{}};
    });
    (ctx.config['options'] as Map).remove('auth');
    ctx.client.mode = 'test';
    bindCtx(st, ctx);

    Future<dynamic> send(FakeOp? op, String method) {
      final fctx = FakeCtx(client: ctx.client)..op = op;
      return ctx.utility.fetcher(fctx, 'https://api.x.com/v1',
          <String, dynamic>{'method': method, 'headers': <String, dynamic>{}});
    }

    String codeOf(dynamic out) =>
        out is StationError ? out.code : '${out['status']}';

    eq(codeOf(await send(FakeOp('pet', 'load'), 'GET')), '200', 'admitted');
    eq(codeOf(await send(FakeOp('', 'direct'), 'GET')), '200', 'raw admitted');
    eq(codeOf(await send(FakeOp('pet', 'remove'), 'GET')), 'station_op_allow',
        'op refused');
    eq(codeOf(await send(FakeOp('', 'direct'), 'POST')), 'station_method_allow',
        'method refused');
    eq(codeOf(await send(null, 'DELETE')), 'station_method_allow',
        'no operation, method checked');
    eq(sent, 2, 'two requests reached the wire');
    await st.close();
  });
}

class _Bare {
  String mode = 'live';
  final List<dynamic> features = [FakeFeature('station')];
}
