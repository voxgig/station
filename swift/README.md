# station - Swift

Swift port of the canonical TypeScript implementation
([`../typescript`](../typescript)) of the station library core - solo
mode ([design](../docs/design/station.md) D1): plugin registry,
profiles, `station.json` validated against the config shape at
`open()`, the secret broker over sekreto with placeholder injection, the
descriptor normalizer + canonical serializer, the three-level feature
merge and its order, the declarative front door, the event ring/tap, and
the transport middleware decisions the generated station feature
delegates to.

It attaches to the local proxy as the canonical library does
([`station-attach.md`](../docs/design/station-attach.md)): with the
daemon running, a live operation goes through it, and without one
`auto` stays solo with one warning event and `require` fails operations
closed with `station_no_proxy`. The link reads and writes HTTP/1.1 over
a POSIX socket itself, on threads of its own, so attaching adds no
dependency.

```sh
make test         # links vendor/struct, vendor/plugin and vendor/omni to their checkouts, then
                  # `swift test` and `make beside-sdk`
make build-clean  # removes the omni link and builds the LIBRARY alone - the proof
                  # that nothing shipped names omni (register 4.13)
make beside-sdk   # builds a stand-in for a generated SDK with `secrets` beside the port, and runs it
make sync-shape   # rewrites the config shape's mirror from spec/config-shape.json
```

## Dependencies

voxgig/struct, voxgig/sekreto and voxgig/plugin are this port's three
dependencies (design §9, §10), and each is a **runtime** dependency, not
a test one: `Shape.validateConfig` runs at `open()`, the secret broker
resolves through sekreto, and plugin holds the ref grammar, the feature
order and the option ladder (design §3.3, §6.1, §8.4). A station port
may take those three and no other. struct and plugin are checkouts this
package links; sekreto is a copy it carries.

struct has no Swift package registry entry, so `Package.swift` names
`vendor/struct`, a link `make vendor-struct` makes to the `swift/`
directory of a struct checkout, found by `$STRUCT_HOME`, then a sibling
directory, then two fixed fallbacks.

plugin's Swift port is sources with no manifest: `swiftc` is its whole
build. So `Package.swift` builds them as a target of this package, from
`vendor/plugin/src`. `vendor/plugin` is a link `make vendor-plugin`
makes to the `swift/` directory of a plugin checkout, found by
`$PLUGIN_HOME` the same way.

The target is `VoxgigStationPlugin`, and not `VoxgigPlugin`, the name
plugin's own Makefile gives the module. A generated SDK with the
`secrets` feature builds the plugin it vendors as a `VoxgigPlugin`
target of its own, and names this package as a dependency. SwiftPM
takes one target of a name in a build, so under plugin's name that SDK
does not resolve. Under station's, the SDK and this port each run their
own copy, and the two exchange no value.

sekreto's Swift port is sources with no manifest too, and a link to them
would not do: they import `VoxgigPlugin` and `Sekreto`, and such an SDK
has a target of each name. So the package carries a copy, whose imports
name `VoxgigStationPlugin` and `VoxgigStationSekreto` instead:
`Sources/vendor/sekreto/` holds sekreto's `src/` and `plugins/`, read
out of git at the commit `tools/vendor.py` pins as
`SEKRETO_SWIFT_COMMIT`, the one CI checks out, with four repairs of
station's. `make vendor-check`, at the repository root, compares it with
its source, and `make vendor-refresh` rewrites it.
[`Sources/vendor/VENDORED.md`](Sources/vendor/VENDORED.md) names the
repairs, and says the rest.

`make beside-sdk` lays out a stand-in for such an SDK, builds it beside
the port, and runs its plugin and sekreto and then this port's.

Every target that builds makes both links first, and nothing builds
without them: with no plugin link SwiftPM stops at `invalid custom path
'vendor/plugin/src' for target 'VoxgigStationPlugin'`. An application
that takes this package by path needs the same two links in this
checkout (`make vendor-struct vendor-plugin`), as the manifest names
them relative to itself.

`Station.swift`, `Feature.swift` and `Profile.swift` call plugin, one
piece each:

