# station - Dart

Dart port of the canonical TypeScript implementation
([`../typescript`](../typescript)) of the station library core - solo
mode ([design](../docs/design/station.md) D1): plugin registry,
profiles, `station.json` validated against the config shape at
`open()`, the secret broker over sekreto with placeholder injection, the
descriptor normalizer + canonical serializer, the three-level feature
merge and its order, the declarative front door, the bounded event
ring + tap, and the transport middleware the generated station feature
delegates to.

It attaches to the local proxy as the canonical library does
([`station-attach.md`](../docs/design/station-attach.md)): with the
daemon running, a live operation goes through it, and without one
`auto` stays solo with one warning event and `require` fails operations
closed with `station_no_proxy`. The link speaks HTTP through `dart:io`'s
`HttpClient`, on the event loop as the canonical's does, so attaching
adds no dependency.

```sh
make test           # pub get against a struct checkout, then dart run test/run.dart:
                    # the unit suites, the front door, attaching, and the
                    # spec/station.json corpus through the sibling voxgig/omni
                    # checkout (../../omni - Dart imports are static, so the
                    # sibling layout is assumed)
make build          # pub get, then dart analyze
make install-check  # resolve from git by the entries under Install, use with no checkout
```

## Dependencies

voxgig/struct, voxgig/sekreto and voxgig/plugin are this port's three
dependencies (design §9, §10), and each is a **runtime** dependency,
not a test one: `validateConfig` runs at `open()`, the secret broker
resolves through sekreto, and plugin holds the ref grammar, the
feature order and the option ladder (design §3.3, §6.1, §8.4). A
station port may take those three and no other. pub fetches struct,
but can fetch neither sekreto's Dart port nor plugin's Dart library,
so the package carries a copy of each (see below).

The `voxgig_struct` on pub.dev does not know the `$NOF` validator the
config shape uses, so `pubspec.yaml` takes struct by git: the `dart/`
directory of voxgig/struct, at the commit `python/pyproject.toml` pins.
An application resolves that entry with station's (see Install). `make
test` and `make build` point pub at a struct checkout instead, through
a `pubspec_overrides.yaml` they write, finding the checkout by
`$STRUCT_HOME`, then a sibling directory, then two fixed fallbacks, as
the other ports take the checkout CI makes. Git ignores the override and
the lock pub writes beside it.

omni drives only the conformance suite, which imports its Dart runner
from the sibling checkout by relative path. Nothing under `lib/` reaches
it, and `make omni-isolation`, at the repository root, checks that
`pubspec.yaml` never names it.

### sekreto and plugin are carried, not fetched

sekreto's Dart port keeps its code in `src/` and `plugins/`, with no
`lib/`, and imports voxgig/plugin's Dart library through a package
config only sekreto's own Makefile writes; plugin's Dart port has no
pubspec. So pub can fetch neither, from git or by path, and this
package carries both under `lib/src/vendor/`. `sekreto/` holds
sekreto's `src/` and `plugins/`, read out of git at the commit
`tools/vendor.py` pins as `SEKRETO_DART_COMMIT`, the one CI checks out,
and `plugin/` holds plugin's `dart/lib/`, read from the checkout, as
the perl payload's copy is. Each file is stamped with its source, and
plugin's package imports become relative ones; any other package
import is refused. `make vendor-check`, at the repository root,
compares both with their sources, and `make vendor-refresh` rewrites
them. `lib/src/secrets.dart` imports sekreto's copy, and `ref.dart`,
`feature.dart` and `profile.dart` import plugin's, the one sekreto's
copy imports, so a build holds one plugin. The package exports
neither. [`lib/src/vendor/VENDORED.md`](lib/src/vendor/VENDORED.md)
says the rest.

### plugin's three pieces

`ref.dart`, `feature.dart` and `profile.dart` call plugin, one piece
each:

- **The ref grammar** is plugin's `checkName` and `checkTag`.
- **The feature order** is plugin's `resolveOrder`. plugin orders
  refs, and a feature's name need not be one, so each feature goes as
  its position. Each band goes as its rank among the bands, counted by
  value: plugin's Dart port reads a band as an `int`, so 0.5 is 0, and
  turns a whole `double` into one, which Dart clamps past an `int`'s
  range and refuses for an infinite one. A feature keeps the band it
  declared. A cycle is still `station_feature_order`, with the names
  sorted.
- **The option ladder** is plugin's `resolveOptions`: each `api`
  block is a definition default and each `sdk` block an instance, in
  the base profile and then in the selected one. plugin merges maps
  deeply unless the shape says otherwise, so the block shape marks
  every map-valued block key `replace`, and `BLOCK_SHAPE` is held to
  the grammar by a test. plugin copies the maps it merges and hands
  every other value back as given, so an SDK receives a code-supplied
  block's own objects. `resolveProfile` checks every block key first,
  and refuses one no ref can be in station's own words.

### The config shape is a mirror

`spec/config-shape.json` is the config grammar, as data, and the copy
every port reads. A package cannot read `spec/`, and `validateConfig`
runs at `open()`, so `lib/src/config_shape.dart` carries a **mirror** of
it as a raw string. `make sync-shape`, at the repository root, rewrites
the mirror, and refuses a shape holding a triple quote, which that
string cannot carry. The corpus suite's `conform: shape mirror` compares
the two and fails on drift. Never hand-edit the mirror: change
`spec/config-shape.json` and re-run `make sync-shape`.

## Install

Not on pub.dev, so an application takes the port from this repository at
a commit, by a git dependency whose `path` is this port's directory, in
its `pubspec.yaml`:

```yaml
dependencies:
  voxgig_station:
    git:
      url: https://github.com/voxgig/station.git
      ref: <commit>
      path: dart
