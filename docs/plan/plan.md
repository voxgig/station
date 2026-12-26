# The plan

Status: **plan** (2026-11-10). The live per-item state is
[`progress.md`](progress.md), what station needs from other repositories
is [`upstream.md`](upstream.md), and what is in flight right now is
[`status.md`](status.md).

This document does not replace the design. Phases 1–3
([`station.md`](../design/station.md) §17) and Stages 1–5
([`station-declarative-config.md`](../design/station-declarative-config.md)
§12) stay authoritative for *what* is built. This says in what order the
remaining work runs, what each piece is gated on, and when it counts as
finished.

No calendar dates appear below. Every ordering is a dependency.


## 1. The goal

Station is one control surface for an application's outbound
integrations: the place where they are configured, credentialed,
observed, policed and debugged, for a developer and for an AI agent.

The design's own bar for "it works" is Phase 1's exit: **the §11
quickstarts and the §12 agent transcript are both real.** That takes
three parts working together: the library in the application's
language, the generated adapter in each SDK, and the proxy with its MCP
surface.

Four outcomes get there, and the workstreams below are grouped by them:

1. **A developer can install station and trust it in live mode.**
   Installable from their own package manager, working with the SDK's
   other features switched on, and keeping secrets out of everything it
   prints. (W0–W3)
2. **Every port behaves the same, and a test says so.** (W4)
3. **The proxy and the agent surface work end to end.** (W5)
4. **The rest of Phases 2 and 3.** (W6, W7)


## 2. Where things stand

The per-port matrix and the evidence are in [`status.md`](status.md).
In one table, on `main` at `9a650d4`, which is 0.2.0 and the six pull
requests of W1:

| design phase | in-process library | proxy and agent surface |
|---|---|---|
| **Phase 1**, prove the loop | Done. Stages 1–3b in the canonical. | Written and tested, but stranded: it does not compile against the sekreto CI pins, has no CI lane, and no library speaks its wire protocol. Phase 1's exit is not met. |
| **Phase 2**, breadth and depth | Sixteen ports in CI, all green. All sixteen carry the declarative front door. Thirteen run all nineteen corpus sections, and three the sixteen that need no wire client. | Started: replay of one capture, the capture file, the grants' hardening and revocation, and the unix socket are done; the record, replay and mock modes, OTLP and config reload wait on the owner. |
| **Phase 3**, long tail and remote | rust, lua, c and cpp exist, and every port resolves secrets through sekreto. Six targets have no adapter. | Started: every port with a wire client follows the policy long-poll; `station_call`'s write scopes wait on the owner. |

Released at 0.2.0: `@voxgig/station` and `@voxgig/station-js` on npm,
and the Go module by its tag, `go/v0.2.0`. No other port has a package,
and `@voxgig/sdkgen-station` has never been published. What merged on
2026-11-11 is in no release yet: it goes out with 0.3.0.


## 3. Standing rules

None of these is new. Each is already in the design or `AGENTS.md`, and
the plan depends on all of them.

- **Canonical first.** TypeScript defines behaviour. A behaviour change
  is TypeScript, then the corpus, then every port, in one change set.