- **The ref grammar** is plugin's `Refs.checkName` and `Refs.checkTag`.
- **The feature order** is plugin's `Order.resolveOrder`. plugin orders
  refs, and a feature's name need not be one, so each feature goes as
  its position. Each band goes as its rank among the bands, counted by
  value: an older plugin's Swift port turns a whole band into an `Int`,
  which stops the process past an `Int`'s range, and reads a band with
  a fraction as 0. A feature keeps the band it declared. A cycle is still
  `station_feature_order`, with the names sorted.
- **The option ladder** is plugin's `Config.resolveOptions`: each `api`
  block is a definition default and each `sdk` block an instance, in
  the base profile and then in the selected one. plugin merges maps
  deeply unless the shape says otherwise, so the block shape marks
  every map-valued block key `replace`, and `Profile.BLOCK_REPLACES` is
  held to the grammar by a test. plugin's `Value` is an enum as
  station's `Json` is, with a number a `Double` in both, so a block
  crosses whole and comes back as it was given. `resolveProfile` checks
  every block key first, and refuses one no ref can be in station's own
  words.

plugin's module names a `Json` and a `Binding` of its own. Inside this
package those names are station's.

omni drives only the conformance suite. `Package.swift` declares it
only when `vendor/omni` is there, so a checkout with no omni beside it
still builds the library, which `make build-clean` proves. `make
vendor` links it, finding the checkout by `$OMNI_HOME` the same way.
No link is committed, and `make clean` removes all three. `make
beside-sdk`, which `make test` runs last, also reads a sekreto checkout,
found by `$SEKRETO_HOME` the same way.

### The config shape is a mirror

`spec/config-shape.json` is the config grammar, as data, and the copy
every port reads. A built Swift package cannot read `spec/`, and
`validateConfig` runs at `open()`, so
`Sources/VoxgigStation/ConfigShape.swift` carries a **mirror** of it as
a raw string literal. `make sync-shape` rewrites the mirror, and refuses
a shape holding a backslash or a triple quote, which that literal cannot
carry verbatim. `ConformTest.testShapeMirror` compares the two and fails
on drift. Never hand-edit the mirror: change `spec/config-shape.json`
and re-run `make sync-shape`.

## Use

Swift is an inverted-binding target (design 3.1): the app constructs the
SDK through its existing generated constructor and hands it
station-built options. The generated adapter ships a `stationOptions()`
sugar that builds the SDK's own options-map form:

```swift
import VoxgigStation

let st = try Station.open()                    // profile/env all defaulted
let sdk = TaskpadSDK(stationOptions(st))       // was: TaskpadSDK(opts-with-apikey)

_ = st.tap { ev in print(ev) }                 // live events
```

`stationOptions(st, instance: "taskpad$eu", extra)` names the instance
first: the SDK is constructed with that instance's block `options` and
`base` under your own, one top-level key at a time, and the binding
registers under `taskpad$eu`. A top-level `instance`, or an `as` that
is a full ref, names it the same way, and the library's native
`st.options("taskpad$eu", extra)` builds the same shape.

An SDK reads its options once, when it is constructed (design 3.6), so
what station gives it goes into those options and nowhere later.
`stationOptions()` takes the credential options you pass out of what
the SDK is constructed with: `apikey`, `token`, `username`, `password`
and `secret`, and the options the api's auth names where a factory
(`Station.provide`) gives its descriptor. The station entry carries
them, in a `Construction`, to the binding, which hoists what the
instance uses and warns once of what it dropped and of a credential
the SDK still holds. A named instance with a factory gets the
placeholder at each credential option of an API key or bearer scheme;
any other is constructed with no credential, and the transport puts
the placeholder where the SDK put none, in a header, the query or a
cookie, before it swaps the value in. An hmac instance keeps its key
options, which station does not manage. The generated feature writes
nothing into the SDK's options.

Station enforces a profile's allowlist itself (design 16): an entity
operation `allow.op` denies is refused at `PrePoint`, which the
generated feature hands the SDK as an error the SDK made, in
`ctx.out["point"]`, so no request goes out; the transport checks every
request, `direct()` and `graphql()` as the operation `direct`, and
`allow.method` there.

Map-form activation (`feature: [station: [active: true]]` in the SDK
options) binds to the ambient instance instead; only `Station.open()`
creates it (binding is never implicit, design 3.1).

## The declarative front door (design §6)

`station.json` declares the instances; the application asks for one by
name and station constructs it, wraps it and registers it:

