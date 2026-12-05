# Dependencies on station that resolve: what each target writes

**Status:** W3.2, written 2026-12-04 against sdkgen 4.60.0 (`3b14ad147`)
and station `0c4a2af`. The owner ruled the staged route on 2026-11-11
(D-2026-11-11-1). This note applies it target by target. For each target
it says which step the target is on, what the feature model writes, how
the adapter loads station, and what sdkgen has to change. Station's
first three changes in §5 land with this note. sdkgen's (§4) merged on
2026-12-05 as voxgig/sdkgen#605, with voxgig/sdkgen#614 for the elixir
test it generates, neither in a release yet. The feature model marks
the six dependencies optional since the same day, which is W3.2's exit
(§7). W3.6, W3.7 and W3.8's csharp, elixir and dart
parts brought §1's java, kotlin, rust, csharp, elixir and dart rows, §2
and §6 up to date on 2026-12-05. The live state is in
[`docs/plan/`](../plan/README.md).

The ruling's three steps, briefly:

1. **Optional.** A generated SDK does not require station. Its adapter
   loads station only when the feature initialises, and the feature is
   generated inactive.
2. **A git pin.** The port has a manifest that installs it from this
   repository at a revision.
3. **A registry.** Station is published where the language looks.

Its consequence for the feature model is that it stops writing a
registry dependency that does not resolve ([#31]).


## 1. The short answer

On 2026-12-04 station is on npm (0.5.0, and `-js` 0.5.0) and has the
`go/v0.5.0` tag. PyPI, RubyGems, Packagist, crates.io, NuGet, Hex,
pub.dev and Maven Central were queried and have no station package.

| target | what the feature model wrote before W3.2 | resolves | step after W3.2 | what it writes after W3.2 | how the adapter loads station |
|---|---|---|---|---|---|
| ts | `@voxgig/station` `>=0.5.0`, peer | yes | 3 | the same, as an optional peer | `require` in `init` (§3 fixes its types) |
| js | `@voxgig/station-js` `>=0.5.0`, peer | yes | 3 | the same, as an optional peer | `require` in `init` |
| go | `github.com/voxgig/station/go` `v0.5.0` | yes | 3 | unchanged | imported: Go links what it imports |
| py | `voxgig-station` `0.5.0` | no | 1 | nothing | `import` in `init` |
| rb | `voxgig_station` `0.5.0` | no | 1 | nothing | `require` in `init` |
| php | `voxgig/station` `0.5.0` | no | 1 | a `suggest` entry | `class_exists()` in `init` |
| elixir | `voxgig_station` `>=0.5.0` | where an application's `mix.exs` overrides it with this repository at a commit, with Hex installed to read the requirement it overrides (W3.8) | 1 | nothing | a remote call in `init`, made dynamic by §5 |
| java, kotlin | `com.voxgig:station` `0.5.0` | from the local repository, once `make install` fills it (W3.6); in kotlin only with `mavenLocal()` added | 2, since W3.6 | unchanged | imported |
| csharp | `Voxgig.Station` `0.5.0` | from a local feed, once `make pack` fills it and a `nuget.config` names it (W3.8); sdkgen writes none for an SDK (`sdkgen-29`) | 2, since W3.8 | unchanged | imported |
| dart | `voxgig_station` `>=0.5.0` | where `dependency_overrides` sends it to this repository at a commit (W3.8): in an application's pubspec, or in a `pubspec_overrides.yaml` in the SDK's own repository (`sdkgen-31`) | 2, since W3.8 | unchanged | imported |
| rust | `voxgig_station` `>=0.5.0` | where a `[patch.crates-io]` sends it to this repository at a commit (W3.7): in an application's manifest, or in a `.cargo/config.toml` in the SDK's own repository (`sdkgen-28`) | 2, since W3.7 | unchanged | imported |
| swift | `VoxgigStation`, from `github.com/voxgig/station-swift` | no | waits for W3.8 | unchanged | imported |
| perl, lua, c, cpp | nothing: the library is vendored | — | — | unchanged | vendored in the SDK |

So W3.2 fixes the three targets the fleet generates with a dependency
that does not resolve: py, rb and php. It also makes ts and js truly
optional, which the plan already said they were (§3), and moves elixir
to step 1. The compiled targets keep their names until their ports have
manifests (§6).


## 2. py, rb, php and elixir take step 1

A published SDK cannot carry a git reference in any of these four
ecosystems:

- PyPI refuses an upload whose metadata names a dependency by URL, and
  an extra is part of that metadata.
- A gemspec names a dependency by name and version only. A git source
  is a Bundler feature of the application's `Gemfile`.
- Composer reads `repositories` from the root package only, so a
  dependency's own `composer.json` cannot point at this repository.
  It could not take the `php/` subdirectory anyway.
- A package published to Hex carries only Hex dependencies.

So step 2 serves only an SDK that is consumed from its own repository,
and step 1 serves that SDK and a published one alike. That answers the
call W3.1 left open, whether "optional" is acceptable for py, rb and
php. Until step 3, step 1 is the only step that serves a published SDK
in those registries.

What step 1 means when the SDK runs:

- The SDK installs, imports and runs without station.
- The station feature is generated inactive (`config.options.active:
  false`), so its `init` runs only for an application that turns it on.
- `init` loads station then. The py, rb and php adapters already do
  that. elixir's calls station by name, which compiles with a warning
  when station is absent; §5 makes the call dynamic.
- The registration at load, which sdkgen 4.56.0 generates for py, rb
  and php, already skips when station is absent: py checks
  `importlib.util.find_spec`, rb rescues the `LoadError` for station's
  own path only, and php checks `function_exists`. php needs one more
  change, in §4.2.

An application that binds the SDK installs station itself. In python
pip installs it from this repository at a commit, since W3.3, in ruby
Bundler does, since W3.4, with sekreto and plugin from checkouts, in
php Composer does, since W3.5, from an archive of this repository,
with sekreto, plugin and struct from archives of theirs, and in elixir
Mix does, since W3.8, from this repository at a commit, taking
`elixir/` alone. Outside typescript, javascript, go, python, ruby, php,
java, rust, csharp, elixir and dart it is still a checkout of this
repository. The generated README says so (§4.3).


## 3. ts and js become optional peers

The plan and D-2026-11-11-1 say station is already optional in
TypeScript and JavaScript. It is not. A peer dependency is installed by
npm 7 and later unless `peerDependenciesMeta` marks it optional, and
that is why `tools/sdkgen.sh` installs the fixture SDKs with
`--legacy-peer-deps`. Marked optional, the version range still applies
when an application installs station, and npm no longer installs it for
one that never binds.

The ts adapter has a second dependency on station, in its types. It
declares `_binding: ReturnType<typeof featureBinding>`, with
`featureBinding` imported by `import type` from `@voxgig/station`. So
the SDK's own declaration file imports station, and two things fail once
npm stops installing it:

- the SDK's own `npm run build`, which compiles the adapter;
- an application that type-checks its dependencies' declarations
  (`skipLibCheck: false`, the default).

The adapter uses three methods of the binding: `PrePoint`, `PreDone`
and `PreUnexpected`. A local type with those three replaces the import,
and the `require` in `init` stays untyped, as it is in js. This change
is station's alone, and comes first.


## 4. What sdkgen changes

### 4.1 An optional dependency

One new field on a feature dependency, `optional: true`, means that the
SDK can use the library but does not require it. sdkgen's model already
admits it: a feature's `deps` entries are open, as swift's `url`
shows.

- `collectDeps` leaves an optional dependency out of what it returns.
  So every writer that reads it writes nothing for it, and the README
  components that count dependencies ("dependency-free") count none.
  A second helper returns the optional ones, for a writer that can
  name them.
- `Package_ts` and `Package_js` read feature dependencies themselves.
  For an optional one they write the peer entry and
  `peerDependenciesMeta: { <name>: { optional: true } }`.
- `Package_php` writes an optional dependency under `suggest`, which
  Composer shows and never resolves.
- `stationLibrary` does not change. An optional dependency is still
  active, so the registration fragment is still generated and still
  names the library.

A model that does not say `optional` gets what it gets today. An older
sdkgen ignores the field and writes the dependency as it does today, so
the feature model can say it before every SDK is generated on the
release that reads it.

### 4.2 php registers whatever order Composer loads the files in

php's registration fragment says that Composer loads station first, "as
a dependency of this package". Once station is only suggested, nothing
orders the two packages: Composer sorts autoload files by dependency,
and between packages that do not depend on each other the order is its
own. When the SDK's file loads first, `function_exists()` misses, and
the SDK never registers.

The fix has two halves:

- sdkgen's fragment registers as it does when `provide` exists.
  Otherwise it leaves its slug and factory in a pending list,
  `$GLOBALS['voxgig_station_pending']`.
- Station's php port, when its autoload file loads, registers every
  entry in that list and empties it.

With station absent, the list holds one entry and nothing reads it.
Both halves are safe alone: with only station's half, the list is
always empty, and with only sdkgen's half, an SDK that loads first is
not registered, as today.

### 4.3 The README says which step its language is on

The ruling asks each target's README to say which step its language is
on. `ReadmeStation` holds what each station port offers as facts per
target, and this is one more: whether station is a dependency of the
SDK (go, and the compiled targets while they keep their names), an
optional one the application installs from a registry (ts and js), or
an optional one the application installs from a checkout (py, rb, php
and elixir). Two sentences change with it:

- php's bootstrap text, which says Composer loads the station library
  "this package depends on";
- the elixir adapter's header comment, which is station's and says the
  SDK's `mix.exs` depends on the hex package.


## 5. What station changes

- The ts adapter takes a local type for the binding (§3).
- The elixir adapter names `Voxgig.Station.Adapter` by a module name
  built at run time and calls it through `apply/3`, so the SDK compiles
  without a warning when station is absent. An application that turns
  the feature on without station still gets an error from `init`, as it
  does in ts, js, py and rb.
- The php port registers what the pending list holds (§4.2).
- Once sdkgen has §4, the feature model marks the ts, js, py, rb, php
  and elixir dependencies `optional: true`. The compiled targets keep
  theirs. Done on 2026-12-05.
- `station.md` §9 item 2 said the feature model writes a peer
  dependency for ts and js and a prod one elsewhere. It was revised
  with that commit.


## 6. The compiled targets wait for their manifests

java, kotlin, csharp, dart, rust and swift import station when the SDK
compiles, so the SDK cannot be built without station, whatever its
manifest says. Dropping the registry name would trade a failure to
resolve for a failure to compile, and lose the clearer of the two
errors. They keep their names until each port's manifest work gives
them a step:

| target | what it waits for | then |
|---|---|---|
| java, kotlin | W3.6, done: `java/pom.xml`, which `make install` puts in the local repository with sekreto, plugin and struct, each from an archive at a commit | Maven Central, or a git pin through a build service, as the owner chooses. A kotlin SDK's Gradle build reads Maven Central alone, so it needs `mavenLocal()` added until a project can declare another repository (`sdkgen-27`) |
| rust | W3.7, done: sekreto from git and struct from crates.io, with a `[patch]` that supplies plugin to sekreto's crates. `rust/README.md` gives an application that `[patch]` and the `[patch.crates-io]` that sends `voxgig_station` to this repository at a commit | crates.io, which takes only crates.io dependencies, so not before sekreto and plugin are there (`plugin-12`). Until sdkgen can write the tables (`sdkgen-28`), an SDK's own repository builds with them in a `.cargo/config.toml` |
| csharp | W3.8, done: `make pack` builds `Voxgig.Station` from archives at a commit, with sekreto's and plugin's assemblies inside, into a folder an application's `nuget.config` names as a feed | nuget.org, which takes no git reference. The package needs no other feed, as it carries sekreto and plugin, but a package of each (`sekreto-12`, `plugin-13`) would let it name them instead. Until sdkgen writes a `nuget.config` (`sdkgen-29`), an SDK's own repository builds with one added by hand |
| dart | W3.8, done: `dart/README.md` gives an application a git dependency on this repository at a commit, with `path: dart`, and the same entry under `dependency_overrides`, which replaces the SDK's requirement | pub.dev, which refuses a package with a git dependency, so a published SDK cannot carry the entry. Until the language pack writes a `pubspec_overrides.yaml` (`sdkgen-31`), an SDK's own repository resolves with one added by hand |
| swift | W3.8 | SwiftPM needs a package at a repository's root, so a repository of its own or a registry |

Java and C# could load station by reflection and so take step 1. That
would be a new decision, outside the ruling, and is not taken here.


## 7. Order

1. This note, with the register corrected: sdkgen-7 is released in
   sdkgen 4.56.0, so W3.10 is no longer blocked.
2. Station's half that needs no sdkgen release: the ts adapter's type,
   elixir's dynamic call and php's pending list. Each is safe with
   every sdkgen in use.
3. sdkgen: §4.1 to §4.3, in one pull request with its tests. It reaches
   generated SDKs in sdkgen's next release. Merged on 2026-12-05 as
   voxgig/sdkgen#605. An elixir SDK then names no station, and the
   station test sdkgen generates for it called the adapter all the
   same, so voxgig/sdkgen#614 runs that test only where station loads.
4. Station's feature model marks the six dependencies optional. An
   sdkgen without §4 writes them as it did before, so this waits only
   for §4's merge, and takes effect in each SDK generated on the release
   that carries it. Done on 2026-12-05.
5. The fleet's SDKs take it when W3.13 regenerates them.

The exit of W3.2 is step 4: no target the fleet generates writes a
dependency that does not resolve. The compiled targets' dependencies
resolve with W3.6 to W3.8.


## 8. What this does not do

- It publishes nothing and pins nothing. Registries and git pins are
  W3.3 to W3.8.
- It does not make the station feature apply only to targets that have
  a station port. That is sdkgen's applicability change, which the
  owner has shelved. No target without a port has a dependency here.

[#31]: https://github.com/voxgig/station/issues/31
