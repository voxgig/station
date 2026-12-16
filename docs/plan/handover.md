# Handover: W8.4 part way through

Written on 2026-12-16 by a session that stopped after W8.4's third
part. `status.md` stays the place to start. This file adds what a
status file does not hold: what is in flight, what the first three
ports taught, and how this session's container was set up. Once its
pull requests have merged and its lessons are in `status.md`, delete
this file, as W2.19's handover was deleted.

## 1. In flight

W8.4's python and ruby parts are merged, as voxgig/station#208
(`88ce328`) and voxgig/station#209 (`f5f42ca`).

Its php part is the one in flight. It is in the pull request that
brings this file, from station's `claude/awesome-cori-nhk8hg` branch:
commit `89c1661`, with this file's commit on top of it.

- Merge it once its five checks pass and no P1 finding is open, as
  "How a session lands an item" in `status.md` says.
- In the next part's commit, change the W8.4 row's "**php** is done,
  in the pull request that carries this row" to "merged on <date> as
  voxgig/station#<n> (`<sha>`)". The php and ruby parts did the same
  for the part before each.

## 2. Next: java, then the rest of W8.4

The order is the adoption note's §5
(`docs/design/station-plugin-adoption.md`): java, perl, rust and c;
then csharp, for its grammar and ladder; then cpp, with plugin
vendored; then swift, dart, elixir and lua; then W8.5, the documents.
One port to a pull request.

java was read but not started:

- **The grammar** is `Station.checkInstanceName` and
  `checkInstanceTag`, over `REF_NAME_RE`, `REF_TAG_RE` and `REF_MAX`.
  They become `voxgig.plugin.Plugin.checkName` and `checkTag`.
  `NAME_RULE` and `TAG_RULE` stay, with station's wording.
- **The order** is `Feature.resolveorder`. It becomes
  `Plugin.resolveOrder(List<Order.Binding>, null)`, where
  `new Order.Binding(ref, pos, block)` takes a `double` position. java
  reads a band as `((Number) raw).intValue()`, else `defaultband(name)`,
  so its bands are integers already. A cycle arrives as
  `voxgig.plugin.PluginException` with code `plugin_order_cycle` and
  the stuck refs in its details' `cycle`.
- **The ladder** is `Profile.shallow` and `Profile.resolveProfile`. It
  becomes `Plugin.resolveOptions`. `Shape.checkKeys` is private, and
  the profile needs it first. plugin's java `Types.copy` copies maps
  and lists only and passes any other object through, so a
  code-supplied block keeps its objects.
- **The dependency.** `java/pom.xml` names `sekreto-java` and
  `struct-java`, and sekreto's pom names `com.voxgig:plugin-java`
  0.2.0, which `java/deps/plugin/pom.xml` builds from `PLUGIN_HOME`.
  Station's pom gains it directly. The rest is in place already:
  - the install block in `java/README.md` fetches plugin at `8605cdc`,
    and `tools/java-install-check.py` checks that its jar loads;
  - `make build` compiles against sekreto's `java/build/classes`,
    which holds plugin's classes.

  So the README's account of which pom names plugin is what changes.
  plugin's `java/src` is one tree, `b0e8dda`, at `java/v0.2.0`,
  `8605cdc`, `2202a61` and `java/v0.3.0`.

## 3. What the first three parts settled

These hold for every port still to go.

- **Features go to plugin as positions, not names.** Each is `f<i>`,
  and a constraint maps to the position of the feature it names, if
  present. ruby's and php's plugin read a name outside the ref grammar
  as itself, and match a constraint by a ref's name part, so a
  constraint naming `cache` would also catch `cache$eu`. Positions
  stop that. The test case is `cache$eu`, then `log` with
  `before: cache`, then `cache`, which must order
  `[cache$eu, log, cache]`.
- **Bands go as ranks wherever a band may not be an integer.** plugin
  reads only an integer band, and any other number as 0. Count the rank
  by value. A rank keyed by the band breaks: a Ruby hash tells `0`
  from `0.0`, and a PHP array key truncates a float. Each feature keeps
  its own band in the result. The band test orders `cache` (-3), `log`
  (0), `flat` (0.0), `trace` (0), `retry` (0.5), `station` (100),
  `test` (200) and `far` (1e12), in that order.
- **A cycle stays station's**: `station_feature_order`, "feature
  ordering constraints form a cycle among [...]", with the names
  sorted. Any other plugin error is raised again as it came.
  `check_pin` stays station's.
