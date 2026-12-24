# Taking voxgig/plugin: what each port replaces

**Status:** W8.1, written 2026-11-30, measured on the canonical at
`51c2eb3` against `@voxgig/plugin` 0.2.0. W8.2 took the canonical's ref
grammar and feature order onto the library on 2026-12-02, and W8.7 its
option ladder on 2026-12-14, on plugin 0.3.0 (§3.3). W8.3 put go on all
three on 2026-12-04; javascript's two wait on its CI lane linking
plugin-js. W8.4 put python, ruby, php, java, perl, rust, c, csharp,
cpp and then swift on all three on 2026-12-16, and dart, elixir and
lua on 2026-12-17: all thirteen others. W8.5 brought the documents
that said station builds natively up to date the same day. The owner
ruled on 2026-11-11 that station's ports replace
their native implementation of what plugin defines with plugin's port
of their language (D-2026-11-11-4). This note says what that replaces,
what stays station's, what it costs, and the order the ports go in.
W8.2 onwards does it. The live state is in
[`docs/plan/`](../plan/README.md).

[`station-and-plugin.md`](./station-and-plugin.md) is the agreed model
between the two designs, and §n below refers to it. This note does not
change the model. It only says which half of it moves into the library.


## 1. The short answer

Three pieces of station are plugin's, and nothing else is:

| piece | plugin's function | ports that carry it natively | in the canonical |
|---|---|---|---|
| the ref grammar | `checkname`, `checktag` | all but dart, elixir and lua | 16 lines out, 3 in |
| the feature order | `resolveorder` | the eleven full ports | 52 lines out, 14 in |
| the option ladder | `resolveoptions` | all sixteen | 15 lines out, 33 in |

The eleven full ports are typescript, javascript, python, go, rust,
ruby, java, php, perl, c and cpp. csharp and swift lack the `config`
and `feature` sections, so they carry no order resolver. dart, elixir
and lua lack `instanceref` as well, so they carry no ref grammar either.

The fourth C4 section, `lifecycle`, has no counterpart in station.
Nothing is replaced there (§3.4).

Measured on the canonical, swapping all three for plugin's left every
test unchanged (§4.1). It removed 83 lines of source and added 50.


## 2. Method

The measurement is a working change, not an estimate. On a scratch copy
of `main` at `51c2eb3`, the typescript port was changed to call plugin
for all three pieces, and its whole suite ran before and after:

- the unit suites, unchanged;
- the station corpus, all eleven sections, through the sibling omni;
- C4, plugin's corpus run against station, with `STATION_REQUIRE_C4`
  set so that it runs rather than skips;
- the comment gate.

Plugin came from npm at 0.2.0, as the typescript port already takes it
for extensions. The C4 corpus came from plugin's `main` at `8605cdc`.
Its `spec/plugin.json` is the same file as at the `typescript/v0.2.0`
tag, `721de3a`, since what changed on `main` after the release is
comments and documents. So the corpus and the library agree.

The change itself is not merged here. W8.2 starts from it.


## 3. What a port replaces

### 3.1 The ref grammar

Station's name and tag rules are a copy of plugin's: the same two
regular expressions, the same 1024-character bound, the empty tag
allowed. In the canonical they were two functions in `Station.ts`, and
now they are two aliases:

```ts
export const checkInstanceName = checkname
export const checkInstanceTag = checktag
```

Station keeps its own error, `station_instance_api`, and its own
wording. `checkref` still splits the ref and raises station's error,
since plugin's `parseref` raises plugin's. The C4 suite's map from
`plugin_bad_name` and `plugin_bad_tag` to `station_instance_api` stays
as it is.

`refapi`, the name half of a ref, stays station's. It runs on keys that
have not been validated yet, and plugin's `parseref` raises on those.

### 3.2 The feature order

Station's resolver and plugin's are the same algorithm: Kahn's, taking
the lowest band first and then the declared position, with a constraint
on an absent feature satisfied vacuously. Station's becomes a call to
plugin's. Station still supplies what plugin does not know:

- **The default bands.** `test` is 200, `station` 100, every other
  feature 0. Station puts each into the binding's `order.band` unless
  the feature declares its own.
