# Workflow patches

GitHub refuses a change under `.github/workflows/` pushed by a token
without the `workflow` scope, and a session's token has no such scope.
So a workflow change is not pushed. It is written as a patch against
`main`, and the patch file is committed to `main` itself, in this
directory, for a maintainer to apply.

**The patch file goes on `main`.** That is where the maintainer looks
for it. The first one was written into voxgig/likeness, and then onto a
session's branch here, and was on station's `main` in neither case.

A patch is cut from `main`, never from a feature branch, so that it
applies to what the maintainer has checked out.


## Applying one

```sh
git switch main && git pull --ff-only
git am docs/plan/patch/<file>.patch
# run the checks its row lists
git push                         # with a token that has the workflow scope
```

Then delete the patch file, drop its row below, and move its item's row
in [`../progress.md`](../progress.md).


## Pending

| patch | items | what it does | checked |
|---|---|---|---|
| `proxy-ci-lane.patch` | W5.1 | Adds a `proxy` job to `build.yml`, beside `versions`: it checks out sekreto at the pinned revision and plugin unpinned, runs `make -C station/proxy build vet test`, then `make -C station/proxy build-clean` with no workspace. | 2026-11-12, on the commit that made the proxy build: `git am` on a clean checkout, actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, and both of the job's steps run in CI's directory layout against sekreto `32b83ac` and plugin `8605cdc`, all clean. Apply it once that commit is on `main`. Re-checked 2026-11-13 on `main` at `4fe4700`: it still applies, alone and with `fixtures-ci-lane.patch` in either order, actionlint 1.7.12 passes over the result, and the job's steps pass on that tree with W2.15's proxy follow-up. |
| `fixtures-ci-lane.patch` | W4.3, W3.18 | Adds a `fixtures` job at the end of `build.yml`: it checks out the siblings at the revisions `ports` uses, sets up go, python and ruby at the versions `ports` does, installs and builds the typescript and javascript ports as their lanes do, then runs `make -C station fixtures` and `make -C station fixtures-test`, with `PLUGIN_HOME` set. | 2026-11-12, on the commit that added the targets: `git am` on a clean checkout, alone and with `proxy-ci-lane.patch` in either order; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file; and all three of the job's steps run in a fresh copy of CI's directory layout, with the siblings at CI's revisions: 56 tests pass, none skipped. Apply it once that commit is on `main`. Re-checked 2026-11-13 on `main` at `4fe4700`: it still applies, alone and in either order, actionlint 1.7.12 passes over the result, and `make fixtures` and `make fixtures-test` passed that day on the W2.15 tree, 77 tests, none skipped. Rewritten 2026-12-04 from `main` at `390c533` for W8.3, with one line more: the javascript setup links `@voxgig/plugin-js` to the plugin checkout, as the javascript lane does once `javascript-plugin-link.patch` is applied. That link is unused until the port takes plugin-js, so the job's steps were not run again. 2026-12-04, on `main` at `390c533`: `git am` applies each of the five pending patches alone, and all five in every one of the 120 orders, each order giving the same tree; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, for each patch alone and for all five, clean. Rewritten 2026-12-04 from `main` at `e7c25e3` for W3.18, which adds python and go suites to `make fixtures-test`: the job sets up go 1.24 and python 3.12, with the actions and pins `ports` uses. On that commit `git am` applies it alone, and with the other four in all 120 orders, each giving the same tree; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, alone and with all five, clean. Its last step, `make fixtures-test`, run on W3.18's tree with the siblings beside the checkout as CI lays them out: 118 tests in seven ports, none skipped. |
| `plugin-ci-pin.patch` | W8.2 | Pins `build.yml`'s plugin checkout in the `ports` job to `721de3a`, the commit of `typescript/v0.2.0`, the release the typescript port installs, and says why in the file's header: since W8.2 the port runs on the library, so C4 must read the corpus of the release it runs. Every source change on plugin's `main` since that tag is a comment, so no lane changes behaviour. The two patches above check plugin out for their own jobs, unpinned, which C4 does not read. | 2026-12-02, on `main` at `568cc5c`: `git am` applies it alone, and with the two patches above in every order tried, and the workflow parses as YAML each time. actionlint was not available, so it was not run. C4 against a checkout at the pinned commit: 144 pass, 0 divergences, 128 skipped, as against plugin's `main`. Apply it with the change that lands W8.2, or after. |
| `e2e-ci-lane.patch` | W5.7 | Adds an `e2e` job to `build.yml`, before `versions`: it checks out omni and sekreto at the revisions `ports` uses, and plugin and struct unpinned, installs and builds the typescript and javascript ports as their lanes do, then runs `make -C station fixtures` and `make -C station e2e-test`, with `SEKRETO_HOME` and `PLUGIN_HOME` set. The target builds the daemon from `proxy/`, and fails rather than skips without it or the SDKs. | 2026-12-04, on `main` at `caf98bf`: `git am` applies it alone, and with the three patches above in all 24 orders; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, clean. The job's three steps run in a copy of CI's directory layout, on that tree with the import-conditions fix that lands beside this patch, against sekreto `32b83ac`, plugin `8605cdc`, omni `dcbab7a` and struct `35235a3`: `make e2e-test` passes 7 of 7, none skipped, on node 22 where the job sets up node 24. Rewritten 2026-12-04 for W8.3 as `fixtures-ci-lane.patch` was, with the same one line, and checked with it. |
| `javascript-plugin-link.patch` | W8.3 | Links `@voxgig/plugin-js` in the `ports` job's javascript lane to the plugin checkout the job already has, as the lane links sekreto-js and struct-js: the lane installs nothing in the port, so without it a port that takes plugin-js cannot load it. plugin-js declares no dependencies, so nothing is installed there. The link is unused until the port takes plugin-js, so the patch can go first, and javascript's half of W8.3 waits on it. | 2026-12-04, on `main` at `390c533`: `git am` applies each of the five pending patches alone, and all five in every one of the 120 orders, each order giving the same tree; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, for each patch alone and for all five, clean. The lane's steps, run in a copy of CI's directory layout with javascript's half of W8.3: `Cannot find module '@voxgig/plugin-js'` without the link, and 72 of 72 tests with it, against plugin at `721de3a` and at `8605cdc` alike. |
| `python-install-check.patch` | W3.3 | Adds a step to the `ports` job in `build.yml`, after the python lane: `make -C station python-install-check`, which installs `python/` from the committed tree into a fresh venv, with sekreto and struct from the git pins in its manifest and plugin through sekreto, then uses it from a directory with no checkout in reach. It fails if station, struct, sekreto or plugin loads from anywhere but the venv. The step's outcome joins the job's result, as each lane's does. | 2026-12-04, on `main` at `7cfa06d`: `git am` applies it alone, and with the other five pending patches in all 720 orders, each order giving the same tree, with `fixtures-ci-lane.patch` as W3.18 rewrote it; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, alone and with all six, clean. Its step, run on W3.3's tree with Python 3.13 where the job sets up 3.12: it installs and passes, resolving sekreto `32b83ac`, struct `358af9d` and plugin `8605cdc`. Apply it with the change that lands W3.3, or after. |
| `ruby-install-check.patch` | W3.4 | Adds a step to the `ports` job in `build.yml`, after the ruby lane: `make -C station ruby-install-check`, which builds the gem from the committed tree and installs it with Bundler, then installs the tree from git by its gemspec, with struct from GitHub at the checkpoint and sekreto and plugin from the checkouts beside it, and uses each from a directory with no checkout in reach. It fails if station or struct loads from anywhere but what Bundler installed. The step's outcome joins the job's result, as each lane's does. | 2026-12-04, on `main` at `004dcb3`: `git am` applies it alone, and with the other six pending patches in all 5,040 orders, each order giving the same tree; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, alone and with all seven, clean. Like `python-install-check.patch`, it carries one line of context, since the two add outcome lines a line apart. Its step, run on W3.4's tree in a copy of CI's directory layout, with sekreto at `32b83ac` and plugin at `8605cdc` beside it and no `SEKRETO_HOME` or `PLUGIN_HOME`, on Ruby 3.3.6 with Bundler 2.5.22, the Bundler Ruby 3.3 ships: it installs both ways and passes, resolving struct `358af9d`. Apply it with the change that lands W3.4, or after. |
| `php-install-check.patch` | W3.5 | Adds a step to the `ports` job in `build.yml`, after the php lane: `make -C station php-install-check`, which installs the committed tree with Composer twice, whole from an archive by the `composer.json` in `php/README.md`, with sekreto, plugin and struct from GitHub at the commits it names, and as `php/` alone by a path repository, then uses each from a directory with no checkout in reach. It fails if any file loads from outside the application's `vendor/`, or station, sekreto, plugin or struct from anywhere but its own package there. It uses the PHP and Composer the runner image carries, as the php lane uses its PHP. The step's outcome joins the job's result, as each lane's does. | 2026-12-04, on `main` at `1356cdb`: `git am` applies it, and `git apply` applies it alone and with the other seven pending patches in all 40,320 orders, each order giving the same tree; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, alone and with all eight, clean. Like the two install checks before it, it carries one line of context, since the three add outcome lines a line apart. Its step, run on W3.5's tree with PHP 8.3.6 and Composer 2.8.12, and with checkouts of sekreto, plugin and struct at paths station's locators would try: it installs both ways and passes, resolving sekreto `32b83ac`, plugin `8605cdc` and struct `358af9d`. Apply it with the change that lands W3.5, or after. |
| `java-install-check.patch` | W3.6 | Adds a step to the `ports` job in `build.yml`, after the java lane: `make -C station java-install-check`, which runs the install block in `java/README.md` with the committed tree in station's place. The block fetches sekreto, plugin and struct from GitHub at the commits it names, and installs the four into a fresh local Maven repository. The check then builds an application whose pom names `com.voxgig:station`, and runs it from a directory with no checkout in reach. It fails if the application's classpath holds anything but the four jars, or if station, sekreto, plugin or struct loads from anywhere but its own. It uses the Java the job sets up and the Maven the runner image carries. The step's outcome joins the job's result, as each lane's does. | 2026-12-04, on `main` at `4d75bba`: `git am` applies it, and `git apply` applies it alone and with the other eight pending patches in all 362,880 orders, each order giving the same tree; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, alone and with all nine, clean. Like the three install checks before it, it carries one line of context, since the four add outcome lines a line apart. Its step, run on W3.6's tree with Java 21 and Maven 3.9.11, and with checkouts of sekreto, plugin and struct at paths `java/Makefile` tries: it installs and passes, with sekreto `32b83ac`, plugin `8605cdc` and struct `358af9d` from GitHub. Apply it with the change that lands W3.6, or after. |
| `rust-install-check.patch` | W3.7 | Adds a step to the `ports` job in `build.yml`, after the rust lane: `make -C station rust-install-check`, which builds an application from the manifest `rust/README.md` gives, with the committed tree in station's place and a fresh `CARGO_HOME`. Cargo fetches sekreto and plugin from GitHub at the commits the manifests name, and struct from crates.io. Beside the application, a crate names station by the requirement the feature model writes, as a generated SDK does, and the application runs from a directory with no checkout in reach. It fails unless station, sekreto, plugin and struct each resolve once, from their own source. The two rust steps stop setting `SEKRETO_HOME`, which `rust/Makefile` no longer reads, and the comment above them says what `vendor` links now: omni, for the corpus package. It uses the cargo the runner image carries and the Python 3.12 the job sets up. The step's outcome joins the job's result, as each lane's does. | 2026-12-05, on `main` at `9742d53`: `git am` applies it, and `git apply` applies it alone and with the other nine pending patches in all 3,628,800 orders, each order giving the same tree; actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, alone and with all ten, clean. It keeps the first line of the comment above the rust steps, which `java-install-check.patch` carries as context, so the two apply in either order. Its step, run on W3.7's tree with cargo 1.97.0 and no sibling checkout: it builds and passes in 14 seconds, with sekreto `32b83ac` and plugin `8605cdc` from GitHub and struct 0.2.1 from crates.io. Apply it with the change that lands W3.7, or after. |
| `csharp-install-check.patch` | W3.8 | Adds a step to the `ports` job in `build.yml`, after the csharp lane: `make -C station csharp-install-check`, which runs the install block in `csharp/README.md` with the committed tree in station's place. The block fetches sekreto and plugin from GitHub at the commits it names, and `make pack` writes one package, `Voxgig.Station`, into a fresh feed. The check then builds an application with the README's `nuget.config` and package reference and a global packages folder of its own, and runs it from a directory with no checkout in reach. It fails unless the application resolves `Voxgig.Station` alone, from the feed, compiles against station's assembly alone, and station, sekreto and plugin each load from the application's own output. It uses the .NET SDK and the Python 3.12 the job sets up. The step's outcome joins the job's result, as each lane's does. | 2026-12-05, on `main` at `215a847`: `git am` applies it, and `git apply` applies it alone and with the other ten pending patches in all 39,916,800 orders, each order giving the same tree. The orders were counted over each set of patches already applied rather than run one by one, which, for the ten, matched running every order. actionlint 1.7.12 with shellcheck 0.9.0 over every workflow file, alone and with all eleven, clean. Like the install checks before it, it carries one line of context. Its step, run on W3.8's tree with .NET SDK 8.0.134 and no sibling checkout: it packs, restores and passes in 12 seconds, with sekreto `32b83ac` and plugin `8605cdc` from GitHub. Apply it with the change that lands W3.8's csharp half, or after. |

