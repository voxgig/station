# station — Python

The Python port of [station](../README.md): one control surface for
outbound integrations. A port of `typescript/src/`, which is canonical.
It attaches to the local proxy as the canonical library does
([`station-attach.md`](../docs/design/station-attach.md)): with the
daemon running, a live operation goes through it, and without one
`auto` stays solo with one warning event and `require` fails
operations closed with `station_no_proxy`.

```sh
make test                     # conformance corpus + unit suite
make install-check            # install from the committed tree, use it with no checkout
```

## Install

Not on PyPI yet. pip installs the port from this repository, at a
commit:

```sh
pip install "voxgig-station @ git+https://github.com/voxgig/station.git@<commit>#subdirectory=python"
```

Its three dependencies come the same way, from git:
[voxgig/sekreto](https://github.com/voxgig/sekreto) at the commit
station's CI checks out, [voxgig/struct](https://github.com/voxgig/struct)
at the checkpoint the generated SDKs vendor, and
[voxgig/plugin](https://github.com/voxgig/plugin), whose ref grammar,
feature order and option ladder station uses, as that sekreto names
it. PyPI's `voxgig-struct` predates the `$NOF` the config shape is
written in, so it cannot stand in. sekreto names plugin's default
branch with no commit, and pip refuses two different URLs for one
package, so station cannot pin plugin either: an install takes
plugin's default branch as it stands that day. Python 3.10 or later,
which struct asks for.

```py
from voxgig_station import Station
from taskpad_sdk import TaskpadSDK

station = Station.open()          # profile/env all defaulted
pad = station.connect(TaskpadSDK) # was: TaskpadSDK({"apikey": ...})

todos = list(pad.Todo().list())
```

…or declaratively, from `station.json` — one call per instance, no
constructor arguments anywhere:

```py
station = Station.open()
Station.provide('taskpad', {'construct': TaskpadSDK, 'config': CONFIG})

pad = station.sdk('taskpad')        # constructed on first ask, cached
eu = station.sdk('taskpad$eu')      # a second instance of one api
report = station.check()            # every active instance, in CI
```

Synchronous throughout — the generated py SDKs are synchronous and
their transport seam returns `(response, err)` tuples, so the
middleware does too. The link to the proxy speaks through the standard
library's `http.client`, and keeps its heartbeats, event batches and
reprobes on threads of its own, so attaching adds no dependency.

Secrets resolve through [voxgig/sekreto](https://github.com/voxgig/sekreto)'s
Python port (`voxgig-sekreto`). The SDK's options never hold the value:
construction takes any credential out of them, and an instance named
before construction is built with the `[station:<instance>]`
placeholder in its place. The middleware places the placeholder where
the SDK put none, and swaps the real value in at send time, into a
copied fetchdef (copy-on-inject — `ctrl.explain`/`ctx.spec` never see
the value).

The config grammar validates through the Python port of
[voxgig/struct](https://github.com/voxgig/struct). An installed station
has it as a dependency; run from a checkout, `voxgig_station/structhome.py`
finds a sibling struct checkout instead (set `STRUCT_HOME` if yours is
elsewhere — the same convention as omni below). Unlike omni this is a
**runtime** dependency: `validate_config` runs at `open()`, not just
under test. sekreto and struct are the two this port declares.

## Layout

| | |
|---|---|
| `voxgig_station/station.py` | `Station` — open/connect/adopt/options, `sdk`/`create`/`check`/`warm`, the registry, the transport middleware, ref canonicalization, each operation's route, directly or through the proxy, and the bytes an `http` event counts |
| `voxgig_station/attach.py` | the wire's pure decisions, which the corpus runs: discovery, the proof, the degrade causes, the envelope's headers and body, and the `app` a registration names (`docs/design/station-attach.md`) |
| `voxgig_station/proxylink.py` | the link to the proxy: the probe, a session per instance, heartbeats, grants, event batches and `/v1/forward` |
| `voxgig_station/ref.py` | the ref grammar, and the wording of its two rules |
| `voxgig_station/adapter.py` | `feature_binding` (both entry paths) + the carried adapter for `connect`/`adopt` |
| `voxgig_station/construct.py` | what construction hands an SDK's constructor: the credentials taken out, the placeholder put in, and where the transport places it (§3.6) |
| `voxgig_station/allow.py` | the allowlist station enforces at `PrePoint` and in its transport (§16) |
| `voxgig_station/shape.py` | `normalize_config`/`validate_config`: the §4 grammar, the §4.4 workarounds, the §5.2 credential scans, and each `api` and `sdk` key held to what its map is keyed by |
| `voxgig_station/feature.py` | the §8 three-level merge, the order resolver, the descriptor-derived checker |
| `voxgig_station/factory.py` | the process-global factory table (`provide`, §6.2) |
| `voxgig_station/loader.py` | `load_sync`: `importlib` by module name, behind `check_package` (§6.3) |
| `voxgig_station/descriptor.py` | descriptor normalizer, canonical serializer, `envtoken`/`secretname_default` |
| `voxgig_station/secrets.py` | the sekreto-backed broker: miss vs error, exact-value scrub (no length floor), and the placeholder's fill |
| `voxgig_station/profile.py` | `station.json` lookup, config scope, profile selection + merge (providers replace wholesale) |
| `voxgig_station/structhome.py` | finds voxgig/struct: the installed package, else a sibling checkout |
| `voxgig_station/config-shape.json` | `spec/config-shape.json`, carried as package data; `make sync-shape` writes it |
| `voxgig_station/events.py` | the bounded ring + tap |
| `voxgig_station/error.py` | the pinned error-code catalog |
| `tests/test_conform.py` | the corpus (`spec/station.json`), all twenty-two sections, through the Python voxgig/omni runner |
| `tests/test_construct.py` | construction against an SDK that reads its options once, as sdkgen 4.67.0 and later build it |
| `tests/test_attach.py` | attaching, against a fake proxy that speaks the wire (`tests/attachkit.py`) |
| `tests/test_attach_daemon.py` | attaching, against the real daemon from `proxy/`, the testkit among its modes; it skips, naming why, when the daemon is not built |
| `tests/test_bytes.py` | the bytes an `http` event counts |
| `tests/isolate.py` | a home of each suite's own, so no proxy, token file or user-level `station.json` on the machine takes part |
| `tests/test_station.py` | focused unit tests against a miniature of the py SDK's seams |
| `tests/test_quickstart.py` | the quickstarts against a generated py SDK and the taskpad test server |
| `tests/test_retrofit.py` | `connect()` and `adopt()` on a py SDK generated without the station feature |

## py-specific notes

- The options-borne station handle is a **zero-arg callable** returning
  the instance: the generated SDK's option pipeline (`vs.clone`)
  carries function references but flattens arbitrary objects.
  `feature_binding` accepts the instance, the callable, or falls back
  to `Station.current()`.
- The wrap-position guard counts by feature **name**: the generated
  `_make_feature` falls back to an inert BaseFeature for unknown names,
  so the features list may hold strays and indexes alone prove nothing.
- Mock detection reads the public `client.mode` (`'live'` vs `'test'`),
  not the ts `_mode`.
- **`options()` takes an optional leading instance name** —
  `options(extra)` and `options(name, extra)` — so every existing call
  is unchanged.
- **One module system, so one loader.** py imports by name at runtime,
  so `api.<slug>.package` closes the §6.3 loop and `sdk()` stays
  synchronous. A generated package keeps its config in a `config`
  submodule, behind `shared_config()`, and imports it only when a client
  is built, so the loader imports that submodule itself.
  The ts/js CommonJS-vs-ESM split has no counterpart here:
  there is no `load_async`, and `Station.load()` is a **synchronous
  preload** that nothing needs before `sdk()` — it exists so an import
  error is one failure at startup rather than one at first use.
- **`warm()` is serial over the deduplicated secret names**, where
  ts/js resolve them concurrently: this port is synchronous throughout
  and so is sekreto's py port, so there is no await to overlap. The
  deduplication is what the method exists for either way — the broker's
  resolution cache is keyed by secret name (§5.3), so several instances
  sharing one api-level `secret` cost one round-trip rather than one
  each.
- The package carries `spec/config-shape.json` **as data**, byte for
  byte, and reads it with `importlib.resources`, so an installed station
  needs no checkout beside it. `make sync-shape` writes the copy, and a
  test fails when it drifts. Every `config_shape()` call returns a fresh
  deep copy, because struct's validator consumes the spec it walks.
- **An `http` event's bytes.** A py SDK's fetcher reads a body whole
  into text, except the success body of a `raw` response, which it
  hands on unread. So `http.bytes` is a declared `Content-Length`, else
  a text body's length in UTF-8 bytes, else a stream counted as the SDK
  reads it (design §6). Through the proxy, a `raw` answer reaches the
  SDK as such a stream. The `test` feature's mock answers with a body
  no response carries, and counts none.
- **No inferred content type.** A py SDK sends through `http.client`,
  which infers no `Content-Type` from a body, so the envelope carries
  the request's own headers and adds none, where the fetch ports add
  the type fetch would.
- **A cancellation interrupts nothing.** The SDK's `signal`, a
  `threading.Event` or anything with `is_set()`, stops none of its own
  requests in flight: its transport runs to its end, and the pipeline
  reads the signal after it. A forward does the same, and one the
  signal outlived reads as aborted rather than as a lost proxy, so the
  link stays attached.
- **A connection per call.** Each call to the proxy opens a connection
  and closes it once its answer is read, a relayed `raw` answer once
  the SDK reads it to its end or closes it. A proxy that stops refuses
  the next call, which goes directly under `auto` and R1.

## Testing

`tests/test_conform.py` runs [`spec/station.json`](../spec/station.json)
— the same file every port runs — through the Python
[voxgig/omni](https://github.com/voxgig/omni) runner. omni and sekreto
are located as sibling checkouts; set `OMNI_HOME` / `SEKRETO_HOME` if
yours live elsewhere.

The suite carries a **completeness guard**: `test_sections_covered`
asserts that the sections it runs (the `DRIVERS` table, from which the
per-section tests are registered) plus its explicit `PENDING` list
exactly cover the sections in the spec file, read as raw JSON. A corpus
section silently not running is a failure, not a gap. All twenty-two
sections run, the wire's three, `degrade`, `envelope` and `redact`,
among them, since this port attaches to the proxy, so `PENDING` is
empty.

Every suite imports `tests/isolate.py` first, which gives the process a
`HOME` of its own and clears `VOXGIG_STATION_URL`. A Station opened with
the default `proxy: "auto"` reads the token file under `HOME`, so
without it a suite would attach to a daemon the developer runs.

`tests/test_attach.py` holds attaching against a fake proxy that speaks
protocol 1 and records what it receives. `tests/test_attach_daemon.py`
runs the daemon `make -C ../proxy build` builds, or the binary
`STATION_PROXY_BIN` names, with `HOME` in a folder of its own, so the
token it reads is the one that daemon wrote. It skips, naming why,
without the binary.

`tests/test_quickstart.py` and `tests/test_retrofit.py` run against
the SDKs `make fixtures` generates, found through `STATION_TEST_SDKS`,
and each case that builds an SDK by name runs in a process of its own.
They skip without an SDK; `make fixtures-test` sets
`STATION_REQUIRE_SDKS`, so there a missing SDK fails.

`make install-check` installs `python/` as the commit `HEAD` names it
(or `REV`) into a fresh venv, with its dependencies from the pins above,
and uses it from a directory with no checkout in reach: the config
shape loads, a misspelled key is refused, and an environment secret
resolves. It fails if any of station, struct, sekreto or plugin loads
from anywhere but the venv. It needs the network, and so is not part
of `make test`.