- **The error.** A cycle raises plugin's `plugin_order_cycle`. Station
  raises `station_feature_order` in its place, with the same sorted
  list of names it gave before.
- **The pin.** `checkpin` stays. Station's pin is "innermost, but
  immediately outside the base transport". Plugin's pins move a name to
  the first or the last place, so `innermost` would put `station` after
  `test`. The bands already place `station` there, and `checkpin`
  refuses any constraint that moves it.

### 3.3 The option ladder

This is the one piece where the adapter is longer than what it
replaces. Station merges a block shallowly, one key at a time: an
overlay's `policy` replaces the base's whole, so an egress allowlist
cannot widen by merging. Plugin merges maps deeply unless the shape
says otherwise. §2.5 settled how the two meet, and the spike follows
it. Plugin's options for an instance are station's whole block, and the
block's shape declares each map-valued key `replace`:

```ts
const BLOCK_SHAPE = {
  options: { $MERGE: 'replace' },
  policy: { $MERGE: 'replace' },
  agent: { $MERGE: 'replace' },
  feature: { $MERGE: 'replace' },
}
```

Each `api` block becomes plugin's `default.<name>`, each `sdk` block
its `instance.<ref>`, and the overlay profile plugin's profile overlay.
`resolveoptions` then walks levels 3 to 6 of the ladder in §3.2's
order. `feature` replaces here because the block's own `feature` key
always has. The feature merge proper is a separate step (§3.5).

Station's semantics held under it. An api-level `active: false` still
disables its instances, since `active` is an ordinary key of the block.
An overlay's `policy` and `agent` still replace the base's.

The adapter is 33 lines against the 15 of the shallow merge it
replaces. In exchange, the ladder is plugin's, and C4's `config`
section tests one implementation rather than two.

**W8.2 found why the ladder waits.** Plugin copies what it merges, and
its typescript and javascript ports copy every object as a plain map.
Station's shallow merge hands the SDK each block value as given. So
under `resolveoptions`, a class instance in a code-supplied block
reached the SDK as a plain object without its methods, and a `Date`
stopped being one, where struct's `merge` keeps both in an SDK built
directly. Every test configures with JSON, so the measurement above
could not see it. Plugin's python and go ports copy only their
language's maps and lists, and keep anything else as given. By ruling
(D-2026-12-02-1), the ladder moves to W8.7, after plugin's typescript
port does the same and is released (`plugin-8`). A canonical test now
pins the SDK receiving such a value as given. Plugin 0.3.0 keeps such a
value as given in every port, and W8.7 put the ladder on it with that
test passing.

### 3.4 Lifecycle: nothing to replace

Station's SDK instances have no lifecycle of plugin's kind. A Station
constructs an SDK and keeps it, and it cannot unload one. All fourteen
of C4's `lifecycle` groups are skipped for that reason, and they stay
skipped.

Station's extensions already live on plugin's host (W8.6). Putting SDK
instances on a host too would bring runtime deactivation, one of the
mechanisms §1 names as missing from station's own design. That is a
new capability rather than a replacement, so it is outside W8. Whether
to build it is for the owner.

### 3.5 What stays station's

§3.3 of the joint document lists what station keeps: the credential
scan and sekreto's `validname()`, the descriptor, the placeholder, the
registry, the event stream, `feature.station` reserved by name, and
the closed block grammar. The spike adds four:

- **`checkpin`**, for the reason in §3.2.
- **The feature merge.** Station merges a feature's options from six
  places: the profile-wide `feature` map, the `api` block and the `sdk`
  block, each in the base and in the overlay. Plugin's ladder has no
  level for the overlay's profile-wide map, which falls between
  plugin's levels 4 and 5. So `featuresources` and `mergefeatures`
  stay as they are.
- **The block defaults**, applied after the merge, never per layer
  (§2.6). Plugin's shape defaults sit at level 1, which would do for
  `active: true`. They cannot hold `feature: {}`, because a key with a
  `$MERGE` directive takes no default.
- **The profile's secret providers and `checksecrets`**, which plugin
  has no notion of.


## 4. What it costs

### 4.1 Measured on the canonical