```

A generated SDK names station by the requirement the station feature
writes into its `pubspec.yaml`, `voxgig_station: '>=0.5.0'`, which pub
looks for on pub.dev. Beside such an SDK, the application repeats the
entry under `dependency_overrides`, which every package in its graph
takes:

```yaml
dependency_overrides:
  voxgig_station:
    git:
      url: https://github.com/voxgig/station.git
      ref: <commit>
      path: dart
```

Without the override, pub stops: one package asks for station from git
and another from pub.dev. The port's one dependency, struct, is a git
dependency too, so neither entry needs a package server.

`make install-check` resolves the tree the commit `HEAD` names (or
`REV`) by these entries with a fresh `PUB_CACHE` and no package server,
twice: alone, by the first, and beside a package standing in for a
generated SDK, which names station as the feature does, by both. Pub
must refuse the second without the override. It then uses station from
a directory with no checkout in reach: a station.json that is not JSON
is refused, and so is one outside the config shape, by struct's
validate; the adapter binds through the ambient station, an environment
secret is resolved through the sekreto station carries, placed in the
request and redacted, and station and struct
both load from pub's cache. It resolves the committed tree, so commit
first. It needs GitHub, from which pub fetches struct at the pinned
commit, but no package server, and is not part of `make test`.

## Use (inside a generated Dart SDK)

The two-line quickstart (design station.md 11) - pass the generated
constructor as a tear-off:

```dart
import 'package:voxgig_station/voxgig_station.dart';

final station = Station.open();
final pad = station.connect(TaskpadSDK.new);