```swift
import VoxgigStation

// ONE LINE PER API - see "`package` is not honoured here" below.
try Station.provide("taskpad", Factory(taskpadConfig) { options in
  TaskpadSDK(sdkOptions(options))
})

let st = try Station.open()
let pad = try st.sdk("taskpad") as! TaskpadSDK   // constructed once, then cached
```

A factory is a **constructor plus the SDK's own embedded config**, not a
bare closure: station composes the ordered feature list *for* the
constructor, so it needs the feature option schemas and transport roles
before construction, and the config is the only thing that carries them
that early. The descriptor is normalized at `provide` time, which is
what lets `check()` validate every instance's feature config with
nothing constructed. The same `Factory` object twice is a no-op; any
other for the same api is `station_factory_conflict`.

`construct` takes station's native options, `[String: Any?]`, and
returns `AnyObject`; `sdk()` hands that back, and the caller casts, as a
station library cannot name a generated package's type. The generated
adapter carries neither conversion the factory needs yet, so
`taskpadConfig` (the SDK's embedded config, as station's `Json`) and
`sdkOptions` (station's options, as the SDK's `VMap`) stand for code the
application writes. The station entry's `station` is a native handle,
which `sdkOptions` carries as one (`.nat`).

| | |
|---|---|
| `st.sdk(name)` | construct on first ask, then CACHED by name |
| `st.create(name, overrides)` | an UNCACHED client under an auto-assigned integer tag |
| `st.instances()` | every DECLARED instance, sorted, with `active`, `live` and `rung` |
| `st.plugins()` | every LIVE instance, auto-tagged entries included |
| `st.features(filter)` | the fleet feature view: instance × feature, with provenance |
| `st.featuresOf(name)` | one instance's merged features, order, and which level set each value |
| `st.check()` | construct every active declared instance now, and report every failure |
| `st.warm(names)` | resolve secrets, once per distinct secret name |
| `st.options(name, extra)` | the inverted binding, with the instance name |

`features("taskpad")` takes the text as an instance name or an api. A
`FeatureFilter` can also require the api, and its `feature` narrows the
view to the instances that set that feature, and each row to it.

`sdk()` and `create()` run the factory while holding the station's lock.
The lock is recursive, so the station feature's own binding, which the
constructor reaches on the same thread, takes it again freely.

`warm()` resolves serially, and instances that share one secret name
cost one lookup between them. sekreto's Swift port takes one caller at a
time, so any two lookups follow one another, and a slow store holds up
the next.

## `package` is not honoured here (design §6.3, and it is a divergence)

Of §6.2's three paths to a factory this port has **one**:
`Station.provide`, called by the application. The other two cannot
exist in Swift.

- **Self-registration** needs a hook that runs when a module is linked.
  Swift has none: no module initializer, and no import side effect.
- **The loader** (`api.<slug>.package`) needs import-by-name at run
  time. SwiftPM links a dependency; loading one at run time means
  `dlopen` and a symbol lookup, a different artifact from the dependency
  graph a reviewer reads in `Package.swift`.

So `package` and `export` **stay in the grammar** - they are shape keys,
the corpus validates configs carrying them, and one `station.json`
serves a polyglot fleet - and are **ignored here, with one warning event
per api at `open()`**, never an error. `station_no_factory` names the
one remedy this port offers, and says plainly that `package` is not
honoured. `station_sdk_load` stays in the §14 catalog (the `errors`
section pins every code for every port) and is never raised.

## Feature declaration order

§8.4's LAST tie-break - after constraints, after bands - is the order
the config declared its features in. Station's `Json` holds a map as a
Swift `Dictionary`, which has no order, so the authored order is gone
before any config reaches this library. `Feature.resolveOrder` takes the
declared order as an **explicit list** (the shape the go and rust ports
use for the same reason), and a config's feature maps reach it in
**bytewise key order**: deterministic, and identical to the authored
order whenever the config is authored in sorted order. A per-call
feature list, sdkgen's form, keeps its own order. This is the port's one
divergence on §8.4: constraints, bands, the pin and the cycle check are
all exact.

## Secrets resolve through sekreto