| | before | after |
|---|---|---|
| typescript source | — | 83 lines out, 50 in |
| suite | 210 tests: 190 pass, 20 skipped | the same, and the same 20 skipped |
| station corpus | eleven sections pass | eleven sections pass |
| C4 | 144 pass, 0 divergences, 128 skipped | the same |
| comment gate | clean | clean |

No test changed. The source shrank by 33 lines net: the ref grammar by
13, the order resolver by 38, while the ladder grew by 18.

Five cases outside both corpora were run against the old and the new
resolver. Four behave the same: an api-level `active: false`, an
overlay `policy` that replaces, an overlay `agent` that replaces, and a
key written `stripe$`. One does not:

- **An `sdk` key that is not a valid ref**, such as `"bad key"`. Station
  accepted it, and no SDK could ever connect under it. Plugin refuses
  it, and its own error, `plugin_bad_name`, escapes station unmapped.
  W2.16 refuses it first (§6).

The `stripe$` case behaves the same because it is wrong in both, and
W8.1 found it. The key survives as written, so
`station.sdk('stripe$')` builds from the block. But the instance then
registers under the canonical `stripe`, where no block is found. So the
block's `base` and `options` reach the SDK while its `secret` does not:
measured on `main`, a block naming `custom.apikey` bound with the
default `stripe.apikey`. `station.sdk('stripe')`, and `connect()` with
either spelling, do not find the block at all. The javascript port
does the same, so this is not typescript's alone, and W2.16 settles it
in every port (§6).

### 4.2 For the other ports

Every port removes the same pieces, in the measure it has them. In the
canonical the native resolver was 65 lines and its adapter is 25. In
the other full ports the resolver runs from about 70 to 165 lines,
helpers and comments included (javascript 85, python 76, go 116, rust
123, ruby 68, java 142, php 133, c 165, cpp 118), against an adapter of
about the canonical's size. So every full port shrinks. When their
turns came, python, ruby and php did, by ten to thirteen lines, and
java, perl and rust grew by twenty to thirty, their adapters' comments
included. c grew by some three hundred: its adapters cross between two
value models, keep a leaf out of plugin's, which holds a number as a
double, and keep plugin's answers, since its C host frees nothing a
call allocates (§5). csharp
and swift replace the grammar and the ladder, which nets out to little.
csharp grew by some fifty in the event: it had an order resolver to
replace by then, which shrank, and its ladder lays each block in
plugin's own kind of map (§5).
cpp grew by sixty-five: its adapters cross between two value models
and keep a leaf out of plugin's, as c's do, and it keeps no answer,
since plugin's C++ port frees a value when the last holder lets go.
swift grew by fifty-eight: it too had an order resolver to replace by
then, its grammar shrank by sixteen, and its ladder crosses each block
into plugin's value and back.
dart, elixir and lua replace only the ladder, which adds a few lines.
dart grew by twenty-six in the event: it too had a grammar and an
order resolver to replace by then, its grammar shrank by sixteen, and
its ladder hands each block to plugin as it is.
elixir grew by forty-four, for the same reasons, and carries five of
plugin's modules besides, renamed, which are plugin's code and not
counted (§4.3).
lua grew by eighty-five: it too had a grammar and an order resolver to
replace, and its ladder crosses each block's maps into plugin's and
back. It carries four of plugin's modules inside itself, which are
plugin's code and not counted (§4.3).

What a port adds is the dependency, and for eleven ports it is already
there. sekreto's core is built on plugin in every language, so each
port that takes sekreto already builds with plugin: typescript,
javascript, python, go, rust, csharp, ruby, java, php, perl and c.
Taking it directly adds nothing to those builds. swift took no
sekreto then, and elixir, lua and cpp take only the copy a generated SDK
carries with its `secrets` feature, so for them plugin is a new dependency,
found the way their language finds a sibling checkout. The copy of
sekreto swift's package has carried since (W7.4) is built on the target
that holds plugin. dart's package
carries a copy of sekreto's Dart port, which pub cannot fetch, and of
plugin's Dart library beside it, which that port imports, so its build
already holds plugin. Station's dart imports that copy too, and adds
nothing. elixir's library carries five of plugin's modules itself,
under its own names, and declares nothing (§4.3). lua's module carries
four of plugin's modules inside itself, and declares nothing (§4.3).

### 4.3 Two copies of plugin