## Applied

| patch | items | applied as | checked |
|---|---|---|---|
| `station-release-workflow.patch` | W0.3, W4.9 | `690b08f`, on `main`, 2026-11-10 | `main`'s tree is exactly `a570686` plus the patch. CI run 42878382277 on it is green. Before it was applied: `git am` on a clean `main`, `make version-check release-plan-test`, and actionlint 1.7.12 with shellcheck 0.9.0, all clean. |


## Not written yet

Each of these is a workflow change the plan needs, and none can be a
patch on `main` today: each waits on something that is not on `main`
yet. A lane added before then would be red.

| item | the workflow change | what has to be on `main` first |
|---|---|---|
| W4.4 | A `ref:` on the `struct` checkout | Stage 5 complete (W4.2). `build.yml` says to pin struct then and not before. |
| W3.11 | A `port` value for `sdkgen-station` in `release.yml` | The package registered for trusted publishing, and its release scripts |


## Writing one

```sh
git fetch origin main
git worktree add -b <scratch> <dir> origin/main
# edit, then commit with a full message, as for any change
git -C <dir> format-patch -1 --stdout > <name>.patch
```

Check it the way the maintainer will use it: `git am` on a clean
checkout of `main`, the repository's own gates on the result, and
[actionlint](https://github.com/rhysd/actionlint) with shellcheck on
every workflow file it touches.

Check it with the other pending patches too, in every order, since the
maintainer may apply them in any. Two patches that add lines a line
apart each break the other's context, so cut a patch that adds a step
or an outcome beside another pending patch's with one line of context,
`format-patch -U1`, as both install checks are.

Then commit the patch file, and its row under "Pending" with what was
run and when, to `main`, as a commit that holds nothing else. The
scratch branch is never pushed.

A patch may carry files outside `.github/workflows/` when they have to
land with the workflow change, as the release patch carried `AGENTS.md`
and the `Makefile`. Anything that can land on its own goes in an
ordinary pull request.
