# station - Elixir

Elixir port of the canonical TypeScript implementation
(`typescript/src/`): plugin registry, profiles validated at `open()`,
the declarative front door, the secret broker over sekreto with
placeholder injection, the feature merge and its order, bounded event ring + tap,
descriptor normalizer and canonical serializer.

It attaches to the local proxy as the canonical library does
([`station-attach.md`](../docs/design/station-attach.md)): with the
daemon running, a live operation goes through it, and without one
`auto` stays solo with one warning event and `require` fails operations
closed with `station_no_proxy`. The link speaks HTTP/1.1 itself, over
`:gen_tcp`, from a process of its own, so attaching adds no dependency.

```sh
make test        # mix test: unit suites, the front door, attaching, and the
                 # spec/station.json corpus through the sibling
                 # voxgig/omni checkout (OMNI_HOME); struct's elixir
                 # port comes from a voxgig/struct checkout (STRUCT_HOME),
                 # and sekreto's, with plugin's under it, from the
                 # voxgig/sekreto and voxgig/plugin checkouts
                 # (SEKRETO_HOME, PLUGIN_HOME); then again with
                 # STATION_SEKRETO=off, which leaves sekreto out
```

## Install

Not on Hex, so an application takes the port from this repository at a
commit, beside the generated SDK it binds, by this entry in its
`mix.exs` dependencies:

```elixir
{:voxgig_station,
 git: "https://github.com/voxgig/station.git",
 ref: "<commit>",
 sparse: "elixir",
 override: true}
```