final todos = await pad.Todo().list();
```

Inverted binding works on the constructor the SDK already generates:

```dart
final st = Station.open();
final pad = TaskpadSDK(st.options());
```

`st.options(r'taskpad$eu', extra)` names the instance first: the SDK is
constructed with that instance's block `options` and `base` under your
own, one top-level key at a time, and the binding registers under
`taskpad$eu`. A top-level `instance`, or an `as` that is a full ref,
names it the same way.

`adopt()` is the retrofit path for SDKs generated without the station
feature - the library's carried adapter rides `options.extend` and the
generated constructor's featureorder tolerance (sdkgen station.md 9.3):

```dart
final pad = station.adopt(TaskpadSDK.new, {'apikey': resident});
```

A generated SDK reads its options once, as it is constructed, so station
writes nothing into them after that (design §3.6). Every construction
path, `connect()`, `adopt()`, `options()`, `sdk()` and `create()`, takes
the credential options out of what the SDK is constructed with
(`lib/src/construct.dart`). An instance whose api is provided and takes
an API key or a bearer token gets the placeholder at each of its
credential options. Registration hoists what the instance's auth takes,
and warns once of what the SDK still holds and of what was dropped; an
hmac instance keeps its key options, as station holds no hmac key. The
transport wrap checks the profile's allowlist first (`lib/src/allow.dart`),
puts the placeholder where the SDK placed none, in a header, the query
or a cookie, and swaps the value in at the last boundary, the two values
of a Basic instance as one composite. An entity operation the allowlist
denies ends at `PrePoint`, with the refusal in `ctx.out['point']`, which
a generated SDK takes as the operation's failure.

## The declarative front door (design §6)

`station.json` declares the instances; the application asks for one by
name and station constructs it, wraps it and registers it:

```dart
import 'package:voxgig_station/voxgig_station.dart';

// ONE LINE PER API - see "`package` is not honoured here" below.
Station.provide('taskpad', Factory(taskpadConfig, TaskpadSDK.new));

