# station - C

C port of the canonical TypeScript implementation. **Tier C** (design
station.md §2.2): solo mode only - no wire client, no proxy attachment;
secrets resolve through **sekreto's C port**, vendored at
`vendor/sekreto` (see **Secrets** below); **no `station.json` file
lookup** - configuration arrives in code (`vxstn_open` takes the config
JSON), which keeps the vendored surface small (design §10.1). A consumer
that reads `station.json` itself passes the text.

```sh
make test          # check-core and payload-check, then the unit, conformance and secret-store suites, twice: the second time in Turkish
make asan          # the same suites, everything rebuilt with AddressSanitizer and UBSan
make valgrind      # the same suites under Valgrind
```

Builds with `-Wall -Wextra -Werror`. The conformance suite needs a
sibling `voxgig/omni` checkout (or `OMNI_HOME`); the library itself
needs sibling `voxgig/struct` and `voxgig/plugin` checkouts (or
`STRUCT_HOME`, `PLUGIN_HOME`); the secret-store suite links libcrypto -
see **Dependencies** below.

## Use

The library is C99 + POSIX (`getenv`, `clock_gettime`), one public
header plus seven sources over the vendored sekreto, designed to be
**vendored into a generated C SDK** by the `@voxgig/sdkgen-station`
package (C has no
package registry; design §9.2). The generated `feature/station.c`
adapter is the SDK-side bridge; every decision it enforces - wrap order,
host policy, secret resolution, event shapes - lives here.

```c
#include "voxgig_station.h"

vxstn_error* err = NULL;
vxstn_station* st = vxstn_open(NULL, &err);   /* profile/env defaulted; solo */

/* Inverted binding (design §3.1): the app constructs the SDK through
 * its existing generated constructor with the activation entry
 * options.feature.station.active = true; the generated station feature
 * binds to the ambient instance during construction. */

vxstn_val* events = vxstn_events(st);          /* ring buffer, copied out */
vxstn_val* status = vxstn_status(st);          /* mode, profile, plugins, drops */
char* d = vxstn_canonical_descriptor(st, "taskpad", &err);
vxstn_close(st);
```

### The declarative front door (design §6)

Write the fleet once in the config, register each api's constructor
once, then ask for an instance by name:

```c
vxstn_open_opts opts = {0};
opts.config_json =
  "{\"station\":1,\"profiles\":{\"default\":{"
  "\"sdk\":{\"solar\":{},\"solar$eu\":{\"base\":\"https://eu.solar.example\"}}}}}";
vxstn_station* st = vxstn_open(&opts, &err);   /* validates the config here */

/* The ONLY way an api reaches the factory table in C - see the
 * divergence below. SOLAR_CONFIG is the generated package's own
 * module-level config constant. */
vxstn_provide("solar", solar_construct, NULL, solar_config, &err);

solar_sdk* eu = vxstn_sdk(st, "solar$eu", &err);   /* built once, then cached */
solar_sdk* one = vxstn_create(st, "solar$eu", NULL, &err); /* uncached, auto-tagged */

vxstn_val* report = vxstn_check(st);    /* construct every active instance, for CI */
vxstn_val* view = vxstn_features(st, NULL); /* instance x feature, with provenance */
vxstn_val* warm = vxstn_warm(st, NULL);     /* batch-resolve the fleet's secrets */
```

`vxstn_options(st, name, extra)` is the inverted binding for the same
config: the instance name is the LEADING and OPTIONAL argument (pass
`NULL` for none), because C cannot overload and a second method name
would be a second spelling of one rule.

### What an SDK is constructed with (design §3.6)

An SDK reads its options once, when it is constructed, so what station
gives it goes into those options and nowhere later. `vxstn_options`
takes the credential options out of what the SDK is built with: a named
instance whose api is provided has its own credential options taken out
and, for an API key or bearer scheme, the placeholder put in their
place; otherwise the five fixed names (`apikey`, `token`, `username`,
`password`, `secret`) are taken out. `vxstn_sdk` and `vxstn_create`
construct through it. The activation entry carries a token naming the
construction and the station, and registration hoists into the broker
what construction took and the instance uses, with a warning naming the
fix, and drops the rest.