`sparse:` makes `elixir/` the dependency's project. The port declares
no dependency: `Voxgig.Struct`, which its adapter calls and which
validates `station.json` at `open()`, comes from the SDK, which carries
its own copy. So `open()` with a config needs a generated SDK built into
the application, and without one it raises, saying so. sekreto comes
from the SDK too, where its `secrets` feature is on ([Secrets](#secrets)).
voxgig/plugin's ref grammar, feature order and option ladder come from
the port itself, which carries them under its own names ([plugin's
three pieces](#plugins-three-pieces)).

An SDK's own `mix.exs` names station as a Hex requirement where the
sdkgen that generated it does not read the feature model's `optional`
mark, and `override: true` replaces it with this entry. Mix reads that
requirement through Hex first, so an application whose SDK names one
needs Hex installed (`mix local.hex`), though Hex never fetches station.
With no such SDK, the entry resolves with no Hex at all.

`make install-check` resolves the tree the commit `HEAD` names (or
`REV`) by this entry with a fresh `MIX_HOME`, twice: alone, with no Hex,
and beside a project standing in for a generated SDK that names station,
as an sdkgen without the `optional` mark writes it, and carries struct's
elixir port, and the five modules of plugin's that station carries too,
under plugin's own names, as an SDK with `secrets` carries them. It then
uses it from a directory with no checkout in reach: a station.json that
is not JSON is refused, a config that breaks the shape is refused by the
SDK's struct, features are ordered through station's copy of plugin, the
adapter binds through the ambient station, an environment secret is
placed in the request and redacted, and station and both copies load
from the application's own build. Last, it builds the application as a
release, which Mix refuses when two applications define one module. It
needs the network, and so is not part of `make test`.

## Use (inside a generated Elixir SDK)

Inverted binding is the primary form for Elixir's functional SDKs
(design station.md 3.1):

```elixir
st = Voxgig.Station.open()
solar = Solardemo.new(Voxgig.Station.options(st))
```

`connect/3` and `adopt/3` are the same construction as sugar, and carry
the library's adapter on `options.extend` for SDKs generated without the
station feature:

```elixir
solar = Voxgig.Station.connect(st, Solardemo)
```

The SDK's options never hold the value: construction takes any
credential out of them, and an instance named before construction is
built with the `[station:voxgig-solardemo]` placeholder in its place. The
transport places the placeholder where the SDK put none, and swaps in
the real value at send time (design station.md §3.6, §5). A Basic
instance is sent the composite of its two secret names; an hmac
instance keeps its key options, which the SDK places itself. A
profile's `policy.allow` is station's own: an entity operation it does
not admit ends at `PrePoint`, before its request, and every request
meets it in the transport, in every mode (design station.md §16).

## Secrets

The profile's `secrets.providers` chain goes to sekreto, as in every
other sekreto port, and `[{ "kind": "env" }]` is its default. The port
declares no sekreto: a generated SDK carries sekreto's elixir port, and
voxgig/plugin's under it, for its own `secrets` feature, and station
resolves through that `Sekreto` wherever it is loaded. The four
built-in kinds - `env`, `memory`, `dotenv` and `file` - need nothing
more. A plugin kind resolves only when the application hands its
definition to `open`, which is sekreto's own rule, and the SDK's config
lists the ones its model turned on:

```elixir
st = Voxgig.Station.open(plugins: Taskpad.Config.feature_plugins("secrets"))
```

A chain naming a kind that was not handed in fails `open()` with
`station_secret_error` and sekreto's refusal, which names the kind and
the `plugins` option. A store that cannot answer - a wrong passphrase,
a missing vault file - fails the lookup with `station_secret_error`,
and never falls through to the store behind it.

Without sekreto, in an SDK whose `secrets` feature is off, the broker
reads the process environment under the sekreto env key of the secret
name (`voxgig_solardemo.apikey` -> `VOXGIG_SOLARDEMO_APIKEY`), and says
so: `status()` reports `secrets: "env-only"`, a chain naming any other
store warns at `open()`, and a lookup that reaches one fails rather
than falling through. A vault reaches that application through the
proxy, with `resolve: proxy`: the proxy's sekreto runs the chain, and
the value never enters the process.

## plugin's three pieces

The ref grammar, the feature order and the option ladder are
voxgig/plugin's, from five modules of its elixir port the library
carries in `lib/voxgig/station/plugin/`. Hex has no package for them,
and plugin's elixir port has no `mix.exs`. An SDK generated with
`secrets` carries all of that port under plugin's own module names, and
two applications that define one module do not build as a release, so
the copy is renamed into `Voxgig.Station.Plugin`. `make vendor-check`,
at the repository root, compares it with the voxgig/plugin checkout,
and `make vendor-refresh` rewrites it;
[`lib/voxgig/station/plugin/VENDORED.md`](lib/voxgig/station/plugin/VENDORED.md)
says the rest.

`ref.ex`, `feature.ex` and `profile.ex` call it, one piece each:

- **The ref grammar** is plugin's `check_name` and `check_tag`. plugin
  raises on a binary that is not UTF-8, which the grammar refuses, so
  station answers false for one before asking.
- **The feature order** is plugin's `resolve_order`. plugin orders
  refs, and a feature's name need not be one, so each feature goes as
  its position. Each band goes as its rank among the bands, counted by
  value, which is whole and small whatever the band. A feature keeps
  the band it declared. A cycle is still `station_feature_order`, with
  the names sorted.
- **The option ladder** is plugin's `resolve_options`: each `api`
  block is a definition default and each `sdk` block an instance, in
  the base profile and then in the selected one. plugin merges maps
  deeply unless the shape says otherwise, so the block shape marks
  every map-valued block key `replace`, and `Profile.block_shape/0` is
  held to the grammar by a test. A block that is not a plain map, a
  struct among them, adds nothing. `Profile.resolve/2` checks every
  block key first, and refuses one no ref can be in station's own words.

## The declarative front door (design §6)

`station.json` declares the instances; the application asks for one by
name and station constructs it, wraps it and registers it:

```elixir
alias Voxgig.Station

# ONE LINE PER API - see "`package` is not honoured here" below.
Station.provide("taskpad", taskpad_config, Taskpad)

st = Station.open()
pad = Station.sdk(st, "taskpad")   # constructed once, then cached
```

A factory is the **SDK's own embedded config plus a constructor**, not
a bare constructor: station composes the ordered feature list *for* the
constructor, so it needs the feature option schemas and transport roles
before construction, and the config is the only thing that carries them
that early. The descriptor is normalized at `provide` time, which is
what lets `check/1` validate every instance's feature config with
nothing constructed, and an api's descriptor is shared by all its
instances. The same constructor with the same config again is a no-op;
any other for the same api is `station_factory_conflict`.

The constructor is the generated module, whose `new/1` takes station's
options, or any function of the options. `taskpad_config` stands for
the SDK's embedded config, as a map or as struct nodes, which the
application passes: the generated adapter does not hand it over.

| | |
|---|---|
| `sdk(st, name)` | construct on first ask, then CACHED by name |
| `create(st, name, overrides)` | an UNCACHED client under an auto-assigned integer tag |
| `instances(st)` | every DECLARED instance, sorted, with `active`, `live` and `rung` |
| `plugins(st)` | every LIVE instance, auto-tagged entries included |
| `features(st, filter)` | the fleet feature view: instance × feature, with provenance |
| `features_of(st, name)` | one instance's merged features, order, and which level set each value |
| `check(st)` | construct every active declared instance now, and report every failure |
| `warm(st, names)` | resolve secrets, once per distinct secret name; an R2 instance is warm when the proxy holds a grant for it |
| `options(st, name, extra)` | the inverted binding, with the instance name |

`features(st, "taskpad")` takes the text as an instance name or an api.
A map or keyword filter names the `instance` (a name or an api) or the
`api`, and its `feature` narrows the view to the instances that set that
feature, and each row to it.

The front door is synchronous: for an R2 instance, `warm` waits for the
proxy to attach and register it, as that instance's operations do.
Instances that share one secret name cost one read between them.

An Elixir map keeps no declared order, so §8.4's last tie-break, the
declared order, cannot hold here: features in one band with no
constraint between them are ordered by name, as in go, rust and swift.

## `package` is not honoured here (design §6.3, and it is a divergence)

Of §6.2's three paths to a factory this port has **one**:
`Station.provide`, called by the application. Mix compiles a dependency
in, so there is no load by package name, and no module-init hook for a
package to self-register from.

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
| `lib/voxgig/station.ex` | the core: ambient instance, registry, the front door, broker + policy decisions, events, and the link's state and status |
| `lib/voxgig/station/attach.ex` | the wire's pure decisions, which the corpus runs: discovery, the proof, the degrade causes, the envelope's headers and body, and the `app` a registration names |
| `lib/voxgig/station/proxylink.ex` | the link to the proxy: the probe, a session per instance, heartbeats, grants, event batches and `/v1/forward`, over HTTP/1.1 it reads and writes itself |
| `lib/voxgig/station/adapter.ex` | the struct-facing half: feature binding, wrap-position guard, transport middleware and each operation's route, directly or through the proxy, hook bridge, carried adapter |
| `lib/voxgig/station/construct.ex` | what construction hands an SDK's constructor: the credentials taken out, the placeholder put in, and where the transport places it (design station.md 3.6) |
| `lib/voxgig/station/allow.ex` | the allowlist station enforces at `PrePoint` and in its transport (design station.md 16) |
| `lib/voxgig/station/descriptor.ex` | envtoken/secretname grammar, descriptor normalizer, canonical serializer |
| `lib/voxgig/station/profile.ex` | station.json lookup + profile resolution, over plugin's ladder |
| `lib/voxgig/station/shape.ex` | `normalize_config` + `validate_config`, over struct's validate (ports `shape.ts`) |
| `lib/voxgig/station/config-shape.json` | a copy of `spec/config-shape.json`, read at compile time, which `make sync-shape` writes and a test compares |
| `lib/voxgig/station/factory.ex` | the process-wide factory table behind `provide` (ports `factory.ts`) |
| `lib/voxgig/station/feature.ex` | the three-level feature merge, the constraint-and-band order through plugin, the descriptor-derived §8.5 checker (ports `feature.ts`) |
| `lib/voxgig/station/ref.ex` | the instance ref grammar, plugin's, and the registry key an SDK binds as (ports `ref.ts`) |
| `lib/voxgig/station/plugin/` | five modules of voxgig/plugin's elixir port, renamed into `Voxgig.Station.Plugin`: the grammar, the order and the ladder ([plugin's three pieces](#plugins-three-pieces)) |
| `lib/voxgig/station/secrets.ex` | the placeholder, its fill, and the broker: over the SDK's sekreto, or env-only without it, and saying so |
| `lib/voxgig/station/events.ex` | bounded ring + taps |
| `lib/voxgig/station/error.ex` | the station.md 14 error catalog |
| `lib/voxgig/station/json.ex` | dependency-free JSON parser for station.json |

## Testing

`test/conform_test.exs` carries two tables: `@drivers`, the sections
this port runs, and `@pending`, the sections it deliberately does not,
each with its reason. `conform: sections covered` reads
`spec/station.json` and asserts that the two together cover exactly the
sections the corpus carries, so a section added to the corpus and not
picked up here fails, and so does a stale driver or pin. All twenty-two
sections run, and `@pending` is empty: the wire's three, `degrade`,
`envelope` and `redact`, run with the rest, since this port attaches to
the proxy. `test/construct_test.exs` constructs against an SDK that
reads its options once, as sdkgen 4.67.0 and later build it.

`make test` runs the suites twice. The first compiles sekreto's elixir
core and its mini vault, with plugin's port under them, from the
checkouts, as an SDK with `secrets` carries them. The second, with
`STATION_SEKRETO=off`, leaves them out, as an SDK without `secrets`
does, and runs only the tests tagged `envonly` or `eitherbroker`; the
first leaves out those tagged `envonly`. `test/plugin_test.exs` holds
station's side of each call into plugin, and runs in both: in the
first, plugin's port from the checkout is loaded under sekreto, as in an
SDK with `secrets`, beside station's copy.

`test/test_helper.exs` gives the run a home of its own: a station
opened with the default `proxy: "auto"` reads the token file under
`HOME`, so without it the suites would attach to a daemon the developer
runs. `test/attach_test.exs` runs the link against a fake proxy, and
against the daemon `make -C ../proxy build` builds, or the one
`STATION_PROXY_BIN` names, with `HOME` in a folder of its own, so the
token it reads is the one that daemon wrote. Those cases skip, naming
why, without the binary, and the IPv6 case skips where `::1` cannot
bind.

## Notes

- **Secrets go through the sekreto the SDK carries** (design station.md
  2.2), and are env-only, saying so, in an SDK without it
  ([Secrets](#secrets)).
- **A station outlives the process that made it.** An instance is a
  tagged reference whose state is a row in a public named ETS table, and
  a process that does nothing else holds the table. That process belongs
  to the application that made the first station, so once that
  application stops, every station is gone: a handle raises, and the
  ambient station reads as none open. No call frees a row, `close/1`
  included, so make a station once and share it, rather than one for
  each request.
- `Voxgig.Struct` ships inside each generated SDK, not on hex, so only
  `Voxgig.Station.Adapter` and `Voxgig.Station.Shape` reference it,
  resolved at run time: the core and the pure modules compile with no
  SDK present, and the suites load struct's elixir port from a
  checkout.
- Zero dependencies; the JSON parser began as the omni port's, and
  takes what `JSON.parse` takes.
  OTP's `:crypto`, which the proxy's proof needs, is declared among
  `extra_applications`, so a release carries it.
- **The link is a process of its own.** The probe, the registrations,
  the heartbeats and the event batches run there, so none holds the
  caller, and an operation that needs the proxy waits for the probe, up
  to 3 seconds. A forward runs in the operation's own process. The link
  ends at `close/1`, when the application that made the station stops,
  and when the VM halts, so a program that ends without `close/1` drops
  what is queued, as the canonical's does.
- **A connection per call.** Each call to the proxy opens a connection
  of its own, asks the proxy to close it, and closes it once the answer
  is read. Its deadline covers the connection as well as the answer,
  except the body of an answer the proxy relays, which is read past it,
  as the canonical reads one. The link reads and writes HTTP/1.1
  itself and carries no TLS, so an `https` proxy URL reads as
  `not found: elixir attaches over http only`.
- **A forwarded body gets the type the SDK's own send gives it.** An
  Elixir SDK's fetcher types every body `application/json`, and sends
  one only with a POST, PUT, PATCH or DELETE, so the envelope carries
  that type where the request names none, and no body for any other
  method.
- **Every forwarded answer is read whole** and shaped as the SDK's
  fetcher shapes an answer it reads whole: the body decoded by its
  `Content-Encoding`, as lossy text and as bytes, the header names in
  lower case, a repeated one keeping its last value, and the text read
  as JSON by the fetcher's own reader, which the link finds through the
  fetcher the adapter wraps. A fetcher of any other kind leaves the
  text to station's reader, which keeps no key order. A 204, 205 or
  304 gives an empty body. An Elixir SDK streams the body of a file it
  reads, which arrives whole through the proxy.
- **Bytes travel as bytes.** Text and bytes are both binaries: a body
  that is valid UTF-8 travels as text, and any other only as base64, to
  a proxy whose binding carries `body`. A stream goes directly, with
  one warning, and fails `station_no_proxy` under `require` or R2
  (`station-attach.md` §7).
- **A cancellation ends a forward.** An Elixir SDK's `signal` is a
  function of no arguments. The link asks it every 50 milliseconds
  while a forward waits, and once it answers `true` ends the call; the
  SDK fails the operation `request_aborted`, as it fails a direct send,
  and the link stays attached.
- **An `http` event's `bytes`** is a declared `Content-Length`, read as
  the canonical's `parseInt` reads it, so `7x` counts 7 and a length
  that is no number counts none; else the bytes the link read; else, for
  a live operation, the length of the body the SDK read whole. The
  `test` feature's mock counts none.
- **The `app` a registration names** is the `app` in the nearest
  `mix.exs` up from the application root, the `folder` that `open()`
  searches for `station.json`, else the working directory, without
  leaving its repository; else `RELEASE_NAME`; else the file name of
  the script the `elixir` command ran. A `mix.exs` is read as text,
  never compiled, so an `app` it computes is not seen.
- **The token file** is read as UTF-8 with each malformed byte
  replaced, and trimmed as JavaScript's `trim()` trims, as the
  canonical's is: it strips a byte order mark and keeps U+0085, where
  Elixir's `String.trim/1` does the opposite of each. It is found under
  `HOME`, else `USERPROFILE`.
