# station - C++

C++17 port of the station library core, in one header (solo mode, tier
C). A port of the canonical TypeScript implementation
(`typescript/src/`); behaviour must match, case for case, through the
shared conformance corpus (`spec/station.json`, run via
[voxgig/omni](https://github.com/voxgig/omni)).

One header, one file: `src/voxgig_station.hpp`. That is deliberate -
generated C++ SDKs receive this library **vendored** (there is no C++
package registry to declare a dependency in; the C++ SDK target is
registry-less). The sdkgen-station package carries the vendored copy at
`sdkgen-station/.sdk/tm/cpp/feature/station/voxgig_station.hpp`; the
copy here is canonical. Edit here first, then run `make vendor-refresh`
from the repo root; `make vendor-check` fails on drift and runs in CI.
The copy is byte-identical apart from two transforms. Its two struct
includes are rewritten to `../../utility/voxgigstruct/`, and its three
voxgig/plugin includes to `plugin/`, because a generated C++ SDK passes
no `-I` flags at all and the bare includes would not resolve there.

The header is not the whole of a program any more. It calls
voxgig/plugin's C++ port, which is `.cpp` sources, so a program that
includes it links five of plugin's objects (below).

## Dependencies

**voxgig/struct is a RUNTIME dependency** (design station.md §4, §9),
and the only one it cannot do without. `validate_config` runs at `open()`, not just under
test, and validation is struct's - `validate` with an `errs` collection
so it COLLECTS rather than throwing at the first problem, closed maps by
default, and `` `$OPEN` `` where a foreign grammar passes through - not
a second validator written here.

C++ has no registry, so struct is **vendored** exactly as this library
is: a generated C++ SDK already carries it (the SDK's own
`utility/voxgigstruct/`, the precedent this library's `VENDORED.md`
names) beside `feature/station/`. struct is header-only, so there is
nothing of it to link. In THIS checkout the Makefile finds a sibling the way
every port finds its siblings: `$STRUCT_HOME`, then `../../struct`, then
two fixed fallbacks. It is put on the include path with `-isystem`, for
the same reason the C port compiles struct with struct's own flags:
`-Werror` over somebody else's warnings is a build that breaks on their
next release.

**voxgig/plugin is the second**, since W8.4 (design station.md §3.3,
§6.1, §8.4). The instance ref grammar is its `checkname` and
`checktag`, the feature order its `resolveorder`, and the option ladder
its `resolveoptions`; the header keeps no implementation of its own.
Station hands plugin each feature as its position, and each band as
its rank, and reads back places: a feature's name need be no ref, and
plugin's ports differ on a band that is no integer. A block crosses
into plugin's value as its maps alone. Every other value goes as its
place in a table, and comes back from there as it was given.

plugin's C++ port is `.cpp` sources with no dependency of their own,
so **a program that includes the header links plugin**: five of its
files, `value`, `types`, `ref`, `order` and `config`, which include
only each other. Which copy depends on where the header sits:

- **In this checkout** the Makefile finds a sibling (`$PLUGIN_HOME`,
  then `../../plugin`), puts its `cpp/src` on the include path with
  `-isystem`, and links the five objects into the env-only suites. The
  second build links all of plugin, under sekreto.
- **In a generated SDK with the `secrets` feature**, the SDK already
  compiles plugin's C++ port under sekreto's, into `libsdkfeature.a`.
  The header includes `../secrets/plugin/` and calls that copy.
- **In any other generated SDK**, the payload carries the five files
  in `feature/station/plugin/`, and its `kinds.mk` has the SDK's
  Makefile compile them into `libsdkfeature.a`. The header includes
  that copy.

The header and the payload's `kinds.mk` ask the same question of the
same two files, so one build never holds two copies. `make
payload-check` builds, links and runs a program in each layout.

**The cost is the link.** Until W8.4 an SDK with station and without
`secrets` was headers alone, and an application compiled with one
`g++ -I` line. It now links `libsdkfeature.a`, as an SDK with
`secrets` always did; a program that links nothing fails with
undefined references to `plugin::`. A header-only build of those five
files would have to come from plugin (`docs/plan/upstream.md`,
`plugin-17`).

Secrets resolve through the sekreto a generated SDK compiles for its
own `secrets` feature, and are env-only, saying so, without it - see
below. Nothing else is taken.

### One recorded workaround, in `pin_spec_names`

Canonical struct lowers a spec term's `` `$NAME` `` to a bare `name`
across the whole joined description, so a `$NOF` failure reads
`[exact,library]`. The **C++ port of struct applies that only to a
top-level string term**, so a nested list or map term keeps its
backticked names. Five corpus entries pin the canonical spelling, so
this port finishes the replacement itself, over canonical's own scope
and no wider. Remove it when struct's C++ port lowers the joined
description - those corpus entries are what will say so.

## Tier C scope (design station.md §2.2, §10.1)

Solo mode only - no wire client, no proxy attachment. `proxy: "require"`
fails on the operation path with `station_no_proxy` (§2.1/§14); `auto`
degrades to solo with one warning event. The proxy is a deferred
amplifier, never a required dependency.

## Secrets

The profile's `secrets.providers` chain goes to sekreto, as in every
other sekreto port, and `[{ "kind": "env" }]` is its default. The port
declares no sekreto: a generated C++ SDK compiles sekreto's C++ port,
and voxgig/plugin's under it, from `feature/secrets/sekreto/` and
`feature/secrets/plugin/` for its own `secrets` feature, and the header
includes that copy when the SDK carries the feature's
`feature/secrets/kinds.mk` and sekreto's header beside it. The test is
`__has_include`, relative to the header's own directory, so every
translation unit that includes the header agrees, whatever flags it was
compiled with; `VXSTN_SEKRETO` takes a sekreto from the include path
instead, as this checkout's suites do. The four built-in kinds -
`env`, `memory`, `dotenv` and `file` - need nothing more. A plugin kind
resolves only when the application hands its definition to `open`,
which is sekreto's own rule, and the SDK's `featurePlugins("secrets")`
gives the ones its model turned on:

```cpp
vstation::StationOptions opts;
opts.plugins = sdk::featurePlugins("secrets");
auto st = vstation::Station::open(opts);
```

A chain naming a kind that was not handed in fails `open()` with
`station_secret_error` and sekreto's refusal, which names the kind and
the `plugins` option. A store that cannot answer - a wrong passphrase,
a missing vault file - fails the lookup with `station_secret_error`,
and never falls through to the store behind it. A second `open()`
compares its plugin definitions with the first's by name, as they carry
functions. sekreto's C++ port builds and reads its chains
unsynchronised, so the broker takes one process-wide lock around it.

The mini vault's crypto is OpenSSL's libcrypto, which the SDK's
`kinds.mk` links while a plugin group is active. As sdkgen vendors it
up to 4.75.0, though, that group does not compile: `Minivault.hpp` and
`Minivault.cpp` name sekreto's headers by bare names, which resolve in
sekreto's own build and not in a generated SDK, where they sit in
`../sekreto/`.

Without sekreto, in an SDK whose `secrets` feature is off, the broker
reads the process environment under the sekreto env key of the secret
name (`taskpad.apikey` → `TASKPAD_APIKEY`), and says so:
`status().secrets` is `"env-only"`, a chain naming any other store
warns at `open()`, and a lookup that reaches one fails rather than
falling through. Tier C has no wire client, so there is no proxy to
resolve it instead.

One consequence, stated rather than hidden: `warm()` resolves the
**deduplicated** secret-name set **serially**. The canonical resolves
one per distinct name concurrently because a provider round-trip
dominates; here lookups through sekreto take turns at its lock anyway,
and env-only a resolution is a `getenv`. The deduplication itself is
not optional - the broker's resolution cache is keyed by secret name,
so several instances sharing one api-level `secret` cost one lookup.

## Design deltas, recorded

### No `connect()`/`adopt()` - no `extend` seam

Station design §3.1 lists inverted binding for static languages and an
`extend`-riding `adopt()` where the SDK's options seam allows it. The
generated **C++ SDK target deliberately does not wire `options.extend`**
(its options are a closed data `Value`, and a feature instance cannot
ride one), so `connect()`/`adopt()` do not exist in this port -
regeneration with the station feature is the only retrofit, exactly as
§3.1 already states for the extend-less targets (c, zig, haskell,
ocaml, lean); cpp belongs on that list. Binding forms here:

- **Inverted binding** - `st->options(extra)`, or
  `st->options(instance, extra)` when the construction registers under
  a named instance, returns the plain options `Value` the generated
  constructor already accepts. C++ cannot overload on a *leading*
  optional argument the way the canonical `options(instanceName?,
  extra?)` does, so the name gets its own overload and every existing
  `options({...})` call is unchanged. The declarative path's Jval
  spelling of the same map is `st->options_for(instance, extra)`.
- **A string token for a handle** - a C++ options map cannot carry an
  instance pointer through the generated clone/merge/validate pipeline,
  so the station entry carries a token instead. The generated
  `StationFeature` binds to the station the token names while that
  station lives, else to `Station::current()` (the ambient instance
  `Station::open()` created). What construction took waits on the
  station under the token until the first registration that reads it,
  so one options map constructs one client.

### `package` is in the grammar and is not honoured here (§6.2/§6.3)

Of the three ways the factory table gets filled, **this port offers
exactly one**: `vstation::provide(api, {construct, config})` (or
`Station::provide`), called by the application - or by a generated C++
SDK's own registrar - before the first `sdk()`.

- **Self-registration is not available.** A header vendored into a
  static C++ SDK has no module-init hook a linker is required to run.
- **The loader does not exist.** C++ has no import-by-name at run time
  at all, so `loadSync`/`loadAsync`/`factoryFromModule` are absent,
  `load()` is present and inert, and `StationOptions{load = false}` is
  accepted and equally inert.
- **`package` and `export` stay IN THE GRAMMAR**: they are shape keys,
  the corpus validates configs carrying them, and removing them would
  break one-config-file-serves-a-polyglot-fleet. They are ignored at
  runtime with **one warning event per api at `open()`**, never an
  error.
- `check_package()` is still implemented, as the pure validator it is,
  and raises the same `station_sdk_load` message every loader port
  raises - so a config shared with a loader port fails the same way in
  both. Nothing in this port ever imports anything.
- `station_sdk_load` stays in the error catalog (the `errors` corpus
  section pins all 30 codes for every port) and is raised only by that
  validator.
- `resolve_factory` therefore has TWO paths - the registered factory,
  then the error - and the `station_no_factory` message names only the
  remedies this port actually offers.

### What an SDK is constructed with (design §3.6)

An SDK reads its options once, when it is constructed, so what station
gives it goes into those options and nowhere later. `options()` takes
the credential options out of what the SDK is built with: a named
instance whose api is provided has its own credential options taken out
and, for an API key or bearer scheme, the placeholder put in their
place; otherwise the five fixed names (`apikey`, `token`, `username`,
`password`, `secret`) are taken out. `sdk()` and `create()` construct
through it. Registration hoists into the broker what construction took
and the instance uses, with a warning naming the fix, and drops the
rest.

The generated feature writes nothing into the SDK's options, and reads
a context's options through `sdk_options`, the method from sdkgen 5 and
the field before. Its transport puts the placeholder where the SDK put
none, in a header, the query or a cookie, and, for a live request that
carries it, swaps in the value on the copy it sends: for Basic, the
composite of the instance's two secrets, `<envtoken>.apikey` and
`<envtoken>.secret`. An hmac instance is `none`: station holds no hmac
key, and the SDK signs with its own. At `PrePoint` station refuses an
entity operation the profile's allowlist does not admit, which the
feature hands the SDK in `ctx->out.pointError`; the transport checks
every request, `direct()` and `graphql()` as the operation `direct`.
The allowlist uppercases and trims its entries, and the cookie fill
trims a cookie's name, in ASCII alone, so a name outside ASCII is
matched byte for byte.

## Use (inside a generated SDK with the station feature)

```cpp
#include "core/sdk.hpp"   // the generated SDK (vendors this library)

auto st = vstation::Station::open();          // profile/env defaulted; solo
TaskpadSDK sdk(st->options());                // was: TaskpadSDK({apikey: ...})

auto untap = st->tap([](const vstation::Jval& ev) {
  std::cout << vstation::canonical_serialize(ev) << "\n";
});
sdk.Todo()->list(Value::undef(), Value::undef());
std::cout << st->canonical_descriptor("taskpad") << "\n";
```

The declarative front door (design §6), for a `station.json` that
declares its instances:

```cpp
vstation::Factory factory;
factory.config = TASKPAD_CONFIG;              // the generated config constant
factory.construct = [](const vstation::Jval& options) -> std::shared_ptr<void> {
  return std::make_shared<TaskpadSDK>(to_sdk_value(options));
};
vstation::Station::provide("taskpad", factory);

auto st = vstation::Station::open();
auto client = std::static_pointer_cast<TaskpadSDK>(st->sdk("taskpad$eu"));

auto report = st->check();                    // one CI failure, not twenty
auto warmed = st->warm();                     // batch-resolve the credentials

vstation::Station::FeatureFilter want;        // "is debug on anywhere?"
want.feature = "debug";
for (const auto& row : st->features(want)) {
  std::cout << row.instance << " " << vstation::canonical_serialize(row.from) << "\n";
}
```

A factory's client is a `std::shared_ptr<void>` because a station
library cannot name the generated SDK's type - the same opaque identity
the binding seam already crosses with.

The SDK-facing seams follow the generated C++ SDK's conventions: the
transport middleware **throws `SdkErrorPtr`** on failure (and catches/
rethrows to observe - the C++ SDK convention), client mode is
`client->mode`, per-op correlation rides an id-guarded `station$` slot
on the SDK ctx's `shared` map, and the adapter is a `BaseFeature`
subclass (`StationFeature`) whose hook overrides delegate here. The
SDK-coupled half of the header compiles only when the generated SDK's
`core/types.hpp` include guard is visible; standalone (tests, corpus)
the self-contained core compiles alone.

## Layout

| File | Contents |
|---|---|
| `src/voxgig_station.hpp` | the whole library: value model + JSON, canonical serializer, identity (envtoken/secretname), descriptor normalizer, **the config shape mirror + `normalize_config`/`validate_config`**, **feature merge/order/checker**, profile resolution, **the instance ref grammar and the factory table**, event ring/taps, the secret broker (sekreto where compiled in, env-only without), **the Station hub and its declarative front door**, and the SDK seam |
| `tools/sync-shape.py` | regenerates the embedded `spec/config-shape.json` mirror (`make sync-shape`) |
| `test/unit.cpp` | focused unit tests (ring, broker, ambient, register, shape mirror + invariants, factory table, declarative front door, station's side of each call into plugin), built once env-only and once with sekreto |
| `test/conform.cpp` | the shared corpus (`spec/station.json`) through the omni C++ runner, built the same two ways |
| `test/payload.sh` | the sdkgen-station payload laid out as a generated SDK lays it out, in four layouts, with the SDK's own Makefile rules: a program is built, linked and run in each, on the one copy of plugin that layout compiles (`make payload-check`) |

## The completeness guard

`test/conform.cpp` declares two static tables - `DRIVERS` (section →
subject) and `PENDING` (section → the reason it does not run) - and
**registers its per-section tests by iterating `DRIVERS`**, so a
section named there cannot silently fail to execute. The
`sections-covered` test then reads `spec/station.json` as raw JSON (not
through the runner, which resolves a named section and would hide one
it never resolved) and asserts that the sections the corpus carries are
**exactly** `DRIVERS` plus `PENDING`. A section added to the corpus and
not picked up here fails loudly instead of never running; a section
renamed or deleted while this port still lists it fails too.

Nineteen sections run. The wire's three, `degrade`, `envelope` and
`redact`, are pinned pending: they pin what a library decides when it
attaches to the proxy, and tier C has no wire client in v1 (design
§8).

## Test

```sh
make test            # both builds of each suite, and the payload check
./build/unit         # unit suite, env-only
./build/unit-sekreto # unit suite, through sekreto
./build/conform      # corpus only (19 sections + the guard)
make payload-check   # the payload in four SDK layouts: the sekreto switch, and one plugin in each
OMNI_HOME=/path/to/omni STRUCT_HOME=/path/to/struct PLUGIN_HOME=/path/to/plugin make test
make sync-shape      # after editing spec/config-shape.json
make inspect         # which omni, struct, sekreto and plugin checkouts were found
```

Builds with `-Wall -Wextra -Werror`. The conformance suite needs a
sibling `voxgig/omni` checkout (or `OMNI_HOME`); the library needs
sibling `voxgig/struct` and `voxgig/plugin` checkouts (`STRUCT_HOME`,
`PLUGIN_HOME`), five of plugin's sources being in every build; and the
second build of each suite, and the payload check, the sibling
`voxgig/sekreto` checkout as well (`SEKRETO_HOME`). The C++ ports of
plugin and sekreto are compiled with their own flags, and the second
build links OpenSSL's libcrypto, for the mini vault.