Two installs can carry plugin twice, because sekreto's releases still
take plugin's 0.1 line:

- **typescript** already does. Station takes `@voxgig/plugin` `^0.2.0`
  for extensions, and `@voxgig/sekreto` 0.3 takes `^0.1.3`, so an
  install holds 0.2.0 and 0.1.7 (`sekreto-7`).
- **javascript** will. `@voxgig/sekreto-js` 0.2.1 takes
  `@voxgig/plugin-js` `^0.1.6`, which does not admit 0.2.0.
- **go** will not, since the module graph keeps one version. It lifts
  sekreto's requirement from a pseudo-version of 2026-09-01 to
  `v0.2.0`, and sekreto's Go code then builds against `v0.2.0`. W8.3
  checks that first.

The two copies never exchange a value. Station's resolvers run on its
copy and sekreto's providers on theirs, and station recognises
sekreto's errors by sekreto's own class. One copy follows when sekreto
releases on plugin 0.2.

swift's build carries plugin twice for another reason. A generated SDK
with `secrets` builds the plugin its sdkgen vendors as a target named
`VoxgigPlugin`, and SwiftPM takes one target of a name in a build, so
station's copy is the target `VoxgigStationPlugin`. These two exchange
no value either. One copy follows when plugin's Swift port is a package
both can name (`docs/plan/upstream.md`, `plugin-18`).

elixir's application holds plugin twice where its SDK has `secrets`.
That SDK carries plugin's whole elixir port under plugin's module
names, and Mix refuses a release in which two applications define one
module, so station's copy of the five modules it calls is renamed into
`Voxgig.Station.Plugin`. These two exchange no value either. One copy
follows when plugin's elixir port is a package both can name, or when
every SDK with station carries it (`plugin-19`, `sdkgen-34`).

lua's application holds plugin twice where its SDK has `secrets`.
That SDK carries plugin's whole lua port as `feature.secrets.plugin`,
and its rockspec installs station's payload as one module, so
station's copy of the four modules it calls lives inside that module,
where no `require` reaches it. These two exchange no value either. One
copy follows when every SDK with station carries plugin
(`sdkgen-34`).

### 4.4 Against the earlier estimate

§2.1 put the cost at about 800 lines more per language than the native
code replaced. That figure assumed station would carry plugin's core,
about 1200 lines, in every language itself. Plugin now ships that core
in all sixteen, so station carries only adapters, and the canonical
came out 33 lines smaller.


## 5. The order of the ports

1. **typescript** (W8.2). Measured here.
2. **javascript and go** (W8.3). Plugin is released for both:
   `@voxgig/plugin-js` 0.2.0, and the tag `go/v0.2.0`.
3. **python, ruby, php, java, perl, rust and c**, in that order
   (W8.4). Full ports whose builds already carry plugin through
   sekreto, in `station.md` §2.2's tiers: tier A first, then rust in B
   and c in C. For c that held for the port's own build alone. Its
   sdkgen-station payload is built env-only in an SDK with no `secrets`
   feature, and compiled no plugin, as item 5 says of cpp. So the
   payload carries the five files of plugin's C host that station
   calls, and compiles them only where the SDK compiles none. The C
   host also holds what each call allocates until the process ends, so
   c asks it each ordering question once and keeps the answer
   (`docs/plan/upstream.md`, `plugin-16`).
4. **csharp** (W8.4). It carries plugin through sekreto, and replaces
   the grammar and the ladder. By its turn W4.2 had given it the
   `config` and `feature` sections, and an order resolver with them, so
   it replaced all three. plugin's C# port reads a map only as its own
   sorted map, where station's are the maps sekreto's parser makes. So
   a block goes laid in one of plugin's, with its values as they are,
   and plugin hands each back as given.
5. **cpp** (W8.4). A full port, but plugin is new to its build. It is
   vendored the way c vendors sekreto. A generated SDK with `secrets`
   compiles plugin's C++ port under sekreto's, but one without it
   carries none, so the library cannot lean on that copy.
   In the event the port vendors none: its Makefile compiles the
   checkout, as c's does, and the sdkgen-station payload carries the
   five pairs station calls, with a `kinds.mk` that has an SDK compile
   them only where its `secrets` build compiles no plugin. The cost is
   the one this item foresaw and did not price. plugin's C++ port is
   sources, and station's was one header, so an SDK with station and
   without `secrets`, which an application compiled as headers alone,
   now has an archive to link (`docs/plan/upstream.md`, `plugin-17`
   and `sdkgen-37`).
