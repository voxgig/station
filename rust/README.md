# station — Rust

The Rust port of [station](../README.md): one control surface for
outbound integrations. Hand-written and modem-principle small (design
§10).

It attaches to the local proxy as the canonical library does
([`station-attach.md`](../docs/design/station-attach.md)): with the
daemon running, a live operation goes through it, and without one
`auto` stays solo with one warning event and `require` fails operations
closed with `station_no_proxy`. The link speaks HTTP/1.1 itself, over
`std::net::TcpStream`, from threads of its own, so attaching adds no
dependency.

```sh
make test           # cargo test: the unit and attach suites; then the corpus suite with omni linked under vendor/
make sync-shape     # re-copy spec/config-shape.json into the embedded mirror
make install-check  # build an application from the block under Install, with no checkout
```

The canonical implementation is `typescript/src/*`; each module here
names the file it ports. Where the canonical library throws, this port
panics for construction-time misconfiguration (`open` conflicts, wrap
order, double binding — the generated Rust SDKs' own idiom for a broken
constructor) and returns `StationError` on the operation path (secrets,
hosts policy, `require`).

## Install

Not on crates.io yet, and neither are sekreto and plugin, so Cargo takes
all three from their repositories at a commit. The application's
`Cargo.toml` names station by version, as a generated SDK does, and
points that name at this repository:

```toml
[dependencies]
voxgig_station = "0.6.0"

[patch.crates-io]
voxgig_station = { git = "https://github.com/voxgig/station", rev = "<commit>" }

[patch."https://github.com/voxgig/sekreto"]
voxgig_plugin = { git = "https://github.com/voxgig/plugin", rev = "8605cdc5e68a691130ae9b585baf8c0091a66351" }
```

Cargo reads `[patch]` from the application's own manifest and from no
dependency's, so these two tables cannot come with station:

- The first sends every crate that names `voxgig_station` to this
  repository, the application and its generated SDKs alike, so they
  share one copy of the port and one ambient station.
- The second supplies plugin to sekreto, whose crates name it by a path
  to a link that only sekreto's own `make deps` creates. A git checkout
  of sekreto has no such link. It names the commit this crate's manifest
  takes plugin at, so Cargo builds one plugin for station and for
  sekreto. With another commit there the build stops: station's `Json`
  is the `Value` of sekreto's plugin, and station hands it to its own.

`make install-check` builds an application from this block, with the
committed tree in this repository's place, beside a crate that names
station as a generated SDK does, and runs it with no checkout in reach.

## Dependencies

`voxgig_sekreto`, `voxgig-struct` and `voxgig_plugin` are the three
dependencies (design §10, §9, and
[`station-plugin-adoption.md`](../docs/design/station-plugin-adoption.md)).
sekreto resolves secrets; struct validates the config
grammar — and struct is a **runtime** dependency, not a test one:
`validate_config` runs at `open()`. plugin gives the ref grammar, the
feature order and the option ladder. Rust is also the design's stated
exception to "no transitive tree": sekreto takes `rustls` +
`webpki-roots` for TLS, and that rides along. Nothing else. The
proof the link gives the proxy is the HMAC-SHA256 that
`voxgig_sekreto_plugins` carries for its AWS signer, so attaching adds
nothing to the tree.

struct comes from crates.io, from 0.2.0, the first release with `$NOF`,
which the config shape uses. `Cargo.lock` holds 0.2.0, whose source is
struct's at the commit the other ports take. sekreto, with
`voxgig_sekreto_plugins` for every provider kind a profile may name,
comes from sekreto's repository at `32b83ac`, the commit CI checks out.
plugin comes from its repository at `8605cdc`, whose `rust/src` is its
0.3.0 release's, and the `[patch]` above, which this crate's own
manifest carries too, gives sekreto's crates that commit. So building
the port needs no checkout beside this one.

omni drives only the conformance suite, which is its own package in
`corpus/`, so that the library's manifest never names it. `make vendor`
links the omni checkout to the path `corpus/Cargo.toml` names, finding
it by `$OMNI_HOME`, then a sibling directory, then two fixed fallbacks.

### The config shape is a mirror

