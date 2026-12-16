# The upstream register

What station needs from repositories it does not own, and what it pins
of them. One row per ask. The items these rows gate are in
[`progress.md`](progress.md).

**A row is `DONE` when the change has merged upstream**, and the row
names where. A fix in sdkgen reaches a generated SDK only when that SDK
is regenerated, so "done upstream" and "in an SDK" are tracked apart
(see "The generated SDKs").

Everything below was observed on **2026-11-10**. Issue states were read
through GitHub's search API, package lists from each registry, and
sdkgen at its `main`, `66de706` (4.41.0).

Checked again on **2026-11-11**: every issue and pull request a row
below gives as open is still open, and the heads of struct and sdkgen
had moved, as the pins table says. sdkgen's source was not read again.

On **2026-11-12** the eleven asks that had no issue were filed, on the
owner's instruction. Before that, the three sdkgen rows were read again
at sdkgen `9aebaf9` (4.44.0), the two sekreto rows at sekreto
`ee83713`, and the plugin row at plugin `8605cdc`. All six still held.

On **2026-12-14** plugin's rows were read again, at plugin `2202a61`,
the merge of its 0.3.0 release on 2026-12-12: `plugin-8` is done, and
npm and the Go module proxy serve 0.3.0.

States: `DONE`, `OPEN` (an issue or pull request exists upstream),
`NOT FILED` (station needs it and nothing upstream tracks it),
`WATCH` (nothing is owed, but a change there will reach
station), `DECISION NEEDED`.


## What station pins

