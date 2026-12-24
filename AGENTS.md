# AGENTS.md

Guidance for AI coding agents (and humans) working on **voxgig/station**.

station is a multi-port library in the same family as
[`voxgig/sekreto`](https://github.com/voxgig/sekreto),
[`voxgig/omni`](https://github.com/voxgig/omni) and
[`voxgig/struct`](https://github.com/voxgig/struct), and it shares their
layout: per-language directories, `spec/` at the root, one shared corpus run
by every port through voxgig/omni. It differs from them in three ways that
matter, and each has burned someone.

## The three differences from its siblings

### 1. sekreto is a LIBRARY dependency, not a test one

Every other repo in this family declares voxgig/omni for **tests only**, and
`tools/omni_isolation.py` enforces that no shipped manifest names it (omni
register 4.13). That rule still holds here — but station additionally takes
**voxgig/sekreto as a genuine runtime dependency** (design §10).

sekreto is one of **exactly three** library dependencies a station port may
take. The second is **voxgig/struct**, which validates `station.json` at
`open()` rather than only under test (design §4, §9) — it is in
`typescript/package.json` `dependencies`, in `javascript/package.json` as
`@voxgig/struct-js`, in the library `go/go.mod`, as a git pin in
`python/pyproject.toml`, in `ruby/voxgig_station.gemspec`, in
`php/composer.json`, in `java/pom.xml` as `com.voxgig:struct-java`, in
`rust/Cargo.toml` as `voxgig-struct` from crates.io, in
`swift/Package.swift` as `vendor/struct`, a link `swift/Makefile` makes
to a checkout (`STRUCT_HOME`, or a sibling), as struct has no Swift
package registry entry, in `dart/pubspec.yaml` as `voxgig_struct` by
a git pin, as the one on pub.dev lacks the `$NOF` the config shape uses,
and in `csharp/src/Station.csproj` as a private `StructPath` project
reference, to a checkout `csharp/Makefile` finds, as NuGet's
`Voxgig.Struct` 0.1.0 lacks `$NOF` too; the package `make pack` builds
carries struct's assembly. elixir and lua declare none: struct's
elixir port has no Hex package and its lua port no rock, and the
generated SDK beside each carries its own copy, `Voxgig.Struct` and
`utility.struct.struct`, which station calls at run time.
`docs/design/station.md` names the pair. Do not "clean up" either one.

The third is **voxgig/plugin**, accepted by the owner on 2026-11-11
(`docs/design/decisions.md`, D-2026-11-11-4). It arrives port by port,
canonical first, as workstream W8 of `docs/plan/plan.md`. typescript
takes it directly, `^0.3.0`, to host extensions (W8.6, D-2026-11-14-1,
`docs/design/station-extensions.md`), since W8.2 for its ref grammar
and feature order, and since W8.7 for its option ladder. Since
W8.3, go takes `v0.2.0` in the library `go.mod` for the grammar, the
order and the option ladder. javascript takes `@voxgig/plugin-js` for
the first two once CI's javascript lane links it
(`docs/plan/patch/javascript-plugin-link.patch`). Since W8.4, python
takes `voxgig-plugin` in `python/pyproject.toml` for all three, from
git as sekreto names it, unpinned, since pip refuses two different URLs
for one package (`sekreto-2`), ruby takes `voxgig_plugin` in
`ruby/voxgig_station.gemspec` for all three, from the checkout by path
an application's Gemfile already named for sekreto, php takes
`voxgig/plugin` in `php/composer.json` for all three, as sekreto
loaded it, from the archive an application's `composer.json` already
declared for sekreto, java takes `com.voxgig:plugin-java` in
`java/pom.xml` for all three, at the version
`java/deps/sekreto/pom.xml` names, from the jar
`java/deps/plugin/pom.xml` builds, perl takes `Voxgig::Plugin`
for all three, from `@INC`, as it takes sekreto: it has no manifest,
and the bootstrap in `perl/lib/Voxgig/Station.pm` finds the payload's
copy or a checkout (`PLUGIN_HOME`, or a sibling), rust takes
`voxgig_plugin` in `rust/Cargo.toml` for all three, by a git pin at
the commit its `[patch]` gives sekreto's crates, so that Cargo builds
one crate for both, and c takes plugin's C host for all three, from
the checkout `c/Makefile` already compiled for sekreto's core
(`PLUGIN_HOME`, or a sibling): it has no manifest, and its
sdkgen-station payload carries five files of the host for an SDK that
compiles none, and csharp takes plugin's C# port for all three, in
`csharp/src/Station.csproj` by a private `PluginPath` project
reference, to the checkout `csharp/Makefile` already found for
sekreto's projects, so that a build holds one copy, whose assembly the
package `make pack` builds carries, and cpp takes plugin's C++ port for
all three, from the checkout `cpp/Makefile` finds (`PLUGIN_HOME`, or a
sibling): it has no manifest, plugin's port is sources, so every
program that includes the header links five of them, and its
sdkgen-station payload carries those five, with a `kinds.mk` that has
an SDK compile them only where its `secrets` build compiles no plugin.
swift takes plugin's Swift port for all three, in `swift/Package.swift`
as a target of station's own package, `VoxgigStationPlugin`, built from
`vendor/plugin/src`, a link `swift/Makefile` makes to a checkout
(`PLUGIN_HOME`, or a sibling), as plugin's Swift port has no manifest.
The target is not named `VoxgigPlugin`: a generated SDK with `secrets`
has a target of that name, and SwiftPM takes one of a name in a build.
dart takes plugin's Dart library for all three, from the copy its
package carries at `dart/lib/src/vendor/plugin`, beside its copy of
sekreto's, which imports it: pub can fetch neither, and `make
vendor-check` holds the copy to the checkout (`PLUGIN_HOME`).
elixir takes plugin's elixir port for all three, from five of its
modules the library carries at `elixir/lib/voxgig/station/plugin`,
renamed into `Voxgig.Station.Plugin`: Hex has no package for it, an
SDK generated with `secrets` carries the whole port under plugin's own
names, and Mix refuses a release in which two applications define one
module. `make vendor-check` holds the copy to the checkout.
lua takes plugin's lua port for all three, from four of its modules
that `lua/src/voxgig_station.lua` carries inside itself, between
`-- BEGIN voxgig/plugin` and `-- END voxgig/plugin`: LuaRocks has no
package for it, an SDK without `secrets` carries none, and a generated
SDK's rockspec installs station's payload as one module. `make
vendor-check` holds the region to the checkout.
The ports took plugin in the order §5 of W8.1's design note,
`docs/design/station-plugin-adoption.md`, gives. Where plugin appears
anywhere else, it came through sekreto: `proxy/go.mod` lists it as
indirect, the elixir suites
compile plugin's elixir port under sekreto's, and the lua suites put
plugin's lua port on the path beside sekreto's.

Attaching to the proxy adds no dependency, but in lua: its link speaks
through luasocket, the one well-known dependency design §2.2 allows a
tier B port, which the lua SDK's own fetcher already takes. The lua
port has no manifest to declare it in, and loads it only if it is
there: without it a station runs solo, and says why.

ALL SIXTEEN ports take sekreto in shipped code, by eight different
mechanisms — so a sekreto compatibility sweep has sixteen places to look, not
two:

| port | how it takes sekreto |
| --- | --- |
| `typescript` | npm `@voxgig/sekreto` `^0.3.0` |
| `javascript` | npm `@voxgig/sekreto-js` `^0.2.0` |
| `python` | `voxgig-sekreto` by a git pin in `pyproject.toml`, at the commit CI checks out |
| `go` | `github.com/voxgig/sekreto/go` — in the LIBRARY `go.mod`, not just `testutil/` |
| `rust` | `voxgig_sekreto` and `voxgig_sekreto_plugins` by a git pin in `rust/Cargo.toml`, at the commit CI checks out; a `[patch]` there, which an application repeats, supplies plugin, as sekreto's crates name it by a path to a link only its own `make deps` creates |
| `csharp` | a private `SekretoPath` project reference, to a checkout `csharp/Makefile` finds; the package `make pack` builds carries sekreto's assemblies, as sekreto has no NuGet package and declares no package id |
| `ruby` | `voxgig_sekreto` in `voxgig_station.gemspec`; the application's Gemfile takes it from a checkout by path, as sekreto has no gemspec |
| `java` | `com.voxgig:sekreto-java` in `java/pom.xml`, which `java/deps/sekreto/pom.xml` builds from a tree of the repository, as sekreto has no build file; `java/Makefile` finds a checkout |
| `php` | `voxgig/sekreto` in `php/composer.json`; the application's `composer.json` declares it as an archive at a commit, as sekreto has no `composer.json`, and `src/Sekreto.php` loads it from there, else from `SEKRETO_HOME` or a sibling checkout |
| `perl` | `require Voxgig::Sekreto` via `@INC` — sibling checkout, no CPAN distribution |
| `elixir` | the `Sekreto` a generated SDK carries for its own `secrets` feature, called at run time, as struct is; the port declares neither, and is env-only, saying so, without it. Its suites compile sekreto's elixir core and mini vault from the checkout CI pins, and run once more with `STATION_SEKRETO=off` |
| `lua` | the `feature.secrets.sekreto` a generated SDK carries for its own `secrets` feature, required at run time, as struct is, else `sekreto` from `package.path`; the port declares neither, and is env-only, saying so, without it. Its suites put sekreto's and plugin's lua ports on the path from the checkouts CI takes, build the mini vault's module where the lua5.4 headers are, and run once more with `STATION_SEKRETO=off` |
| `c` | source vendored at `c/vendor/sekreto`, read out of git at `SEKRETO_C_COMMIT` (`tools/vendor.py`) and stamped with it; sekreto's core is built on voxgig/plugin's C host from a sibling checkout (`PLUGIN_HOME`), which station calls too. The sdkgen-station payload takes the sekreto a generated SDK compiles for its own `secrets` feature, and is built env-only without one |
| `cpp` | the sekreto a generated SDK compiles for its own `secrets` feature, included from beside the header when the SDK carries that feature's `kinds.mk` and sekreto's header, as struct is; the port declares neither, and is env-only, saying so, without it. Its suites build twice, env-only and with `VXSTN_SEKRETO` against the sekreto and plugin checkouts CI takes, and `make -C cpp payload-check` lays the payload out as an SDK does, in four layouts, with and without the `secrets` build |
| `dart` | source vendored at `dart/lib/src/vendor/sekreto`, read out of git at `SEKRETO_DART_COMMIT` (`tools/vendor.py`) and stamped with it, as pub cannot fetch sekreto's Dart port, which has no `lib/`; plugin's Dart library, which that port imports and which has no pubspec, is vendored beside it from the checkout `make vendor-check` reads. `lib/src/secrets.dart` imports sekreto's copy, and since W8.4 `ref.dart`, `feature.dart` and `profile.dart` import plugin's; the package exports neither |
| `swift` | source vendored at `swift/Sources/vendor/sekreto`, read out of git at `SEKRETO_SWIFT_COMMIT` (`tools/vendor.py`) and stamped with it, as sekreto's Swift port has no manifest. `swift/Package.swift` builds it as two targets of station's own package, `VoxgigStationSekreto` and `VoxgigStationSekretoPlugins`, on station's plugin target, and the copy's imports are renamed to match, as a generated SDK with `secrets` has `Sekreto` and `SekretoPlugins` targets of its own. Four faults of that port are repaired in the copy, by `SWIFT_REPAIRS` in `tools/vendor.py`, which stops once a newer pin no longer holds what one replaces. The plugin kinds are built on macOS and Linux only |

`perl`'s vendored SDK payload carries sekreto's modules too, and
plugin's, which station and sekreto both load — see `vendor-check`
below.

The proxy daemon is a seventeenth place. `proxy/go.mod` requires sekreto's Go
module at the revision CI pins, and builds its broker the way `go/` does.
It stopped compiling once when sekreto's API moved, and nothing noticed.
Its one other direct requirement is `github.com/ncruces/go-sqlite3`, for
the optional capture file (D-2026-12-16-1).

So a sekreto change can reach station's *shipped* code, which is never true of
omni. When sekreto releases, check station: `npm update @voxgig/sekreto` in
`typescript/`, and the equivalents elsewhere — for `c`, a new
`SEKRETO_C_COMMIT` and `make vendor-refresh`, and for `dart`, a new
`SEKRETO_DART_COMMIT` and the same, as for `swift` and its
`SEKRETO_SWIFT_COMMIT`. The committed lockfiles pin real
versions, so a new sekreto does **not** arrive on its own. java's, php's
and perl's brokers build their `file` and `dotenv` stores on sekreto's
classes, since its own take one that cannot be read for an empty one
(W2.34), so a change to those classes reaches all three.

### 2. The corpus is hand-written JSON, NOT compiled from aontu

`spec/station.json` is edited directly. There is **no `@voxgig/model`
dependency, no `.model-config/`, and no aontu source** anywhere in this
repository's own spec.

That is the opposite of sekreto, omni and struct, which compile their corpora
from `.aon` sources with `@voxgig/model` and gate freshness in CI. **Do not
"align" station by introducing that toolchain** — the corpus here has no build
step, and there is nothing to regenerate.

`spec/README.md` carries the honest coverage count. typescript, the
canonical port, javascript, go, python, ruby, java, perl, swift, dart,
csharp, elixir, rust and lua run all nineteen sections. Three more run
the sixteen that need no wire client and pin the wire's three
(`degrade`, `envelope`, `redact`) as pending until each has one; all
sixteen carry a completeness guard. Read it before adding a section.

### 3. The one `.aontu` file must stay `.aontu`

`sdkgen-station/.sdk/model/feature/station.aontu` is **not** a station spec
source. It is the model fragment of the published sdkgen package
`@voxgig/sdkgen-station`, found by sdkgen's `provides.feature` convention.

sdkgen's own shipped fragments are still `.aontu` as of **sdkgen 4.5.3**
(`.sdk/model/feature/*.aontu`, `.sdk/model/target/*.aontu`). Renaming station's
to `.aon` would break the package against every sdkgen in the field, and the
extension is sdkgen's call, not station's. Leave it alone until sdkgen moves.

## JSON is JavaScript's, in every language

Where station reads or writes JSON, a port does what JavaScript's
`JSON.parse` and `JSON.stringify` do, whatever its own language's library
does. The owner ruled it (D-2026-12-23-1, `docs/design/decisions.md`), and
the record names the few places where station's own rules stand instead. So
check a new reader or writer against node, not against the library. The
few places where a port's language still parts from it are at the end of
W2.28's row in `docs/plan/progress.md`.

Nor does an answer depend on the machine's language. A port changes
letter case, sorts, and reads and writes a number the same way in every
locale: in Turkish the capital of `i` is not `I`, and in German 1.5 is
`1,5`. java's, lua's, c's and cpp's suites run a second time in Turkish,
the last three by `tools/turkish.sh`, which runs any command so.

## Release and publish

**Every port shares one version: the one in `VERSION`.** Every port but go
declares it, in its manifest or, where it has none, in a version constant; go's
version is its tag. So must the proxy daemon's `Version`, the c, cpp, lua and perl
payloads in sdkgen-station, and the station dependencies the sdkgen-station
feature model writes into generated SDKs. `make version-check` fails naming any
that differ; CI runs it in the `versions` job, and every release runs it
before it plans. `make version-set V=X.Y.Z` rewrites them all in one diff. **Never
bump one port alone.**

Three ports have a release route, and a release ships all three at `VERSION`:

| port | released as | tag |
| --- | --- | --- |
| `typescript/` | npm `@voxgig/station` | `typescript/v<version>` |
| `javascript/` | npm `@voxgig/station-js` | `javascript/v<version>` |
| `go/` | the tag itself: `go get github.com/voxgig/station/go@v<version>` | `go/v<version>` |

The other thirteen ports ship no package and have no publish flow; they are
consumed from this repository, and their declarations still follow `VERSION`.

Outside the shared version, on purpose: the `version` each port's carried
adapter gives the station *feature* (it mirrors the feature model's own
`version` and moves with sdkgen-station), sdkgen-station's own package version,
the wire, descriptor and event schema versions (design §8.6), and `rust/corpus`,
the unpublished conformance crate.

`sdkgen-station/` is a **third** npm package, `@voxgig/sdkgen-station` — the
sdkgen feature package described above. `release.yml` has no `port` value for
it, it carries no release scripts, and it is **not on npm** at all (0.0.1 has
never been published). Releasing it needs a route that does not exist yet;
bumping its version alone publishes nothing.

`make release-plan` shows, for each port, whether `VERSION` is released, the
commit its tag and its npm build came from, and what a release would still do.

`release.yml`'s header carries the `npm trust` command that registers a new
package. Note its `--file release.yml`. **Every other @voxgig package
registers `publish.yml`; station and sekreto use `release.yml`.** npm binds a trusted
publisher to one owner, one repo and a single workflow **filename**, so
renaming this file breaks publishing until the `npm trust` re-run — and an
unregistered workflow's OIDC token comes back **404, not 403**, a message that
reads as "the package does not exist" and costs an hour if you have not met it.

### Releasing

1. **Bump every port in a reviewed PR:** `make version-set V=X.Y.Z`, and
   commit the diff.
2. **Once it merges, Actions → release → Run workflow** on `main`. One run
   releases every port at `VERSION` from that commit: typescript and
   javascript publish to npm, then all three tags go up in one atomic push,
   after every publish has succeeded and the go module has passed as a
   consumer resolves it. A port already released at `VERSION` is skipped,
   but only while its directory is unchanged since its tag; otherwise the run
   refuses, because one version must not name two trees of a port.
3. `make release-plan` then reports every port `done`.

`allow_removals` exists because a release that would *remove* files from the
published package fails unless you declare it deliberate: adding files is
ordinary, silently dropping some is how a patch release breaks consumers.
`make pack-diff` is the same check by hand.

### Five jobs, each with the least it needs

| job | holds | runs |
| --- | --- | --- |
| `plan` | `contents: read` | the version gate and `tools/release_plan.py`: what each port still needs. |
| `npm` | `contents: read` | per npm port: sibling checkouts, install, build, tests, packaging checks — all project code and every dependency lifecycle script. Uploads the tarball. |
| `go` | `contents: read` | builds and tests the go module with no workspace, as a consumer resolves it. |
| `publish` | `id-token: write`, `contents: read` | per npm port: downloads that tarball and publishes it. **No checkout at all.** |
| `tag` | `contents: write` | git, and nothing else. |

`id-token: write` is a **job-level** grant — it reaches every process in the
job — so a compromised `postinstall` during install could mint a publish
credential. That is why the publish job never checks out the repository and
only ships the tarball the `npm` job produced.

The publish job's `contents: read` is belt-and-braces: with no checkout,
nothing there reads the repository and the grant could be dropped. It is
listed because a permissions table that omits a grant is worse than no table.

They cannot be split across two **files**: a ref pushed with `GITHUB_TOKEN`
starts no further workflow run, so "tag in A, publish on the tag" publishes
nothing, silently.

### Irreversible

**npm never allows republishing a version.** If a run publishes then fails
before tagging, re-dispatch: the plan finds the version on npm, built from this
commit, and only tags.

**That retry works only while `main` still points at the published commit.**
npm records no `gitHead` for a tarball publish, so the plan reads the source
commit from the version's provenance attestation, and refuses to tag a
different one. If `main` has moved on, do not re-dispatch, and do not bump the
version to get past it, which publishes a *second* version rather than
tagging the first. Push one port's tag on the published commit instead:

```sh
make release-plan                              # "npm built it from <commit>"
git tag <port>/v<version> <that commit>
git push origin <port>/v<version>
```

`release.yml` triggers on `typescript/v*`, `javascript/v*` and `go/v*` **tag
pushes**, and that run plans at the tagged commit: it publishes whatever is
missing and pushes the remaining tags. The pushed tag must be one of
`VERSION`'s port tags, and its commit must be on `main`.

**go is the exception, because it is a tag and nothing more.** A dispatch can
still tag go after `main` has moved, as long as `go/` is the same tree it was
on the commit the npm release came from. The plan says so when it does, and
names both commits. If `go/` has changed since, the plan refuses, and
`go/v<version>` is pushed by hand on that commit, as above.

Never publish locally over a token — that bypasses OIDC and its provenance
attestation.

`voxgig/apidef`'s `docs/how-to/release-and-tag.md` carries the fullest
write-up of this design; sekreto's `AGENTS.md` documents the same shape.

## Checks worth knowing

```sh
make test              # every port whose toolchain is present
make omni-isolation    # omni is declared by no shipped library, + the guard's own mutation test
make vendor-check      # the c/cpp/lua/perl SDK payloads match canonical (+ perl's sekreto and plugin copies, + the c payload's five files of plugin, + the cpp payload's five pairs of plugin, + the c, dart and swift sekreto copies at their pinned commits, + dart's plugin copy, + elixir's five modules of plugin, + the four modules of plugin inside lua's module)
make sync-shape        # mirror spec/config-shape.json into the typescript, javascript, python, ruby, php, csharp, dart, elixir and lua ports
make pack-diff         # what a release would add to or remove from the package
make version-check     # every port declares VERSION, + the gate's own mutation test
make version-set V=X.Y.Z  # move every port to a new version in one diff
make release-plan      # per port: is VERSION released, and what would a release do
make python-install-check  # install python/ from the committed tree into a fresh venv; use it with no checkout
make ruby-install-check    # install ruby/ from the committed tree with Bundler, as a gem and from git; use it with no checkout
make php-install-check     # install php/ from the committed tree with Composer, from an archive and as php/ alone; use it with no checkout
make java-install-check    # install java/ from the committed tree into a fresh local Maven repository; use it with no checkout
make rust-install-check    # build an application from rust/README.md's manifest with the committed tree and a fresh CARGO_HOME; use it with no checkout
make csharp-install-check  # pack csharp/ from the committed tree into a local feed; an application restores it from there alone and uses it with no checkout
make elixir-install-check  # resolve elixir/ from the committed tree by elixir/README.md's git entry with a fresh MIX_HOME, alone and beside a stand-in SDK that carries plugin; use it with no checkout, and build a release
make dart-install-check    # resolve dart/ from the committed tree by dart/README.md's git entries with a fresh PUB_CACHE and no package server, alone and beside a stand-in SDK; use it with no checkout
make fixtures          # generate the SDKs the integration suites need, into test/sdk
make fixtures-test     # run those suites against them; a missing SDK fails, not skips
make e2e-test          # the §11 quickstarts and the §12 transcript, typescript against those SDKs and the daemon
make traffic           # generate the traffic demonstration's SDK and mock, into test/sdk
make traffic-test      # drive tools/traffic.js over MCP and read the calls back from station-view
```

`make fixtures` needs npm registry access, and the typescript and
javascript ports installed and built: the SDKs it generates are built
against them, never against the published station. It needs composer
too, which installs the php SDK into an application, with this
checkout's php port as its station, and the sekreto, plugin and struct
checkouts (`SEKRETO_HOME`, `PLUGIN_HOME` and `STRUCT_HOME`, or
siblings), which the application declares beside it. `make fixtures-test` runs the
suites of seven ports, so it needs node, ruby, php, perl, python and
go. `make python-install-check` needs GitHub, from which pip fetches
the pinned sekreto and struct, and PyPI, for setuptools; it installs
the committed tree, so commit first. `make ruby-install-check` needs
GitHub too, from which Bundler fetches the pinned struct, and the
sekreto and plugin checkouts (`SEKRETO_HOME` and `PLUGIN_HOME`, or
siblings), whose `ruby/` it takes by path; it installs the committed
tree as well. `make php-install-check` needs GitHub, from which
Composer fetches sekreto, plugin and struct at the commits
`php/README.md` names, but no sibling checkout; it installs the
committed tree too. `make java-install-check` needs GitHub as well,
from which the install block in `java/README.md` fetches sekreto,
plugin and struct at the commits it names, and Maven Central, for
Maven's own plugins, but no sibling checkout; it installs the committed
tree too. `make rust-install-check` needs GitHub as well, from which
Cargo fetches sekreto and plugin at the commits `rust/Cargo.toml` and
`rust/README.md` name, and crates.io, for struct and the crates the
others depend on, but no sibling checkout; it builds the committed tree
too. `make csharp-install-check` needs GitHub as well, from which the
install block in `csharp/README.md` fetches sekreto, plugin and struct
at the commits it names, but no sibling checkout; it packs the committed
tree too. `make elixir-install-check` needs GitHub as well, from which
it fetches struct's elixir port at the commit `python/pyproject.toml`
pins and plugin at the commit `rust/Cargo.toml` pins, and Hex's
builds, from which Mix installs Hex, but no sibling checkout; it resolves the committed tree too. `make dart-install-check`
needs GitHub as well, from which pub fetches struct at the commit
`dart/pubspec.yaml` pins, but no package server and no sibling
checkout: pub clones the committed tree from a repository of its own.
`make traffic` needs the typescript port, and checkouts of
voxgig/sdkgen-validpack,
voxgig/station-view and voxgig/station-mcp (`VALIDPACK_HOME`,
`STATION_VIEW_HOME` and `STATION_MCP_HOME`, or siblings). It links both
extensions' `@voxgig/station` to this checkout. `make e2e-test` needs
`make fixtures` first; it builds the daemon from `proxy/`, which needs
the voxgig/sekreto and voxgig/plugin checkouts (`SEKRETO_HOME`,
`PLUGIN_HOME`, or siblings), and fails rather than skips without the
daemon or the SDKs.

`make test` and the per-port suites need a **voxgig/omni checkout**
(`OMNI_HOME`, or a sibling directory); the c port also needs a
**voxgig/plugin checkout** (`PLUGIN_HOME`), as cpp, go, csharp,
swift, elixir and lua do, cpp, swift, elixir and lua need the
**voxgig/sekreto checkout** (`SEKRETO_HOME`) as well, and
c, cpp, go, java, swift, dart, csharp, elixir and lua need a
**voxgig/struct checkout** (`STRUCT_HOME`, or a sibling). `vendor-refresh` and `vendor-check` additionally need a **voxgig/sekreto
checkout** (`SEKRETO_HOME`) that holds the commits `c/vendor/sekreto`,
`dart/lib/src/vendor/sekreto` and `swift/Sources/vendor/sekreto` are
pinned to, and the voxgig/plugin
checkout, whose perl modules the perl payload carries, whose C host the
c payload carries five files of, whose C++ port the cpp payload carries
five pairs of, whose Dart library the dart port does, five of whose
elixir modules the elixir port does, and four of whose lua modules the
lua port does.

## Source code comments

Follow [COMMENT-POLICY.md](COMMENT-POLICY.md): comments are sparse and terse,
only for intricate or surprising code. Names carry intent; documents carry
requirements. Run `make comments comments-test` after editing source.

Durable implementation rationale is in [COMMENT-NOTES.md](COMMENT-NOTES.md).

## The plan

[`docs/plan/`](docs/plan/README.md) holds the plan, the per-item
register and the upstream register. Read `docs/plan/status.md` before
starting work: it says what is in flight and what to pick up first.

**A change that lands a plan item updates that item's row in
`docs/plan/progress.md` in the same commit.** A change to a
dependency's pin, or to the state of an upstream issue, updates
`docs/plan/upstream.md`. Status lives there: `README.md` and the design
documents carry a status line each, and are corrected from it.

**For a change under `.github/workflows/`, create a patch on `main`.**
GitHub refuses a workflow change pushed without the `workflow` scope,
which a session's token does not have. Make the change on a scratch
branch cut from `main`, write it out with `git format-patch`, and commit
the patch file to `main` itself, in `docs/plan/patch/`, with its row in
`docs/plan/patch/README.md`. `main` is where the maintainer looks for
it: a patch left on a feature branch is not found. A session that may
not push to `main` says so at once, and asks. Do not leave the change
waiting for a human to write it.

**A commit message can close an issue.** `close`, `fix` or `resolve`, in
any tense, written directly before an issue's number closes that issue
when the commit reaches `main`, whatever the sentence around it meant.
One issue here closed a step early that way. Name an issue without one
of those words in front of it, unless closing it is the point.

## Client work

Never mention or identify a private work-tracking repository, even indirectly,
in this repository or in anything the client can see. This includes code,
comments, documentation, configuration, branch names, commits, issues, pull
requests, chat messages, and visible tool calls or output.

Only plain delivery and task identifiers may be shared from internal tracking.
For example, “Delivery `rounds`, task `restart`.” Keep repository names,
URLs, paths, skill names, project and session identifiers, and transcript
references private. Describe the product work and test results normally.

## Set up the client checkout

Create a relative symlink named `CLAUDE.MD` at the repository root pointing to
`AGENTS.md` and commit the symlink. On first setup, run `ln -s AGENTS.md CLAUDE.MD`
from the root. On repeat setup, verify `readlink CLAUDE.MD` prints `AGENTS.md`.
If `CLAUDE.md` already links to `AGENTS.md`, keep it and add nothing: the two
names are the same file on a case-insensitive file system.
If a regular file already exists there, preserve its instructions in `AGENTS.md`
before replacing it. The target belongs to this client checkout.

## Track the current session

When you start a delivery, rename the active chat to its plain delivery ID if
the chat host supports renaming. Update the title when you switch deliveries.
Keep the private session key stable. If renaming is unavailable, continue
recording the worked tasks in the same session. Record the nickname of the
account that holds the chat privately when you know it, and leave it out rather
than guess.

In the deliverable description README, link to the session that worked on it.
Use the host's existing client-accessible conversation URL for a client README.
Keep private tracking links inside the private delivery report. Record the
real chat URL privately when available and link every worked task so the
report can link the session record even when the host supplies no URL.
Keep links to earlier sessions when another session takes over.

Record a timestamped session history entry of `working` when work starts or
resumes. Once the final response has been delivered and work is waiting on the
user, record `awaiting_input`. Keep `working` through progress updates. If
the host exposes delivery only after the turn ends, use its completion hook
or record the observed event on resume. Use `unknown` if activity cannot be
confirmed. Refresh the reports after a transition.

Capture each turn once in the session's private `turns.csv`. Use the capture
helper to maintain `requests.idx`, which lists only the physical CSV line
numbers of user requests. Preserve the exact message, role and turn number.

## Describe the goal

For every private node you create or update, keep both fields short and to the
point: `desc` in at most about 40 words, and `statusDetail` in a short
paragraph of at most about 80 words.

- **`desc`** states the intended outcome. For a project or delivery, name the
  capability it will provide. For a task, name the result that would finish it.
- **`statusDetail`** states where that goal stands. Say what is possible now
  and, if it affects the plan, name the remaining gap, blocker or decision.
- **`summary`**, on a delivery, is one sentence of at most 30 words on what
  the delivery makes possible and where it stands. Reports show it in place of
  longer prose, so a run-on sentence defeats it.

Create a delivery only with the user's explicit approval. Add new work,
follow-ups, rulings and redos as tasks of the delivery whose outcome they
serve, rather than opening a numbered successor for the next round.

Apply the same rule to the overall collection, sessions and messages. A
session summarizes its goal and where the work stood at handoff. A message
annotation captures the request or decision and its disposition. Preserve
the original message verbatim.

For example, a rounds delivery could have `desc` “Let players play a series
of rounds” and `statusDetail` “Players can start another round. The score still
resets between rounds.”

Keep PR and issue details, links, branch names, commit IDs, implementation
steps and test logs out of both fields. Put supporting references and
verification evidence in private history notes. When updating an older
summary that reads like a work log, condense it to the current goal and outcome.
At handoff, keep the task state and its history in sync. Update a parent
summary when the goal it describes has moved forward or its outlook has changed.

## Before and after a product pull request

1. **Before opening the product PR**, set each task whose implementation is
   ready to submit to `awaiting_merge` in its private record. In its history,
   record what was tested, the readiness time, and the branch or commit. Refresh
   the affected delivery and project summaries and reports. Open a private
   tracking PR, merge it, and confirm the update is on the tracking default
   branch. Only then submit the product PR.
2. **During review**, keep those tasks in `awaiting_merge` while the change
   is ready and waiting. If changes are requested that require more work,
   return the affected tasks to `in_progress` and record the reason. If the
   PR closes unmerged, record whether the work has resumed or returned to
   the queue.
3. **After the product PR merges**, verify the merge on the intended target
   branch. Set each task fully delivered by that merge to `done`. Append the
   actual merge time, product PR reference and merge commit to its private
   history. Refresh the summaries and reports, then open and merge a second
   private tracking PR. Confirm the completed tasks are on the tracking
   default branch.

Keep all tracking operations and references private under the sharing rules
above. The product PR describes the product change and its tests.