The generated feature writes nothing into the SDK's options. Its
transport puts the placeholder where the SDK put none, in a header, the
query or a cookie, and, for a live request that carries it, swaps in the
value on the copy it sends: for Basic, the composite of the instance's
two secrets, which a profile's `secret` names by position, by default
`<envtoken>.apikey` and `<envtoken>.secret`. An hmac instance is
`none`: station holds no hmac key, and the SDK signs with its own. At
`PrePoint` station refuses an entity operation the profile's allowlist
does not admit, which the feature hands the SDK as the point's error;
the transport checks every request, `direct()` and `graphql()` as the
operation `direct`.

## Secrets

The profile's `secrets.providers` chain goes to sekreto, as in every
other sekreto port, and `[{ "kind": "env" }]` is its default, so a
config that names no chain reads the environment under the envkey of the
secret name exactly as before. A `memory` value that is a number or a
boolean goes as the text the canonical port makes of it, and a null is
left out, so the lookup goes on to the next store. The four built-in
kinds - `env`, `memory`, `dotenv` and `file` - need nothing more. A
plugin kind resolves only when the application links it and hands its
definition over, which is sekreto's own rule; `minivault` is the one
this port vendors:

```c
#include "voxgig_station.h"
#include "sekretoplugins.h"   /* vendor/sekreto/plugins */

void* plugins[] = { sek_plugin_minivault() };
vxstn_open_opts opts = {0};
opts.config_json = config;    /* built in memory: the passphrase rides the provider spec */
opts.plugins = plugins;
opts.plugincount = 1;
vxstn_station* st = vxstn_open(&opts, &err);
```

with a chain such as
`[{"kind":"minivault","file":"app.skmv","passphrase":"..."}]` and a link
line that adds `minivault.c`, `encode.c` and `-lcrypto`. A chain naming a
kind that was not handed in fails `vxstn_open()` with
`station_secret_error` and sekreto's refusal, which names the kind and
the `plugins` option. A store that cannot answer - a wrong passphrase, a
missing vault file - fails the lookup with `station_secret_error` and
never falls through to the store behind it. Whatever the chain says, the
station core links no crypto; `make check-core` reads that off the built
artifacts.

`VXSTN_ENV_ONLY` builds the broker to ask the chain's `env` stores
itself, each under its `prefix`, with no sekreto at all. A generated C
SDK compiles sekreto only while its own `secrets` feature is active, and
the sdkgen-station payload follows it: where the SDK compiles sekreto,
the payload's `kinds.mk` defines `VXSTN_SDK_SEKRETO` and station resolves
through the SDK's copy, and anywhere else it is built env-only. That
build reports `secrets: "env-only"` in `status()`, a chain naming any
other store gets a warning event at open, and a lookup that reaches one
fails with `station_secret_error` rather than falling through. `make
test` runs the unit suite in both builds, and `make payload-check` lays
the payload out as an SDK does, with and without the `secrets` build.

The env-only build still takes voxgig/plugin, for the ref grammar, the
feature order and the option ladder. Those are five files of plugin's C
host (`value`, `types`, `ref`, `order` and `config`), and the payload
carries a copy of them in `plugin/`. An SDK whose `secrets` build
compiles the host has them already, so the payload's `kinds.mk` compiles
the five only where it does not: out of the SDK's own copy while its
tree carries one, as that copy's headers come first on the include path,
else out of the payload's. Either way an SDK links one plugin.
`make payload-check` builds the payload in each of those layouts, and
runs station's three calls into plugin in the ones with no `secrets`
build.

## Dependencies

Three, the three a station port may take (design §4, §9, §10, and
`docs/design/station-plugin-adoption.md`): **voxgig/sekreto**, which
resolves secrets, **voxgig/struct**, which validates the config grammar,
and **voxgig/plugin**, which reads the ref grammar, orders the features
and resolves a block's options. All are RUNTIME dependencies, not test
ones, and C has no registry, so each is carried or borrowed:

- sekreto's C core and its mini vault are carried in `vendor/sekreto`,
  read out of git at one sekreto commit and stamped with it by
  `tools/vendor.py` (`make vendor-refresh`; `make vendor-check` fails on
  drift). sekreto's core is built on **voxgig/plugin**'s C host, which
  this checkout finds as a sibling: `$PLUGIN_HOME`, then `../../plugin`,
  then two fixed fallbacks. The mini vault needs the platform's
  libcrypto, as sekreto's plugins do; the core needs none.
- struct is the one a generated C SDK already carries, at
  `utility/struct/` beside this library's own `feature/station/` (the
  precedent sdkgen-station's `.sdk/tm/c/feature/station/VENDORED.md`
  names), and this checkout borrows the sibling: `$STRUCT_HOME`, then
  `../../struct`, then two fixed fallbacks.
- plugin is that same sibling checkout, taken directly since W8.4:
  `vxstn_check_instance_name` and `vxstn_check_instance_tag` are its
  `checkname` and `checktag`, `vxstn_resolve_order` runs its
  `resolveorder`, and `vxstn_resolve_profile` its `resolveoptions`. The
  library calls five of its files, and the sdkgen-station payload
  carries a copy of those (see `VXSTN_ENV_ONLY` above), which
  `make vendor-check` compares with the checkout.

**Plugin's arena is the cost.** Plugin's C host allocates every value
from one arena for the whole process, and frees it only all at once, in
`arena_reset`. Station cannot call that: sekreto's chain lives in the
same arena. So what a call into plugin allocates stays until the process
ends, where the native code these calls replaced freed everything.
Station keeps that off every path a request takes:

- The grammar checks allocate nothing, as they hand plugin a value of
  station's own.
- The feature order asks plugin each question once in the life of the
  process, and keeps the answer. A question is each feature's rank and
  the places it goes after and before, with no name in it, so every
  client of one instance asks the same one. The first ask holds about
  4 KB for four features and about 18 KB for twelve, and the answer
  kept beside it is a place for each feature. After it, a client made
  for each request with `vxstn_create` holds nothing: 0 bytes a call
  over 2,000 calls, where asking each time held about 9 KB a call.
- The option ladder runs once for each station built, and what it
  allocates is held: about 23 KB for three instances, and about 580 KB
  for 26 instances over 20 apis, as plugin reads every key of the
  document for each ref it resolves. A program opens one station, so
  that is a start-up cost. One that builds stations without end grows by
  it each time.

What would lift the rest is a way for plugin's C host to release what
one call took (`docs/plan/upstream.md`, `plugin-16`).

Each dependency is compiled on ITS OWN include path and with its own
flags - struct ships `src/regex.h` and omni's `util.c` wants POSIX's
`<regex.h>`, so one shared command line breaks the other's build.

No other dependency is added, here or anywhere else in this port.

## Layout

