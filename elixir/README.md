# station - Elixir

Elixir port of the canonical TypeScript implementation
(`typescript/src/`). Solo mode only so far (the wire client is W5.8's):
plugin registry, profiles validated at `open()`, the declarative front
door, env-only secret broker with placeholder injection, the feature
merge and its order, bounded event ring + tap, descriptor normalizer
and canonical serializer.

```sh
make test        # mix test: unit suites, the front door, and the
                 # spec/station.json corpus through the sibling
                 # voxgig/omni checkout (OMNI_HOME); struct's elixir
                 # port comes from a voxgig/struct checkout (STRUCT_HOME)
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
the application, and without one it raises, saying so.

An SDK's own `mix.exs` names station as a Hex requirement where the
sdkgen that generated it does not read the feature model's `optional`
mark, and `override: true` replaces it with this entry. Mix reads that
requirement through Hex first, so an application whose SDK names one
needs Hex installed (`mix local.hex`), though Hex never fetches station.
With no such SDK, the entry resolves with no Hex at all.

`make install-check` resolves the tree the commit `HEAD` names (or
`REV`) by this entry with a fresh `MIX_HOME`, twice: alone, with no Hex,
and beside a project standing in for a generated SDK that names
station, as an sdkgen without the `optional` mark writes it, and
carries struct's elixir port. It then uses it from a directory with no
checkout in reach: a station.json that is not JSON is refused, a config
that breaks the shape is refused by the SDK's struct, the adapter binds
through the ambient station, an environment secret is
placed in the request and redacted, and station loads from the
application's own build. It needs the network, and so is not part of
`make test`.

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
| `warm(st, names)` | resolve secrets, once per distinct secret name |
| `options(st, name, extra)` | the inverted binding, with the instance name |

`features(st, "taskpad")` takes the text as an instance name or an api.
A map or keyword filter names the `instance` (a name or an api) or the
`api`, and its `feature` narrows the view to the instances that set that
feature, and each row to it.

The front door is synchronous. Secrets here come from the process
environment, and instances that share one secret name cost one read
between them.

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
| `lib/voxgig/station.ex` | the core: ambient instance, registry, the front door, broker + policy decisions, events |
| `lib/voxgig/station/adapter.ex` | the struct-facing half: feature binding, wrap-position guard, transport middleware, hook bridge, carried adapter |
| `lib/voxgig/station/descriptor.ex` | envtoken/secretname grammar, descriptor normalizer, canonical serializer |
| `lib/voxgig/station/profile.ex` | station.json lookup + profile resolution |
| `lib/voxgig/station/shape.ex` | `normalize_config` + `validate_config`, over struct's validate (ports `shape.ts`) |
| `lib/voxgig/station/config-shape.json` | a copy of `spec/config-shape.json`, read at compile time, which `make sync-shape` writes and a test compares |
| `lib/voxgig/station/factory.ex` | the process-wide factory table behind `provide` (ports `factory.ts`) |
| `lib/voxgig/station/feature.ex` | the three-level feature merge, the constraint-and-band order, the descriptor-derived §8.5 checker (ports `feature.ts`) |
| `lib/voxgig/station/ref.ex` | the instance ref grammar, and the registry key an SDK binds as (ports `ref.ts`) |
| `lib/voxgig/station/secrets.ex` | the env-only broker (no Elixir sekreto port - it says so) |
| `lib/voxgig/station/events.ex` | bounded ring + taps |
| `lib/voxgig/station/error.ex` | the station.md 14 error catalog |
| `lib/voxgig/station/json.ex` | dependency-free JSON parser for station.json |

## Notes

- **Secrets are env-only, and the library says so** (design station.md
  2.2): no Elixir sekreto port exists, so the broker reads the process
  environment directly under the sekreto env key of the secret name
  (`voxgig_solardemo.apikey` -> `VOXGIG_SOLARDEMO_APIKEY`). A chain
  naming any other store warns at construction and errors (never falls
  through) when resolution reaches it.
- A station instance is a tagged reference whose state lives in a public
  named ETS table - deliberately the generated SDKs' vendored
  `Voxgig.Struct` heap arrangement, hazards included (the table dies
  with the first process that touched the module; a dead ambient handle
  reads as "no station open").
- `Voxgig.Struct` ships inside each generated SDK, not on hex, so only
  `Voxgig.Station.Adapter` and `Voxgig.Station.Shape` reference it,
  resolved at run time: the core and the pure modules compile with no
  SDK present, and the suites load struct's elixir port from a
  checkout.
- Zero dependencies; the JSON parser is the omni port's, with integers.