The broker runs the profile's `secrets.providers` through the copy of
sekreto this package carries, and the process environment when the
profile names none: `voxgig_solardemo.apikey` is read as
`VOXGIG_SOLARDEMO_APIKEY`, the variable the generated SDK's README
already documents. A store that lacks the name passes it on, and one
that cannot answer fails the lookup with `station_secret_error`, never
falling through to a weaker store (design §5.2).

On macOS and Linux a chain may name any kind sekreto has but the mini
vault, which sekreto's Swift port lacks (`sekreto-4` in
`docs/plan/upstream.md`). Two of the kinds, `boru` and `secretspec`, run
a command, and iOS lets no app run one. So on every other platform only
sekreto's built-in kinds are there: `env`, `memory`, `dotenv` and
`file`. A chain naming a kind that is not there is refused at `open()`,
in sekreto's words.

Attached with `resolve: proxy`, the proxy's sekreto runs the chain
instead, and the value never enters the process.

## Layout

| File | Contents |
|---|---|
| `Sources/VoxgigStation/Station.swift` | ambient instance, options(), featureBinding, registry, status/close, and each operation's route, directly or through the proxy |
| `Sources/VoxgigStation/Declarative.swift` | the declarative front door: `sdk`, `create`, `instances`, `features`, `featuresOf`, `check`, `warm` (ports the front door in `Station.ts`) |
| `Sources/VoxgigStation/Factory.swift` | `Factory`, and the process-global factory table behind `provide` (ports `factory.ts`) |
| `Sources/VoxgigStation/Feature.swift` | the three-level feature merge, the constraint-and-band order, on plugin's resolver, the descriptor-derived §8.5 checker (ports `feature.ts`) |
| `Sources/VoxgigStation/Shape.swift` | `normalizeConfig` + `validateConfig`, and the one seam between station's `Json` and struct's `Value` (ports `shape.ts`) |
| `Sources/VoxgigStation/ConfigShape.swift` | the generated mirror of `spec/config-shape.json` (`make sync-shape`) |
| `Sources/VoxgigStation/Binding.swift` | per-plugin hook bridge + transport middleware decisions, and an operation sent through the proxy |
| `Sources/VoxgigStation/Construct.swift` | what an SDK is constructed with: the credential options taken out, the placeholder put in where the instance is known, and where the transport places it (design 3.6) |
| `Sources/VoxgigStation/Allow.swift` | the allowlist station enforces at `PrePoint` and in its transport (design 16) |
| `Sources/VoxgigStation/Attach.swift` | the wire's pure decisions, which the corpus runs: discovery, the proof, the degrade causes, the envelope's headers and body, and the `app` a registration names |
| `Sources/VoxgigStation/ProxyLink.swift` | the link to the proxy: the probe, a session per instance, heartbeats, grants, event batches and `/v1/forward`, over an HTTP/1.1 client of its own |
| `Sources/VoxgigStation/Descriptor.swift` | descriptor v1 normalizer, envToken, canonical serializer |
| `Sources/VoxgigStation/Profile.swift` | station.json lookup, the design-3.3 api/sdk instance merge, on plugin's option ladder (wholesale providers replacement) |
| `Sources/VoxgigStation/Secrets.swift` | the broker, over the copy of sekreto in `Sources/vendor/`: placeholder, hoist, miss-vs-error, floor-less scrub, and the placeholder's fill |
| `Sources/VoxgigStation/Events.swift` | bounded ring + serialized tap |
| `Sources/VoxgigStation/Error.swift` | the design-14 error-code catalog |
| `Sources/VoxgigStation/Json.swift` | in-tree JSON value model + parser (no NSNumber bool/number conflation) |
| `Sources/vendor/` | sekreto's Swift port, as `make vendor-refresh` copies it (`VENDORED.md`) |
| `Tests/VoxgigStationTests/ConformTest.swift` | the shared `spec/station.json` corpus via voxgig/omni, its completeness guard, and the shape mirror check |
| `Tests/VoxgigStationTests/DeclarativeTest.swift` | the front door, against a stand-in SDK |
| `Tests/VoxgigStationTests/StationTest.swift` | unit cases the corpus cannot reach without an SDK |
| `Tests/VoxgigStationTests/SecretsTest.swift` | the broker over sekreto: each built-in store, a vault on loopback, and a store that misses, cannot answer or does not exist |
| `Tests/VoxgigStationTests/PluginTest.swift` | station's side of each call into voxgig/plugin: the grammar, the order and the ladder |
| `Tests/VoxgigStationTests/AttachTest.swift` | attaching, against a fake proxy that speaks the wire (`AttachKit.swift`), and the wire's framing, against a server written by hand |
| `Tests/VoxgigStationTests/AttachDaemonTest.swift` | attaching, against the real daemon from `proxy/`, the testkit among its modes; it skips, naming why, when the daemon is not built |
| `Tests/beside-sdk.sh` | a stand-in for a generated SDK with `secrets`, which has `VoxgigPlugin`, `Sekreto` and `SekretoPlugins` targets of its own, built beside the port and run |