| File | Contents |
|---|---|
| `src/voxgig_station.h` | the public API and the scope statement |
| `src/voxgig_station_int.h` | internal helpers shared by the seven sources (string builder, map reads, sorted keys), the secret store's interface, the block shape plugin's ladder is told, and the count of asks a test reads off the feature order - not public API |
| `src/voxgig_station.c` | the core: value model + JSON, canonical serializer, identity (envtoken/secretname), descriptor normalizer, profile resolution on plugin's option ladder, event ring/taps, the secret broker, the instance registry, and the declarative front door |
| `src/voxgig_station_secrets.c` | design §5: the store the broker asks - sekreto's chain, or its `env` stores alone when built with `VXSTN_ENV_ONLY` |
| `src/voxgig_station_shape.c` | design §4: `vxstn_normalize_config` (the defaults materializer) and `vxstn_validate_config` (the shape run through voxgig/struct, plus the §4.4 and §5.2 scans) |
| `src/voxgig_station_feature.c` | design §8: the three-level feature merge, the constraint-and-band order on plugin's sort, which it asks each question once, the station pin, and the descriptor-derived option checker |
| `src/voxgig_station_factory.c` | design §6.1/§6.2: the instance ref grammar, which is plugin's, and the process-global factory table |
| `src/voxgig_station_construct.c` | design §3.6: what an SDK is constructed with - the credential options taken out, the placeholder where the instance is known - and what registration hoists, drops and finds |
| `src/voxgig_station_allow.c` | design §16: the allowlist station enforces itself |
| `src/config_shape.h` | GENERATED - a verbatim mirror of `spec/config-shape.json` (`make sync-shape`) |
| `tools/sync-shape.py` | regenerates that mirror |
| `vendor/sekreto/` | VENDORED - sekreto's C core and the mini vault plugin, at the commit their stamps name (`VENDORED.md` there) |
| `test/unit.c` | focused unit tests (ring, broker, ambient, register, wrap order, policy, and the whole Stage 5 surface) plus the shape drift guard |
| `test/conform.c` | the shared corpus (`spec/station.json`) through the omni C runner |
| `test/secrets.c` | the secret-store suite: a real mini vault written to a scratch directory and read with its passphrase in memory, plus the file-backed built-in kinds; links libcrypto |
| `test/checkcore.sh` | the link discipline, read off the built artifacts: no crypto in the core, and in the env-only build no sekreto and only the five files of plugin (`make check-core`) |
| `test/payload.sh` | the sdkgen-station payload in an SDK's layout: env-only without the SDK's sekreto, and through it with; on one plugin, the SDK's where it has one (`make payload-check`) |
| `test/leaks.supp`, `test/valgrind.supp` | the one leak the sanitizer and Valgrind runs of the secret-store suite accept: struct's validator, at open |

## The shape mirror

`spec/config-shape.json` is the artifact every port reads. This library
is vendored into a compiled SDK that cannot see `spec/` at run time, and
validation runs at `open()` rather than only under test - so
`src/config_shape.h` embeds the spec file VERBATIM. Re-run
`make sync-shape` after editing the spec; `test/unit.c` compares the
embedded bytes against the file and fails on drift.

Every `vxstn_config_shape()` call returns a fresh deep copy, so no
validate that rewrites the spec it walks can change the shape the next
one reads.

## Conformance, and the completeness guard

`test/conform.c` runs nineteen of the corpus's twenty-two sections. The
tests are registered by iterating a `DRIVERS` table rather than written
out by hand, so a section named there cannot silently fail to run; a
`sections-covered` test reads `spec/station.json` as raw JSON - not
through the omni runner, which resolves a named section and would hide
one it never resolved - and asserts that the sections the corpus carries
are EXACTLY `DRIVERS` plus `PENDING`. A section added to the corpus and
not picked up here fails loudly instead of never running, and a stale
driver or pin fails rather than rotting.

`PENDING` holds the wire's three sections, `degrade`, `envelope` and
`redact`, with their reason: they pin what a library decides when it
attaches to the proxy, and tier C has no wire client in v1 (design
§8).

## Divergences