- **The corpus is the contract.** A fix lands with a case in
  `spec/station.json` wherever the behaviour can be written as data.
  Where it cannot (events, transports), every port's own suite pins it,
  and the pin is shown to fail against the old code.
  [#45] is what skipping this costs: eleven ports wrote a different
  message from the canonical and nothing caught it, because the corpus
  pinned only the codes.
- **One version.** Every port shares `VERSION`. `make version-set`
  moves them together and a release ships every port that has a route.
- **An adapter never ships before its library** (`station.md` §9.6).
  The feature model may not name a package a consumer cannot install.
  [#31] is this rule broken.
- **Three library dependencies, no more**: sekreto, struct and, since
  the ruling of 2026-11-11, plugin (W8). omni is test-only.
- **Station does not re-test sekreto.** Resolution is sekreto's spec;
  station tests that the right name was asked for and the value was
  placed correctly.
- **An upstream gap is filed, not absorbed.** It gets a row in
  [`upstream.md`](upstream.md) and an issue in the repository that owns
  the fix. A local workaround names the issue it waits on, and goes
  when that issue closes.
- **CI is the only check for five ports.** csharp, swift, dart, elixir
  and lua have no toolchain in a typical development container. A
  change to them is not verified until its pull request's CI has run.


## 4. The workstreams

| | workstream | design reference | gated on | who can do it |
|---|---|---|---|---|
| **W0** | Close out 0.2.0 | `AGENTS.md`, Releasing | nothing | whoever may dispatch the release workflow |
| **W1** | Land the review queue | — | review | review and merge rights; no new code |
| **W2** | Make the solo library safe for live use | §3.3, §5, §6, §16 | W1 | anyone; canonical first |
| **W3** | Installable in every language | §9.2, §9.6; Stage 4; `station-dependencies.md` | nothing, since DEC-1 was ruled | anyone, plus upstream releases |
| **W4** | One contract in every port | §13; Stage 5 | W1 | anyone; a workflow change goes in as a patch |
| **W5** | The proxy and the agent surface | §7, §8; Phase 1 exit | W2 for the library half | anyone; a workflow change goes in as a patch |
| **W6** | Phase 2's remainder | §6, §17 | W5 | anyone |
| **W7** | Phase 3 | §8.4, §9.1, §17 | W5, and upstream | anyone, plus upstream |
| **W8** | Take voxgig/plugin as a dependency | `station-plugin-adoption.md`, `station-and-plugin.md`; D-2026-11-11-4 | W8.1, its design note, done | anyone; canonical first |
| **W9** | Observe traffic locally | `station-extensions.md`; D-2026-11-16-1 | W8's item 6, done in typescript | anyone; typescript first |
| **W10** | The extensions, complete in local TypeScript | `station-extensions.md`, §7; D-2026-11-27-1 | W9 | anyone; typescript only |
| **W11** | Station in SDKs that read their options once | §3.6, §4, §5.3, §16; D-2026-12-23-2 | nothing | anyone; typescript first, then port by port |

```
W0 ──► W1 ──┬──► W2 ──► release 0.3.0 ──► W5.5 onward (attach) ──► W6 ──► W7
            ├──► W3
            └──► W4
W5.1 (the proxy builds, and CI holds it) depends on nothing and can start today.
W8 (plugin as a dependency) starts with a design note, which depends on nothing.
W9 (observe traffic locally) rests on W8's item 6, which is done in typescript.
W10 (the extensions in local typescript) follows W9; its item 7 waits on an sdkgen release.
W11 (SDKs that read their options once) depends on nothing; its item 1 gates the rest.
```

W0 and W1 are done. W1 came before any new code because the queue was
the same files: every fix in W2 touches what those six pull requests
touched, in all sixteen ports.

**For a change to a GitHub workflow, a patch is created on `main`.** A
session's token cannot push a workflow file, so it writes the change as
a patch and commits the patch file to `main` itself, which is where the
maintainer looks for one. [`patch/`](patch/README.md) says how, and
lists the workflow changes that cannot be written yet.

### W0. Close out 0.2.0

Three steps were left when the 0.2.0 release session ran out of
permissions. They were written up, with their patches, in
voxgig/likeness `HANDOVER.md`. All three are done.

1. ~~Tag `go/v0.2.0`.~~ Done on 2026-11-10, by a dispatch of the
   release workflow, as every release so far has been made. `main` had
   moved past `a570686`, the later of the two commits the npm packages
   were built from, and the plan used to refuse to tag go anywhere else.
   It now tags go on a later commit of `main` when `go/` is the same
   tree, so the tag is on `e78b38a`. [#27] is closed.
2. ~~Apply the release-workflow patch.~~ Done on 2026-11-10, as
   `690b08f`: one dispatch now releases every port, and CI has a
   `versions` job.
3. ~~Move likeness onto the tag.~~ Done on 2026-11-11:
   voxgig/likeness#13 merged, and it retired the handover too.

The housekeeping is done too. [#24], which `b145609` fixed and 0.2.0
shipped, is closed, after its own script passed against a generated
SDK. The merged branches are gone.

**Exit:** `make release-plan` reports every port `done`, and
`go list -m github.com/voxgig/station/go@v0.2.0` resolves through the
Go proxy. Both held from 2026-11-10, and likeness has been on the tag
since 2026-11-11, so the exit is met. Since W1 merged, `make
release-plan` says something else, and rightly: the ports have changed
since their tags, so `VERSION` must move before the next release.

### W1. Land the review queue

Six pull requests had been open since 2026-10-15, all green at their
heads and a month behind `main`. **All six merged on 2026-11-11**, in
this order: [#60], [#47], [#51], [#56], [#48], [#58].

Each branch was brought up to `main` first, and its CI run again before
the merge. That is the step the trial merge of 2026-11-10 could not
stand in for. Its eleven suites passed, and CI then failed two of the
six in swift and csharp, ports with no toolchain outside CI: three pins
written to a closure signature `main` had since changed, and eight
refusal messages that one pull request had added in the style another
was removing. Both were fixed on the branches, a line at a time, and
nothing merged red. The register has each one's runs and commits.

**Exit:** the six are merged, CI is green on `main` for all twenty
lanes, and [#23], [#26], [#38], [#45], [#49], [#50], [#52] and [#59]
are closed. Met on 2026-11-11.

### W2. Make the solo library safe for live use

The fixes with no pull request yet. Two tranches, because the first is
what stands between station and production use.

**W2a, before 0.3.0.** A live-mode failure, and every known path by
which a credential can reach somewhere it should not:

- [#63]. Binding an SDK that was generated without the station feature
  throws `station_wrap_order` in live mode when another feature, such as
  retry, is active. Tests pass, because in test mode the `test` feature
  is present to anchor station's position. This is the `connect()` and
  `adopt()` path, which exists for exactly those SDKs.
- [#37]. The whole `Station` rides in the SDK's options, so serialising
  them prints resolved secrets and the provider chain's configuration.
- [#29]. A transport error's cause chain can still quote a URL carrying
  a placed credential.
- [#57]. `station.json` accepts a password in a block's `base`, and in
  any URL that does not parse.
- [#53]. An `http` event's path keeps the userinfo of a URL the port
  cannot parse.

**W2b, parity and semantics.** These make one request read the same in
every language, and can ship in 0.3.x:

- [#36]. One failed operation emits three `op` events.
- [#54]. Rust and swift read an IPv6 policy host without its brackets,
  and no port pins the policy's hostname directly.
- [#55]. Four URL forms still read differently from `URL.host`. Ruled:
  three are normalised and long-form IPv6 is named as outside the rule
  (D-2026-11-11-2).
- [#61]. An unpaired surrogate escape in `station.json` reads three
  different ways in four ports.
- [#64]. The kill switch shares its error code with an allowlist miss,
  and takes effect only on restart. Ruled: it gets `station_blocked`
  now, and no solo reload yet (D-2026-11-11-3).
- Found during W2.1, with no issue yet: `connect()` cannot take the
  array form of `options.feature`, and the declarative path drops a
  declared feature order the alphabet disagrees with (W2.12, W2.13).
- Found during W2.9, with no issue yet: java reads a `station.json`
  that is not JSON as though it were, and perl and swift read the
  file's bytes differently from the other ports (W2.14, W2.15).
- Found during W8.1, with no issue yet: a `station.json` key that is
  not a canonical ref is half applied, its `base` reaching the SDK and
  its `secret` not, in typescript and javascript (W2.16).
- Found by the review of W4.2's dart part, with no issue yet:
  `warm()` reads every instance that shares a secret name as warmed
  when the first of them holds a hoisted credential, in every port
  with the front door (W2.17).
- Found by the review of W4.2's csharp part, with no issue yet:
  `featuresOf()` answers for an instance `create()` tagged without the
  features of the instance it was made from, and `create()` checks the
  features before it merges the call's own, in every port with the
  front door (W2.18).
- Found by the review of W5.8's csharp part, with no issue: a
  registration that completed during `close()` could start its
  heartbeat again and leave its session, in every port with a wire
  client, and a flush that found a batch in flight sent nothing queued
  behind it, in each but perl's; five links also handed the SDK an
  empty answer in a shape its own fetcher does not give (W2.19). No
  corpus section runs the link, so each port's suite pins the repair.
- Found during W5.8's rust part, with no issue: the daemon relayed an
  upstream body it failed to read as though it were whole, so a gzip
  body it could not decode arrived empty, and a body cut short arrived
  complete, where a direct read fails, in every port (W2.20). The
  daemon now cuts such an answer short, which every link reads as a
  read that failed. Its suite pins the repair, and so does each port
  with a wire client, against the daemon.
- Found by the review of W5.8's rust part, with no issue: a lookup of
  the proxy's name that stalled held a call past its deadline, as the
  system resolver takes none, in python's, java's, swift's, perl's and
  lua's links; rust's was repaired with the finding (W2.21). python's,
  java's and swift's now look a name up on a thread of their own, and
  perl's in a child process, each waiting no longer than the call's
  deadline. lua's cannot be bounded, as luasocket's lookup blocks and
  Lua has no thread to move it to, and the attach design says so.
- Found by the review of W4.2's lua part, with no issue: `create()`
  dropped a per-call constraint against `station`, such as `retry =
  { order = { after = 'station' } }`, without a word, where the same
  constraint in `station.json` raises `station_feature_order`, in
  every port with the front door (W2.22). Each port now orders a
  call's features with a `station` row, as `featuresOf()` orders the
  declared ones, so the constraint is refused before anything is
  constructed.
- Found by the review of W5.8's lua part, with no issue: the events
  of an instance still registering when `close()` ran were dropped,
  as the close flushed before the registration settled, and the
  registration then ended its session without posting them, in the
  canonical and so in every port with a wire client (W2.23). Such a
  registration now posts what waited for its instance under the
  session it made, then ends that session, inside the close's bound.
- Found by the review of W5.8's lua part, with no issue: lua's and
  java's links connected to the first address the proxy's name
  resolves to alone, so `localhost` resolved to `::1` first never
  reached a daemon listening on `127.0.0.1` (W2.24). Each link now
  tries the name's addresses in turn until one connects; python's now
  passes over an address it cannot make a socket for, and elixir's
  tries a name's IPv6 addresses once its IPv4 ones fail.
- Found during W7.2's third part, with no issue: the daemon waits out
  its whole 5-second grace period when it stops while a library holds
  a policy long-poll, as its graceful shutdown waits for every request
  in flight, and since W7.2 every attached session holds one (W2.25).
  A stop now answers each held poll with the policy as it stands, and
  ends each tap stream, as it begins.
- Found by the review of W7.4's cpp part, with no issue: a refresh
  that runs while a lookup is in flight leaves a stale value cached,
  in the canonical and in each port whose lookup can overlap a
  refresh, on another thread or across an await (W2.26). A broker
  that drops its own cache and then sekreto's lets a lookup between
  the two cache sekreto's old value again, and a lookup that read
  before a refresh can cache its value after it. A lookup that began
  before a refresh is to return its value without caching it, in the
  broker or in sekreto: a broker whose lookup can overlap a refresh
  runs sekreto with its read cache off, and counts refreshes.
  typescript's, javascript's, python's, ruby's, dart's, cpp's and
  elixir's now do, and elixir's station joins what each lookup learned
  to the broker as it then stands, where it wrote back the broker the
  lookup began from and undid a refresh.
- Found during W8.4's swift part, with no issue: swift's canonical
  serializer stopped the process on the number 2^63, csharp's wrote it
  negated, and every port but typescript and javascript wrote some
  number in other text than the canonical's (W2.27). Each now writes
  the text `JSON.stringify` writes, and the corpus pins it past 2^53
  (D-2026-12-23-1).
- Found by comparing the ports' JSON with node's for that record, with
  no issue: swift refused a `station.json` with Windows line endings,
  which its reader takes now; eight ports read numbers, line breaks,
  comments or escapes `JSON.parse` refuses, and three opened without a
  config on a file that holds a list or a number, and each refuses them
  now; and go and php escaped two characters `JSON.stringify` does not,
  four ports wrote an unpaired surrogate raw, and twelve showed a
  refused value in their own way, where each writes the canonical's
  text now. The daemon wrote a numeric id of a million or more in
  exponent form, and kept a credential that an upstream's JSON echoed
  with escapes; it does neither now. Seven links refused or misread
  some of a proxy's answers, and six ports' canonical text broke, or was
  not UTF-8, where a value was not; each is read and written as
  JavaScript would now (W2.28).
- Found while W2.28's c and cpp part was prepared, with no issue: with
  the machine's language set to Turkish, java, lua and cpp built the
  wrong credential names, and with it set to German, c and cpp read
  `1.5` as 1. Each answers the same in every language now (W2.29).
- Found while W2.29's corpus entries were written, with no issue: where
  a descriptor's text field held a number or a boolean, every port but
  javascript wrote some of them otherwise than the canonical. Each
  writes JavaScript's `String(value)` now (W2.30).
- Found while W2.28's daemon part was prepared, with no issue: the
  daemon sent a path parameter of `.` or `..`, which a generated SDK
  refuses, so that a server read the path as another route. It refuses
  one now (W2.31).
- Found while W2.30 was prepared, with no issue: a memory store in
  `station.json` may hold a number, and the canonical raised where one
  goes in a URL's query, go refused the chain and rust asked the next
  store. For a null, go and elixir sent an empty credential and dart the
  word `null`. Every port and the daemon make text of each value now,
  and a null is no value (W2.32).
- Found by W7.4's swift part, with no issue: a chain given as an empty
  list names no store, and dart and elixir read the environment for it.
  c's build without sekreto read the environment whatever its chain
  named, a vault among them. Each asks what the chain names now, in its
  order, and nothing else (W2.33).
- Found by the review of W7.4's swift part and the test written for it,
  with no issue: in java, php and perl a `file` or `dotenv` store that
  could not be read passed for an empty one, so a weaker store answered
  in its place, or an empty credential went out. The lookup fails now,
  and only a file that is not there is a miss (W2.34).

**Exit:** each issue is closed by a change that carries a corpus case
or, where the corpus cannot see it, a pin in every port's suite. 0.3.0
is released from the commit that completes W2a.

### W3. Installable in every language

Today only a TypeScript or JavaScript consumer can install station. The
feature model writes a registry dependency into every generated SDK,
and outside npm none of those packages exists ([#31]). The cause runs
upstream: station's ports depend on sekreto, and sekreto is published
on npm only ([`upstream.md`](upstream.md), registries).

- The route is staged, by the ruling of 2026-11-11 (D-2026-11-11-1):
  make station an optional dependency of a generated SDK wherever the
  language allows it; give each port a manifest that installs from a
  git pin; and publish to a registry as sekreto and plugin arrive
  there. In TypeScript and JavaScript station is a peer dependency,
  which npm installs unless it is marked optional. What each target
  takes, and what sdkgen and station change for it, is
  [`station-dependencies.md`](../design/station-dependencies.md).
- Make each port installable on its own terms: Python ships the config
  shape as package data and takes struct from PyPI ([#39]); Ruby gains a
  gemspec; PHP declares its requirements; Java gains a build file; Rust
  stops depending on a symlink.
- The Perl payload carries voxgig/plugin, which sekreto's core needs
  ([#42]).
- Generated SDKs register themselves in every language that can express
  it, or their README stops saying they do ([#30]). This is Stage 4's
  unfinished half, and the generator side belongs to sdkgen.
- A generated Perl SDK loads one copy of station and of struct, where
  W3.10 found it compiling a second of each.
- The fixtures move to a create-sdkgen whose SDKs register themselves,
  so that each fixture suite holds W3.10's result in CI.
- The loader builds an SDK generated without the station feature by
  name in python, ruby, perl and php, as typescript does, where W3.16
  found each unable to read the SDK's config.
- go and python gain fixture suites, so that W3's exit has evidence in
  CI for those two as well.
- A php SDK with the `secrets` feature shares a process with station,
  where W3.5 found station's broker requiring sekreto's full set of
  plugins from the copy the SDK carries, which leaves the set out.
- `@voxgig/sdkgen-station` gets a release route.
- The fleet's SDKs are regenerated on the result.

**Exit:** for each language the fleet generates, a generated SDK with
the station feature installs and passes its own lane with no checkout
of station on disk; Stage 4's exit holds in each of those languages
("a generated SDK is reachable through `station.sdk()` with no import
in application code"); and no README promises what its target does not
do.

### W4. One contract in every port

- TypeScript gains the completeness guard the other ten have, so a
  corpus section cannot go unrun in the canonical.
- csharp, swift, dart, elixir and lua take Stage 5's last tranche: the
  `config`, `feature` and `instanceref` sections, the declarative front
  door, and a guard each.
- A fixture lane generates real SDKs from `test/api/` and runs the
  integration suites against them. Today those suites skip in CI in
  every port, adapter code that compiles only inside a generated SDK is
  never compiled ([#60] names three such pieces), and [#63] could not
  be caught. This is the lane `station.md` §9.5 and §13 already require.
- Station moves to struct's `$NOF` checker, which replaced `$ONE` on
  struct's `main` on 2026-11-16, by a flag day at 0.4.0
  (D-2026-11-17-1). The shape, the corpus and the option-spec reading
  move together, and the three manifests move to struct's next release.
  sdkgen re-vendors the same struct first, so that station's fixture
  SDKs carry it.
- CI pins `struct` once the last five ports have taken that tranche,
  which is when `build.yml` itself says to. `plugin` stays unpinned, on
  purpose: its corpus is the C4 contract, and a red lane when plugin
  moves is that contract working.
- The corpus gains the sections §13 names and it lacks, starting with
  `event`, so that an event's shape is pinned once and not sixteen
  times.
- Found during W5.7, with no issue yet: the descriptor reads a point's
  parameters, a field's kind and requiredness, and the credential
  header from a config shape sdkgen does not write, and the corpus pins
  that shape (W4.11).

**Exit:** all sixteen ports run every corpus section or pin it as
pending by name; every port has a completeness guard; the integration
suites run in CI; and the only dependency that floats in `build.yml` is
`plugin`, which floats on purpose.

### W5. The proxy and the agent surface

This is the largest block of remaining work, and half of it already
exists. `proxy/` holds a daemon with the §8 wire surface, the policy
authority, capture, tap, grants and eight MCP tools. Its 49 tests pass
against the sekreto revision it was written for. Against the revision
CI pins it fails to compile: two undefined names, in one file ([#46]).
What does not exist at all is the other end: no library port can
attach.

1. The proxy builds against the pinned sekreto, takes the single-pass
   scrub, and gets a CI lane ([#46]).
2. ~~The two proposed decisions are signed off.~~ Done on 2026-11-11:
   both accepted.
3. `voxgig-station testkit`: the proxy in deterministic mode, which §13
   makes the way every library tests attachment.
4. The wire's corpus sections: `envelope`, `degrade`, and the attached
   half of `redact`.
5. Attach in the canonical: discovery and the proof-of-token handshake
   (§8.1), register, events, the forward envelope, `resolve: proxy`, and
   the `auto`, `require` and `off` semantics (§2.1).
6. The same in JavaScript, so that both released packages attach.
7. End to end: a generated SDK through the proxy, the §11 quickstarts
   and the §12 agent transcript run for real, and each MCP tool checked
   against a live registration.
8. Attach in go and python, then the rest of tier A, then tier B with
   its one declared dependency. Tier C does not attach in v1.
9. The proxy binary gets a release route.
10. The wire's gaps W5.5 found: a credential in the URL and a binary
    request body go through the proxy.
11. The small gaps W5.7 found, none of which leaks a secret.
12. The five defects W5.6's review found in attach, in typescript and
    javascript alike: a stalled answer, an IPv6 address, the backoff
    after a failed reprobe, a caller's cancellation, and a token file
    written after construction.
13. Found by the review of W11.8, with no issue: a capture keeps a
    credential the SDK places itself, which no marker names, where the
    API echoes it in a response header, or where it goes in the URL or
    in a header off the redact-list.
14. Found during item 13, with no issue: the daemon stores the password
    of an approved instance's base URL, and gives it to an agent.
15. Found by the review of item 13, with no issue: a capture at depth
    `full` keeps a token that the API's answer issues.

**Exit:** Phase 1's exit, as the design states it.

### W6. Phase 2's remainder

Replay, record and mock with §6's per-class semantics; SQLite capture
persistence; OTLP export; grants hardening and the revocation
experience; config reload; a unix-socket listener. All proxy-side, and
all listed as deferred in `proxy/README.md`.

### W7. Phase 3

Remote mode behind the tenancy design (§8.4, §18); policy long-poll in
the libraries; `station_call` write scopes; adapters for scala, clojure,
haskell, ocaml, zig and lean, each behind an sdkgen prerequisite; and
sekreto ports for the languages that have none.


### W8. Take voxgig/plugin as a dependency

Ruled on 2026-11-11 (D-2026-11-11-4), against this plan's
recommendation to defer. Station's ports replace their native
implementation of what plugin defines with plugin's port of their
language.

The first item is the design, done as `station-plugin-adoption.md`:

1. A design note. It says what is replaced in a port, starting from the
   four corpus sections station already runs against plugin as C4
   (`ref`, `config`, `lifecycle` and `order`); what stays station's;
   the order the ports go in; and the cost per port, measured on the
   canonical. plugin's own first step is its register's item 3.1, the
   extraction against station.
2. The canonical takes `@voxgig/plugin`. The C4 suite then runs
   plugin's corpus against the library, through station.
3. javascript and go, the other two released ports. A released plugin
   exists for both: `@voxgig/plugin-js` on npm, and the tag
   `go/v0.2.0`.
4. The other thirteen ports, in the tiers §2.2 gives them. Each needs
   plugin installable in its language, which is the question
   D-2026-11-11-1 answers for sekreto.
5. The documents that say station builds natively.
6. Extensions (D-2026-11-14-1): a Station hosts the voxgig/plugin
   definitions a caller hands it, station-view and station-mcp first,
   as stubs (`station-extensions.md`). typescript first, then
   javascript. It takes the canonical's dependency on plugin ahead of
   item 2, for extension hosting only.

**Exit:** no port carries a native implementation of what plugin
defines, every port passes station's own corpus unchanged, and the
documents that say station builds natively say what it does now.

### W9. Observe traffic locally

Directed by the owner on 2026-11-16 (D-2026-11-16-1). A user drives an
MCP, its tools call a generated SDK, the SDK calls a generated local
mock, and a local web page shows the calls. Nothing is published for
it: the repositories link to each other through ignored dependency
directories, as `tools/fixtures.sh` already links `sdkgen-station`.

1. Extension points, in typescript. An extension can add feature
   options, callbacks among them, to every SDK the Station builds, and
   is told of each client bound (`station-extensions.md`).
2. `ts-seed`, a target in voxgig/sdkgen-validpack: a generated library
   of test data for an API's entities, deterministic from a seed,
   readable, and valid against the API definition's schemas.
3. `ts-mock`, a target there that requires `ts-seed`: a generated
   local HTTP mock of the API.
4. station-mcp serves MCP, with tools in the shape sdkgen's go-mcp
   target gives its own.
5. station-view collects what sdkgen's `telemetry`, `debug`, `audit`
   and `metrics` features report, and station's own events where an
   SDK lacks them, and serves a page that filters them.
6. A demonstration and its test: one command, and a tool call over MCP
   that is read back from the view.
7. likeness as the live test. Its TypeScript port loads both
   extensions, and a `likeness mcp` command serves its SDKs over MCP,
   which its other ports refuse (D-2026-11-27-2). It waits on
   `sdkgen-14`, a `tls` option in every SDK target, and on likeness's
   three SDKs regenerated on the sdkgen that carries it, and it takes
   station 0.5.0 (D-2026-11-28-1).

Items 2 and 3 are in another repository and can run beside item 1.
Items 4 and 5 need item 1, and item 6 needs the five before it.

**Exit:** the demonstration's test passes from clean checkouts of the
four repositories, linked, with no package published for it.

### W10. The extensions, complete in local TypeScript

Directed by the owner on 2026-11-27, with two points ruled by question
that day (D-2026-11-27-1). station-view and station-mcp do everything
the design asks of an extension in the application's process, in
typescript. The proxy, attach, other languages and a release stay out
of it.

1. Both extensions build and test on npm's station 0.4.0, which
   carries the extension points, with no checkout link.
2. A CI workflow for each, as a patch for the owner to apply.
3. station-mcp keeps §7's rules in process: a write tool needs both
   the `write` option and the instance's `agent.write`, and what it
   returns is labelled as external data, as the proxy labels its own.
4. station-mcp answers the rest of §7's tools in process:
   `station_describe`, `station_traffic`, `station_secrets` and
   `station_policy`. The typescript Station says which store answers
   each secret, never its value.
5. station-mcp serves MCP's streamable HTTP transport, on loopback
   only.
6. station-view keeps a record log, and a `station-view` command
   serves the page from it, live and with its history.
7. One call's records are joined: sdkgen puts the operation context's
   id on `telemetry`'s span, `debug`'s entry and `audit`'s record in
   every target, a release carries it (`sdkgen-17`), and station-view
   joins on it.

Items 1 to 6 need nothing outside these repositories, and item 7
needs sdkgen's release. W9.7, likeness as the live test, follows
item 6.

**Exit:** likeness's TypeScript commands, run against its mock, show
in one `station-view` page that outlives them, with each call's
records joined; an MCP client drives the same SDKs over stdio and
streamable HTTP, with §7's in-process tools and gates; and both
repositories' tests pass on npm's station.

### W11. Station in SDKs that read their options once

Ruled by the owner by question on 2026-12-23 (D-2026-12-23-2): now,
beside sdkgen 5.0.0 rather than after it. A generated SDK reads its
options once, into an option table, when it is constructed: the ts and
js SDKs since sdkgen 4.67.0, and the other targets as each took the
table. Station's feature init wrote `apikey`, `base` and `allow` into
the options after that read, so in those SDKs no credential reached a
request, the profile's base and allowlist were ignored, and a resident
key went out as the caller gave it while station reported it hoisted
(`station.md` §3.6). The fixtures generate on sdkgen 4.60.0, which
predates the table, so no suite saw it. sdkgen 5.0.0 renames the
credential options by scheme, moves `auth.in` to the scheme and
server variables under `variable`, and stops a cpp SDK carrying station
from compiling.

1. The corpus pins what station hands a constructor (`construct`),
   where it puts the placeholder when the SDK put none (`fill`), what
   the allowlist admits (`allow`), and `inject` on SDKs that are not
   written to at init; the descriptor reads 5.0.0's config and gains
   `kind` and `credential`; the second credential has a secret name;
   two codes join the catalog. With the design text.
2. Every port gives an SDK only constructor options, takes a resident
   credential out of them, and places the credential in its transport
   wrap; its init writes nothing; registration warns of what it kept
   and dropped.
3. Every port enforces the allowlist itself: an entity operation at
   `PrePoint`, each request in the transport.
4. Basic through station, as a composite of two credentials; hmac
   declared unmanaged; the profile's `secret` may name both
   credentials, in the config shape and every mirror of it.
5. The proxy reads `kind` and both credentials, places Basic's
   composite under R2, and enforces the allowlist.
6. sdkgen-station: each template writes nothing into the SDK's
   options, cpp's payload compiles on 5.0.0, and the range is
   `>=3.6 <6`.
7. Fixtures in three generations: sdkgen 4.60.0 through create-sdkgen
   0.35.0, 4.80.1 from npm, and 5.0.0, linked from an sdkgen checkout
   until it is published, never committed as a path. Their CI lane is
   a patch.
8. Found by the review of the W11 pull request, with no issue: an SDK
   that keeps a Basic pair in its own options sends it as one
   composite, which the scrub held only as its two values, so a
   transport failure quoting the header put it in station's error
   events. Every port holds the composite as well now.
9. Found while 0.6.0 was prepared, with no issue: a station feature
   generated before W11 names no operation in go, java, kotlin and
   csharp, and item 3's check let every operation of such an SDK
   through, where on 0.5.0 a go or java SDK refused it. The libraries
   refuse every request of such an SDK now where the policy lists
   operations, and the kotlin feature names its operation, as java's
   does.

Item 1 comes first, alone, so the ports can be written from it. Item 2
to 4 then go port by port, typescript first; javascript and go follow,
and the rest as their owners take them.

**Exit:** every port runs all twenty-two corpus sections; the
typescript fixtures pass against SDKs of all three generations, each
request carrying the credential where the API's auth puts it, and a
resident key never reaching the wire; and no port writes into an SDK's
options after construction.


## 5. The decisions

Seven were open. All were put to the owner on 2026-11-11 and ruled that
day. Each ruling is a dated record in
[`decisions.md`](../design/decisions.md), with what was not chosen and
a revisit trigger. Three went another way than this plan recommended:
DEC-3, DEC-6 and DEC-7.

| | question | ruling | record |
|---|---|---|---|
| DEC-1 | How does a non-JavaScript consumer get station? | Staged: optional where the language allows, a git pin now, a registry as sekreto and plugin arrive | D-2026-11-11-1 |
| DEC-2 | Are the two proposed decision records signed off? | Both accepted: a grant is scoped per instance, and remote v1 serves one trust domain | D-2026-08-24-1, D-2026-08-24-2 |
| DEC-3 | Does station take voxgig/plugin as a dependency? | **Yes, now**, port by port. Recommended: keep it deferred | D-2026-11-11-4 |
| DEC-4 | How far does an event's host follow `URL.host`? | Three forms are normalised; long-form IPv6 is named as outside the rule | D-2026-11-11-2 |
| DEC-5 | What is the kill switch's contract? | `station_blocked` now; no solo reload yet | D-2026-11-11-3 |
| DEC-6 | What does station-view read? | **Parked** on 2026-11-11 until the proxy and attach ship. Ruled on 2026-11-16: sdkgen's telemetry features, and station's own events for an SDK without them, in process | D-2026-11-11-5, D-2026-11-16-1 |
| DEC-7 | What is seneca-station? | **Parked** until 0.3.0. Recommended: a one-page design first | D-2026-11-11-6 |

What each ruling changes in this plan:

- **DEC-1** unblocks W3. Its items no longer wait on a decision, only
  on the work and on other repositories' releases.
- **DEC-2** closes W5 item 2, and leaves remote mode (W7) waiting on W5
  alone.
- **DEC-3** adds W8, and changes a standing rule: a port may take three
  library dependencies, not two. The facts that were put to the owner
  are in the record: all sixteen of station's languages now have a
  plugin port, no second consumer of plugin exists, and the cost the
  design estimated has not been measured.
- **DEC-4** and **DEC-5** turn [#55] and [#64] into ordinary W2b work.
- **DEC-7** takes seneca-station out of the plan until 0.3.0. That
  release is out, so its revisit is due.
- **DEC-6** took station-view out of the plan too, until the owner
  directed W9 on 2026-11-16.

No decision is open.


## 6. The release train

| release | carries | gate |
|---|---|---|
| **0.2.0** | Released: on npm 2026-10-16 and 17, and the Go tag on 2026-11-10. | Done; W0's housekeeping remains |
| **0.3.0** | Released 2026-11-14 from `ef358d6`: W1, W2a and W2b, which landed before it. The first release to recommend for live use. | Done |
| **0.3.x** | W3's port packaging, W4. | each item's own exit |
| **0.4.0** | Released 2026-11-27 from `8639364`: W4.10, every port on struct's `$NOF` (D-2026-11-17-1), with typescript's extension host (W8.6) and its first two extension points (W9.1). | Done |
| **0.5.0** | Released 2026-11-28 from `b26a62a` (D-2026-11-28-1), carrying W10's work: the typescript Station's `secrets()` and `policies()`, and the SDK's id as an op's `corr`. | Done |
| **0.6.0** | Released 2026-12-25 from `628dfbb` (D-2026-12-25-1), carrying W11: station in SDKs that read their options once, sdkgen 4.67.0 and later, with what else landed since 0.5.0. It was ready before attach's release, which moves to 0.7.0 (D-2026-12-23-2). | Done |
| **0.7.0** | The proxy, released beside the libraries that attach to it. Phase 1's exit. It was to be 0.4.0, until D-2026-11-17-1 gave that release to the flag day, then 0.5.0, until D-2026-11-28-1 gave that one to W10 (D-2026-12-04-1), then 0.6.0, until W11 was ready first. | W5 items 1–7, and item 9 for the proxy's tag |

Every release moves every port (`make version-set`), and one dispatch
of `release.yml` on that commit ships every one with a release route.
0.3.0 changes behaviour that 0.2.0 shipped: [#60] checks feature options
as the SDK does, [#48] changes message text, and [#58] makes the C port
refuse a provider kind it used to warn about. Its release notes say so,
and name [#36] too if it lands first: a failed operation then emits one
`op` event where 0.2.0 emitted two or three.


## 7. The clients

| client | state | what it needs from this plan |
|---|---|---|
| **voxgig/likeness** | Stages 0 and 1 done; Stage 2 at 9 of 20 cells; Stage 3 not started. On station 0.2.0 in every port that pins it. CI green. | A release carrying [#51], for eight Go entries, and [#58], for the C port; [#36] and [#61] for parity. The rest is the generated SDKs: see [`upstream.md`](upstream.md). |
| **voxgig/station-view** | A local web view of one process's traffic, in typescript (W9.5). Its CI runs the comment gate alone. | W10: npm's station (W10.1), CI (W10.2), the record log and its command (W10.6), and each call's records joined (W10.7). |
| **voxgig/station-mcp** | An MCP server over the Station's SDKs, in process and on stdio, in typescript (W9.4). No CI. | W10: npm's station (W10.1), CI (W10.2), §7's gates and labels (W10.3), the rest of §7's tools (W10.4) and streamable HTTP (W10.5). |
| **senecajs/seneca-station** | A README. No code, no design. | Nothing now. It was parked until 0.3.0 (D-2026-11-11-6), which is released, so its revisit is due. |


## 8. Risks

| risk | why it is real | what the plan does |
|---|---|---|
| **A local merge passes and CI does not.** | Five ports have no toolchain outside CI. Both faults found while W1 merged were in them, and the trial merge had passed. | A branch is brought up to `main` and its CI run again before it merges. Standing rule 8. |
| **Upstream moves under a floating CI.** | `plugin` and `struct` float in `build.yml` until `plugin-ci-pin.patch` and `struct-ci-pin.patch` are applied. It happened on 2026-11-16: struct's `main` dropped `$ONE`, and ten lanes went red on every pull request. | A red lane is read as upstream drift first, and reported upstream. The owner ruled against a pin for that drift and for a flag day instead (D-2026-11-17-1, W4.10). The last five ports have landed since, so W4.4 pins struct. |
| **Code without a CI lane dies quietly.** | The proxy stopped compiling when sekreto's API moved, and nothing went red. | W5 item 1 adds the lane before anything else is built on it. |
| **A fix skips the corpus.** | Sixteen ports make every fix expensive, and the cheap version is to fix the port that was reported. | Standing rule 2, and the exit of every W2 item. |
| **Distribution waits on other repositories.** | sekreto and plugin are on npm only. | The staged route does not wait for them (D-2026-11-11-1). |
| **Attach has one side.** | The proxy implements the wire; no library does. A protocol with one implementation has not been tested. | The testkit and the wire's corpus sections come before the first client. |
| **Human-only steps queue up.** | Tags, merges, registry setup and applying a workflow patch all need the maintainer. | `status.md` lists them together, so they can be done in one sitting, and every workflow change arrives as a patch ready for `git am`. |
| **Station carries plugin as its only consumer.** | The owner ruled to take the dependency before a second consumer exists (D-2026-11-11-4), and sdkgen's adoption is still uncommitted. | W8 starts with a design note that measures the cost on the canonical before any other port moves. |


## 9. Not in this plan

The design's non-goals stand (`station.md` §19). Its open questions
(§18) are not scheduled here unless a workstream above needs one
answered: remote multi-tenancy (W7), streaming uploads (W6), capture
encryption at rest (W6), and sekreto ports for the gap languages (W7).


[#23]: https://github.com/voxgig/station/issues/23
[#24]: https://github.com/voxgig/station/issues/24
[#26]: https://github.com/voxgig/station/issues/26
[#27]: https://github.com/voxgig/station/issues/27
[#29]: https://github.com/voxgig/station/issues/29
[#30]: https://github.com/voxgig/station/issues/30
[#31]: https://github.com/voxgig/station/issues/31
[#36]: https://github.com/voxgig/station/issues/36
[#37]: https://github.com/voxgig/station/issues/37
[#38]: https://github.com/voxgig/station/issues/38
[#39]: https://github.com/voxgig/station/issues/39
[#42]: https://github.com/voxgig/station/issues/42
[#45]: https://github.com/voxgig/station/issues/45
[#46]: https://github.com/voxgig/station/issues/46
[#47]: https://github.com/voxgig/station/pull/47
[#48]: https://github.com/voxgig/station/pull/48
[#49]: https://github.com/voxgig/station/issues/49
[#50]: https://github.com/voxgig/station/issues/50
[#51]: https://github.com/voxgig/station/pull/51
[#52]: https://github.com/voxgig/station/issues/52
[#53]: https://github.com/voxgig/station/issues/53
[#54]: https://github.com/voxgig/station/issues/54
[#55]: https://github.com/voxgig/station/issues/55
[#56]: https://github.com/voxgig/station/pull/56
[#57]: https://github.com/voxgig/station/issues/57
[#58]: https://github.com/voxgig/station/pull/58
[#59]: https://github.com/voxgig/station/issues/59
[#60]: https://github.com/voxgig/station/pull/60
[#61]: https://github.com/voxgig/station/issues/61
[#63]: https://github.com/voxgig/station/issues/63
[#64]: https://github.com/voxgig/station/issues/64