`spec/config-shape.json` is the config grammar, as data, and the copy
every port reads. This crate is published and compiled, so it cannot
see `spec/` at run time — and `validate_config` runs at `open()` — so
`src/config-shape.json` is an embedded **mirror** of it
(`include_str!`). `make sync-shape` rewrites the mirror;
`tests/unit.rs::config_shape_mirror_matches_the_spec` deep-compares the
two and fails on drift. Never hand-edit either file: change
`spec/config-shape.json` and re-run `make sync-shape`.

## Binding

Rust SDKs are an Rc/RefCell world: options are pure data (`Value`), no
handle can ride them, and there is no `extend` seam — so binding is the
**ambient** form only (design §3.1, tier table). Open the station, then
construct the SDK with the station feature activated in plain options;
the generated adapter (installed by `@voxgig/sdkgen-station`) binds to
the ambient instance:

```rust
use voxgig_station::{Station, StationOptions};
use taskpad_sdk::{jo, TaskpadEntityBase, TaskpadSDK, Value};

let st = Station::open(StationOptions::default());
let pad = TaskpadSDK::new(jo(vec![(
    "feature",
    jo(vec![("station", jo(vec![("active", Value::Bool(true))]))]),
)]))?;

let todos = pad.todo(Value::Noval).list(Value::Noval, Value::Noval)?;
st.close();
```

A credential goes through `st.options(&extra)` or
`st.options_for(name, &extra)`, converted to the SDK's `Value` as the
front door's factory below converts it: construction takes it out of
what the SDK holds, and the transport places it on each live request
(design §3.6). In options of the application's own, it stays with the
SDK, which places it itself, and station warns once.

There is no `connect`/`adopt`: a hand-written library cannot implement
each generated SDK's own `Feature` trait (every SDK crate vendors its
own `Value`), so the retrofit path for a pre-station Rust SDK is
regeneration with the feature installed.

## The declarative front door (design §6)

`station.json` declares the instances; the application asks for one by
name and station constructs it, wraps it and registers it:

```rust
use voxgig_station::{Factory, Station, StationOptions};

// ONE LINE PER API - see "`package` is not honoured here" below.
Station::provide("taskpad", Factory {
    construct: Rc::new(|options| Rc::new(TaskpadSDK::new(to_sdk_value(options)))),
    config: taskpad_sdk::config_json(),
})?;

let st = Station::open(StationOptions::default());
let pad = st.sdk("taskpad")?;                 // constructed once, then cached
let pad = pad.downcast::<TaskpadSDK>().unwrap();
```

A factory is a **constructor plus the SDK's own embedded config**, not a
bare function: station composes the ordered feature array *for* the
constructor, so it needs the feature option schemas and transport roles
before construction, and the config is the only thing that carries them
that early. The descriptor is normalized at `provide` time, which is
what lets `check()` validate every instance's feature config with
nothing constructed.

`construct` returns `Rc<dyn Any>` and `sdk()` hands it back — a station
library cannot name a generated crate's type, so the caller downcasts.
The `Rc<dyn Any>` opacity is the same one `BindSpec.client` already
crosses the seam with.

| | |
|---|---|
| `st.sdk(name)` | construct on first ask, then CACHED by name; synchronous |
| `st.create(name, overrides)` | an UNCACHED client under an auto-assigned integer tag |
| `st.instances()` | every DECLARED instance, sorted, with `active` / `live` / `rung` |
| `st.plugins()` | every LIVE instance — exhaustive, auto-tagged entries included |
| `st.features(filter)` | the fleet feature view: instance × feature, with provenance |
| `st.features_of(name)` | one instance's merged features, order, and which level set each value |
| `st.check()` | construct every active declared instance now, and report every failure |
| `st.warm(names)` | batch-resolve secrets, deduplicated by secret name |
| `st.options_for(name, extra)` | the inverted binding, with the instance name |

`options(extra)` and `options_for(instance, extra)` are two methods
rather than one with an optional leading argument, because Rust does not
overload — the accommodation §6.3 allows a statically typed port. Every
existing `options(&extra)` call is unchanged.

