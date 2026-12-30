# station — Perl

The Perl port of [station](../README.md): one control surface for
outbound integrations. It attaches to the local proxy as the canonical
library does ([`station-attach.md`](../docs/design/station-attach.md)):
with the daemon running, a live operation goes through it, and without
one `auto` stays solo with one warning event and `require` fails
operations closed with `station_no_proxy`. The link speaks HTTP/1.1 over
core sockets, and having no thread to run on, it moves its probe,
heartbeats, event batches and reprobes on at each call to the station,
so attaching adds no dependency.

```sh
make test                     # conformance corpus + focused unit tests
```

## Use

```perl
use lib '/path/to/station/perl/lib';
use Voxgig::Station;

my $station = Voxgig::Station->open();          # profile/env defaulted
my $sdk     = $station->connect('TaskpadSDK');  # was: TaskpadSDK->new({apikey=>...})

my $todos = $sdk->Todo->list();

$station->tap(sub { print Voxgig::Station::Descriptor::canonical_serialize($_[0]), "\n" });
```

Inverted binding and the retrofit path work the same way:

```perl
my $sdk = TaskpadSDK->new($station->options('taskpad'));          # inverted binding
my $sdk = $station->adopt('TaskpadSDK', { apikey => $resident });  # hoists
```

An SDK reads its options once, when it is constructed (design 3.6), so
what station gives it goes into those options and nowhere later. Naming
the instance, here or with `{ instance => 'taskpad' }` on `connect()`,
lets the profile's options and base reach the constructor, and so does
the placeholder at each credential option of an API key or bearer
instance whose SDK has registered. Unnamed, the SDK is constructed with
no credential, and the transport puts the placeholder where the SDK put
none. Either way the credential options the caller passed are taken
out, and the binding holds what the instance uses. Nothing writes into
the SDK's options after it is constructed: a perl SDK of sdkgen 4.80.1
or 5.0.0 has read them into its option table by then, so a write during
feature init reaches nothing it does.

## The declarative front door

`station.json` names the instances, and `sdk($name)` is how you get one —
constructed on first ask and CACHED, so "get it where you need it" is a
real instruction:

```perl
my $station = Voxgig::Station->open();
my $pad = $station->sdk('taskpad');        # cached: same name, same client
my $eu  = $station->sdk('taskpad$eu');     # a second instance of one api
my $one = $station->create('taskpad');     # UNCACHED, auto-tagged taskpad$1
```

An instance ref is `<name>$<tag>`, and `as` is a TAG rather than a free
name (design station.md 6.1): `connect($SDK, { as => 'test' })` on api
`taskpad` is the instance `taskpad$test`, and a `$`-less `as` is always a
tag — `as => 'taskpad'` gives `taskpad$taskpad`, never the untagged
instance. Someone who wants that passes no `as` at all.

Station has to know how to construct an api before it constructs one, so
a **factory is a constructor PLUS the SDK's static config** (6.2) — the
feature option schemas and transport roles have to be readable BEFORE
construction, and the adapter only registers its descriptor DURING it.
Three paths fill the process-global table, in order of preference:

1. **Self-registration.** A generated package calls
   `Voxgig::Station::Factory::provide` when it is loaded, so putting it
   on `@INC` is enough.
2. **`Voxgig::Station->provide($api, $factory)`** — one line per api:

   ```perl
   Voxgig::Station->provide('taskpad', {
       construct => sub { return TaskpadSDK->new( $_[0] ) },
       config    => $TaskpadSDK::CONFIG,
   });
   ```
3. **The loader.** `api.<slug>.package` names a module for station to
   `require`. Perl resolves modules by name at runtime, so this port has
   a loader — see the note below for what that does and does not reach.

The rest of the surface: `instances()` lists every DECLARED instance
(live or not), `plugins()` lists every LIVE one, `features($filter)` is
the fleet feature view with per-value provenance, `check()` turns
deferred availability errors into one CI failure, and `warm($names)`
batch-resolves credentials.

## Resolution

Core modules only (`JSON::PP`, `HTTP::Tiny` transitively via sekreto,
`Time::HiRes`, `Hash::Util::FieldHash`) plus the three Voxgig
dependencies a station port may take (design station.md 10, 9, and
[`station-plugin-adoption.md`](../docs/design/station-plugin-adoption.md)):