6. **swift, dart, elixir and lua** (W8.4). Plugin is new to the swift,
   elixir and lua builds; dart's already carries plugin's Dart library,
   vendored beside its copy of sekreto's.
   Each should take plugin when it takes the `config` and `feature`
   sections it lacks (W4), so that none writes an order resolver only
   to delete it. W4.2 landed before W8.4 reached them, so each now
   carries one to replace, as csharp did.
   In the event swift's manifest builds plugin's sources as a target of
   its own package, through a link to a checkout, as plugin's Swift
   port has no manifest (`docs/plan/upstream.md`, `plugin-18`). The
   target has a name of station's own, since a generated SDK with
   `secrets` builds the plugin it vendors under plugin's (§4.3).
   dart's package carried plugin's Dart library already, and station's
   three pieces import that copy, so the package gains nothing
   (`docs/plan/upstream.md`, `plugin-14`). elixir's library carries
   the five modules of plugin's elixir port it calls, renamed, as Hex
   has none and an SDK with `secrets` carries the port under plugin's
   names (§4.3). lua's module carries the four modules of plugin's lua
   port it calls inside itself, as a generated SDK's rockspec installs
   station's payload as one module, and an SDK without `secrets`
   carries no plugin (§4.3).

Each port's step re-runs its own corpus. Only typescript runs C4.


## 6. What W8.2 settles

**First, W2.16, in every port with a ref grammar.** Each key must be what its map is
keyed by: an `sdk` key a canonical ref, and an `api` key a name. Any
other is refused, with `station_instance_api`, naming the key: `"bad
key"` because it is no ref, and `stripe$` with the canonical spelling
to write instead. Canonicalising silently would let `stripe`
and `stripe$` in one map collide, so refusal is the safer of the two.
It ends the half-applied key of §4.1, which javascript shares with
typescript, so it is a defect in released code rather than part of the
adoption. It goes canonical first with a case in the station corpus,
like every W2 item. Once it lands, plugin is never handed a key it
would refuse.

The spike is then the starting point, and three things finish W8.2:

1. **No plugin error escapes.** Every call into plugin maps its codes
   to station's, with a test at each call site.
2. **A guard on the block shape.** A test asserts that every map-valued
   key a block may hold, read from `spec/config-shape.json`, has a
   `$MERGE` directive. A new map key without one would merge deeply,
   which is the widening §2.5 exists to prevent.
3. **CI pins plugin.** The C4 checkout floats today on purpose, because
   C4 tested station's own code. Once the library decides the
   behaviour, the checkout should be the tag of the release the
   canonical installs. That is a workflow change, so it goes to `main`
   as a patch.

W8.2 landed the grammar and the order with the first and third. The
second belongs to the ladder, and moved with it to W8.7 (§3.3), which
landed it and moved the third's pin to 0.3.0's tag.

After W8.2, C4 answers a different question, as D-2026-11-11-4 said it
would: whether station drives the library correctly. Its `ref` section
then mostly tests plugin through station's aliases. Its `config` and
`order` sections test station's adapters: the block shape, the bands
and the mapped errors. Its skip list does not change, because station's
semantics do not.


## 7. D-2026-11-11-4's two conditions

The ruling named two findings that would reopen it.

- **A port where the library cannot replace the native code without
  changing behaviour the corpus pins.** None in the canonical: both
  corpora pass unchanged. The one change found is in behaviour no
  corpus pins (§4.1), and W2.16 pins it in every port before W8.2. Each
  later port meets this question again in its own step.
- **A measured cost far from §2.1's estimate.** It is far from it, on
  the side that supports the ruling: 33 lines fewer in the canonical,
  against 800 more estimated, and no new dependency in the eleven
  ports that take sekreto.

Plugin's own item 3.1 asks for an extraction against a working station.
This measurement is its ref, config and order half: plugin's code took
the place of station's working implementation with no corpus change.
Its other half, plugin's `FeatureHost` run against a generated SDK, is
not exercised here.