`warm()` resolves **serially over the deduplicated secret-name set**
rather than concurrently: sekreto's Rust port is synchronous and this
library is `!Send` throughout, so there is no async idiom to fire them
together in (§6.9 allows this, and says to say so). The deduplication is
the half that carries the saving anyway — the broker's cache is keyed by
secret name, so several instances sharing one api-level `secret` cost
one round-trip either way.

## `package` is not honoured here (design §6.3, and it is a divergence)

Of §6.2's three paths to a factory this port has **one**:
`Station::provide`, called by the application. The other two cannot
exist in Rust.

- **Self-registration** needs a module-init hook that actually runs when
  a crate is linked. Rust has none — no `func init()`, no import side
  effect — and `#[ctor]`-style constructors are a third-party crate this
  library will not take.
- **The loader** (`api.<slug>.package`) needs import-by-name at run
  time. A Rust dependency is linked; loading one at run time means
  `dlopen` over an unstable ABI, which is a different artifact with its
  own toolchain constraints rather than the ordinary dependency graph a
  reviewer reads in `Cargo.toml`.

So `package` and `export` **stay in the grammar** — they are shape keys,
the corpus validates configs carrying them, and one `station.json`
serves a polyglot fleet — and are **ignored here, with one warning event
per api at `open()`**, never an error. `station_no_factory` names only
the remedy this port offers, and says plainly that `package` is not
honoured; `Station::load()` is present and inert, and
`StationOptions { load: Some(false) }` is accepted and equally inert.
`station_sdk_load` stays in the §14 catalog (the `errors` corpus section
pins all 30 codes for every port) and is never raised — what survives of
the loader is `check_package`, a pure predicate exported so a Rust-side
tool can hold a shared config to the same rule the loading ports apply.

## Feature declaration order

§8.4's LAST tie-break — after constraints, after bands — is the order
the config declared its features in. Station's value model IS plugin's
`Value`, named through sekreto, whose maps are `BTreeMap`, and omni's
`Json` is a `BTreeMap` too, so the authored order is gone before any
config or corpus entry reaches this library. `resolve_order` therefore
takes the declared order as an **explicit list** (the shape the Go port
uses for the same reason) and falls back to **bytewise key order** when
it is empty, which is every caller in this port today. Deterministic,
and identical to the authored order whenever the config is authored in
sorted order. This is the port's one behavioural divergence on §8.4,
and it is the only one: constraints, bands, the pin and the cycle check
are all exact.

The sort is plugin's `resolve_order`. A feature name need not be a ref,
so each feature goes as its position in that list. An older plugin's
rust port reads a band only when it has no fraction, and station's is
any number, so each band goes as its rank among the bands present,
counted by value, and each row keeps its own band. A cycle comes back
as `station_feature_order`, naming the features.

The same map type is why `build()` hands the constructor
`options.feature` as a **map**: the order is resolved there — so a cycle
or a pin violation fails the build — and reported by `features_of()`,
while what a Rust SDK actually inits in is its own generated feature
list, whose one station-relevant invariant (the pin) `bind()` still
verifies and fails loudly with `station_wrap_order`.

Because every generated SDK carries its own value types, the adapter
translates at one seam (`src/binding.rs`): `bind(BindSpec)` once at
init, `send()` and `done_ok()`/`done_err()` per request, and
`op_start()`/`refused()`/`op_done()` from the hook bridge. `bind`
writes nothing into the SDK's options. Construction
(`Station::options`, `src/construct.rs`) has already taken the
credential options out of what the constructor receives, and left the
instance's placeholder where the SDK places its own credential (design
§3.6); the registration `bind` makes hoists what construction took, or
warns of it. Per request, the transport checks the allowlist first
(`src/allow.rs`, design §16), in every mode, then `proxy: require`, the
policy mode and the hosts policy. A live request then has the
placeholder filled where the SDK placed nothing, and, where the request
carries it, swapped for the broker's value. `refused()` answers the
allowlist for an entity operation at PrePoint, and the generated adapter
ends the operation there through the SDK's own short-circuit, its
`point` out. Every binding rule (wrap position, fill and substitution,
secret-name precedence, the allowlist and the hosts policy, events)
lives in the library. The generated adapter
(`sdkgen-station/.sdk/tm/rust/feature/station.rs`) only converts types,
deep-clones its fetchdef before applying the plan's header set and
placed URLs (copy-on-inject, §5.3), and scrubs a transport error that
quotes a placed URL.

