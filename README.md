# station

`voxgig/station` — one control surface for outbound integrations.

Station sits between an application and all of its generated
[sdkgen](https://github.com/voxgig/sdkgen) SDKs. Each SDK registers with
a local station as a plugin, making station the single place where
outbound integrations are configured, credentialed, observed, policed,
and debugged — for the developer and for an AI agent working on or
through the application.

Secrets are brokered through
[voxgig/sekreto](https://github.com/voxgig/sekreto); application code
names a secret, never a value.

## Status

The solo-mode library is written in sixteen languages and is green in
CI in all of them, beside the `@voxgig/sdkgen-station` feature package
that turns generated SDKs into station plugins. Three ports have a
release route: `@voxgig/station` and `@voxgig/station-js` on npm, and
the Go module by tag. The others are consumed from this repository.

The proxy (D2) is written, in [`proxy/`](./proxy/), with
`voxgig-station testkit`, the same daemon in deterministic mode, for
the libraries' tests. Since 0.6.0, TypeScript, JavaScript, Go, Python,
Ruby, Java, Perl, Swift, Dart, C#, Elixir, Rust and Lua attach to it.
It has no release of its own yet, which 0.7.0 is planned to carry, so
build it from `proxy/`. CI does not build it either, so the suites that
need the daemon skip there. Every other port runs in-process.

**The plan, the per-item register and the current status are in
[`docs/plan/`](./docs/plan/README.md).** The table below is for
orientation; that directory is the authority.

| port | dir | secrets | tested in CI | declarative config |
|---|---|---|---|---|
| TypeScript (canonical) | `typescript/` | sekreto | unit, corpus (22 sections), plugin conformance | full declarative front door |
| JavaScript | `javascript/` | sekreto-js | unit, corpus (22 sections) | full declarative front door |
| Go | `go/` | sekreto go | unit, corpus (22 sections) | full declarative front door |
| Python | `python/` | sekreto py | unit, corpus (22 sections) | full declarative front door |
| Ruby | `ruby/` | sekreto rb | unit, corpus (22 sections) | full declarative front door |
| PHP | `php/` | sekreto php | unit, corpus (19 of 22 sections) | full declarative front door |
| Perl | `perl/` | sekreto perl (vendored into SDKs) | unit, corpus (22 sections) | full declarative front door |
| Java | `java/` | sekreto java | unit, corpus (22 sections) | full declarative front door |
| Kotlin | (rides the java library, JVM interop) | — | generation-validated | rides java |
| C# | `csharp/` | sekreto csharp | unit, corpus (22 sections) | full declarative front door |
| Swift | `swift/` | sekreto swift, vendored, or the proxy's when attached | unit, corpus (22 sections) | full declarative front door |
| Dart | `dart/` | sekreto dart, vendored with the plugin library it imports, or the proxy's when attached | unit, corpus (22 sections) | full declarative front door |
| Elixir | `elixir/` | the sekreto a generated SDK carries with its `secrets` feature; env-only without it, or the proxy's when attached | unit, corpus (22 sections) | full declarative front door |
| Lua | `lua/` | the sekreto a generated SDK carries with its `secrets` feature; env-only without it, or the proxy's when attached (vendored into SDKs) | unit, corpus (22 sections) | full declarative front door |
| Rust | `rust/` | sekreto rust | unit, corpus (22 sections) | full declarative front door |
| C (tier C) | `c/` | sekreto c, vendored (the SDK payload takes the SDK's own sekreto where its `secrets` feature is on, and is env-only without) | unit, corpus (19 of 22 sections), secret store | full declarative front door; config arrives in code (`vxstn_open` takes the JSON), so a consumer that reads `station.json` itself is fine |
| C++ (tier C) | `cpp/` | the sekreto a generated SDK compiles with its `secrets` feature; env-only without it (vendored) | unit, corpus (19 of 22 sections) | full declarative front door |

The declarative-config column is the status the design's §12 promises
this table. All sixteen ports carry the full front door
(`station.sdk()`/`create()`/`check()`, struct-validated config,
feature management) and run the nineteen sections of the conformance
corpus that need no wire client. TypeScript, JavaScript, Go, Python,
Ruby, Java, Perl, Swift, Dart, C#, Elixir, Rust and Lua, which attach
to the proxy, also run the wire's three; the other three pin them as
pending until each has a wire client (see `spec/README.md`).

CI runs every port's unit and corpus suites. The end-to-end suites run
against real generated SDKs: `make fixtures` generates them into
`test/sdk/`, and `make fixtures-test` runs those suites against them,
failing rather than skipping when one is missing. `make e2e-test` runs
TypeScript end to end through the proxy daemon, the quickstarts and the
agent transcript among them, against the same SDKs. CI's ports job
generates neither, so there both skip. Those SDKs come from sdkgen
4.60, whose SDKs do not yet read their options once, at construction.
`make fixtures-4.80` and `make fixtures-5.0` generate the TypeScript
ones with sdkgen 4.80.1 and 5.0.0, under `test/sdk/sdkgen-<generation>/`,
and `make fixtures-test-4.80` and `make fixtures-test-5.0` run the
TypeScript suites against them. `make fixtures-5.0
SDKGEN_HOME=<sdkgen>/ts` links an sdkgen checkout in place of the
published 5.0.0.

Deferred per the design's §9.1/§17: scala, clojure, haskell, ocaml,
zig, lean adapters (monolithic feature modules or static reference
points). TypeScript, JavaScript, Go, Python, Ruby, Java, Perl,
Swift, Dart, C#, Elixir, Rust and Lua attach to the proxy. Not built
yet: attaching any other port, and the proxy features
`proxy/README.md` lists as deferred.

- [`docs/plan/`](./docs/plan/README.md) — the plan and its registers:
  the workstreams in order, one row per item with its evidence, what
  each dependency owes, and the current status of every port.
- [`docs/design/station.md`](./docs/design/station.md) — the full design:
  the plugin contract, the descriptor, secret placement, observability
  and debugging, the MCP agent surface, the wire protocol and companion
  proxy, the sdkgen integration, and delivery phasing.
- [`docs/design/station-declarative-config.md`](./docs/design/station-declarative-config.md)
  — declarative config and dynamic SDK instances: `station.json`
  declares named SDK instances, `station.sdk(name)` returns one, the
  registry is keyed by instance rather than by API, and the config is
  validated with [voxgig/struct](https://github.com/voxgig/struct) so
  that the grammar cannot express a credential, plus universal
  management of SDK features. Implemented in the TypeScript port
  (Stages 1–3b of its §12), no longer a pure proposal; its §16
  amendments are folded into the full design.
- [`docs/design/station-and-plugin.md`](./docs/design/station-and-plugin.md)
  — the settled agreement with
  [voxgig/plugin](https://github.com/voxgig/plugin), which names
  station as its first host: what the two designs share, where they
  disagreed, and which side moved. The core of it: adopt the model
  now (`name$tag` refs, the precedence ladder, constraint-and-band
  ordering), take the library as a dependency only when it has ports,
  which every port but javascript has since done (W8). Pinned to a
  specific plugin revision and re-pinned as its design advances.
- [`docs/design/station-and-plugin-plan.md`](./docs/design/station-and-plugin-plan.md)
  — the cross-repo sequencing that neither per-repo plan can state
  from inside its own repo: the two tracks, the four meeting points,
  and the four obligations (C1–C4) the build-natively decision hung
  on, with their current state.
- [`sdkgen-station/`](./sdkgen-station/) — the sdkgen feature package
  (design §9 item 5): the feature model, per-target adapter overlays,
  and the deps that flow each target's station library into generated
  manifests. `voxgig-sdkgen package add @voxgig/sdkgen-station`.
- [`typescript/`](./typescript/) — the canonical library port:
  `Station.open`/`connect`/`adopt`, the descriptor normalizer and
  canonical serializer, profile resolution over `station.json`, the
  sekreto-backed secret broker with placeholder injection at the
  transport seam, the event ring and `tap`, and the solo half of the
  hosts policy. Integration suites run against real sdkgen-generated
  SDKs (solardemo plus the two test APIs below).
- [`proxy/`](./proxy/) — the companion proxy daemon, `voxgig-station`
  (design D2, §8): the wire surface, proxy-side policy, capture, tap
  and the MCP tools. TypeScript, JavaScript, Go, Python, Ruby, Java, Perl,
  Swift, Dart, C#, Elixir, Rust and Lua attach to it, and CI does not
  build it yet; [`docs/plan/status.md`](./docs/plan/status.md) has its
  state.
- [`spec/`](./spec/README.md) — the omni conformance corpus (the
  pure-contract sections; the SDK-machinery sections live in the
  integration suites for now).
- [`test/api/`](./test/api/) — synthetic test APIs (OpenAPI spec +
  dependency-free server each): `taskpad`, a plain CRUD API with a raw
  apiKey scheme, and `gnarly-pets`, a deliberately awkward one — Bearer
  auth, error envelopes that echo the presented credential, a redirect
  to an off-policy host, fat `Set-Cookie` headers, pagination.

## Watching an SDK's traffic

`tools/traffic.js` runs a generated SDK against a generated local mock in
one process. station-mcp serves the SDK's operations as MCP tools, and
station-view shows each call on a local page as it happens. The SDK is
solardemo, generated with sdkgen's `telemetry`, `debug`, `audit` and
`metrics` features. The mock serves records from a seed, so the same seed
gives the same data.

It needs the typescript port built, and checkouts of
[voxgig/station-view](https://github.com/voxgig/station-view),
[voxgig/station-mcp](https://github.com/voxgig/station-mcp) and
[voxgig/sdkgen-validpack](https://github.com/voxgig/sdkgen-validpack)
beside this one. Generate the SDK and its mock once:

```sh
make traffic
```

Then register the command with an MCP client, Claude Code for example:

```sh
claude mcp add station-traffic -- node /path/to/station/tools/traffic.js
```

The page is at <http://127.0.0.1:8960/>; `--view-port` moves it.
The tools are `solardemo_demo_list`, `_load`, `_create`, `_update` and
`_remove`, and `--read-only` leaves out the three that write.
`make traffic-test` drives the same command over MCP and reads the calls
back from the view.

Run the spike: `make test` (needs sibling `sekreto`, `struct`, `plugin`
and `omni` checkouts; the integration suites also need generated SDKs,
which `make fixtures` writes, and skip cleanly without them).