- **No loader (design §6.3, §5.4).** C has no runtime module loading and
  no module-init hook a linker is required to run, so of design §6.2's
  three ways to fill the factory table this port offers exactly ONE:
  `vxstn_provide(api, construct, ud, config, &err)`, called by the
  application (or by a generated SDK's own registrar function) before
  the first `vxstn_sdk()`. Self-registration is NOT available and
  `api.<slug>.package` is NOT honoured - it stays in the grammar,
  because the corpus validates configs carrying it and one config file
  serves a polyglot fleet, but `open()` emits one warning event per
  declared api saying so, and `station_no_factory` names only the
  remedies this port actually offers. `vxstn_check_package` is
  implemented as the pure validator (same `station_sdk_load` message as
  every loader port), so a shared config can be checked here; nothing in
  this port ever imports anything. `station_sdk_load` stays in the
  error catalog - the `errors` section pins all 30 codes for every port
  - but is never raised.
- **No `extend` seam.** The dynamic ports carry the station adapter on
  `extend` so that an SDK generated before the station feature is still
  bound; C has no runtime composition to carry it with, so both the
  imperative and the declarative paths require a regenerated SDK that
  vendors `feature/station.c`. `vxstn_sdk` sets the activation entry
  that feature reads; design §3.1's retrofit case belongs to the ports
  with a loader.
- **Plugin kinds are handed in, never all linked.** The dynamic ports give
  sekreto its whole plugin set; in C that set would link every plugin's
  TLS and crypto into every binary, so a chain may name a plugin kind
  only when the application links it and passes its definition in
  `vxstn_open_opts.plugins` - sekreto's own C rule. This port vendors the
  mini vault, and another kind is the same shape.
- **`vxstn_warm` resolves serially** over the DEDUPLICATED secret names.
  C has no async idiom; the deduplication is the half that matters here,
  since the broker's resolution cache is keyed by secret name and
  several instances sharing one api-level `secret` must cost one read.
- **`vxstn_options` takes the instance name as a leading, optional
  argument** rather than through an overload, and the station handle
  rides the options map as a string token: a C value tree holds JSON,
  not pointers. The generated feature binds to the station the token
  names while that station lives, else to the ambient instance
  (`vxstn_current`). What construction took waits in a process-wide
  table, as the factory table does, until the first registration that
  reads the token, so one options map constructs one client; the table
  forgets a station's records when the station is freed.
- **ASCII case and space.** The allowlist uppercases and trims its
  entries, and the cookie fill trims a cookie's name, in ASCII alone:
  C has no Unicode case map, and an operation, method or cookie name
  outside ASCII is matched byte for byte.
- **The `$CHILD` map-mode message.** struct's C build names the spec key
  in a `$CHILD` type error ("profiles.\`$CHILD\` to be object") where the
  canonical port names the field. The corpus pins the canonical
  spelling, so `vxstn_validate_config` states it itself, beside the
  §4.4 workarounds and for the same reason: the pinned message is
  produced whatever struct build is vendored. Pinned by
  `config#profiles-must-be-a-map` and `config#feature-must-be-a-map`,
  so it is removed deliberately rather than forgotten.
- **`\u0000` in a `station.json` is refused.** `JSON.parse` takes it,
  but a string here ends at its first zero byte, so a key or a value
  holding one would be cut short there. `vxstn_open` answers
  `station_config_invalid` instead, as for any text that is not JSON.
- The corpus sections a tier-C library cannot honestly run (`envelope`,
  attached `degrade` - wire-dependent, tiers A/B only per design §13)
  are out of scope here, not faked; `spec/station.json` currently
  carries the pure-contract sections, and all of them run.

## Notes

- Memory: plain `malloc`; owned-return discipline documented per
  function in the header. Inside a generated C SDK (a never-free host)
  leaking short-lived station values matches the host's discipline.
- Threading: none - the generated C SDKs are single-threaded and the
  library matches that scope (see the header). The factory table is
  process-global by design, so a threaded host calls `vxstn_provide`
  before it starts its threads.
- Locale: no answer follows the one an application sets. struct finds a
  type by its marker in lower case, which it makes by the locale, so in
  Turkish it would refuse a valid `station.json`: `vxstn_open` holds its
  thread in the C locale while struct validates, and gives the thread
  its own back.
- **Copies**: the sdkgen-station package vendors the library's sources
  byte-identical at `.sdk/tm/c/feature/station/`, apart from the
  `VXSTN_ENV_ONLY` switch its copy of `voxgig_station_int.h` carries,
  beside the `kinds.mk` that sets it; its SDK Makefile compiles
  `feature/*/*.c` by wildcard, so every source rides along, and
  `VENDORED.md` there lists them. Edit here
  first, then `make vendor-refresh` from the repo root; `make
  vendor-check` fails on drift and runs in CI.