## Corpus completeness

`Tests/VoxgigStationTests/ConformTest.swift` carries two named tables:
`drivers()`, the sections this port runs, and `pending`, the sections it
deliberately does not, each with its reason. The section runs are
derived from `drivers()`, so a section named there cannot silently fail
to run, and `testSectionsCovered` reads `spec/station.json` and asserts
that the two tables together cover **exactly** the sections the corpus
carries. A section added to the corpus and not picked up here fails
loudly; a stale driver or a stale pending pin fails too.

All twenty-two sections run. `pending` is empty: the wire's three
sections, `degrade`, `envelope` and `redact`, run with the rest, since
this port attaches to the proxy.

Every test class gives the process a home of its own before it builds a
Station (`isolateHome()`): a Station opened with the default
`proxy: "auto"` reads the token file under `HOME`, so without it a
suite would attach to a daemon the developer runs.
`AttachDaemonTest` runs the daemon `make -C ../proxy build` builds, or
the binary `STATION_PROXY_BIN` names, with `HOME` in a folder of its
own, so the token it reads is the one that daemon wrote. It skips,
naming why, without the binary.

## Notes

- The generated Swift SDKs vendor their own `Value` type, so the
  physical fetcher wrap and the copy-on-inject deep clone live in the
  generated `StationFeature.swift` adapter; every *decision* (wrap
  position, hosts policy, injection, event shapes) lives here - the rust
  port's arrangement, for the same reason.
- The library carries its own `Json` enum and parser (as the omni Swift
  port does) because Foundation's NSNumber bridge does not keep booleans
  and numbers distinct on every platform.
- **The link works on threads of its own.** The probe, a registration
  and the end of a session each run on a thread of their own, and
  heartbeats and event batches on timers. An operation that needs the
  proxy waits for the probe, as the canonical does.
- **HTTP only.** The link reads HTTP/1.1 itself, over a socket, and
  carries no TLS. So an `https` proxy URL reads as absence, and the
  warning names `not found: swift attaches over http only`. The proxy
  listens on loopback, over http, by default.
- **Reading HTTP/1.1 itself, the link refuses what Node's parser
  refuses:** a repeated `Content-Length`, even one that agrees, a
  `Content-Length` beside a `Transfer-Encoding`, a malformed
  `Content-Length`, and a chunk size that is not hex or runs past
  fifteen digits. A body whose final coding is not `chunked` runs to the
  connection's end. A 1xx answer is passed over.
- **Every forwarded answer is read whole** before the SDK sees it: the
  adapter hands the library a function that builds the SDK's response
  from a status, the headers and the bytes, so nothing is streamed.
- **A forwarded body gets the type the SDK's own send gives it.** The
  generated fetcher sends a body of text as `application/json`, and
  URLSession gives the bytes of a POST sent without a type
  `application/x-www-form-urlencoded`, so the envelope carries those
  types where the request names none. That is URLSession on Linux;
  Darwin's is not tested here.
- **An adapter generated before W5.8** hands the library no way to build
  the SDK's response, so an operation through it goes directly, with
  one warning, and fails `station_no_proxy` under `require` or R2
  (`station-attach.md` §7). Generating the SDK again fixes it.
- **An `http` event's `bytes`** is what the generated adapter reads off
  the response: its declared `Content-Length`, and none for a body that
  declares none, where the canonical counts such a body as the SDK
  reads it.
- **The `app` a registration names** is the literal `name` of the
  `Package(name: ...)` in the nearest `Package.swift` up from the
  application root, the `folder` that `open()` searches for
  `station.json`, without leaving its repository; else the file name of
  the main executable. A name written with an escape or an
  interpolation is passed over.