- **The ladder** is plugin's `resolve_options` with `ref`, the block
  shape and `profile` (`''` for `default`). Its `doc` holds `default`
  (the base `api` blocks), `instance` (the base `sdk` blocks, for an
  instance only) and `profile.<name>`, which holds the same two from
  the overlay. A block value goes as `{options: v}`, and a value that
  is not a map is dropped. The shape marks `options`, `policy`,
  `agent` and `feature` `{$MERGE: replace}`. The key check runs
  first, and fails `station_instance_api` with its faults joined by
  `; `. plugin's errors become `station_instance_api` with plugin's
  message. The api report is the ladder for the api's slug, and each
  sdk ref's is the ladder for that ref, then the block defaults.
- **Five tests, as go's**:
  - a name outside the ref grammar orders, and a cycle is reported in
    station's terms;
  - a band orders by its value and keeps it;
  - a code-supplied block reaches the SDK as given;
  - a profile resolved without validation refuses a key no ref can be;
  - every map-valued block key in the config shape replaces, and only
    those.

  Then the deliberate breaks that apply to the port, each applied, run
  and restored by a script. Each must fail the suite:
  - raw names handed to plugin;
  - a band sent as its integer part;
  - a band kept as its rank;
  - an option deep-copied;
  - the key check dropped;
  - a key dropped from the shape;
  - a key added to the shape;
  - a cycle left as plugin raised it;
  - bands ranked by a keyed map.

  A break nothing notices means a missing test: ruby's first run
  missed raw names until the first test gained `cache$eu`.
- **The dependency is declared as sekreto declares plugin, so one copy
  serves both.** python names it by git URL, unpinned, since pip
  refuses two URLs for one package (`sekreto-2`). ruby's gemspec names
  it, and the application's Gemfile already takes it by path. php's
  `composer.json` names it, and station loads it through sekreto
  (`php/src/Plugin.php`). A generated SDK's sekreto requires the
  plugin the SDK carries, by path, and PHP cannot define a function
  twice.
- **Each part's documents**:
  - the W8.4 row in `progress.md`, which gains a paragraph for the
    port and marks the part before it merged;
  - `status.md`: the snapshot, the checks, "In flight", the first
    item to pick up, and "Recently settled";
  - `upstream.md`: plugin's row and the port's own row;
  - plugin's paragraph in `AGENTS.md`;
  - the adoption note's status line;
  - the port's `README.md`.
- **Each part's checks**:
  - the port's whole suite;
  - the breaks;
  - the port's install check, where it has one;
  - `make comments comments-test version-check omni-isolation
    vendor-check`;
  - `for p in docs/plan/patch/*.patch; do git apply --check "$p";
    done`.

## 4. How this container was set up

- **Sibling checkouts** sat in `/home/user/voxgig`, named by
  `OMNI_HOME`, `SEKRETO_HOME`, `PLUGIN_HOME` and `STRUCT_HOME`:
  - omni at `dcbab7a`;
  - sekreto at `32b83ac`, CI's pin;
  - plugin at `2202a61`, its 0.3.0 release (`main` is `f85d93d`);
  - struct at `d0bad399`.
- **Toolchains not in the image**: dart in `/opt/tc/dart-sdk`, .NET in
  `/opt/tc/dotnet` (with `DOTNET_ROOT`), and swift 6.4.3 in `/opt/tc`.
  elixir 1.18.4 was unpacked into the session's scratch directory. A
  new container may have none of them, so check with `command -v`.
- **GitHub archives need the repository attached.** `make
  php-install-check` downloads archives of sekreto, plugin and struct,
  and so do java's and csharp's checks. Here the proxy answered 403
  ("GitHub access to this repository is not enabled for this session")
  until voxgig/plugin, voxgig/sekreto and voxgig/struct were attached
  with push access. A plain `git clone` of them works without that.
- **Leave `/home/user/plugin` and `/home/user/sekreto` empty.** php's
  and sekreto's loaders search those paths, so a checkout there can
  change which copy a test loads.
- **The breaks and the version and omni gates edit the tree while they
  run**, so edit nothing until they finish. The omni gate's self-test
  briefly adds `"voxgig/omni"` to `php/composer.json`.

## 5. Waiting on others

`status.md`'s "Blocked on a human" holds what needs the owner,
including D-2026-12-16-1, which is proposed and awaits sign-off, and
the 17 workflow patches, which all still apply. Besides those:

- voxgig/station#67 tracks work W4.2 finished, and can be closed by
  hand.
- `sdkgen-34`, `sdkgen-35`, `sdkgen-36`, `sekreto-13`, `sekreto-14`,
  `sekreto-15` and `plugin-14` are in `upstream.md` as NOT FILED.
- 43 rows of `progress.md` still say "the pull request that carries
  this row" for parts that have since merged. php's is the 44th, and
  is still true.
- voxgig/station#202's description names sdkgen 4.73.0, but the run
  used 4.60.0.