## Concurrency

Single-threaded by design, but for the link: the generated SDKs'
`Value` is neither `Send` nor `Sync` and transports are `Rc<dyn Fn>`,
so the station is `!Send` and the ambient instance is
**thread-local** — each thread that opens a Station gets its own. The §6.2 factory table is
thread-local for the same reason (everything in it is `Rc<dyn Any>`):
"process-global" means once per SDK-owning thread here, and `provide` is
called once per such thread. The §10.2 "any thread" contract is
satisfied vacuously; a multi-threaded app runs one station per
SDK-owning thread.

The link to the proxy is the exception. Its probe, its sessions with
their heartbeats, and its event batches run on threads of its own,
behind one lock, so none holds the caller, and an operation that needs
the proxy waits for the probe, up to 3 seconds. A forward runs on the
operation's own thread. A cause the link falls solo for reaches the
station at its next call, an operation, `events()`, `status()` or
`close()`, which warns of it then. The link's threads end once the
station lets go of it, and none holds the program open, so a program
that ends without `close()` drops what is queued, as the canonical's
does.

## Layout

| | |
|---|---|
| `src/station.rs` | the core: ambient instance, instance-keyed registry, the declarative front door, events surface (ports `Station.ts`) |
| `src/shape.rs` | `normalize_config` + `validate_config`, the embedded shape mirror, and the one seam between station's `Json` and struct's `Value` (ports `shape.ts`) |
| `src/feature.rs` | the three-level feature merge, the constraint-and-band order, on plugin's sort, the descriptor-derived §8.5 checker (ports `feature.ts`) |
| `src/factory.rs` | the process-global (per-thread) factory table and `provide` (ports `factory.ts`) |
| `src/instance.rs` | the §6.1 instance ref grammar, which is plugin's (`instance_ref`, `check_ref`) |
| `src/loader.rs` | `check_package` and `camelify` — the pure half of `loader.ts`, and why there is no loader here |
| `src/binding.rs` | `bind` + per-request seam — the generated adapter's entry points (ports `adapter.ts` + the transport middleware) |
| `src/construct.rs` | what construction hands the SDK: the credential options taken out, the placeholder, the rung and the place (ports `construct.ts`) |
| `src/allow.rs` | the allowlist check and its refusals (ports `allow.ts`) |
| `src/descriptor.rs` | envtoken, secretname default, descriptor normalizer, canonical serializer (ports `descriptor.ts`) |
| `src/secrets.rs` | the broker over sekreto: miss-vs-error, floorless exact-value scrub (ports `secrets.ts`) |
| `src/profile.rs` | station.json lookup + profile resolution, on plugin's option ladder (ports `profile.ts`) |
| `src/events.rs` | StationEvent + the bounded ring / tap (ports `events.ts`, `types.ts`) |
| `src/attach.rs` | the library's half of the wire: discovery, the token, the proof, the app name, the envelope and the answer, as pure decisions the corpus runs (ports `attach.ts`) |
| `src/proxylink.rs` | the link to the proxy: the probe, a session per instance, heartbeats, grants, event batches and `/v1/forward`, over HTTP/1.1 it reads and writes itself (ports `attach.ts`'s `ProxyLink`) |
| `src/error.rs` | the §14 code catalog (ports `error.ts`) |
| `src/config-shape.json` | the embedded mirror of `spec/config-shape.json` (`make sync-shape`) |
| `corpus/tests/conform.rs` | the shared `spec/station.json` corpus through voxgig/omni |
| `tests/unit.rs` | the guards and seams the corpus cannot see |
| `tests/attach.rs` | the link against a fake proxy, and against the daemon `proxy/` builds |

## Corpus completeness

`corpus/tests/conform.rs` carries two named tables: `drivers()`, the
sections this port runs, and `PENDING`, the sections it deliberately does
not, each with its reason. The per-section runs are derived from
`drivers()`, so a section named there cannot silently fail to execute,
and `sections_covered` reads `spec/station.json` as raw JSON and asserts
that the two tables together cover **exactly** the sections the corpus
carries. A section added to the corpus and not picked up here fails
loudly; a stale driver or a stale pending pin fails too.

All nineteen sections run, and `PENDING` is empty: the wire's three,
`degrade`, `envelope` and `redact`, run with the rest, since this port
attaches to the proxy.

`tests/unit.rs` gives the process a home of its own before it builds a
station: a station opened with the default `proxy: "auto"` reads the
token file under `HOME`, so without it the suite would attach to a
daemon the developer runs. `tests/attach.rs` runs the link against a
fake proxy, and against the daemon `make -C ../proxy build` builds, or
the one `STATION_PROXY_BIN` names, with `HOME` in a folder of its own,
so the token it reads is the one that daemon wrote. Those cases skip,
naming why, without the binary, and the IPv6 case skips where `::1`
cannot bind. `HOME` and `VOXGIG_STATION_URL` belong to the process, so
its cases run one at a time.

## Attaching to the proxy

- **A connection per call.** Each call to the proxy opens a connection
  of its own, asks the proxy to close it, and closes it once the answer
  is read. Its deadline covers the connection as well as the answer,
  except the body of an answer the proxy relays, which is read past it,
  as the canonical reads one. The link carries no TLS, so an `https`
  proxy URL reads as `not found: rust attaches over http only`.
- **A forwarded body gets no type the SDK's send would not give it.**
  A Rust SDK's fetcher, `ureq`, adds none to a body sent without one,
  so the envelope adds none either.
- **Every forwarded answer is read whole**, and the adapter shapes it
  as the SDK's fetcher shapes the answer it reads: the body decoded by
  its `Content-Encoding`, gzip, x-gzip, or deflate with or without
  zlib's wrapper, its text read as UTF-8 with each malformed byte
  replaced, within `ureq`'s 10 MB bound on text, the header names in
  lower case, a repeated one keeping its first value, and the text read
  as JSON by the fetcher's own reader. A `raw` answer is decoded from
  gzip and read to one byte past `maxBuffer`, and not at all past a
  declared length beyond it, unless it is a file, which is read whole;
  it reaches the SDK as text where it is UTF-8, and as bytes where it
  is not. A 204, 205 or 304 gives an empty body.
- **Bytes travel as bytes.** A body that is valid UTF-8 travels as
  text, and any other only as base64, to a proxy whose binding carries
  `body`. A body that streams goes directly, with one warning, and
  fails `station_no_proxy` under `require` or R2 (`station-attach.md`
  §7).
- **A cancellation needs no link.** A Rust SDK checks its `signal`
  before its transport runs and once it returns, and its fetcher runs
  to its end between, so an operation through the proxy cancels where a
  direct one does.
- **An `http` event's `bytes`** is a declared `Content-Length`, read
  whole as a number, as the SDK's own `fparse_int` reads it, so `7x`
  counts 0, where the canonical's `parseInt` counts 7; else the bytes
  the link read; else, for a live operation, the length of the body the
  SDK read. The `test` feature's mock counts none.
- **The `app` a registration names** is the `name` in the `[package]`
  table of the nearest `Cargo.toml` up from the application root, the
  `folder` that `open()` searches for `station.json`, else the working
  directory, without leaving its repository; else the file name of the
  running program. A `Cargo.toml` is read as text, line by line, so a
  `[workspace]` or `[package.metadata]` table names no package.
- **The token file** is read as UTF-8 with each malformed byte
  replaced, and trimmed as JavaScript's `trim()` trims, as the
  canonical's is: it strips a byte order mark and keeps U+0085, where
  Rust's `str::trim` does the opposite of each. It is found under
  `HOME`, else `USERPROFILE`.
- **sdkgen 4.60 and 4.73.** The adapter builds against an SDK either
  generates. 4.60's `ureq` asks for gzip itself, decodes it and drops
  the declared length, so a compressed answer that goes directly counts
  its decoded length, and a corrupt one fails in `ureq`'s words rather
  than the adapter's.