| dependency | role | where it is pinned | pinned at | upstream now |
|---|---|---|---|---|
| **voxgig/sekreto** | library | `build.yml` checkout | `32b83ac` (voxgig/sekreto#34, 2026-09-16) | `main` is `42ade41` on 2026-12-16 |
| | | `go/go.mod` | a pseudo-version of `32b83ac` | no `go/v*` tag exists |
| | | `proxy/go.mod`, since W5.1 | a pseudo-version of `32b83ac` | — |
| | | `typescript/package.json` | `^0.3.0`, locked 0.3.0 | npm 0.3.0 |
| | | `javascript/package.json` | `@voxgig/sekreto-js` `^0.2.0`, locked 0.2.0 | npm 0.2.0 |
| | | `python/pyproject.toml`, since W3.3 | a git pin of `32b83ac` | not on PyPI |
| | | `ruby/voxgig_station.gemspec`, since W3.4 | no version: an application's Gemfile takes a checkout by path (`sekreto-8`) | not on RubyGems |
| | | `php/composer.json`, since W3.5 | no version: an application's `composer.json` declares sekreto as an archive of `32b83ac`, at 0.0.0, since its PHP port states none (`sekreto-9`) | not on Packagist |
| | | `c/vendor/sekreto`, since W1.6 | `SEKRETO_C_COMMIT`, `32b83ac` | — |
| | | `java/pom.xml`, since W3.6 | `com.voxgig:sekreto-java` 0.0.0, which `java/deps/sekreto/pom.xml` builds from an archive of `32b83ac` that `java/README.md` names, since its Java port has no build file and states no version (`sekreto-10`) | not on Maven Central |
| | | `rust/Cargo.toml` and `rust/corpus/Cargo.toml`, since W3.7 | a git pin of `32b83ac`, for `voxgig_sekreto` and `voxgig_sekreto_plugins` | not on crates.io |
| | | `csharp/src/Station.csproj`, since W3.8 | no version: a private project reference to the archive of `32b83ac` that `csharp/README.md` names, whose two assemblies the package `make pack` builds carries, since its C# port declares no package id or version (`sekreto-12`) | not on NuGet |
| | | `dart/lib/src/vendor/sekreto`, since W7.4 | `SEKRETO_DART_COMMIT`, `32b83ac`: a copy of its Dart port read out of git, as pub cannot fetch it (`sekreto-13`) | not on pub.dev |
| **voxgig/struct** | library | `build.yml` checkout | **unpinned**, until Stage 5 is complete, and not pinned for the drift of 2026-11-16 (D-2026-11-17-1) | `main` is `358af9d` on 2026-11-25, which the checkpoint `sdk-20261125-1959-0` names: the validate changes of [struct#192] (a list spec is closed) and [struct#193] (`$REST`), on top of `publish.yml`'s go target (D-2026-11-20-1), the c and cpp fixes of [struct#184] (`struct-9`, `struct-10`), a change to its PHP CI job and the release bump `03b9f2f` (`struct-7`). On 2026-11-16 it dropped `$ONE` (`struct-3`). |
| | | `typescript/package.json` | `^0.4.0`, locked 0.4.0, since 2026-11-20 (W4.10) | npm 0.4.0 |
| | | `javascript/package.json` | `@voxgig/struct-js` `^0.2.0`, locked 0.2.0, since 2026-11-20 (W4.10) | npm 0.2.0 |
| | | `go/go.mod` | `v0.2.0`, since 2026-11-21 (W4.10) | `go/v0.2.0` |
| | | `rust/Cargo.toml` | `"0.2.0"` from crates.io since W3.7, the first release with `$NOF`, locked 0.2.0, whose `src/` is struct's at `358af9d`, the checkpoint. The corpus package, whose lockfile git ignores, and an application resolve the newest 0.2 | crates.io 0.2.1, read on 2026-12-05 |
| | | `python/pyproject.toml`, since W3.3 | a git pin of `358af9d`, the checkpoint `sdk-20261125-1959-0` | PyPI 0.1.0, which predates `$NOF` (`struct-13`) |
| | | `ruby/voxgig_station.gemspec`, since W3.4 | no version: an application's Gemfile takes a git pin of `358af9d`, the checkpoint | RubyGems 0.1.1, which predates `$NOF` (`struct-14`) |
| | | `php/composer.json`, since W3.5 | no version: an application's `composer.json` declares struct as an archive of `358af9d`, the checkpoint, at 0.1.3, its `php/VERSION` | not on Packagist (`struct-4`) |
| | | `java/pom.xml`, since W3.6 | `com.voxgig:struct-java` 0.1.1, which struct's own pom builds from an archive of `358af9d`, the checkpoint, that `java/README.md` names | Maven Central 0.1.0, which predates `$NOF` (`struct-15`) |
| | | `swift/Package.swift`, since W4.2 | no version: a path dependency on `swift/vendor/struct`, a link `swift/Makefile` makes to a checkout (`STRUCT_HOME`, or a sibling), so the port runs the commit that checkout holds, `main` in CI | no Swift registry |
| | | `dart/pubspec.yaml`, since W4.2 | a git pin of `358af9d`, the checkpoint `sdk-20261125-1959-0`, for an application. The suite takes a checkout (`STRUCT_HOME`, or a sibling) by a `pubspec_overrides.yaml` that `make -C dart deps` writes, so CI's lane runs `main` | pub.dev 0.2.2, which lacks `$NOF` (`struct-16`) |
| | | `csharp/src/Station.csproj`, since W4.2 | no version: a private project reference to a checkout (`STRUCT_HOME`, or a sibling), so the suite runs the commit that checkout holds, `main` in CI. An application packs station with struct from the archive of `358af9d`, the checkpoint, that `csharp/README.md` names, and the package `make pack` builds carries struct's assembly | NuGet 0.1.0, which lacks `$NOF` (`struct-17`) |
| **voxgig/plugin** | library, in typescript and go; sekreto's dependency; the C4 corpus | `build.yml` checkout | **unpinned** until `plugin-ci-pin.patch` is applied, which pins `2202a61`, the commit of `typescript/v0.3.0` (W8.2, W8.7) | `main` is `f85d93d` on 2026-12-16, two commits past its 0.3.0 release, `2202a61`, which record C4 as discharged (`plugin-1`) |
| | | `typescript/package.json` | `^0.3.0`, locked 0.3.0, which carries `plugin-8`: extensions since W8.6, the ref grammar and feature order since W8.2, and the option ladder since W8.7 | npm 0.3.0 |
| | | `go/go.mod`, since W8.3 | `v0.2.0`: the ref grammar, the feature order and the option ladder. sekreto's requirement rises to it | `go/v0.3.0` |
| | | `proxy/go.mod`, indirect | a pseudo-version of `91f294b` (2026-09-01), through sekreto | `go/v0.3.0` |
| | | typescript and javascript lockfiles, transitive | 0.1.7, through sekreto. javascript takes 0.2.0 directly once its CI lane links it (W8.3) | npm 0.3.0 |
| | | `python/pyproject.toml`, transitive since W3.3 | unpinned: sekreto names plugin's default branch by URL (`sekreto-2`), `8605cdc` on 2026-12-04 | not on PyPI |
| | | `ruby/`, through sekreto since W3.4 | unpinned: an application's Gemfile takes a checkout by path (`plugin-9`) | not on RubyGems |
| | | `php/`, through sekreto since W3.5 | an application's `composer.json` declares plugin as an archive of `8605cdc`, the checkpoint, at 0.2.0, its `VERSION` (`plugin-10`) | not on Packagist |
| | | `java/`, through sekreto since W3.6 | `java/deps/sekreto/pom.xml` names `com.voxgig:plugin-java` 0.2.0, which `java/deps/plugin/pom.xml` builds from an archive of `8605cdc`, the checkpoint, that `java/README.md` names: its `java/` is the `java/v0.2.0` tag's (`plugin-11`) | not on Maven Central |
| | | `rust/`, through sekreto since W3.7 | a `[patch]` for sekreto's repository in `rust/Cargo.toml` and `rust/corpus/Cargo.toml`, which `rust/README.md` gives an application too, takes `8605cdc`, the checkpoint, from git, as sekreto's crates name plugin by a path its own `make deps` links (`sekreto-11`) | not on crates.io (`plugin-12`) |
| | | `csharp/`, through sekreto since W3.8 | sekreto's project takes a `PluginPath`, the archive of `8605cdc`, the checkpoint, that `csharp/README.md` names, and the package `make pack` builds carries plugin's assembly, since its C# port declares no package id or version (`plugin-13`) | not on NuGet |
| | | `dart/lib/src/vendor/plugin`, beside sekreto's copy since W7.4 | unpinned: a copy of its `dart/lib/` from the checkout `make vendor-check` reads, which CI takes at `main`, as the perl payload's copy is, since pub cannot fetch it (`plugin-14`) | not on pub.dev |
| **voxgig/omni** | tests only | `build.yml` checkout | `dcbab7a` (voxgig/omni#36, 2026-08-22) | `main` is `ef55ad0`; npm 0.2.0; `go/v0.2.0` |
| **voxgig/sdkgen** | generator, for sdkgen-station | `sdkgen-station/package.json` peer | `>=3.6` | npm 4.48.1 on 2026-11-26, vendoring struct at `sdk-20261125-1959-0`, with `$NOF` (`sdkgen-18`), and keeping an entity's data when a response carries none (`sdkgen-23`). 4.48.0, the same day, was the first release with both. `main` is `84fb893`, the 4.48.1 release |
| **ncruces/go-sqlite3** | library, for the daemon's optional capture file (D-2026-12-16-1, proposed) | `proxy/go.mod`, since W6.2 | `v0.23.3`, the newest at go 1.22, which carries SQLite 3.49.1; wazero `v1.9.0`, julianday `v1.0.0` and x/sys `v0.30.0` come with it. wazero 1.9 sets the daemon's floor at go 1.22: 1.8 faults in the write-ahead log under an exclusive lock | `v0.39.0`, at go 1.26, on wazero `v1.12.0`, on 2026-12-16 |
| **voxgig/create-sdkgen** | scaffolds the fixture SDKs | `tools/fixtures.sh`, `tools/traffic.sh` | `CREATE_SDKGEN` defaults to `0.35.0`, since 2026-12-04 (W3.16) | npm 0.35.0 on 2026-12-04, which takes sdkgen `~4.60.0`, whose go, py, rb, php and perl SDKs register themselves |

Three things in that table are worth knowing. The first two are rows
W4.4 and W4.5 of the plan register:

- **struct and plugin float in CI, and both by decision.** `build.yml`
  leaves plugin unpinned so that drift from plugin's corpus goes red,
  which is the C4 contract working, and leaves struct unpinned until
  Stage 5 is complete. Since W8.2 the typescript port runs on plugin, so
  `plugin-ci-pin.patch` pins it to the release that port installs; plugin
  floats only until that patch is applied. So a change in either reaches every station pull
  request. A lane that goes red on an unrelated change is upstream
  drift until shown otherwise.
- **The canonical port tests a different struct from most other
  ports.** The typescript lane links no struct checkout, so it runs
  npm's 0.4.0 from its lockfile. Since W3.7 the rust lane runs
  crates.io's: 0.2.0 from its lockfile for the library's own tests, and
  the newest 0.2 for the corpus, whose lockfile git ignores. The lanes
  that link the checkout run struct `main`.
- **Moving the sekreto pin is twelve edits**: `build.yml`, `go/go.mod`,
  `proxy/go.mod` (since W5.1), the npm ranges, `SEKRETO_C_COMMIT`
  (since W1.6) and `SEKRETO_DART_COMMIT` (since W7.4), with a `make
  vendor-refresh`, `python/pyproject.toml`
  (since W3.3), the archive URLs in `php/README.md` (since W3.5),
  `java/README.md` (since W3.6) and `csharp/README.md` (since W3.8),
  and the git pins in
  `rust/Cargo.toml` and `rust/corpus/Cargo.toml` (since W3.7), with a
  `cargo update` that moves `rust/Cargo.lock`.


## Registries

Where each package is published. "—" means the registry was queried
and has no such package. A blank means it was not checked. Station's
row, and the npm and Go columns, were read on 2026-12-04.

| | npm | Go tags | PyPI | RubyGems | crates.io | NuGet | Maven Central | Packagist | Hex | pub.dev |
|---|---|---|---|---|---|---|---|---|---|---|
| **station** | 0.5.0, and `-js` 0.5.0 | v0.5.0 | — | — | — | — | — | — | — | — |
| **sdkgen-station** | — | | | | | | | | | |
| **sekreto** | 0.3.1, and `-js` 0.2.1 | — | — | — | —, read on 2026-12-05 | —, read on 2026-12-05 | —, read on 2026-12-04 | —, read on 2026-12-04 | | |
| **struct** | 0.5.1, and `-js` 0.3.1 | v0.3.1 | 0.1.0, read on 2026-12-04 | 0.1.1, read on 2026-12-04 | 0.2.1, read on 2026-12-05 | 0.1.0, read on 2026-12-10 | `struct-java` 0.1.0, read on 2026-12-04 | — | yes | 0.2.2, read on 2026-12-10 |
| **plugin** | 0.2.0, and `-js` 0.2.0 | v0.2.0 | — | — | —, read on 2026-12-05 | —, read on 2026-12-05 | —, read on 2026-12-04 | —, read on 2026-12-04 | | |
| **omni** | 0.2.0 | v0.2.0 | | | | | | | | |

The consequence is what DEC-1 ruled on, and its answer is the staged
route (D-2026-11-11-1). Station cannot be published anywhere but npm
until sekreto is, and sekreto's own Python package takes plugin from
git because plugin is not on PyPI either. At `32b83ac`, sekreto's Ruby,
PHP and Java ports carry no gemspec, no `composer.json` and no Maven
build, and its Rust crates name plugin by a path to a link that only
its own `make deps` creates. What a generated SDK's dependency on station resolves to, target
by target, is in
[`station-dependencies.md`](../design/station-dependencies.md) (W3.2).


## voxgig/sdkgen

The design's asks are `station.md` §9 and
`station-declarative-config.md` §11. Most have shipped since those
sections were written.

| # | what station needs | upstream | state | gates, and notes |
|---|---|---|---|---|
| sdkgen-1 | Every feature model declares its `transport` role, and `configDefinition` carries it (§11 items 6 and 7) | in the tree | DONE | Nothing. Twenty bundled models carry it: one `base`, eight `wrap`, eleven `none`. |
| sdkgen-2 | A per-feature option schema (§11 item 8, planned for "later") | in the tree, as `optspec` (`ts/src/helpers/optspec.ts`) | DONE | Nothing. W1.1 was station catching up with it. |
| sdkgen-3 | `ReadmeStation`, the agent-guide paragraph, `docs/how-to/use-station.md`, and an error-code catalog (§9.4; §11 items 3 to 5) | in the tree | DONE | Nothing. The how-to leads with the declarative flow. |
| sdkgen-4 | `configDefinition(model, target.name)` in every `Config_*` component (§9.3) | in the tree | DONE | Nothing. All twenty do. |
| sdkgen-5 | A misspelled feature option is refused | [sdkgen#422] | DONE, released in 4.52.0 | Closed 2026-11-28 by sdkgen#546. A feature's option spec is closed unless its model says `strict: false`, which is why station's model had to declare the keys its connect adds (W3.14). See also `struct-2`. |
| sdkgen-6 | An `extend`-carried feature is added at its `featureorder` slot, not appended when its `__after__` anchor is absent | [sdkgen#489] | DONE, released in 4.52.0 | Closed 2026-11-28 by sdkgen#546. W2.1, for newly generated SDKs. The constructor gives an `extend`-supplied instance the slot the order gives its name in fifteen targets (read on 2026-11-30); clojure appends its `extend` features after the ordered ones, and c, cpp, ocaml and rust have no `extend` seam. |
| sdkgen-7 | A generated SDK registers itself with station at module load in every target that can express it (§6.2; §11 item 2) | [sdkgen#490] | DONE, released in 4.56.0 | Closed 2026-11-30. Filed 2026-11-12, when only `cmp/ts` and `cmp/js` had a `MainStation` fragment and `ReadmeStation` told ten targets that loading the package registers it. Since 4.56.0 go, py, rb, php and perl have one too, each registering only when the station library is installed, and the README says only what each target's station port does. W3.10, station's half, saw a generated SDK of each register on 2026-12-04, on sdkgen 4.60.0. php's fragment relies on Composer loading station first, which `sdkgen-25` stops relying on. |
| sdkgen-8 | `PreDone` runs for every operation that ends | [sdkgen#428] | DONE, released in 4.52.0 | Closed 2026-11-28 by sdkgen#546. W2.6. It decides which stage station's `op` event can ride. |
| sdkgen-9 | The SDK does not keep a hoisted credential in its own options | [sdkgen#491]; related: [sdkgen#274] | DONE, released in 4.51.0 | Closed 2026-11-27 by sdkgen#541. The SDK half of W2.2. [#37] found the key under `options().__derived__.clean.values`. The registry now lives on the client's root context, beside the options, and `options()` returns what the caller set. |
| sdkgen-10 | `Package_*` consumes `collectDeps` in clojure, ocaml and scala, and in haskell and lean in the language pack (§9.2) | —; sdkgen `docs/design/feature-tags.md` | NOT FILED | W7.3. Twelve targets call it now, elixir among them, which the design still lists as missing. ts and js carry feature deps inline; c, cpp and zig vendor. |
| sdkgen-11 | Feature tags: which features a target can take | sdkgen `docs/design/feature-tags.md`, a proposal dated 2026-08-17 | OPEN | W7.3, for the targets whose features live in one module. |
| sdkgen-12 | — | [sdkgen#430] | WATCH | It reported that a feature passed in `extend` fires its hooks whatever `active` says. Closed 2026-11-28 by sdkgen#546, released in 4.52.0: an `extend` feature is active by its option, else by its own flag. Station's `adopt()` passes the activation entry with its carried adapter, so the adapter's hooks should still fire. Not yet run: the fixture SDKs date from 4.48.1. |
| sdkgen-13 | Two generated Ruby SDKs load in one process | [sdkgen#404] | DONE, released in 4.53.0 | Station's premise in Ruby: many SDKs, one process. Since 4.53.0 each Ruby SDK declares its entities and typed models in its own module and names its struct copy for itself. likeness's Ruby port loads three SDKs generated on 4.54.0 with no redefinition (W9.7). The issue is still open. |
| sdkgen-14 | A TLS trust option in every transport | [sdkgen#408] | DONE, released in 4.53.0 | likeness's Obsidian source. Station passes `options.tls` through and owns none of it. The owner ruled on 2026-11-28 that likeness's Obsidian pin waits for it (D-2026-11-28-1): a `tls` option in `main.kit.optspec`, honoured by every target's transport, verification never switched off. Built as sdkgen `c6a89bd` on 2026-11-28 and first released in 4.53.0: `tls` takes `{ fingerprint, ca }`, a pinned SHA-256 or a PEM authority, and every target refuses `tls: false`. likeness's TypeScript port pins Obsidian through it since W9.7, and its Go, Python and Ruby ports still pin through `utility.fetcher`. The issue is still open. |
| sdkgen-15 | Does sdkgen adopt voxgig/plugin? (plugin's design §17.2) | plugin's register, item 6.2 | DECISION NEEDED | Nothing here. It is the "second consumer" this plan wanted DEC-3 to wait for. DEC-3 was ruled without it on 2026-11-11 (D-2026-11-11-4), so until sdkgen decides, station is plugin's only consumer. |
| sdkgen-16 | A public `client.extend()` late-attach seam (`station.md` §18) | — | NOT FILED | Nothing. It would upgrade `adopt()` beyond construction time; v1 does not need it. |
| sdkgen-17 | One id for a call across `telemetry`'s span, `debug`'s entry and `audit`'s record | [sdkgen#542] | DONE, released in 4.50.0 | W9.5. The span carried `traceId` and `spanId`, the audit record `correlationId`, the context's id, and the debug entry no id of its own (read, at 4.44.0, and again at 4.48.1). The owner ruled on 2026-11-27 that one sdkgen change puts the operation context's id on all three in every target, and a release carries it (D-2026-11-27-1, W10.7). **Merged as [sdkgen#542] (`823e292`) on 2026-11-27**, with CI green on every lane and no review finding: in all twenty targets the span and the debug entry take `correlationId` from the expression each target's audit already uses, and each generated feature suite proves one call's three records share it. Released in 4.50.0 on 2026-11-27. |
| sdkgen-18 | Vendor struct at a checkpoint that has `$NOF`, and generate specs with `$NOF` in place of `$ONE` | [sdkgen#523], with [create-sdkgen#72] | DONE, merged 2026-11-26 | W4.10. Without it every SDK sdkgen generates holds a struct that station 0.4.0's shape cannot use, in ruby, perl, php, c and cpp. **Merged as [sdkgen#523] (`d90b8bc`) on 2026-11-26, at the checkpoint `sdk-20261125-1959-0`, with create-sdkgen's corpus as [create-sdkgen#72] (`0bbd464`).** At the checkpoint the c and cpp patches are gone, as struct's `main` carries their fixes, and omni and plugin move to `ef55ad0` and `8605cdc`. Their vendored files change only in their stamps, apart from omni's runners. Before that: `7cbda27` re-vendors at a local tag, `sdk-local-nof`, which names struct `03b9f2f`, and must not merge as it is; `dd797f6` writes every spec as `$NOF`. As the owner ruled on 2026-11-17 (D-2026-11-17-2), the ten targets whose struct copies no route produced, rb, php, rust, c, cpp, swift, scala, clojure, elixir and ocaml, are routed and resynced at the same tag, each built and run on its own toolchain (target by target below), and `dee8b22` deletes the `$ONE` shim: a spec that still names `$ONE` is refused at generation. On `dee8b22`, `make all` passed: 3236 tests, none failed, 96 skipped where a toolchain or a header is missing (run). Re-checked apart from that run: `make vendor-check` clean at 80 routes; the vendoring, null, option-spec and swift-type guards, 220 tests; and cpp's secrets and entity lanes (run). Three struct defects are carried as marked patches until struct fixes them (`struct-9` to `struct-11`). create-sdkgen's struct corpus is struct's own at `03b9f2f`, on its `claude/bold-newton-4of9bo` at `b9fb8e9`, and a project re-pulls it, since the runners now run `validate.nof`. The checkpoint will also move omni to `ef55ad0` and plugin to `8605cdc`, past the commits `sdk-20261016-0845-0` names, and that part of the resync is not run yet. After it: a pull request in each of sdkgen and create-sdkgen, then sdkgen's release. **Released in sdkgen 4.48.0 on 2026-11-26, with the corpus in create-sdkgen 0.31.12.** |
| sdkgen-19 | The `debug` feature records the URL a call was sent to | — | NOT FILED | Found by W9.6, in the ts template at sdkgen 4.44.1; the other targets are not read. `PreRequest` runs before `makeFetchDef` sets `spec.url`, so the entry takes `spec.path`, the route (`api/planet/{id}`), and `PreResponse` keeps it: `entry.url = entry.url \|\| spec.url`. A call with path parameters is reported by its route, never by its address. station-view shows the route as written. |
| sdkgen-20 | Does a swift SDK refuse invalid options, as every other target's does? | — | WATCH | Found by W4.10 (`sdkgen-18`) on 2026-11-17. A swift SDK's `makeOptions` has never refused anything, because the struct copy it carried dropped validate's errors. struct's swift `validate` now throws, and the resync keeps the old behaviour on purpose: `validateKept` and `transformKept` discard the errors. Refusing needs a throwing initialiser or a trap, and that is the owner's call. The owner ruled on 2026-11-19 to leave it for now (D-2026-11-19-1): the sdkgen change makes no swift API change, and the gap stays recorded. |
| sdkgen-21 | Every target's struct-corpus runner runs every `validate` group | [sdkgen#523] | DONE, merged 2026-11-26 | Found by W4.10 (`sdkgen-18`) on 2026-11-17. struct's corpus now has six more groups: `directive`, `all`, `len`, `range`, `like` and `unknown`. rust's runner, whose completeness guard asks for every group, runs them; the others run the groups they name, `nof` among them, and none of the six (read). The owner ruled on 2026-11-19 to close it in the sdkgen change (D-2026-11-19-1), with a check in each runner that fails when a group is left out; under way on sdkgen's branch. **Done on sdkgen's branch**, `dee8b22..3b287c9`, twenty commits, on 2026-11-19: every target's runner runs all twelve `validate` groups, with a check that reads the groups from the corpus file and fails on one left out or on none, each check seen red with a group removed. No struct copy needed a patch. perl's corpus adapter handed struct bytes where it wants characters, and is corrected; c now runs `validate.special` too. lua leaves out fourteen entries and elixir three, each needing a JSON null the language cannot hold, guarded and named as struct's own runners do; the owner accepted that on 2026-11-19 (D-2026-11-19-2). `make all` on `3b287c9`: 3236 tests, 3218 passed, none failed, 18 skipped where a toolchain or a probe is missing (run); `make vendor-check` clean. Runners still leave other sections out, which is `sdkgen-22`. At the checkpoint struct's corpus has a thirteenth group, `rest`: every runner names it, and lua drops the four entries struct's own lua suite drops. Merged with `sdkgen-18` as [sdkgen#523]. |
| sdkgen-22 | Every target's struct-corpus runner runs every section and group of the corpus, not only `validate` | — | NOT FILED | Found by `sdkgen-21` on 2026-11-19 (read): php leaves out all of `nullsem`, all of `select` and transform's `apply`, `each`, `format` and `pack`; rb, clojure and lua all of `nullsem`; java, kotlin and cpp `getpath.handler`, `inject.basic`, `merge.basic`, `transform.basic` and `walk.log`; swift getpath's `handler`, `relative` and `special`, `inject.basic`, `merge.basic`, `transform.basic` and walk's `copy`, `depth` and `log`; c transform's `apply`, `basic`, `format` and `modify` and walk's `copy` and `log`; zig `inject.basic`, `merge.basic`, `transform.basic` and `walk.log`. The owner ruled on 2026-11-19 to take it up as sdkgen's next pull request, after the current one merges, with the same check per runner (D-2026-11-19-2). |
| sdkgen-23 | A response that carries no data keeps the entity's data, and an empty payload validates as a map | [sdkgen#525] | DONE, merged 2026-11-26 | Found by the review of [sdkgen#523] on 2026-11-26, and verified. In PHP, struct's `transform` now returns its no-value sentinel for a reference that resolves to nothing, an empty `stdClass`, where the struct on sdkgen's `main` returned `[]`. The sentinel is truthy, so a 204 on update, patch or remove clears the entity's data. PHP's validate feature hands struct an empty payload as `[]`, which struct reads as a list and refuses against a map spec. A check of every target found the first in three more: perl's, java's and scala's struct return a truthy sentinel too, on `main` as well, so their update already cleared data on a 204. **Merged as [sdkgen#525] (`96f8435`) on 2026-11-26**, with CI green on every lane and no review finding. Each of the four maps the sentinel to null in its response transform, at sdkgen's own boundary rather than in the vendored struct, and php's validate feature checks an empty payload as a map. Each new test fails without its change. The other sixteen were right already: go and csharp return null, and ts, js, py, rb and lua their language's nil (probed). The rest test for no-value or get null back (read). Released in 4.48.0 on 2026-11-26. |
| sdkgen-24 | perl's `audit` keys its emit-once mark by the context's address, and never clears it | — | NOT FILED | Found during W10.7 on 2026-11-27 (probed). perl's audit feature marks a context as recorded under `refaddr($ctx)`, and nothing clears the mark, so a context allocated at a freed one's address is never recorded. A probe that frees each context between operations recorded 28 to 50 of 50, and the existing "audit keeps the newest" test fails about once in 80 runs for it. ruby, php and lua key the mark by identity or by a weak map. It predates `sdkgen-17`, which left it alone. |
| sdkgen-25 | A feature dependency the SDK can use without requiring it, php's registration in whichever order Composer loads the two packages, and a README that says which of D-2026-11-11-1's steps its target is on | [sdkgen#605] | DONE, merged 2026-12-05 | W3.2, from its note's §4 ([`station-dependencies.md`](../design/station-dependencies.md)): `optional: true` on a feature dependency, left out by `collectDeps`, written by `Package_ts` and `Package_js` as an optional peer and by `Package_php` under `suggest`; php's `MainStation` fragment leaves its factory in a pending list when station has not loaded yet, which station's php port drains since W3.2's first pull request; and one more `ReadmeStation` fact. It went to sdkgen on 2026-12-04 as W3.2's pull request rather than an issue. An sdkgen without it writes an optional dependency as it does today. **Merged as [sdkgen#605] (`125259c`) on 2026-12-05**, from head `8109af8`, with CI green on every lane and no open review finding. It is in no release yet: sdkgen's latest is 4.60.0. `sdkgen-30` merged after it, so the release that carries it carries both, and W3.2's last step, the feature model's `optional` marks, followed. |
| sdkgen-26 | A generated SDK takes the struct its process has already loaded | — | NOT FILED | Found by W3.10 (php) and W3.15 (perl) on 2026-12-04. Both SDKs load their own vendored struct by file path. Where station has already taken struct from another file, a checkout found by `STRUCT_HOME` for one, php's copy declares `ListRef` a second time, a fatal error, and perl's compiles over the one loaded, redefining 181 subroutines. Station's side is done: since W3.15 perl's station takes a struct an SDK loaded, and records the one it loads under the real path an SDK requires, so the two share a copy whenever they find the same file. Only the SDK can keep from loading its own copy when another is loaded. Since W3.5 station's php port declares struct with no autoload. In a Composer application the SDK's entry file is a `files` autoload, so its struct loads before station opens and station takes it; the collision remains where an SDK is loaded by path after station has loaded struct. |
| sdkgen-27 | A kotlin SDK's Gradle build reads a repository its model declares, beside Maven Central | — | NOT FILED | Found by W3.6 on 2026-12-04. `Package_kotlin` writes `mavenCentral()` alone into `build.gradle.kts` (read, at `44890f5`), so a kotlin SDK with the station feature cannot resolve `com.voxgig:station` from the local repository `make -C java install` fills, where a java SDK's Maven does, the local repository being Maven's first. The taskpad SDK create-sdkgen 0.35.0 generated in kotlin, on sdkgen 4.60.0, fails to resolve it, and with `mavenLocal()` added by an init script passes its suite, 181 tests, 3 skipped (run). A project can only fork the component today. Maven Central (`station-dependencies.md` §6) would close it too. |
| sdkgen-28 | A rust SDK's manifest takes a dependency from git, or carries `[patch]` tables | — | NOT FILED | Found by W3.7 on 2026-12-05. `Package_rust` writes a dependency's version, `default-features` and features, and nothing else (read, at `8109af8`), so a rust SDK with the station feature names `voxgig_station = ">=0.5.0"`, which no registry serves. The taskpad SDK create-sdkgen 0.35.0 generated in rust, on sdkgen 4.60.0, cannot resolve it with a fresh `CARGO_HOME`, and with the two `[patch]` tables `rust/README.md` gives, in a `.cargo/config.toml`, passes its suite, 140 tests (run). An application that depends on the SDK carries the tables in its own manifest, which is the manifest Cargo reads; the SDK's own repository can only add the file by hand. crates.io (`station-dependencies.md` §6) would close it too, once sekreto and plugin are there. |
| sdkgen-29 | A csharp SDK's build reads a package source its model declares | — | NOT FILED | Found by W3.8 on 2026-12-05. sdkgen writes no `nuget.config` for a csharp SDK and no restore source in its project (read, at `8109af8`), so its build reads the sources of the machine it runs on, nuget.org by default, and a csharp SDK with the station feature cannot restore `Voxgig.Station`. The taskpad SDK create-sdkgen 0.35.0 generated in csharp, on sdkgen 4.60.0, fails to restore it with an empty global packages folder (NU1101), and with a `nuget.config` naming the feed `make -C csharp pack` writes passes its suite, 199 tests, and with the `secrets` feature too, 242 (run). An application that depends on the SDK restores by its own `nuget.config`, which NuGet reads for the whole restore; the SDK's own repository can only add the file by hand. nuget.org (`station-dependencies.md` §6) would close it too. |
| sdkgen-30 | An elixir SDK's suite passes without station | [sdkgen#614] | DONE, merged 2026-12-05 | Found by W3.8 on 2026-12-05. The elixir `feature_test.exs` template has a test, "station adapter with no open station is an inert no-op", that turns the station feature on in the feature harness, so the feature's `init` calls station's adapter (read, at `8109af8`). No other target's template has such a test. The taskpad SDK create-sdkgen 0.35.0 generated in elixir, on sdkgen 4.60.0, passes its 189 tests with station, and with the dependency removed that one fails, with `UndefinedFunctionError` (run). W3.2's last step removes the dependency from every elixir SDK an sdkgen with `sdkgen-25` generates, so the test has to skip unless station's adapter loads, in the same sdkgen release as `sdkgen-25`. It went to sdkgen on 2026-12-05 as a pull request rather than an issue. **Merged as [sdkgen#614] (`e86dd92`) on 2026-12-05**, from head `1efafc9`, with CI green on every lane and no review finding. The test runs only where the config holds the station feature and station's adapter loads, named at run time so the file compiles without station, and prints a skip line otherwise. On a copy of the generated SDK: without station, 189 tests and one failure before, none after, the skip line printed; with station, by a git dependency at a commit, 189 and none, the test run; with its assertion inverted, that test fails (run). In sdkgen's next release with `sdkgen-25`. |
| sdkgen-31 | A dart SDK's own repository resolves station by an override its model declares | — | NOT FILED | Found by W3.8 on 2026-12-05. The language pack's `Package_dart` writes a dependency as a name and a version and nothing else (read, in `@voxgig/sdkgen-langpack` 0.6.1), so a dart SDK with the station feature names `voxgig_station: '>=0.5.0'`, which pub looks for on pub.dev, where there is none (read on 2026-12-05). The taskpad SDK create-sdkgen 0.35.0 generated in dart, on sdkgen 4.60.0 with the language pack 0.6.1, cannot resolve it with a fresh `PUB_CACHE`, and with the `dependency_overrides` entry `dart/README.md` gives, in a `pubspec_overrides.yaml` beside its pubspec, passes its suite with no package server, 175 tests, 174 passed and 1 skipped (run). An application that depends on the SDK carries the override in its own pubspec, the only one whose overrides pub reads; the SDK's own repository can only add the file by hand. pub.dev (`station-dependencies.md` §6) would close it too. |
| sdkgen-32 | A swift, dart, csharp, elixir or lua SDK's README names the declarative front door its station library has | — | NOT FILED | Found by W5.8's swift part on 2026-12-10. `ReadmeStation` keeps swift in `NO_FRONT_DOOR_TARGETS` (read, at `495fa732b`), so the README of a swift SDK with the station feature says its station library has no `station.sdk()`, `Station.provide()` or `station.check()`, which W4.2 gave the swift port. The taskpad SDK create-sdkgen 0.35.0 generated in swift says so (read). Taking swift out of the list is the whole change: a swift SDK then gets the text java, rust, c and cpp get, a front door without self-registration, which writes no `package` key and tells the application to call `Station.provide()` once at startup, as a swift application must, since Swift runs no code when a module loads. W5.8's dart part found the same for dart on 2026-12-10: `ReadmeStation` keeps dart in `NO_FRONT_DOOR_TARGETS` and `UNTAGGED_TARGETS` (read, at `495fa732b`, still sdkgen's `main`), though W4.2 gave the dart port the front door and tagged instances, so the README of a dart SDK with the station feature says `station.json` builds no instance and one client binds per API. Taking dart out of both lists is its change, and a dart SDK then gets the text a swift one gets, as Dart runs no code when a library loads either. W4.2's csharp part found the same for csharp on 2026-12-10: `ReadmeStation` keeps csharp in `NO_FRONT_DOOR_TARGETS` (read, at `495fa732b`, still sdkgen's `main`), though W4.2 gave the csharp port the front door. csharp is not in `UNTAGGED_TARGETS`, as its port has had tagged instances since W1.1, so taking it out of the one list is its change, and a csharp SDK then gets the text a java one gets. W4.2's lua part found the same for lua and elixir on 2026-12-15: `ReadmeStation`, read in sdkgen 4.73.0's published package, keeps both in `NO_FRONT_DOOR_TARGETS` and `UNTAGGED_TARGETS`, though W4.2 gave each port the front door and named instances. Taking each out of both lists is the change, and each SDK then gets the text a java one gets, a lua SDK with `connect()`. lua's station also loads the module a `package` key names and reads its constructor and config off it, so a lua README could name the SDK's main module, `<name>_sdk`, in place of the `provide()` call, but not the rock name `loaderModule` gives lua, which `require` does not load. The swift and dart READMEs also say the station library reads the environment alone, which holds for a station that runs solo: attached, an instance that resolves `proxy` takes its secret from the proxy's stores. |
| sdkgen-33 | A dart SDK sends a body of bytes as bytes | — | NOT FILED | Found by W5.8's dart part on 2026-12-10. The language pack's dart fetcher writes every body with `req.write(body.toString())` (read, in `@voxgig/sdkgen-langpack` 0.8.0), so a body of bytes goes out as Dart's list notation, `[1, 2, 3]`, typed `application/json` when it has no type, and it decodes every answer as strict UTF-8, so an answer that is not text fails as a transport error. station's dart link sends bytes as bytes and reads an answer as the canonical does, with replacement characters, so the same request differs by its route. Writing a `List<int>` with `req.add`, and decoding with `allowMalformed`, is the change. |
| sdkgen-34 | A C, C++, elixir or lua SDK carries sekreto and voxgig/plugin whenever station is active, and its README says station resolves through them | — | NOT FILED | Found by W3.12 on 2026-12-15. A C SDK compiles sekreto and the plugin host only for its `secrets` feature: `Config_c` writes `feature/secrets/kinds.mk`, which names them, only when the model turns `secrets` on (read, in sdkgen 4.73.0). Since W3.12 station's payload resolves through that copy where it is compiled, and is env-only without it. `ReadmeStation` lists c among the targets whose station reads the environment alone, so the README of a C SDK with `secrets` says its station does not use sekreto, which it now does. W7.4's elixir part found the same for elixir on 2026-12-16. An elixir SDK carries sekreto's elixir port, and voxgig/plugin's under it, in `lib/<name>/feature/secrets/` only with its `secrets` feature (read, in sdkgen 4.73.0), and since W7.4 station's broker resolves through that `Sekreto` wherever it is loaded, and is env-only without it. `ReadmeStation` lists elixir among the same targets, so the README of the taskpad SDK create-sdkgen 0.35.0 generated in elixir with `secrets` says its station library does not use sekreto, which it now does (read). W7.4's lua part found the same for lua on 2026-12-16. A lua SDK carries sekreto's lua port as `feature/secrets/sekreto`, voxgig/plugin's as `feature/secrets/plugin`, and a `native.mk` that builds the mini vault's module, only with its `secrets` feature (read, in the SDK sdkgen 4.60.0 generated), and since W7.4 station's broker resolves through that copy wherever it is on `package.path`, and is env-only without it. The README of the taskpad SDK create-sdkgen 0.35.0 generated in lua with `secrets` says its station library does not use sekreto, which it now does (read). W7.4's cpp part found the same for C++ on 2026-12-16. A C++ SDK compiles sekreto's C++ port, and voxgig/plugin's under it, from `feature/secrets/` only with its `secrets` feature, whose generated `kinds.mk` names them (read, in the SDK sdkgen 4.60.0 generated), and since W7.4 station's header includes that copy wherever the SDK carries it, and is env-only without it. The README of the taskpad SDK create-sdkgen 0.35.0 generated in cpp with `secrets` says its station library does not use sekreto, which it now does (read). |
| sdkgen-35 | An elixir or python SDK's error keeps the code of a station failure | — | NOT FILED | Found by W7.4's elixir part on 2026-12-16. Design §14 says station's codes surface through the SDK's own error path, `err.code`. The canonical typescript `makeError` keeps the error it is given and rewords its message, so a station error keeps its `code` (read, in sdkgen 4.73.0). The elixir `make_error_impl` builds a new `%<Name>.Error{}` and takes the code only from an error of that type, and python's `make_error` does the same with its own error class (read), so in those SDKs a station failure arrives with an empty `code` and its code only at the head of the message. The taskpad SDK create-sdkgen 0.35.0 generated in elixir raised `station_secret_error` that way for a wrong vault passphrase (run). The other targets were not read. The change is to keep a string `code` from any error, as typescript keeps the error itself. python's quickstart suite reads the code from the message and from the station's `error` event, which carry it. A lua SDK keeps it: the taskpad SDK create-sdkgen 0.35.0 generated in lua answered a wrong vault passphrase with `err.code` `station_secret_error` (run, in W7.4's lua part). |
| sdkgen-36 | A C++ SDK's mini vault group compiles | — | NOT FILED | Found by W7.4's cpp part on 2026-12-16. With a `secrets` plugin group active, a C++ SDK's `kinds.mk` compiles `feature/secrets/plugins/*.cpp`, and its `kinds.cpp` includes `plugins/Minivault.hpp`. That header names sekreto's `Provider.hpp`, and `Minivault.cpp` its `Json.hpp`, `Providers.hpp` and `Sekreto.hpp`, by bare names, which resolve in sekreto's own build, where `-I` names its `src/`, and not in a generated SDK, which passes no `-I` and keeps them in `../sekreto/` (read, in sdkgen 4.60.0's template and in 4.75.0's). The other plugin files name theirs by sibling paths. So the taskpad SDK create-sdkgen 0.35.0 generated in cpp with the mini vault group fails `make` at `kinds.cpp`; with those four includes routed to `../sekreto/` it builds, and station resolved through its vault (run). |

### sdkgen-18, target by target

The ten targets of D-2026-11-17-2, resynced on sdkgen's
`claude/bold-newton-4of9bo` at `sdk-local-nof` (run, 2026-11-17).
"Generated SDK" is the generated solardemo SDK's own suites, with its
struct corpus where it carries one; "lanes" are sdkgen's
`generatedcompile` lanes for the target.

| target | commit | generated SDK | lanes | notes |
|---|---|---|---|---|
| php | `9ced9e9`, after `c5e82bb` | 265 tests, none failed; 53 skipped, features this SDK lacks | 44, all passed | |
| rb | `2bcb977`, `4439a1d` | 267 runs, none failed; 58 skipped, features this SDK lacks | 56 passed | struct's null class moves, and `structnull.test.ts` pins it |
| rust | `888398f` | 125 passed | 41 passed | the one runner that runs every `validate` group (`sdkgen-21`) |
| c | `a7f63eb` | 14 binaries, 355 checks; struct corpus, 1256 cases | 36 passed; 1 skipped, the secrets lane, for want of libcurl and OpenSSL headers | one patch (`struct-9`) |
| cpp | `1aef54b` | 15 binaries, 452 checks; struct corpus, 1317 cases | 34 passed; 2 skipped, transport probes | one patch (`struct-10`) |
| elixir | `046d3dc` | 153 passed; struct corpus, 1317 cases | 25 passed; 1 skipped, Hex | |
| ocaml | `a03b5d3` | 68 passed; struct corpus, 1322 cases | 26 passed; 2 skipped | run on OCaml 4.14, where CI's is 5 |
| scala | `4ba2e8c` | every suite passed; struct corpus, 1322 cases | 16 passed | routes both its struct copies, the scala port and a java `Struct.java` |
| clojure | `8d7b356` | 149 passed; struct corpus, 1289 cases | 17 passed | |
| swift | `8c8bd93` | 111 tests, 110 passed; struct corpus, 1265 cases | 25 passed | ten patches (`struct-11`), and `sdkgen-20`. The failing test, `testTheSweepCanSeeALeakCleanSwitchedOffShowsTheCredential`, fails the same way before the resync. |


## voxgig/sekreto

| # | what station needs | upstream | state | gates, and notes |
|---|---|---|---|---|
| sekreto-1 | Releases beyond npm, starting where the fleet generates: PyPI and RubyGems, then the rest; and a `go/v*` tag | [sekreto#43] | OPEN | Filed 2026-11-12. W3.3 to W3.8, on the staged route. PyPI waits on `plugin-5`, since sekreto's Python metadata names plugin by URL. |
| sekreto-2 | Its Python metadata pins voxgig/plugin | [sekreto#44] | OPEN | Filed 2026-11-12. W3.3. `python/pyproject.toml` requires `voxgig-plugin @ git+https://github.com/voxgig/plugin.git#subdirectory=python`, with no revision, so a pinned station and a pinned sekreto still resolve whatever plugin's default branch is that day ([#39]). Since W3.3 station pins sekreto, and plugin still floats through it: `8605cdc` on 2026-12-04. Station cannot pin plugin itself, since pip refuses two different URLs for one package. |
| sekreto-3 | `minivault.c` declares what it calls | [sekreto#41] | DONE, closed 2026-10-15 | W1.6 compiles with `-D_DEFAULT_SOURCE` until `SEKRETO_C_COMMIT` moves past the fix. |
| sekreto-4 | A Swift package and mini vault; AES-GCM for Dart's mini vault; a native crypto module for Lua's | — | NOT FILED | W7.4. From [#58]'s assessment of each port; not re-checked here. |
| sekreto-5 | An OS-keychain provider (`station.md` §18) | — | NOT FILED | Nothing. Wanted by the design's first draft. |
| sekreto-6 | Are the publish-time `aql` vault and the `boru` provider one vault or two? (`station.md` §18) | — | NOT FILED | Nothing. An open design question. |
| sekreto-7 | Its TypeScript port takes `@voxgig/plugin` `^0.1.3`, and its JavaScript port `@voxgig/plugin-js` `^0.1.6` | — | NOT FILED | Found by W8.6: station's typescript takes `^0.2.0`, so an install holds 0.2.0 and sekreto's 0.1.7 (run). W8.1 found the same of javascript, where sekreto-js 0.2.1 takes `^0.1.6`, which does not admit 0.2.0, and that go's module graph keeps one copy, lifting sekreto's requirement from a pseudo-version of 2026-09-01 to `v0.2.0` once station requires it. Since W8.3 go builds sekreto on `v0.2.0`, with no workspace (run); javascript holds both copies once its half lands, as a run with it showed. Harmless while the copies never exchange a value; one copy once sekreto releases on plugin 0.2. |
| sekreto-8 | A gemspec for its Ruby port | — | NOT FILED | Found by W3.4 on 2026-12-04: `ruby/` has none at `32b83ac`, which CI checks out, or at `82e890e`, `main` that day. Bundler takes a path that has no gemspec only at an exact version, for which it writes a stand-in rooted at that path, so station's application takes sekreto from a checkout. A git source roots at the repository, where the stand-in's `lib` is not, so a git pin needs a gemspec of sekreto's own. `sekreto-1` is the registry half. |
| sekreto-9 | A `composer.json` for its PHP port | — | NOT FILED | Found by W3.5 on 2026-12-04: there is none at `32b83ac`, which CI checks out, or at `82e890e`, `main` that day, and the PHP port states no version. Composer reads a package's `composer.json` only at the root of its repository, so station's application declares sekreto itself: an archive of `32b83ac`, at 0.0.0, requiring plugin, with no autoload. A manifest of sekreto's own, at the root, would state its requirements and version. `sekreto-1` is the registry half. |
| sekreto-10 | A Maven build for its Java port | — | NOT FILED | Found by W3.6 on 2026-12-04: `java/` has a Makefile and no `pom.xml` or Gradle build at `32b83ac`, which CI checks out, or at `82e890e`, `main` that day, and the Java port states no version. Station's `java/deps/sekreto/pom.xml` builds it from a tree of the repository as `com.voxgig:sekreto-java` 0.0.0, the core and its `plugins/` in one jar, and names plugin. A build of sekreto's own would state its coordinates and version. `sekreto-1` is the registry half. |
| sekreto-11 | Its Rust crates name plugin by a source Cargo can fetch | — | NOT FILED | Found by W3.7 on 2026-12-05. `rust/Cargo.toml` and each crate under `rust/plugins/` name `voxgig_plugin` by a path to `.plugin/rust`, a link its `make deps` creates and `.gitignore` excludes, at `32b83ac`, which CI checks out, and at `82e890e`, `main` that day. So a git dependency on sekreto does not build as it stands: Cargo looks for that path in its own checkout of sekreto and finds nothing. Station's rust port, its corpus package and every application supply plugin with a `[patch]` for sekreto's repository, at `8605cdc`, the checkpoint. A git or registry dependency in sekreto's manifests would end that; the registry half is `plugin-12`. |
| sekreto-12 | Its C# port declares a package id and version | — | NOT FILED | Found by W3.8 on 2026-12-05: `csharp/src/Sekreto.csproj` and `csharp/plugins/SekretoPlugins.csproj` declare no `PackageId` or `Version` at `32b83ac`, which CI checks out, and NuGet has no sekreto (read). So no package of station's can name sekreto as a dependency: station's references to the two projects are private, and the package `make -C csharp pack` builds carries their assemblies, `VoxgigSekreto` and `VoxgigSekretoPlugins`, in its own `lib/`. A package id and version of sekreto's own would let station's package name it, and a NuGet release would follow, as `sekreto-1` for the other registries. |
| sekreto-13 | A pub layout for its Dart port: a `lib/`, and plugin named by a source pub can fetch | — | NOT FILED | Found by W7.4's dart part on 2026-12-16, at `32b83ac`, which CI checks out, and at `42ade41`, `main` that day: `dart/` keeps its code in `src/` and `plugins/` with no `lib/`, and its pubspec, named `sekreto`, declares no dependency, while the code imports `package:voxgig_plugin/plugin.dart`, which sekreto's own Makefile maps with a package config it writes. So no git or path dependency on it resolves, and station's dart package carries a copy, read out of git at `SEKRETO_DART_COMMIT` (`tools/vendor.py`), with plugin's library beside it (`plugin-14`). A `lib/` and a dependency on plugin by a source pub can fetch would let `dart/pubspec.yaml` name it; a pub.dev release would follow, as `sekreto-1` for the other registries. |
| sekreto-14 | A refresh during an async lookup leaves that lookup's value cached | — | NOT FILED | Found by the review of W7.4's cpp part, and read in its TypeScript and Dart ports on 2026-12-16, at `32b83ac`: a lookup caches the value its provider answers once the answer arrives, whether or not `refresh()` ran meanwhile, so the next read returns the value the refresh was meant to drop. W2.26 repairs station's brokers, which cache across the same wait, whichever way sekreto goes. |


## voxgig/struct

| # | what station needs | upstream | state | gates, and notes |
|---|---|---|---|---|
| struct-1 | `$CHILD` in list mode validates element 0 | [struct#113] | DONE, closed 2026-08-25 | Every port's struct carries the fix, so W4.8 removed station's explicit first-element checks, and the corpus pins struct's own wording. |
| struct-2 | A closed map whose keys are all optional still refuses an undeclared key | [struct#175] | OPEN | `sdkgen-5`. A strict feature refuses a misspelled option only when a correctly spelled one is passed beside it. Found by W1.1. |
| struct-3 | — | [struct#178], a parity pull request across its ports | DONE, merged 2026-11-16 | It replaced `$ONE` with `$NOF` and made `validate` refuse a checker it lacks. Station's CI went red the same day: W4.10, D-2026-11-17-1. |
| struct-4 | A package on Packagist | — | NOT FILED | W3.5. It is on every other registry station's ports use: W3.6 found `struct-java` 0.1.0 on Maven Central, released 2026-06-30, which predates `$NOF` (`struct-15`). W3.5 read struct's `composer.json` on 2026-12-04, at `358af9d` and at `9c05abb`, `main` that day: it sits in `php/`, where Composer does not read it, and states no PHP version and no autoload. Packagist reads a repository's root as well. Station's application declares struct as an archive of the checkpoint, with no autoload, since a generated SDK loads its own copy by path (`sdkgen-26`). |
| struct-5 | Perl's `parse_json` decodes an escaped surrogate pair as one character | — | NOT FILED | Found by W2.9: it decodes each `\u` escape on its own, so `\ud83d\ude00` arrives as two surrogate characters (run, at `055ac4a`). Station's perl joins the halves after it reads (`jsonform`), and the corpus holds it to that. |
| struct-7 | A release that carries `$NOF`: `@voxgig/struct` 0.4.0, `@voxgig/struct-js` 0.2.0, `go/v0.2.0` | [struct#180], the version bump | DONE: npm has `@voxgig/struct` 0.4.0 and `@voxgig/struct-js` 0.2.0 since 2026-11-20, and `go/v0.2.0` exists since 2026-11-21 | W4.10. Prepared from this session, and merged with one CI job red on the owner's ruling (`struct-8`). The owner dispatches `publish.yml` for typescript and for javascript, and runs `make publish-go` for the go tag. typescript's lane is red until npm has 0.4.0. On 2026-11-20, on the owner's word, this session dispatched `publish.yml` for typescript and for javascript on `main` at `d47ba41`. Both published over OIDC and tagged `typescript/v0.4.0` and `javascript/v0.2.0`. The go tag comes from `make publish-go`, which pushes a tag, and a session cannot. Later that day the owner chose to release go by a `publish.yml` dispatch instead (D-2026-11-20-1). The owner applied the patch that gives `publish.yml` a go target on 2026-11-21, and this session dispatched it with target go on `main` at `a37f0d9`. Run 44949979286 built, vetted and tested the module and tagged `go/v0.2.0` at 21:09Z. `proxy.golang.org` resolves it, and station's `go/go.mod` moved to it the same day. |
| struct-6 | Perl's `parse_json` reads a value that begins with an unexpected character as an empty number | — | NOT FILED | Found by W2.15: `x`, `{"a": x}` and a text that begins with a byte order mark each print `Argument "" isn't numeric in int`, then are refused at the next delimiter, as trailing data or a missing `,` (run, at `055ac4a`). The text is refused either way, so station's answer is right; the warning reaches its perl suite's output, and the refusal names the wrong fault. W5.8's perl part reads the proxy's answers through the same reader, where an answer that is not JSON is ordinary, so station's `struct_parse` now silences the warning, since each of its callers reports the failure itself (run: the perl suites print none). The refusal still names the wrong fault. |
| struct-8 | `test-php (macos-15)` gets as far as struct's tests | — | NOT FILED | Found by W4.10 on 2026-11-17. The job fails inside `shivammathur/setup-php`, before any of struct's code runs: `Could not setup PHP 8.3`, after `php_config: parameter null or not set`. It failed so twice on [struct#180], and `main`'s build of `1ba9203` was cancelled in it after 28 minutes. Until it passes, no struct build is green on every leg. On 2026-11-19 struct's `main` took `a6e713c`, which retries a stalled Setup PHP once and moves macOS back to `-latest`; whether the job now passes is not yet read. On [struct#184]'s build, the job failed in PHP setup once and passed on its re-run. On 2026-11-19 `da05133` moved macOS PHP to Homebrew's `php@8.3`. |
| struct-9 | c's `getpath` reads each step as `getprop` does, so a stored null is no value | [struct#181], fixed by [struct#184] | DONE, merged 2026-11-19 | Found by W4.10 (`sdkgen-18`) on 2026-11-17, at `03b9f2f`: each step reads the raw value, so `getpath({a: null}, 'a')` gives null where the canonical gives no value. create-sdkgen's `nullsem` corpus sees it; struct's own corpus has no case that does. sdkgen's c copy carries a marked patch until struct is fixed. Filed on 2026-11-19, on the owner's ruling (D-2026-11-19-1). [struct#184] reads each step with `voxgig_getprop`, with smoke checks at one and two levels that fail without it; a shared corpus case was left out, because in the ports with a single null it cannot tell null from no value. [struct#184] merged as `3c2b647`, every check of its build green after one re-run. sdkgen's c copy keeps its patch until it resyncs at a checkpoint at or after `3c2b647`. |
| struct-10 | cpp's `validate` admits a function in a `$NOF` alternative | [struct#182], fixed by [struct#184] | DONE, merged 2026-11-19 | Found by W4.10 (`sdkgen-18`) on 2026-11-17, at `03b9f2f`: `admits` asks `keeps` whether validate gave the value back as it was, `keeps` asks `deepequal`, and no two cpp functions compare equal. So an option holding a function, a secrets provider, an audit sink or a clock, is refused. Four of sdkgen's cpp lanes failed on it, and its cpp copy carries a marked patch. Filed on 2026-11-19 (D-2026-11-19-1). [struct#184] has `keeps` count a function given back as one of the same kind as kept, since `std::function` has no identity, with a smoke check that fails without it. Merged with `struct-9` as `3c2b647`. sdkgen's cpp copy keeps its patch until the same resync. |
| struct-11 | swift's `Value` can hold an opaque native value | [struct#183] | OPEN | Found by W4.10 (`sdkgen-18`) on 2026-11-17: a swift SDK keeps native objects in its struct values, as a `.native` case that struct's swift port lacks, so sdkgen's resynced copy carries it as ten marked patches. Whether the port should have the case is struct's to decide. Filed on 2026-11-19 as a question for the port (D-2026-11-19-1); no fix is offered from here. |
| struct-12 | go's `validate` admits a Go struct value, such as a `time.Time`, in a `$NOF` alternative | — | NOT FILED | Found by W8.3 on 2026-12-04, at `go/v0.2.0`: `_admits` asks `_keeps` whether validate gave the value back as it was, `_keeps` asks `_deepequal`, and past numbers, maps and lists `_deepequal` equates only functions, booleans, strings, pointers and nil, so a struct value equals nothing, itself included. `$MAP` alone admits the same map (run). So station's go refuses, as `station_config_invalid`, a code-supplied block whose `options` hold a `time.Time`, where typescript hands the SDK its `Date`; a pointer, a function and a nested map pass. It holds on `main` before W8.3 too, since validation runs before the ladder. The same class as `struct-10`. W8.3's by-reference test holds a pointer and a function. |
| struct-13 | A PyPI release of `voxgig-struct` that carries `$NOF` | — | NOT FILED | Found by W3.3 on 2026-12-04. PyPI holds `voxgig-struct` 0.1.0 only, released 2026-06-18, before `$NOF`, so station's python refuses every valid `station.json` with it (run). `python/pyproject.toml` pins struct by git at the checkpoint until a release carries `$NOF`. struct's `main` declares 0.2.0. |
| struct-14 | A RubyGems release of `voxgig_struct` that carries `$NOF` | — | NOT FILED | Found by W3.4 on 2026-12-04. RubyGems holds `voxgig_struct` 0.1.1, released 2026-09-03, which has `$ONE` and no `$NOF` (read). The checkpoint `sdk-20261125-1959-0` declares 0.1.1 as well, so one version names two trees, and no bound in station's gemspec tells them apart. An application's Gemfile takes struct by git at the checkpoint until a release carries `$NOF`. |
| struct-15 | A Maven Central release of `struct-java` that carries `$NOF` | — | NOT FILED | Found by W3.6 on 2026-12-04. Maven Central holds `com.voxgig:struct-java` 0.1.0 only, released 2026-06-30, whose `Struct` has `$ONE` and no `$NOF` (read). struct's `java/pom.xml` declares 0.1.1 at the checkpoint and at `9c05abb`, `main` that day. `make -C java install` builds the checkpoint's by struct's own pom, its tests, checkstyle and spotbugs skipped, into the local repository, where station's pom finds 0.1.1. |
| struct-16 | A pub.dev release of `voxgig_struct` that carries `$NOF` | — | NOT FILED | Found by W4.2's dart part on 2026-12-10. pub.dev holds `voxgig_struct` 0.2.1 and 0.2.2, the latter released 2026-09-03, whose library has `$ONE` and no `$NOF` (read). The checkpoint `sdk-20261125-1959-0` declares 0.2.2 as well, so one version names two trees, and struct's `main` declares 0.3.0. `dart/pubspec.yaml` takes struct by git at the checkpoint until a release carries `$NOF`. |
| struct-17 | A NuGet release of `Voxgig.Struct` that carries `$NOF` | — | NOT FILED | Found by W4.2's csharp part on 2026-12-10. NuGet holds `Voxgig.Struct` 0.1.0 alone, published 2026-06-29, whose assembly has `$ONE` and no `$NOF` (read). The checkpoint `sdk-20261125-1959-0` declares 0.1.1, and struct's `main` 0.2.0. `csharp/src/Station.csproj` takes struct from a checkout, as it takes sekreto and plugin, until a release carries `$NOF`. |


## voxgig/plugin

The four obligations between the two repositories are in plugin's
[`doc/plan/contracts.md`][plugin-contracts] and in
[`station-and-plugin-plan.md`](../design/station-and-plugin-plan.md) §3.

| # | what | upstream | state | gates, and notes |
|---|---|---|---|---|
| plugin-1 | `contracts.md` records C4a and C4b as `NOT STARTED`. Station has run both in CI since `ce0819b` (2026-08-24): 144 pass, 0 pinned divergences, 128 skipped with reasons, against plugin `8605cdc`. | [plugin#45] | DONE in `contracts.md` since `910be38`, merged on 2026-12-15 as `f85d93d` | Filed 2026-11-12, as an issue: the draft suggested a two-row pull request, and none was asked for. Nothing here waits on it. plugin's commit records both rows as DONE, cites station's `32cd102` and voxgig/station#11's merge rather than `ce0819b`, a perl change in the same pull request, and gives each section's count, read from station CI runs. The issue's own state was not read. |
| plugin-2 | P3.1, the extraction proof against station | plugin's `progress.md`, item 3.1: `NOT STARTED` | OPEN | Nothing here. Station's half, C3, was discharged by voxgig/station#9. W8.1's measurement is the ref, config and order half of the evidence 3.1 asks for: plugin's code took the place of station's working implementation in typescript with no corpus change (`station-plugin-adoption.md` §7). Its other half, `FeatureHost` against a generated SDK, is not exercised. |
| plugin-3 | `station-and-plugin.md` pins plugin's design at `153c878`. plugin `main` is `8605cdc`. | — | station's to do | Re-pin after reading what changed between the two. plugin's own handover names stale cross-repo pins as the thing its discipline failed to catch. |
| plugin-4 | Does station take the library as a dependency? | plugin's `progress.md`, item 5.2; noted in [plugin#45] | DONE in plugin's register since `910be38`, merged on 2026-12-15 | Ruled here on 2026-11-11: yes (D-2026-11-11-4), and W8 is the work. plugin's register now answers item 5.2 with that ruling, and its C4 paragraph says C4 asks whether station drives the library correctly. |
| plugin-5 | A PyPI release | — | NOT FILED | `sekreto-2`, and through it W3.3. |
| plugin-6 | A host-declared instance under a reserved name cannot be activated | — | NOT FILED | Found by W8.6: after `hostdeclare('station')`, `activate('station')` fails `plugin_ref_reserved`, because `activate` reloads the instance through `declare`, which checks the reserved list again without the host-owned flag (run, at 0.2.0). Station does not reserve `station` through plugin, and refuses the name in `use()` instead. |
| plugin-7 | The host keeps its instances in a plain object | — | NOT FILED | Found by review of W8.6: an instance named `constructor` makes `declare` read `Object.prototype.constructor` as an existing instance, and fail with `TypeError: Cannot read properties of undefined (reading 'name')` (run, at 0.2.0). `checkname` accepts seven names `Object.prototype` holds, `constructor` and `toString` among them. Station refuses those seven in `use()` as `plugin_bad_name`. |
| plugin-8 | `resolveoptions` copies a class instance or a `Date` in an option as a plain map, in its typescript, javascript, elixir and clojure ports | [plugin#46] | DONE, merged 2026-12-12 | Found by W8.2 (D-2026-12-02-1): on plugin's ladder, the SDK received such a value from a code-supplied block without its methods (run, at 0.2.0). Plugin's design §9.4 says merging is struct's `merge`, which keeps it as given, and its python and go ports already do. The pull request, from W8.2, makes every port that copied one keep it, with a test in each: typescript and javascript, and elixir and clojure, which its review found. It also moves plugin's CI onto Ubuntu 26.04, as the owner chose on 2026-12-03: haskell builds under GHC 9.10, and the `swift` check waits on a workflow patch in its `patch/` for the owner to apply. Every other check is green at `8056906`. The review, the patch and the release are the owner's. W8.7, and javascript's ladder in W8.3, wait on it, released. **The owner merged it on 2026-12-12 as `99e6711`. voxgig/plugin#47 applied the swift patch, and voxgig/plugin#48 released it in 0.3.0 (`2202a61`): npm has `@voxgig/plugin` and `@voxgig/plugin-js` at 0.3.0, and the tags `typescript/v0.3.0` and `go/v0.3.0` are pushed. W8.7 can start.** W8.7 took it on 2026-12-14. |
| plugin-9 | A gemspec for its Ruby port | — | NOT FILED | Found by W3.4 on 2026-12-04, at `8605cdc`, `main` that day. As `sekreto-8`: station's application takes plugin from a checkout by path, at an exact version, until plugin has a gemspec. A RubyGems release would follow it, as `plugin-5` for PyPI. |
| plugin-10 | A `composer.json` for its PHP port | — | NOT FILED | Found by W3.5 on 2026-12-04, at `8605cdc`, `main` that day. As `sekreto-9`: station's application declares plugin as an archive of `8605cdc`, at 0.2.0, the version its `VERSION` gives, until plugin has a manifest at its root. A Packagist release would follow it, as `plugin-5` for PyPI. |
| plugin-11 | A Maven build for its Java port | — | NOT FILED | Found by W3.6 on 2026-12-04, at `8605cdc`, `main` that day: `java/` has a Makefile and no `pom.xml` or Gradle build. As `sekreto-10`: station's `java/deps/plugin/pom.xml` builds it from a tree of the repository as `com.voxgig:plugin-java` 0.2.0, the version its `VERSION` gives, and its `java/` is the `java/v0.2.0` tag's. A Maven Central release would follow it, as `plugin-5` for PyPI. |
| plugin-12 | A crate on crates.io | — | NOT FILED | Found by W3.7 on 2026-12-05: crates.io has no `voxgig_plugin`, and no sekreto or station either (read). A crate on crates.io may depend only on crates on crates.io, so station's rust port can go there only after sekreto, and sekreto only after plugin. As `plugin-5` for PyPI. |
| plugin-13 | Its C# port declares a package id and version | — | NOT FILED | Found by W3.8 on 2026-12-05, at `8605cdc`, the checkpoint: `csharp/src/VoxgigPlugin.csproj` declares no `PackageId` or `Version`, and NuGet has no plugin (read). As `sekreto-12`: the package `make -C csharp pack` builds carries `VoxgigPlugin` in its own `lib/`. A NuGet release would follow, as `plugin-5` for PyPI. |
| plugin-14 | A pubspec for its Dart port | — | NOT FILED | Found by W7.4's dart part on 2026-12-16, at `2202a61`, its 0.3.0 release, and at `f85d93d`, `main` that day: `dart/` has a `lib/` and no `pubspec.yaml`, so pub cannot fetch it from git or by path, and sekreto's Dart port names it through a package config its own Makefile writes. Station's dart package carries a copy of `dart/lib/` beside its copy of sekreto's port (`sekreto-13`). A pub.dev release would follow, as `plugin-5` for PyPI. |


## voxgig/omni

Tests only. Nothing is owed.

| # | what | upstream | state | gates, and notes |
|---|---|---|---|---|
| omni-1 | CI pins `dcbab7a`, from August. omni has since released npm 0.2.0 and `go/v0.2.0`, and likeness runs on the tag. | — | station's to do | Nothing. Move the pin to the release when a section needs what it adds. |
| omni-2 | An entry declared as waiting on a named cause | [omni#74] | WATCH | W5.4. It is the general form of the "pinned pending" list §13 asks tier C ports to carry. |
| omni-3 | The rust, c and cpp runners decode an escaped surrogate pair in the spec as one character | — | NOT FILED | Found by W2.9, at the pinned `dcbab7a`: each decodes a `\u` escape on its own, rust to U+FFFD and c to three bytes per half, so an expected value spelled with an escaped pair never matches a port that reads the pair correctly (run); cpp's decoder is the same code (read). `main` was not checked. Until it is fixed the corpus spells such a value as raw UTF-8, and `spec/README.md` says why. |


## The generated SDKs (voxgig-sdk)

voxgig-sdk holds 966 repositories. By GitHub code search, none carries
the station feature on its default branch: the fourteen that mention
`sdkgen-station` do so in a scaffold comment.

| # | what station needs | upstream | state | gates, and notes |
|---|---|---|---|---|
| sdk-1 | The four SDKs likeness uses, regenerated with the station feature and merged | [joplin-sdk#5], [notion-sdk#9], [obsidian-sdk#5], [linear-sdk#3] | OPEN | W3.13, C.1. For W9.7 on 2026-11-30, Joplin, Notion and Obsidian were regenerated on sdkgen 4.54.0 with station 0.5.0's feature, and likeness pins them: `965c24a`, `a2736e9` and `6f92d37`. Each pull request is built on October's ([joplin-sdk#4], [notion-sdk#5], [obsidian-sdk#3]), which it can replace. Their CI's go-cli and go-mcp lanes cannot resolve the SDK's own Go module, required at `go/v0.0.1`, which is not tagged, since the job tidies without the workspace a local `make build` makes, and php cannot install while station is not on Packagist. So each waits for the maintainer: a tag or a workflow change, which a session can make neither of. Linear's is held (`sdk-2`). |
| sdk-2 | Generator fixes that reach an SDK only when it is regenerated | voxgig/sdkgen#400, #401 (Linear's queries and paging), #403, #405 (C: a live transport; two SDKs in one program), #406, #413, #414, #418, #419 | DONE upstream, all closed 2026-10-17; in Joplin, Notion and Obsidian since W9.7's regeneration, not yet in Linear | C.1. These were every sdkgen cause behind a red cell in likeness's matrix. At W9.7 the cells #418 and #419 held are green. Linear's (#400, #401) wait for its regeneration, and the C port's (#403, #405) for likeness's C port to build on the C SDKs, which it does not yet. |
| sdk-3 | Tags and published packages | [joplin-sdk#2], [linear-sdk#2], [obsidian-sdk#2], [notion-sdk#3] | OPEN | A consumer can pin only a commit. |


## Filed on 2026-11-12

Eleven asks had rows and no issue. The owner approved filing them, and
each was checked against the upstream's current code first.

| | where | issue |
|---|---|---|
| `sdkgen-6` | voxgig/sdkgen | [sdkgen#489] |
| `sdkgen-7` | voxgig/sdkgen | [sdkgen#490] |
| `sdkgen-9` | voxgig/sdkgen | [sdkgen#491] |
| `sekreto-1` | voxgig/sekreto | [sekreto#43] |
| `sekreto-2` | voxgig/sekreto | [sekreto#44] |
| `plugin-1` | voxgig/plugin | [plugin#45] |
| W4.1 | voxgig/station | [#66] |
| W4.2 | voxgig/station | [#67] |
| W4.3 | voxgig/station | [#68] |
| W4.4 and W4.5 | voxgig/station | [#69] |
| W5.5 | voxgig/station | [#70] |

Still not filed, and not among the eleven: `sdkgen-10` and `sdkgen-16`,
`sekreto-4` to `sekreto-7`, `struct-4` to `struct-6`, `plugin-5` to
`plugin-7`, and `omni-3`. Each is marked `NOT FILED` in its row above.

Two findings from this review extend issues that are already open,
and are better added there than filed new. They have not been added:

- to voxgig/station#31: the Swift dependency names
  `voxgig/station-swift`, which is not a public repository; the Ruby
  port has no gemspec and the Java port no build file; and sekreto
  itself is on npm only.
- to voxgig/station#39: `structhome.py` looks for a struct checkout
  though `voxgig-struct` is on PyPI, and `pyproject.toml` requires
  `voxgig-sekreto`, which is not. W3.3 settled both: PyPI's struct
  predates `$NOF` (`struct-13`), so both are pinned by git.


[#37]: https://github.com/voxgig/station/issues/37
[#39]: https://github.com/voxgig/station/issues/39
[#58]: https://github.com/voxgig/station/pull/58
[sdkgen#274]: https://github.com/voxgig/sdkgen/issues/274
[sdkgen#404]: https://github.com/voxgig/sdkgen/issues/404
[sdkgen#408]: https://github.com/voxgig/sdkgen/issues/408
[sdkgen#422]: https://github.com/voxgig/sdkgen/issues/422
[sdkgen#428]: https://github.com/voxgig/sdkgen/issues/428
[sdkgen#430]: https://github.com/voxgig/sdkgen/issues/430
[sdkgen#489]: https://github.com/voxgig/sdkgen/issues/489
[sdkgen#490]: https://github.com/voxgig/sdkgen/issues/490
[sdkgen#491]: https://github.com/voxgig/sdkgen/issues/491
[sekreto#43]: https://github.com/voxgig/sekreto/issues/43
[sekreto#44]: https://github.com/voxgig/sekreto/issues/44
[plugin#45]: https://github.com/voxgig/plugin/issues/45
[plugin#46]: https://github.com/voxgig/plugin/pull/46
[#66]: https://github.com/voxgig/station/issues/66
[#67]: https://github.com/voxgig/station/issues/67
[#68]: https://github.com/voxgig/station/issues/68
[#69]: https://github.com/voxgig/station/issues/69
[#70]: https://github.com/voxgig/station/issues/70
[sekreto#41]: https://github.com/voxgig/sekreto/issues/41
[struct#113]: https://github.com/voxgig/struct/issues/113
[struct#175]: https://github.com/voxgig/struct/issues/175
[struct#178]: https://github.com/voxgig/struct/pull/178
[struct#180]: https://github.com/voxgig/struct/pull/180
[struct#181]: https://github.com/voxgig/struct/issues/181
[struct#182]: https://github.com/voxgig/struct/issues/182
[struct#183]: https://github.com/voxgig/struct/issues/183
[struct#184]: https://github.com/voxgig/struct/pull/184
[struct#192]: https://github.com/voxgig/struct/pull/192
[struct#193]: https://github.com/voxgig/struct/pull/193
[sdkgen#523]: https://github.com/voxgig/sdkgen/pull/523
[sdkgen#525]: https://github.com/voxgig/sdkgen/pull/525
[sdkgen#542]: https://github.com/voxgig/sdkgen/pull/542
[sdkgen#605]: https://github.com/voxgig/sdkgen/pull/605
[sdkgen#614]: https://github.com/voxgig/sdkgen/pull/614
[create-sdkgen#72]: https://github.com/voxgig/create-sdkgen/pull/72
[omni#74]: https://github.com/voxgig/omni/issues/74
[plugin-contracts]: https://github.com/voxgig/plugin/blob/main/doc/plan/contracts.md
[joplin-sdk#2]: https://github.com/voxgig-sdk/joplin-sdk/issues/2
[joplin-sdk#4]: https://github.com/voxgig-sdk/joplin-sdk/pull/4
[linear-sdk#2]: https://github.com/voxgig-sdk/linear-sdk/issues/2
[linear-sdk#3]: https://github.com/voxgig-sdk/linear-sdk/pull/3
[obsidian-sdk#2]: https://github.com/voxgig-sdk/obsidian-sdk/issues/2
[obsidian-sdk#3]: https://github.com/voxgig-sdk/obsidian-sdk/pull/3
[notion-sdk#3]: https://github.com/voxgig-sdk/notion-sdk/issues/3
[notion-sdk#5]: https://github.com/voxgig-sdk/notion-sdk/pull/5
[joplin-sdk#5]: https://github.com/voxgig-sdk/joplin-sdk/pull/5
[notion-sdk#9]: https://github.com/voxgig-sdk/notion-sdk/pull/9
[obsidian-sdk#5]: https://github.com/voxgig-sdk/obsidian-sdk/pull/5