- **[voxgig/plugin](https://github.com/voxgig/plugin)**
  (`Voxgig::Plugin`) gives the ref grammar, the feature order and the
  option ladder. `lib/Voxgig/Station.pm` locates it vendored beside this
  library, on `@INC`, via `PLUGIN_HOME`, or as a sibling checkout, and
  before sekreto, which is built on it. No Voxgig distribution is on
  CPAN, so there is nowhere to declare it.
- **[voxgig/sekreto](https://github.com/voxgig/sekreto)**
  (`Voxgig::Sekreto`) resolves secrets. `lib/Voxgig/Station.pm` locates
  it the same way, via `SEKRETO_HOME`.
- **[voxgig/struct](https://github.com/voxgig/struct)**
  (`Voxgig::Struct`) backs `validate_config`, and it is a **runtime**
  dependency: the validator runs at `open()`, not only under test.
  `lib/Voxgig/Station/Struct.pm` finds it the same way — already
  loadable first, then `$STRUCT_HOME`, then a sibling checkout beside
  the station checkout, then two fixed fallbacks. Resolution is LAZY, so
  `use Voxgig::Station` does not fail for a caller that never validates
  a config.

The config grammar itself is DATA: this port reads
[`spec/config-shape.json`](../spec/config-shape.json) at runtime, like
the javascript, python and ruby ports, because it runs straight from
`lib` in the checkout. The lookup walks up from the library root, so a
vendored copy finds `feature/station/spec/config-shape.json` — see
Vendoring.

## Layout

| | |
|---|---|
| `lib/Voxgig/Station.pm` | the core: ambient instance, ref canonicalization, instance-keyed registry, broker, transport middleware, the declarative front door, each operation's route, directly or through the proxy, and the bytes an `http` event counts |
| `lib/Voxgig/Station/Attach.pm` | the wire's pure decisions, which the corpus runs: discovery, the proof, the degrade causes, the envelope's headers and body, and the `app` a registration names |
| `lib/Voxgig/Station/ProxyLink.pm` | the link to the proxy: the probe, a session per instance, heartbeats, grants, event batches and `/v1/forward`, each an exchange on a socket that never blocks |
| `lib/Voxgig/Station/Ref.pm` | the ref grammar, which is plugin's, and the wording of its two rules |
| `lib/Voxgig/Station/Adapter.pm` | `feature_binding` (both entry paths), the carried adapter, the `PrePoint` refusal |
| `lib/Voxgig/Station/Construct.pm` | what an SDK is constructed with: the credential options taken out, and the placeholder where the instance is known (design 3.6) |
| `lib/Voxgig/Station/Allow.pm` | the allowlist station enforces itself, at `PrePoint` and in its transport (design 16) |
| `lib/Voxgig/Station/Descriptor.pm` | normalizer + canonical serializer + `envtoken` and the secret-name rules (`secretname_of`, `check_secret`) |
| `lib/Voxgig/Station/Shape.pm` | `normalize_config`, `validate_config`, the defaults tables, and each `api` and `sdk` key held to what its map is keyed by |
| `lib/Voxgig/Station/Feature.pm` | the feature merge, the feature order, on plugin's sort, the descriptor-derived checker |
| `lib/Voxgig/Station/Factory.pm` | the process-global factory table and `provide` |
| `lib/Voxgig/Station/Loader.pm` | `package` checking and the require-by-name loader |
| `lib/Voxgig/Station/Struct.pm` | voxgig/struct discovery, and the ordered map 8.4 needs |
| `lib/Voxgig/Station/Error.pm` | `StationError` + the pinned code catalog |
| `lib/Voxgig/Station/Events.pm` | the bounded ring buffer + tap |
| `lib/Voxgig/Station/Profile.pm` | `station.json` lookup, config scope, profile resolution, on plugin's option ladder |
| `lib/Voxgig/Station/Secrets.pm` | the secret broker over `Voxgig::Sekreto`, whose `file` and `dotenv` stores it reads for itself so that a failed read is an error, a credential per position, and where the transport puts the placeholder when the SDK put none |
| `t/conform.t` | the shared conformance corpus, via voxgig/omni |
| `t/station.t` | focused unit tests (binding, injection, policy, events, the declarative surface) |
| `t/attach.t` | attaching, against a fake proxy that speaks the wire (`t/lib/StationAttachKit.pm`), and the wire's framing, against a server written by hand |
| `t/attach_daemon.t` | attaching, against the real daemon from `proxy/`, the testkit among its modes; it skips, naming why, when the daemon is not built |
| `t/bytes.t` | the bytes an `http` event counts |
| `t/lib/StationTest{Loadable,Retrofit,GenpadSDK}.pm` | loader fixtures: a package that self-registers, one the retrofit path reads, and one shaped as sdkgen generates an SDK without the station feature |
| `t/lib/StationTestIsolate.pm` | a home of each suite's own, so no proxy, token file or user-level `station.json` on the machine takes part |

## Vendoring

The canonical source lives HERE. The `sdkgen-station` package carries a
vendored copy (plus a vendored `Voxgig::Sekreto`, and the
`Voxgig::Plugin` station and sekreto both load) inside its perl template overlay
at `.sdk/tm/perl/feature/station/lib/`, because generated Perl SDKs load
everything by file path — the vendored `Voxgig::Struct` precedent — and
no Voxgig distribution exists on CPAN to name in `PREREQ_PM`. Edit here
first, then run `make vendor-refresh` from the repo root; `make
vendor-check` fails on drift and runs in CI. The module list is globbed
from `lib/Voxgig`, so a new module that never reached the payload is
drift too.

`spec/config-shape.json` rides along with that refresh, copied to
`feature/station/spec/`: the shape is data this port reads rather than
code it carries, and `Shape.pm` dies if its eight-level walk finds no
copy — so without it a generated SDK throws on the first `open()`.

`Voxgig::Struct` does NOT ride along, and must not: generated Perl SDKs
already carry their own at `lib/Voxgig/Struct.pm`, and a second copy of
the same package name on `@INC` would be resolved by load order rather
than by intent. `Station/Struct.pm` is written for exactly this — it
tries a plain `require Voxgig::Struct` before any checkout lookup, so in
a generated SDK it binds to the SDK's copy with no `STRUCT_HOME` set and
no sibling checkout present.

## Testing

`t/conform.t` runs [`spec/station.json`](../spec/station.json) — the same
file every port runs — through the Perl
[voxgig/omni](https://github.com/voxgig/omni) runner. Set `OMNI_HOME`
(and `PLUGIN_HOME`, `SEKRETO_HOME`, `STRUCT_HOME`) if the checkouts are
not siblings of this repository.

The suite runs all twenty-two of the corpus's sections, and WHICH ones is
not a matter of what happens to be written out by hand: `t/conform.t`
declares a `@DRIVERS` table (section name -> subject) and a `@PENDING`
table (section name -> the reason it is not run), REGISTERS the
per-section tests from `@DRIVERS`, and the `sections-covered` guard
asserts that drivers plus pending EXACTLY equals the sections
`spec/station.json` carries — read as raw JSON, not through the runner,
so a section the runner never resolved cannot hide. A section added to
the corpus and not picked up here fails loudly instead of silently not
running, and a section dropped from `@DRIVERS` to make a red test go away
must be moved to `@PENDING` with a written reason.

`@PENDING` is empty: the wire's three sections, `degrade`, `envelope`
and `redact`, run with the rest, since this port attaches to the proxy.

Every suite loads `t/lib/StationTestIsolate.pm` before it builds a
Station, which gives the process a home of its own: a Station opened
with the default `proxy: "auto"` reads the token file under `HOME`, so
without it a suite would attach to a daemon the developer runs.
`t/attach.t` holds attaching against a fake proxy that speaks protocol 1
and records what it receives, and `t/bytes.t` the bytes an `http` event
counts. `t/attach_daemon.t` runs the daemon `make -C ../proxy build`
builds, or the binary `STATION_PROXY_BIN` names, with `HOME` in a folder
of its own, so the token it reads is the one that daemon wrote. It
skips, naming why, without the binary.

## Perl notes

In the spirit of the omni README, the places where the language decides
something rather than the design:

- **Scalars are untyped**, so the canonical serializer leans on
  `JSON::PP`'s SV-flag scalar encoding rather than guessing numbers from
  strings, and both `kindof` spellings (the shape one and the feature
  one) make the same test. Booleans crossing the corpus or a
  serialization boundary are `JSON::PP` booleans; the tree handed to
  struct's validator is converted to struct's own booleans on the way
  in, because `typify` knows only its own.
- **The transport tuple is `($response, $err)`**, and a status-0
  response (how the generated transport reports network failure) maps to
  the same http-0 + error events the ts library emits when its fetch
  throws.
- **A perl hash has no key order**, and design 8.4 makes declaration
  order load-bearing — it is the LAST tie-break of the feature order. So
  `station.json` is read through struct's own order-preserving JSON
  reader rather than `JSON::PP`'s, which reads the text first only to
  refuse what is not JSON, since struct's takes much of it. Every
  feature map station builds is an insertion-ordered map, and `mapkeys`
  answers insertion order where there is one and sorted keys where
  there is none.
  **The divergence:** a config passed IN CODE (`Voxgig::Station->new({
  config => {...} })`) is a plain perl hash and has no order to read, so
  for those instances the tie-break falls back to sorted keys.
  Constraints and bands are unaffected; only a tie no constraint and no
  band decides is.
- **Plugin reads a number by the scalar's flags**, and perl sets the
  string flag on an integer the first time it is used as text. So station
  hands plugin each name and tag as a string, since `as => 1` is the tag
  `1` to a perl caller, and each feature's position and band as a number
  made for the call. A band goes as its rank among the bands present,
  counted by value: an older plugin's band is an integer, and station's
  is any number.
- **Plugin returns a merged block's maps as plain hashes**, so a resolved
  block carries no declared order. `features_of` reads the features from
  the config as written, and never from the resolved block.
- **One module system, so one loader.** ts/js need
  `await station->load()` because an ESM-only package cannot be required
  from a synchronous `sdk()`; perl has no such split, so `load()` is a
  SYNCHRONOUS preload of the declared packages and nothing needs it
  before `sdk()`. It is kept because loading the fleet at startup — where
  an import error is one failure at a moment somebody is watching — is
  worth having.
- **The "module" a retrofit factory is read off is a PACKAGE NAME**,
  because `require` returns a truth value rather than a module object.
  `export` names a class in it, tried as written, then under the
  package; `config` is looked for as a sub first and then as a `config`
  or `CONFIG` package variable, on the package and then on the
  constructor class — which in perl is itself a package — and last as
  `shared_config` in the `<Name>Config` package a generated SDK keeps
  beside its `<Name>SDK` class. The name is
  turned into a path for `require` (`A::B` -> `A/B.pm`) rather than
  passed through a string eval, so nothing from a config file is ever
  compiled as perl source.
  **The standing limit** is the perl target's rather than the loader's:
  a generated Perl SDK is a FILE TREE loaded by absolute path, not a
  CPAN distribution, so `api.<slug>.package` resolves only when the
  application has put that tree on `@INC` (`use lib`). Where it has not,
  paths 1 and 2 — self-registration and `Voxgig::Station->provide` — are
  the ones that work.
- **`warm` deduplicates but does not parallelize.** It resolves one
  credential per DISTINCT SECRET NAME, which is the half that matters —
  the broker's resolution cache is keyed by secret name, so several
  instances sharing one api-level `secret` cost one round-trip. This
  port has no async idiom, so those distinct names resolve SERIALLY
  rather than concurrently.
- **`options` takes an optional LEADING instance name**
  (`$station->options($name, $extra)`), so every existing
  `$station->options({...})` call is unchanged, and constructs an SDK
  that is not named.
- **What construction took waits in a `Hash::Util::FieldHash`**, keyed
  by the station handle: the closure the station feature's options
  carry, which the generated `make_options` copies by reference. The
  record goes when the closure does.
- **A refused operation is the SDK's own error.** A generated perl SDK
  ends an operation at `PrePoint` only when `$ctx->{out}{point}` holds
  an error of its own class, and reads anything else as the point, so
  the binding hands it `$ctx->make_error()` with station's code and
  message, and the error event carries station's error.
- **Construction options are snake_case** here, matching the rest of the
  port: `repo_scoped`, not `repoScoped`.
- **The link has no thread.** Every exchange with the proxy is a
  socket that never blocks, moved on whenever the application calls the
  station: an operation, `status()`, `warm()` or `close()`. So the
  probe is in flight until a call finds its answer, and a heartbeat or
  an events batch goes at the first call after it falls due. A process
  that stops calling lets its sessions lapse, and the next call
  registers again. An operation that needs the proxy waits for it, as
  the canonical does. Only resolving the proxy's host name blocks,
  which a numeric address such as the default `127.0.0.1` never needs.
- **HTTP only.** Perl's core reads no TLS: `HTTP::Tiny` does only with
  `IO::Socket::SSL`, which is not core. So an `https` proxy URL reads
  as absence, and the warning names `not found: perl attaches over
  http only`. The proxy listens on loopback, over http, by default.
- **Reading HTTP/1.1 itself, the link refuses what Node's parser
  refuses:** a repeated `Content-Length`, even one that agrees, a
  `Content-Length` beside a `Transfer-Encoding`, a malformed
  `Content-Length`, and a chunk size that is not hex or runs past
  fifteen digits. A body whose final coding is not `chunked` runs to the
  connection's end. A 1xx answer is passed over.
- **Every answer is read whole**, as `HTTP::Tiny` reads it, so an `http`
  event's `bytes` is a declared `Content-Length`, read as `parseInt`
  reads it, else the UTF-8 octets of a body of text, and the event goes
  at once. A body that is neither, such as the mock transport's, counts
  none.
- **A forwarded body gets the type `HTTP::Tiny` would give it.** A body
  sent without a `Content-Type` goes from `HTTP::Tiny` as
  `application/octet-stream`, so the envelope carries that type for a
  body that is not empty.
- **The `app` a registration names** is the `NAME` of the nearest
  `Makefile.PL` up from the application root, the `folder` that
  `open()` searches for `station.json`, without leaving its repository;
  else the file name of the main script. A `Makefile.PL` is read as
  text, never run, so a double-quoted `NAME` that interpolates is passed
  over.