final st = Station.open();
final pad = st.sdk('taskpad') as TaskpadSDK;   // constructed once, then cached
```

A factory is the **SDK's own embedded config plus a constructor**, not
a bare constructor: station composes the ordered feature list *for* the
constructor, so it needs the feature option schemas and transport roles
before construction, and the config is the only thing that carries them
that early. The descriptor is normalized at `provide` time, which is
what lets `check()` validate every instance's feature config with
nothing constructed. The same constructor with the same config object
again is a no-op; any other for the same api is
`station_factory_conflict`.

`construct` takes station's options map, the form a generated
constructor already accepts, so a tear-off serves; `sdk()` hands the
client back as `dynamic`, and the caller casts. `taskpadConfig` stands
for the SDK's embedded config, as a map, which the application passes:
the generated adapter does not hand it over.

| | |
|---|---|
| `st.sdk(name)` | construct on first ask, then CACHED by name |
| `st.create(name, overrides)` | an UNCACHED client under an auto-assigned integer tag |
| `st.instances()` | every DECLARED instance, sorted, with `active`, `live` and `rung` |
| `st.plugins()` | every LIVE instance, auto-tagged entries included |
| `st.features(filter)` | the fleet feature view: instance × feature, with provenance |
| `st.featuresOf(name)` | one instance's merged features, order, and which level set each value |
| `st.check()` | construct every active declared instance now, and report every failure |
| `st.warm(names)` | resolve secrets, once per distinct secret name; an R2 instance is warm when the proxy holds a grant for it |
| `st.options(name, extra)` | the inverted binding, with the instance name |

`features('taskpad')` takes the text as an instance name or an api. A
map filter names the `instance` (a name or an api) or the `api`, and its
`feature` narrows the view to the instances that set that feature, and
each row to it.

The front door is synchronous but for `warm()` and `close()`, which
return a `Future`: `warm()` asks the proxy whether it holds an R2
instance's grant, and `close()` flushes the events still queued and
ends every session. Secrets come from sekreto's chain, the environment
unless the profile names other stores, and instances that share one
secret name cost one lookup between them.

A config's feature maps keep the order they were written in, as Dart's
maps keep insertion order, so §8.4's last tie-break, the declared order,
holds here as it does in the canonical port.

## `package` is not honoured here (design §6.3, and it is a divergence)

Of §6.2's three paths to a factory this port has **one**:
`Station.provide`, called by the application. Dart has no import by
name at run time, so the loader (`api.<slug>.package`) cannot exist,
and no module-init hook, so neither can self-registration.

So `package` and `export` **stay in the grammar** - they are shape keys,
the corpus validates configs carrying them, and one `station.json`
serves a polyglot fleet - and are **ignored here, with one warning
event per api at `open()`**, never an error. `station_no_factory` names
the one remedy this port offers, and says plainly that `package` is not
honoured. `station_sdk_load` stays in the §14 catalog (the `errors`
section pins every code for every port) and is never raised.

## Layout

| File | Contents |
|---|---|
| `lib/src/station.dart` | the core: ambient instance, registry, transport middleware, the front door, the events surface, and each operation's route, directly or through the proxy |
| `lib/src/attach.dart` | the wire's pure decisions, which the corpus runs: discovery, the proof, the degrade causes, the envelope's headers and body, and the `app` a registration names |
| `lib/src/proxylink.dart` | the link to the proxy: the probe, a session per instance, heartbeats, grants, event batches and `/v1/forward`, over `dart:io`'s `HttpClient` |
| `lib/src/factory.dart` | `Factory`, and the process-global factory table behind `provide` (ports `factory.ts`) |
| `lib/src/feature.dart` | the three-level feature merge, the constraint-and-band order, on plugin's resolver, the descriptor-derived §8.5 checker (ports `feature.ts`) |
| `lib/src/ref.dart` | the instance ref grammar, plugin's, and the registry key an SDK binds as (ports `ref.ts`) |
| `lib/src/shape.dart` | `normalizeConfig` + `validateConfig`, over struct's validate (ports `shape.ts`) |
| `lib/src/config_shape.dart` | the generated mirror of `spec/config-shape.json` (`make sync-shape`) |
| `lib/src/adapter.dart` | featureBinding, wrap-position guard, the callable-class transport wrap, hook bridge, carried adapter |
| `lib/src/construct.dart` | what a construction hands the SDK: the credential options taken out, the placeholder, and where the transport places it (ports `construct.ts`) |
| `lib/src/allow.dart` | the allowlist: the keys an operation is admitted by, and the refusal (ports `allow.ts`) |
| `lib/src/descriptor.dart` | envtoken/secretname grammar, descriptor normalizer, canonical serializer |
| `lib/src/profile.dart` | station.json lookup, profile resolution, the design-3.3 instance merge, on plugin's option ladder |
| `lib/src/secrets.dart` | the broker, over the copy of sekreto in `lib/src/vendor/` |
| `lib/src/vendor/` | sekreto's Dart port and plugin's Dart library, as `make vendor-refresh` copies them (`VENDORED.md`) |
| `lib/src/events.dart` | bounded ring + taps |
| `lib/src/error.dart` | the station.md 14 error catalog |
| `test/conform.dart` | the shared `spec/station.json` corpus via voxgig/omni, its completeness guard, and the shape mirror check |
| `test/declarative.dart` | the front door, against a stand-in SDK |
| `test/construct.dart` | construction against a stand-in SDK that reads its options once, and the allowlist's refusals |
| `test/plugin.dart` | station's side of each call into voxgig/plugin: the grammar, the order and the ladder |
| `test/station.dart` | unit cases the corpus cannot reach without an SDK |
| `test/attach.dart` | attaching: an in-process fake proxy, an `http` event's bytes, and the daemon in `proxy/`, run plainly and as the testkit, when it is built |

## Corpus completeness

`test/conform.dart` carries two named tables: `DRIVERS`, the sections
this port runs, and `PENDING`, the sections it deliberately does not,
each with its reason. The section runs are derived from `DRIVERS`, so a
section named there cannot silently fail to run, and `conform: sections
covered` reads `spec/station.json` and asserts that the two tables
together cover **exactly** the sections the corpus carries. A section
added to the corpus and not picked up here fails loudly; a stale driver
or a stale pending pin fails too.

All nineteen sections run. `PENDING` is empty: the wire's three
sections, `degrade`, `envelope` and `redact`, run with the rest, since
this port attaches to the proxy.

`test/run.dart` gives the library a home of its own before any case
runs (`environmentOverride`): a Station opened with the default
`proxy: "auto"` reads the token file under `HOME`, so without it the
suite would attach to a daemon the developer runs. The daemon cases run
the binary `make -C ../proxy build` builds, or the one
`STATION_PROXY_BIN` names, with `HOME` in a folder of their own, so the
token they read is the one that daemon wrote. They skip, naming why,
without the binary, and the IPv6 case skips where `::1` cannot bind.
The summary counts a skipped case apart from the ones that pass, as it
does the cases that need `make test`'s environment variables when the
suite runs without them.

## Notes

- **Secrets resolve through sekreto** (design station.md 2.2, 5): the
  broker opens the copy of sekreto's Dart port this package carries
  over the profile's chain, the environment when it names none, with
  every kind that port has: env, memory, dotenv and file, and its ten
  plugin kinds, a vault among them. The env store reads the sekreto
  env key of the secret name (`gnarly_pets.apikey` ->
  `GNARLY_PETS_APIKEY`). The mini vault, which sekreto's Dart port
  lacks, is refused at `open()` in sekreto's words, as any kind the
  port lacks is. A store that cannot answer fails the lookup with
  `station_secret_error`, and never falls through to the next. With
  `resolve: proxy` the proxy's sekreto runs the chain instead, and the
  value never enters the process.
- **The transport wrap is a callable class** (`StationTransport`), not a
  closure: Dart closures cannot carry the ts port's `__station__` marker
  property, so the wrap's concrete type IS the double-wrap/position
  marker, checked with `is`.
- **Errors travel as values.** The transport middleware returns
  `StationError` (an `Exception` carrying `code`/`message`) instead of
  throwing, matching the generated dart pipeline's `iserr` convention;
  only construction-time misuse (open conflict, wrap order, double
  bind) throws.
- The hook bridge keeps its per-operation correlation state in
  `ctx.out['station$']` - the per-op scratch map every generated
  Context carries (the same slot the java/csharp ports use).
- **The link runs on the event loop.** Dart's event loop works as
  Node's does, so the link follows the canonical's method for method,
  and an operation that needs the proxy awaits the probe. The heartbeat's clock runs in
  an isolate of its own, whose port leaves the application's isolate
  free to end, as Node's unreferenced timer does: a `Timer` would hold
  the program open. The quarter-second wait before a batch of events
  is an ordinary `Timer`, so a program that ends without `close()`
  sends what is queued first, within a call's 5-second bound, where
  the canonical's ends at once and drops it.
- **A client per exchange.** Each call to the proxy opens an
  `HttpClient` of its own and closes it once the answer is read, and
  its bound covers the connection as well as the answer. A proxy that
  stops refuses the next call, which goes directly under `auto` and R1.
  `HttpClient` speaks TLS, so the link takes an `https` proxy URL,
  which the perl and swift links refuse.
- **A forwarded body gets the type the SDK's own send gives it.** A
  Dart SDK's fetcher gives every body `application/json`, so the
  envelope carries that type where the request names none. A request
  with no body carries no type.
- **Every forwarded answer is read whole** and shaped as the SDK's
  fetcher shapes the answer it reads: the text, and that text parsed as
  JSON. A Dart SDK reads every body whole, so nothing is streamed, and
  the generated adapter needs no change.
- **Bytes travel as bytes.** A Dart SDK builds every body as text, so
  a body of bytes reaches the transport only from a caller that hands
  it bytes. The envelope carries those as §4 of `station-attach.md`
  says, where the SDK's own send writes their `toString()`. A body that
  is neither text nor bytes goes directly, with one warning, and fails
  `station_no_proxy` under `require` or R2 (`station-attach.md` §7).
- **No cancellation.** A Dart SDK cannot cancel a request in flight, so
  a forward runs to its answer or to its bound.
- **An `http` event's `bytes`** is a declared `Content-Length`, else the
  bytes read, else a text body's length in UTF-8 bytes. A declared
  length is read whole, so `7x` counts none, where the canonical's
  `parseInt` reads 7.
- **The `app` a registration names** is the `name` in the nearest
  `pubspec.yaml` up from the application root, the `folder` that
  `open()` searches for `station.json`, without leaving its repository;
  else the file name of the main script.
- **A token file that is not UTF-8 reads as no token**, as a missing or
  blank one does: the library goes solo at once, naming `not found`,
  where the canonical probes with the text it decodes.
