# Design: declarative station config and dynamic SDK instances

Status: **implemented in all sixteen ports** (state refreshed 2026-12-15;
implemented in the canonical 2026-08-24; proposed 2026-08-22). An
extension of [`station.md`](./station.md), not a replacement. Stages
1–3b of §12 are merged in TypeScript; Stage 4 is partial (the feature
model declares `transport` and `instance`, and sdkgen generates adapter
self-registration for ts, js, go, py, rb, php and perl, which a fixture
suite in each holds, though no CI lane runs them yet); and Stage 5 has
carried the
front door to the fifteen other ports. All sixteen ports speak the §3
grammar. The live register is [`docs/plan/`](../plan/README.md).
§1's inventory describes the shipped system as it stood before this
work — the posture the design set out to change, kept as the record
of why.

> **Reconciled with voxgig/plugin.**
> [`station-and-plugin.md`](./station-and-plugin.md) now holds the
> agreed position between the two designs: **adopt the model, do not
> block on the library** — station built Stages 2–3 natively to
> plugin's semantics and plugin extracted them afterwards. Since
> D-2026-11-11-4 every port but javascript calls plugin's port of its
> language for the ref grammar, the feature order and the option
> ladder ([`station-plugin-adoption.md`](./station-plugin-adoption.md)).
> Five parts of this document change as a result, each amended in place
> and collected in §16:
>
> - **§2's identity** re-keys to `name$tag` refs: `sdk` keys become
>   refs and `sdk.<n>.api` is deleted, because the name before `$` is
>   the api.
> - **§3.1's `api` block** is retained and is now defined as plugin's
>   name-keyed `default` map — it declares no instance, which is what
>   it always meant and could not previously say.
> - **§3.3's shallow-merge rule** is preserved by declaring `policy`
>   and `options` as `$MERGE: replace` in the SDK definition shape,
>   rather than by a global rule plugin does not share.
> - **§8.4's ordering** adopts plugin's constraints and bands
>   throughout: the profile-level `order` list is **removed**, each
>   feature entry gains a reserved `order` object (`before`/`after`/
>   `band`), and station's pinned wrap position becomes a host pin.
>   The proposed `transport` field is **deferred, not deleted** — the
>   role becomes structural only once features are bindings, so it is
>   carried through the native phase, and §11 items 6–7 still land
>   because the native phase is what consumes them.
> - **§6.2's factory table** is the model plugin adopted for its own
>   catalog, and stays as written.
>
> Nothing else here is invalidated.

 Where the two
disagree, this document wins and names the section of `station.md` it
amends (§16 collects every amendment in one list).

Unqualified `typescript/...`, `go/...`, `spec/...` paths are relative
to this repo. Unqualified `ts/src/...` and `ts/project/.sdk/...` paths
are relative to the [sdkgen repo](https://github.com/voxgig/sdkgen),
as in `station.md`.


## 0. The use case this exists to serve

Two steps, and the whole design is accountable to them:

1. **Init station from a fully declarative config.**
2. **Get an SDK instance from station, dynamically, where it is
   needed.**

With four properties that turn those two lines into a real-world
component rather than a demo:

- **Scale.** A real project drives **at least 20 SDKs**. Twenty is the
  design point, not the stress case.
- **SDKs are not singletons.** One API can have **many instances**, each
  with its own configuration — `stripe$live` and `stripe$test`,
  `github-cloud` and `github$enterprise`, one tenant's endpoint and
  another's.
- **The config is plain JSON**, and it is validated with
  [voxgig/struct](https://github.com/voxgig/struct).
- **Secrets come from [sekreto](https://github.com/voxgig/sekreto) and
  nowhere else** — never inline in the config, never by a second
  mechanism — and that has to be coordinated with the generated SDKs,
  which have their own credential convention.
- **SDK features are managed universally** — activation and
  configuration for `retry`, `cache`, `debug`, `proxy` and the rest,
  across the whole fleet from one place, rather than by hand in 20 call
  sites (§8).

All of it works in every target language. `ts` is the tracer bullet.

The one-sentence answer:

> **`station.json` declares named SDK *instances* and the features they
> run; `station.sdk(name)` returns one, constructed lazily and cached;
> the registry is keyed by instance rather than by API; the config is
> normalized to its documented defaults and then validated against a
> struct shape that is closed by construction — so the grammar cannot
> express a credential, and a typo cannot survive `open()`.**


## 1. Why today's design does not do this yet

`station.md` is written for a different starting posture: an
application that already constructs its SDKs, adding station to what it
has. Everything in it is correct for that posture and load-bearing for
this one — the descriptor, the transport seam, copy-on-inject, the
sekreto division of labour. What it does not have is the declarative
front door. With receipts from the shipped code:

- **Nothing is declared; everything is discovered.** `station.json`
  today carries *overlay* config — `profiles.<p>.plugin.<slug>` —
  which modifies plugins that register themselves when app code
  constructs them. Delete every line of app code and station has zero
  integrations. The config describes adjustments to a set it does not
  own.
- **Binding needs the class in hand.** `station.connect(SDK)`
  (`typescript/src/Station.ts`) takes a constructor. At 20 SDKs that is
  20 imports resolved at startup whether or not the process touches
  them, and every call site must know which class it wants.
- **One plugin per API, enforced.** The registry is
  `Map<slug, PluginEntry>` and `_register` throws
  `station_bound_twice` on the second registration of a slug. Two
  instances of one API is not an unimplemented case; it is a
  prohibited one.
- **Identity is the API everywhere downstream.** `placeholderFor(slug)`
  yields one placeholder per API, so two live instances of the same API
  would be indistinguishable at the injection seam.
  `SecretBroker.value()` caches by slug. `StationEvent.plugin` carries
  the slug. `profile.plugin[slug]` is the config lookup. Instance
  identity has nowhere to live.
- **The config is unvalidated.** `loadConfig` is `JSON.parse` and
  nothing more. `resolveProfile` checks configured secret *names* with
  sekreto's `validname()` and nothing else. A typo'd key is caught, if
  at all, by a warning emitted at `close()` — after the process has run
  with a silently unconfigured integration. `station.md` §11 promises
  "a JSON Schema for `station.json` ships in the packages"; struct is
  the better answer and is already a dependency of this ecosystem in
  22 languages.

None of that is wrong. It is the imperative half of a component that
needs both halves.


## 2. Vocabulary

Three words, used precisely from here on. The middle one is new.

| term | is | identified by | example |
|---|---|---|---|
| **api** | a generated SDK — one OpenAPI definition, one package | the descriptor **slug** (the model's hyphenated `name`) | `voxgig-solardemo` |
| **instance** | one configured use of an api: its own base URL, secret, policy, options | the **ref** — `api$tag`, the key in `sdk` | `voxgig-solardemo$eu` |
| **plugin** | an instance *bound to a station* — a live client in the registry | the ref | — |

The change in one line: **a plugin used to be an api; a plugin is now
an instance.** Everything keyed by slug in the registry, the
placeholder, the event stream and the config becomes keyed by ref. The
descriptor stays keyed by api, because it describes the API and not the
use of it — and one descriptor is shared by every instance of its api
(§7.4).

**A ref is `api$tag`, and the part before `$` is always the api**
(`station-and-plugin.md` §3.1, plugin's §4). `stripe$test` is the
`test` instance of api `stripe`; `stripe` alone is the untagged
instance of it. There is no separate instance-name field and no `api`
key to keep consistent with the name — one token carries both, so every
log line naming an instance names its api.

The cost is **aliasing**, and it is worth stating plainly rather than
discovering later: an instance of `voxgig-solardemo` cannot be called
`solardemo`. The api slug is the name, so short local aliases become
`voxgig-solardemo$demo` or nothing at all. That is a real ergonomic
loss on long slugs, accepted because a second name that can disagree
with the first is the thing this identity exists to remove.

The degenerate case is the important one: **an instance whose ref is
just its api slug, and which is the only instance of that api, has
exactly today's behaviour** — the same resolved secret name, the same
env var, the same base URL, the same binding calls, and
`station.md` §11's two-line quickstart unchanged. Multi-instance is what you get when you
ask for it.

Two changes cross that line and are called out rather than buried,
because "unchanged" has to mean it:

- **the config key is renamed.** `profiles.<p>.plugin` becomes `sdk`
  and the old key is rejected by name (§3.4). Every block *means* what
  it meant; the key it sits under changes, and that is a one-line
  migration per file.
- **events gain an `api` field** (§7.3). Additive, so a consumer
  reading `plugin` is unaffected, but a byte-exact snapshot of the
  event stream is not.

Nothing else. No behavioural difference reaches a single-instance
project.


## 3. The config

### 3.1 Shape

`station.json`, complete grammar. Everything is plain JSON — no
functions, no references, no expressions, no environment interpolation
(§5.4 says why that last one is deliberate).

```json
{
  "station": 1,
  "profiles": {
    "<profile>": {
      "secrets": { "providers": [ /* sekreto ProviderSpec, verbatim */ ] },
      "feature": { "<feature-name>":  { /* fleet-wide feature defaults, §8.2 */ } },

      "api":     { "<api-slug>": { /* block — defaults for every instance of it */ } },
      "sdk":     { "<ref>":      { /* block — one instance, ref is `api$tag` */ } }
    }
  }
}
```

A **block** — the same keys in both positions:

| key | type | meaning |
|---|---|---|
| `package` | string | the module/package providing this api's SDK (§6.3) |
| `export` | string | the constructor's exported name; only needed for SDKs generated without the station feature (§6.3) |
| `base` | string | base URL override |
| `secret` | string, or a list of at most two | sekreto secret **names**, one per credential by position — never a value (§5) |
| `resolve` | `"library"` \| `"proxy"` | R1 in-process, or R2 proxy-side (`station.md` §5.3) |
| `policy` | `{ "hosts": [string], "mode": ... }` | egress allowlist, and §16's `mode` kill switch |
| `capture` | `"meta"` \| `"headers"` \| `"full"` | capture depth for this instance, read by the proxy (`station.md` §8.5) |
| `agent` | `{ "write": boolean }` | §16's per-instance opt-in for mutating agent operations, read by the proxy |
| `feature` | map | SDK features to activate and configure (§8) |
| `options` | map | extra options passed to the SDK constructor (§5.2 restricts it) |
| `active` | boolean | default `true`; `false` declares an instance without allowing it to be built |

`capture` and `agent` are read by the **proxy**, out of this same
file: it loads profiles itself (`station.md` §8.3) rather than taking
policy from anything a client registers. They are part of the shared
shape precisely because one `station.json` serves both the application
and the proxy — a shape admitting only the library's keys would make
the documented single file impossible, since the library validates it
at `open()` and would reject it as `station_config_invalid` before the
application could register at all.

`active` here means **barred from running** — a declaration that stays
in the file and in `instances()` while being refused a client. It is
not a runtime state, and the two are no longer spelled alike:
**voxgig/plugin's lifecycle status is `live`**, not `active`, precisely
so that this key can keep the name it already has in every port and
every `station.json` in the field. The key is the same predicate in
both repos — plugin's document `active` means *may this run*, which is
this one in the opposite polarity — so there is one config vocabulary
across the two designs and one runtime one.

This is also why `instances()` reports both `active` and `live`
(§6.1): they answer different questions, and the answers differ
routinely — a lazily-started instance is `active: true` and not yet
live. Station's boolean `live` is exactly plugin's `status == "live"`
(`station-and-plugin.md` §1).

**The two block positions differ in what they key, not in what they
hold.** An `sdk` block is keyed by **ref**: `stripe$test` is the `test`
instance of api `stripe`, and one token carries both, so there is no
`api` field to keep consistent with the key. An `api` block is keyed by
**api slug** and holds settings inherited by every instance of that
api, **declaring no instance of its own** — which is what an api block
always meant and had no way to state while the only per-definition slot
was an untagged instance (§16, `station-and-plugin.md` §2.4; it is
plugin's `default` map under station's spelling).

The two spec objects in the shape file are therefore **identical**, and
a guard test asserts it (§10.1), because they are one concept written
twice as data. An earlier draft had them differ by exactly one key,
`api`, on the `sdk` side; the ref re-key removed it and with it the
merge-phasing hazard §3.3 used to have to handle.

### 3.2 Twenty SDKs, twenty-six instances

```json
{
  "station": 1,
  "profiles": {
    "default": {
      "secrets": { "providers": [ { "kind": "env" } ] },

      "api": {
        "voxgig-solardemo": { "package": "@voxgig-sdk/voxgig-solardemo-sdk" },
        "stripe":  { "package": "@acme-sdk/stripe-sdk",
                     "policy": { "hosts": ["api.stripe.com"] } },
        "github":  { "package": "@acme-sdk/github-sdk" },
        "slack":   { "package": "@acme-sdk/slack-sdk" }
      },

      "sdk": {
        "voxgig-solardemo": { },
        "stripe":           { },
        "stripe$test":      { "base": "https://api.stripe.test",
                              "secret": "stripe_test.apikey",
                              "policy": { "hosts": ["api.stripe.test"] } },
        "github":           { },
        "github$ent":       { "base": "https://ghe.acme.internal",
                              "secret": "github_ent.apikey" },
        "slack$ops":        { "secret": "slack_ops.apikey" },
        "slack$alerts":     { "secret": "slack_alerts.apikey" }
      }
    },

    "prod": {
      "secrets": { "providers": [
        { "kind": "hashicorp", "addr": "https://vault.example.com",
          "auth": { "method": "kubernetes", "role": "acme" } } ] },
      "sdk": {
        "stripe$test": { "active": false },
        "stripe":      { "resolve": "proxy" }
      }
    }
  }
}
```

Four things to read out of that, because they are the requirements:

- **`stripe`, `stripe$test`, `github`, `github$ent`, `slack$ops`,
  `slack$alerts`** — six instances over three apis, each with its own
  base, secret and policy, all in JSON. Note what is *absent*: no block
  names its api, because every key already does. `voxgig-solardemo`
  shows the cost — the instance carries the api's full slug, a shorter
  alias being a second name to keep consistent (§2).
- **`api.stripe.policy.hosts`** is written once and applies to every
  stripe instance that does not say otherwise. At 20 apis this is what
  stops the file being repetitive — and `stripe$test`, which moves its
  `base` off the api's host, has to carry its own `policy` or the
  fail-closed host check in `station.md` §16 denies every request it
  makes. **An instance that overrides `base` away from the api's
  allowlist must override `policy` too.** That is the shallow-merge
  rule of §3.3 doing exactly what an allowlist wants — an inherited
  allowlist is never silently widened by a base URL — and it is the
  first thing `station.check()` should report on (§6.6).
- **The `prod` overlay is short**, because a profile overlays instances
  rather than redeclaring them. `stripe$test` is switched off in prod
  by one key; `station.sdk('stripe$test')` then fails loudly rather
  than quietly talking to a test endpoint from production.
- **There is no credential anywhere**, and §5.2 shows that is a
  property of the grammar rather than of the example.

### 3.3 Resolution order

`station.md` §3.5's total order, extended for the two block levels.
Lowest to highest precedence:

1. generated SDK `Config` defaults (including the feature's model defaults)
2. station feature options passed at SDK construction (in-code defaults)
3. base profile (`profiles.default`) — **`api`** block
4. base profile — **`sdk`** block
5. selected profile overlay — **`api`** block
6. selected profile overlay — **`sdk`** block
7. `VOXGIG_STATION_*` env vars
8. `Station.open(opts)`
9. per-call overrides — `connect`/`adopt` opts, `create(name, overrides)`

Steps 3–6 are one ordered merge, which is the whole point of writing
them in that order: **profile specificity outranks block specificity.**
A `prod` api-level `base` beats a `default` instance-level `base`,
because that is what an environment overlay is for; within one profile,
the instance beats the api default, because that is what an instance is
for. It degenerates to today's `base.plugin ⊕ overlay.plugin` when no
`api` blocks exist.

**Two mechanism rules make that order safe, and a port that skips
either reintroduces a real defect.**

*The api is known before anything merges, and the ref re-key is what
made that true.* An api block is keyed by api slug. Under the old
free-form identity, which api an instance used was itself a merged
value, so the merge could not be a flat pass over both maps and a port
that got the phasing wrong silently picked another api's defaults. With
`api$tag` refs the api is the part of the key before `$` — lexical,
available before any merge, and not overridable by an overlay. So:

1. resolve the api from the ref — the substring before `$`;
2. merge the four sources **in the order §3.3 states**, each over the
   one before it:

   `base.api[<api>]` ⊕ `base.sdk[<ref>]` ⊕ `overlay.api[<api>]` ⊕ `overlay.sdk[<ref>]`

**That is one flat left-to-right merge, and it must not be reorganized
into "collapse each namespace, then put instance over api."** Collapsing
first computes `(base.api ⊕ overlay.api)` and `(base.sdk ⊕ overlay.sdk)`
and then lets *every* instance value beat *every* api value — the exact
opposite of "profile specificity outranks block specificity". A
production `api.stripe.policy` would then fail to override a default
profile's `sdk.stripe$test.policy`, silently keeping the wider
allowlist in production, which is the failure §3.2 designs against.

Earlier drafts of this section had precisely that shape — one namespace
at a time, composed at the end — and were wrong before the ref re-key
as well. The re-key removed the **api-resolution phase**; it does not
remove the **interleave**, and conflating the two is how the wrong
algorithm survives a rewrite. What is genuinely gone is the phasing
hazard: the api can no longer be a merged value, so no order of these
four steps can select the wrong one.

*Absent keys stay absent through the merge, and block defaults are
applied once, to the fully merged instance.* This is the rule §4.2's
normalization must not be confused with, and it is worth showing why
rather than asserting it. Take a base that declares an instance
properly and an overlay that only moves its base URL:

```json
"default": { "sdk": { "taskpad$a": { "active": false } } },
"prod":    { "sdk": { "taskpad$a": { "base": "https://prod.example" } } }
```

If the overlay block had defaults filled in before merging, it would
carry a synthesized `active: true`, and that would overwrite the base's
`false`: the instance would be **live in production despite being
declared inactive** — a one-key environment override silently
re-enabling a disabled integration. So: merge the blocks as authored,
then apply `active` → `true` to the result. The `instance` corpus
section carries exactly this case.

**This example used to carry a second failure and no longer can.**
Before the ref re-key it also synthesized `api: "pad-a"`, so the merged
instance named a *different SDK* as well as being live. That half is
now impossible — the api is the ref's own prefix and no default can
manufacture it — while the `active` half is untouched, which is why the
rule still has to be stated and pinned.

Two rules survive unchanged from `station.md` and one is corrected:

- **`secrets.providers` replaces wholesale**, never merges (`station.md`
  §3.5, §5.2).
  It is profile-level, so this is untouched by the block levels.
- Merging within a block is **shallow, per key**, and under plugin this
  is declared rather than assumed: `policy` and `options` carry
  `{"$MERGE": "replace"}` in the SDK definition shape, because plugin's
  library default is a deep map merge and an allowlist that widens
  because two precedence levels merged is the failure this rule exists
  to prevent (`station-and-plugin.md` §2.5). `station.md` §3.5 says
  "deep-merge per plugin"; the TypeScript and Go ports both implement a
  shallow per-key merge and their comments say so
  (`typescript/src/profile.ts`, `go/station/profile.go:93`). The
  implementations agree with each other and the prose is the outlier.
  **Settled as shallow** — it is the rule that reads the same in 22
  languages — and `station.md` §3.5 is corrected (§16). The visible
  consequence: an overlay's `policy` replaces the base's `policy`
  entirely rather than merging `hosts` into it. That is also the safer
  reading for an allowlist.
- Profile selection is unchanged, and follows the same precedence as
  everything else: `Station.open({profile})`, else
  `VOXGIG_STATION_PROFILE`, else `default` — the explicit option
  outranks the environment, as steps 7 and 8 above require and as every
  shipped `selectProfile` already implements
  (`typescript/src/profile.ts`). `station.md` §3.5 states only the env
  var and the default; it is completed here rather than changed (§16).

### 3.4 Migration from `plugin`

`profiles.<p>.plugin` becomes `profiles.<p>.sdk`. That is the whole
migration for a single-instance project: the keys used to be api slugs
and are now **refs**, and an untagged ref *is* an api slug, so **every
existing block means exactly what it meant before under the new key.**

A project that wants a second instance of an api adds a tag —
`stripe$test` beside `stripe` — and writes no other identity. There is
no rename of the existing key and no `api` field to add, which is the
property the ref form was chosen for.

**Multi-instance projects keep their environment variables too, and
that is worth stating because it is the migration's real cost
question.** Secret names derive through `envtoken`, which maps `-` and
`$` alike to `_` (§5.1), so an instance renamed from `stripe-test` to
`stripe$test` derives the *same* `stripe_test.apikey` and therefore the
same `STRIPE_TEST_APIKEY`. Nobody has to re-issue a credential or edit
a deployment to adopt refs. The one thing to check on the way through is
§5.1's collision rule: the same insensitivity that preserves the
variable is what makes `stripe$test` and a `stripe-test` api collide,
and `open()` reports that rather than resolving it.

Station is pre-1.0 and unreleased. `plugin` is **removed**, not
aliased, and validation rejects it by name with a message that says
what to rename — a deprecated alias would be a second grammar for one
concept in 17 ports, which is the defect class this repo's parent
project has spent five fixes on. The `profile` section of
`spec/station.json` is rewritten in the same change.


## 4. Validating with voxgig/struct

### 4.1 Why struct, and what it buys

struct ships `validate(data, spec, {errs})` in
[22 language ports at full canonical parity](https://github.com/voxgig/struct),
pinned by a shared corpus — the same discipline sekreto and station
themselves run on. So the shape can be **data**: one JSON file, read by
every port, producing the same verdict and the same message paths
everywhere. That is a strictly stronger position than a JSON Schema
(which would need a validator dependency per language, and would be
the only such dependency in a design whose `station.md` §10 forbids them).

Three struct properties do the real work, all verified against
`@voxgig/struct@0.2.2` while writing this:

- **Maps are closed by default.** An unexpected key is an error naming
  the key and its path. This is what turns typo-catching from a
  `close()`-time warning into an `open()`-time failure.
- **`errs` collects instead of throwing.** Every problem in the file is
  reported in one message, not the first one.
- **`` `$OPEN` ``** re-opens a map where a foreign grammar has to pass
  through untouched.

### 4.2 Normalize, then validate

The non-obvious part, and the reason this section exists rather than
just naming a shape file.

struct drops the unexpected-key check for a map whose spec node ends up
empty — "an empty spec object means the object can be open". An
optional key is expressed as `` ['`$NOF`',{min:1},'`$NIL`', spec] ``, and when
the data does not carry that key the validator removes it from the spec
node. So **a block whose keys are all optional degenerates into an open
map exactly when the data has none of them** — and `{"solar": {"bass":
1}}` validates clean. The one property the whole exercise is for,
silently absent in the one case that matters.

Wrapping containers in `` `$NOF` `` has a second cost: the failure
message collapses to `to be at least 1 of nil, {…whole spec dumped…}` instead
of naming the offending path, and sibling errors stop accumulating.

So the pipeline is two steps, and the first one is what makes the
second honest:

> **`normalizeConfig(raw)` materializes every documented default;
> `validateConfig(normalized)` then runs a shape with no optional
> containers at all.**

`normalizeConfig` fills in, defensively — a node that is not the kind
it expects is left alone for `validate` to reject with a proper
message:

- `station: 1` when absent;
- `profiles: {}` when absent;
- per profile: `secrets.providers` → `[{"kind":"env"}]` (the documented
  default chain), `api` → `{}`, `sdk` → `{}`;
- per profile: `feature` → `{}`;
- per block: `active` → `true`, `feature` → `{}`;
- per feature entry, at every level: `active` → `true`. A feature named
  in the config is one you are asking for; the SDK's own default is
  `active: false` for all but `log`, and `{"retry": {"retries": 3}}`
  plainly means "retry, with three attempts". It also keeps the feature
  map closed for the same reason every other block needs one present
  key.

After normalization every container is present, so the shape can
require them, so unexpected-key detection is live at every level and
every error names its path.

**The normalized form is an input to validation and to nothing else.**
The one remaining block-level default — `active` — must *not* be
materialized before the profile merge, because a default synthesized
into an overlay block overwrites the base's real value and produces the
silently-reactivated failure worked through in §3.3. (`api` was the
second such default and is **gone**: the ref carries the api, and
`sdk.<ref>.api` is now an unexpected key that validation rejects. A
normalizer still synthesizing it would write an invalid field.) So the
two consumers read the same defaults table at different moments:

| consumer | when defaults are applied | why |
|---|---|---|
| `validateConfig` | before, to every block | a block with no present keys is an open map (above) |
| the resolver | after, to the merged instance | an absent key must stay absent through the merge (§3.3) |

Written as one defaults table and two callers, not as two lists that
drift. The profile-level containers (`secrets.providers`, `api`, `sdk`)
are safe to materialize early either way — they are containers, and a
missing one merges as empty regardless — so only that one block key
carries the timing rule.

The normalizer is roughly 30 lines and pure data-in/data-out, which is
what makes it portable to 22 languages and expressible in the corpus.

### 4.3 The shape

`spec/config-shape.json`, in full. This is the artifact; it is verified
against the cases in §4.5.

```json
{
  "station": [
    "`$EXACT`",
    1
  ],
  "profiles": {
    "`$CHILD`": {
      "secrets": {
        "providers": "`$LIST`"
      },
      "api": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "package": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$STRING`"
          ],
          "export": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$STRING`"
          ],
          "base": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$STRING`"
          ],
          "secret": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$STRING`",
            ["`$CHILD`", "`$STRING`"]
          ],
          "resolve": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            [
              "`$EXACT`",
              "library"
            ],
            [
              "`$EXACT`",
              "proxy"
            ]
          ],
          "policy": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            {
              "hosts": [
                "`$CHILD`",
                "`$STRING`"
              ]
            }
          ],
          "options": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$MAP`"
          ],
          "feature": {
            "`$CHILD`": {
              "active": "`$BOOLEAN`",
              "order": {
                "before": ["`$NOF`", {"min": 1}, "`$NIL`", "`$STRING`", ["`$CHILD`", "`$STRING`"]],
                "after": ["`$NOF`", {"min": 1}, "`$NIL`", "`$STRING`", ["`$CHILD`", "`$STRING`"]],
                "band": ["`$NOF`", {"min": 1}, "`$NIL`", "`$INTEGER`"]
              },
              "`$OPEN`": true
            }
          }
        }
      },
      "sdk": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "package": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$STRING`"
          ],
          "export": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$STRING`"
          ],
          "base": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$STRING`"
          ],
          "secret": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$STRING`",
            ["`$CHILD`", "`$STRING`"]
          ],
          "resolve": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            [
              "`$EXACT`",
              "library"
            ],
            [
              "`$EXACT`",
              "proxy"
            ]
          ],
          "policy": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            {
              "hosts": [
                "`$CHILD`",
                "`$STRING`"
              ]
            }
          ],
          "options": [
            "`$NOF`",
            {"min": 1},
            "`$NIL`",
            "`$MAP`"
          ],
          "feature": {
            "`$CHILD`": {
              "active": "`$BOOLEAN`",
              "order": {
                "before": ["`$NOF`", {"min": 1}, "`$NIL`", "`$STRING`", ["`$CHILD`", "`$STRING`"]],
                "after": ["`$NOF`", {"min": 1}, "`$NIL`", "`$STRING`", ["`$CHILD`", "`$STRING`"]],
                "band": ["`$NOF`", {"min": 1}, "`$NIL`", "`$INTEGER`"]
              },
              "`$OPEN`": true
            }
          }
        }
      },
      "feature": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "order": {
            "before": ["`$NOF`", {"min": 1}, "`$NIL`", "`$STRING`", ["`$CHILD`", "`$STRING`"]],
            "after": ["`$NOF`", {"min": 1}, "`$NIL`", "`$STRING`", ["`$CHILD`", "`$STRING`"]],
            "band": ["`$NOF`", {"min": 1}, "`$NIL`", "`$INTEGER`"]
          },
          "`$OPEN`": true
        }
      }
    }
  }
}
```

`api` and `active` are required rather than optional — normalization
guarantees both are present, and requiring at least one key per block
is precisely what keeps the block closed.

**A feature's options stay `` `$OPEN` ``**, also by design rather than
omission: which options a feature accepts is the SDK's declaration, not
station's, and station does not hold a descriptor at `open()`. Only
`active` and the reserved `order` (§8.4) are typed statically, and
alike at all three levels a `feature` map sits (§8.2): the profile and
both blocks. The rest is checked — closed, against the
SDK's own key set — at bind time (§8.5), which is the earliest moment
the answer exists.

**`secrets.providers` is `` `$LIST` `` and nothing more**, by design
rather than by omission. `station.md` §5.2 and §19 say station neither
extends nor validates sekreto's `ProviderSpec` grammar, so every
provider sekreto gains is available the day it lands and sekreto's own
error message is the one the developer sees. Station checks that the
chain is a list; sekreto checks what is in it. A memory store's
`values` are made text on the way, as `station.md` §5.2 says.

### 4.4 One honest limit, and one closed

- **`policy` stays optional, so its errors are the generic
  `` `$NOF` `` form.** It cannot be normalized away: a default
  `{"hosts": []}` would mean *deny everything*, which is not what
  "absent" means. A typo inside it is still caught (`hosts` is required
  when `policy` is present), just reported as
  `policy to be at least 1 of nil, {hosts:[child,string]}` rather than by path.
  Accepted.
- **`` `$CHILD` `` in list mode skipped element 0, and struct now
  checks it.** `validate_CHILD` installed the template across the
  data's indices, set `keyI = 0` and returned element 0 as the slot
  value, and the injection loop resumed past it, so `[1]` and
  `[1, "b"]` both passed, at any list length. It reached every string
  list in the shape: `policy.hosts`, `policy.allow.op` and
  `policy.allow.method`, and §8.4's per-feature `order.before` and
  `order.after`. So `validateConfig` carried an explicit first-element
  check for each, raising the same `station_config_invalid` the shape
  would, pinned in the corpus so the workaround would be removed
  deliberately rather than forgotten.

  Filed as voxgig/struct#113 and fixed there. W4.8 removed station's
  checks once every port that runs the `config` section was shown to
  refuse a bad element 0 through struct alone. struct now reports it
  in the generic `` `$NOF` `` form: `order.before to be at least 1 of
  nil, string, [child,string]` for the `order` pair, and `policy to be
  at least 1 of nil, {allow:…` for the three policy lists, since
  `policy` is itself optional. The corpus pins those spellings.

  Taking the checks out showed one more gap. The shape typed `order`
  only in the profile's `feature` map, while the check ran at all three
  levels a `feature` map sits (§8.2). Inside an `api` or `sdk` block,
  element 0 had been station's to refuse, and every later element and
  `band` nobody's. Both blocks' `feature` maps now carry the same
  `order` (§4.3), so struct checks every element and `band` at every
  level, and the corpus pins an entry in each block.

  The lesson outlives the gap. An earlier draft of this section put
  the reach at `hosts` alone, then added `order` without revisiting
  the count: a documented defect becomes two when a rewrite is not
  revisited. W4.8 met it once more, counting the lists `order` holds
  but not the levels it sits at.

### 4.5 What the shape catches

Verified against `@voxgig/struct@0.2.2`, and the element-0 and block
rows again in W4.8 against the struct every port takes; these become
the `config` section of the conformance corpus (§10.1).

| case | verdict |
|---|---|
| `{"station":1}` | passes — an empty config is legal |
| `{"station":1,"profiles":{"default":{"sdk":{"solar":{}}}}}` | passes — `api` defaults to the key |
| the §3.2 twenty-SDK config | passes |
| `sdk.solar.bass` | `Unexpected keys at field profiles.default.sdk.solar: bass` |
| `sdk.solar.apikey` | `Unexpected keys at field profiles.default.sdk.solar: apikey` |
| `sdk.s.token` | `Unexpected keys at field profiles.default.sdk.s: token` |
| top-level `profile` (for `profiles`) | `Unexpected keys at field <root>: profile` |
| `profiles.default.sdks` | `Unexpected keys at field profiles.default: sdks` |
| `secrets.provider` | `Unexpected keys at field profiles.default.secrets: provider` |
| `api.x.packag` | `Unexpected keys at field profiles.default.api.x: packag` |
| `api.x.api` | `Unexpected keys at field profiles.default.api.x: api` |
| `"station": 2` | `Expected field station to be exactly equal to 1` |
| `resolve: "vault"` | `to be at least 1 of nil, [exact,library], [exact,proxy]` |
| `base: 8080` | `to be at least 1 of nil, string, but found integer: 8080` |
| `policy: {host:[…]}` | fails (generic `$NOF` form, §4.4) |
| `profiles: []` | `Expected field profiles to be map, but found list` |
| the §8.2 three-level feature config | passes |
| `profiles.default.features` (typo for `feature`) | `Unexpected keys at field profiles.default: features` |
| `feature.retry.active: "yes"` | `Expected field ... .active to be boolean, but found string: yes` |
| `order: ["test", 7]` | `to be at least 1 of nil, string, [child,string]` |
| `feature: []` | `Expected field profiles.default.feature to be object, but found list` |
| `feature.retry.retires: 5` | **passes statically** — caught at registration by §8.5 when `retry` is `strict`, with the declared key list; a feature that is not strict takes it, as the SDK does |
| `order: [7]` | `order.before to be at least 1 of nil, string, [child,string]` (the §4.4 element-0 gap, closed upstream) |
| `order` in an `api` and an `sdk` block | passes |
| `sdk.solar.feature.retry.order.before: [7]` | `sdk.solar.feature.retry.order.before to be at least 1 of nil, string, [child,string]` (§4.4) |
| `api.solar.feature.retry.order.after: ["test", 7]` | `api.solar.feature.retry.order.after to be at least 1 of nil, string, [child,string]` |
| `sdk.solar.feature.cache.order.band: "inner"` | `sdk.solar.feature.cache.order.band to be at least 1 of nil, integer` |
| `policy.hosts: [1]` | fails (generic `$NOF` form, §4.4) |
| `feature.station.active: false` | `station_feature_reserved` (§8.4) |
| `options.feature.retry` | `station_feature_reserved` (§8.6) |
| `secret: "voxgig_solardemo.apikey"` | passes — a valid sekreto name (§5.2) |
| `secret: "sk-live-abc123"` | `station_config_secret` — not a valid sekreto name |
| three separate errors in three instances | **all three reported in one message** |

### 4.6 Cost

Normalize + validate is linear in instance count at ≈0.7 ms per
instance on Node 22 (1 → 1.5 ms, 20 → 15 ms, 100 → 66 ms, 200 →
132 ms). It is the dominant cost of `Station.open()` and it is paid
once per process.

**Budget: ≤25 ms at the 20-instance design point, measured in CI.**
There is no `validate: false` escape hatch, and there will not be one:
this is the file that decides which credential reaches which host, and
an option to skip checking it would be taken in exactly the deployment
where it matters. If the budget is ever busted the fix is in struct.


## 5. Secrets

`station.md` §5 is unchanged in principle — *application code names a
secret; sekreto resolves it; station places the value where the
application cannot reach it and the wire still gets it.* Three things
change because instances now exist, and one guarantee gets stronger.

### 5.1 Names are per instance

`secretnameDefault` takes the **instance name**, not the slug:

> `envtoken(instanceName).toLowerCase() + '.apikey'`

using the same `envtoken` helper as today (`typescript/src/descriptor.ts`),
which is the one place that grammar lives.

The single-instance case is unchanged to the byte. Instance
`voxgig-solardemo` → `voxgig_solardemo.apikey` → sekreto's `envkey()` →
`VOXGIG_SOLARDEMO_APIKEY` — exactly what sdkgen's `envName()` emits and
exactly what the generated README documents. `station.md` §5.1's
promise, that a project which configures nothing keeps reading the env
var it reads today, survives intact.

Multi-instance follows the same rule with no special case: `stripe$test`
→ `stripe_test.apikey` → `STRIPE_TEST_APIKEY`. Each instance has its own
credential because each instance *is* a separate credentialed use of the
API, and the env var a developer has to set is derivable from the name
they chose. Where that is not wanted — several instances sharing one key
— `secret` at the **api** level names it once for all of them (§3.3),
which is the case the api block exists for.

**`envtoken` is lossy, so derived names can collide, and a collision
here is two integrations quietly sharing one credential.** It collapses
*any* run of non-alphanumerics to `_`, so `$` and `-` are
indistinguishable downstream: the ref `stripe$test` and an untagged
instance of an api slugged `stripe-test` both derive
`stripe_test.apikey`. That pairing is the realistic one rather than a
contrived one, because api slugs are hyphenated by construction (§2) —
so a fleet that has both a `stripe-test` api and a `test` instance of
`stripe` collides by default. Since §5.3 keys the resolution cache by
secret name, the second instance would silently receive the first's
value while this section claims each has its own. So the derived names
are checked for uniqueness at `open()`: **two instances whose
*resolved* secret names are equal, where at least one of them was
derived rather than written, is `station_secret_collision`**, naming
both instances and the shared name. Two instances that *explicitly*
name the same secret are not a collision — that is the shared-key case
the api-level `secret` exists for, and saying so out loud is how you
ask for it.

**An instance whose credential is two values has two names, by
position** (`station.md` §5.1). The second derives `.secret` where the
first derives `.apikey`, and a block's `secret` is a string, which
names the first, or a list of at most two, which names the first and
the second: `["lob.user", "lob.pass"]`. A position the list does not
reach keeps its derived name, so `["lob.user"]` reads as `"lob.user"`
does, and `[]` derives both: it is how a file that validates sets an
api-level list aside, since §5.2 refuses `secret: null`. An instance's
list replaces its api's whole, as every block key replaces (§8.3). A
list of three or more is `station_config_invalid`, at `open()` and in
`resolveProfile` alike, before any name in it is read. The station
feature's own `secret` option also replaces the list whole wherever it
is set; it takes a name or a list of names, as a block's `secret` does,
is checked at construction as `resolveProfile` checks a block's
(`station.md` §5.1), and its unset default is the empty string.

The collision rule covers every resolved name, first and second,
written or derived. Two instances whose derived second names alone are
equal collide; so does a name one instance writes, in either position,
that another derives, in either; and so does one instance whose written
first name is its own derived second, `"lob.secret"` on `lob`, which
would make its two values one. Every first name is checked before any
second, so a collision of first names reads as it did before the list.
A one-credential API pays for this: two instances that write distinct
first names still collide when their derived second names meet, and
the remedy is the one any collision has, to write the name.

Where this departs from the proposal W11.4 started from:

- **An empty string is never a name.** The proposal derived a position
  whose entry was empty. struct's `` `$STRING` `` refuses the empty
  string in every port, as struct's own corpus pins, so the shape
  refuses `""` and `["", "lob.pass"]` at `open()` with
  `station_config_invalid`, and `resolveProfile` refuses either with
  `station_secret_name`. A list that derives the first and names the
  second writes the derived name: `["lob.apikey", "lob.pass"]`.
- **A name sekreto rejects is refused at `open()` as §5.2 refuses it,**
  `station_config_secret`, with the position in the path:
  `profiles.default.sdk.a.secret.1`. `station_secret_name`, which names
  the position in words (`second secret name rejected by sekreto`), is
  `resolveProfile`'s, reached without validation, and the proxy's,
  which reads the file without struct.

The `secretname` corpus section extends to cover instance names in both
directions and the collision case, because this is still the point where
three independently maintained grammars meet.

### 5.2 The grammar cannot express a credential

Scoped precisely, because this is a security claim and the wrong
version of it is worse than none.

**What is structural.** Every block map is closed (§4.1) and not one
block key holds a value: `secret` holds a *name*, further checked by
sekreto's `validname()` at profile-resolution time as today. `apikey`,
`token`, `password`, `key`, `credential` are not in the grammar, so
writing one is `station_config_invalid` naming the key and the path
(§4.5). For the eight-key grammar this is a proof, not a policy.

**Where it stops being structural.** `options` is an arbitrary map — it
has to be, it is passthrough to a generated constructor — so it is the
one place a value can hide. Three defences, in decreasing strength, and
then the residual:

1. **`validateConfig` scans `options` and `feature` recursively** —
   every nested map and list, not just the top level — and rejects
   credential-shaped keys with `station_config_secret`. The list:
   `apikey` (the generated SDK's actual credential option, so this one
   is not a guess); `auth`, `authorization`, `token`, `secret`,
   `password`, `credential`, `bearer`; and any key whose `envtoken`
   normalization ends `_KEY`, `_TOKEN`, `_SECRET` or `_PASSWORD` —
   which is what catches `access_key`, `X-Api-Token` and friends in one
   rule rather than a growing list of spellings. Plus one rule that is
   about values rather than keys, because the `proxy` feature makes it
   concrete: **a string that parses as a URL carrying userinfo** —
   `http://user:pass@proxy.internal:8080` — is rejected wherever it
   appears, with the remediation naming `proxy.fromEnv` (§8.6).

   **A key that holds a secret *name* is exempt, and this is not a
   loophole — it is the whole design.** The top-level `secret` key holds
   a name or a list of names, and so does station's own feature option
   of the same name (`config.options.secret`, `station.md` §9). A
   blanket key deny-list would reject the very mechanism that keeps
   values out of the file. The rule: **a `secret`-named key whose value,
   or each name in a block's list, passes sekreto's `validname()` *and*
   the run bound below is a name and is allowed; anything else under
   that key is `station_config_secret`.**

   **What `validname()` actually excludes, stated precisely, because
   this is the load-bearing check and it was designed as a name grammar
   rather than as a credential filter.** It is
   `^[a-z0-9_]+$` per dot-separated part, so it rejects anything
   carrying uppercase, hyphens, `+`, `/` or `=` — which is most real
   credential formats: Stripe's `sk_test_`/`sk_live_` keys and GitHub's
   `ghp_` tokens each carry a mixed-case random suffix, and base64
   payloads and JWTs carry `+`, `/` or `=`.

   *Their literal forms are deliberately not reproduced here.* A
   section arguing that credentials do not belong in files should not
   carry credential-shaped strings, and this is not a stylistic point:
   an earlier draft of this paragraph pasted a real-format Stripe test
   key as an illustration, and GitHub's push protection rejected the
   commit. The tooling was right, and the incident is the shortest
   available argument for §6.6 running `check()` in CI.

   It does **not** exclude a lowercase token:
   `550e8400e29b41d4a716446655440000` (a UUID with its hyphens stripped)
   and any lowercase hex secret pass it cleanly. A character class
   cannot tell a name from a secret, and pretending otherwise would be
   the wrong version of a security claim.

   So one bound is added, and it targets exactly that gap: **a `secret`
   value containing an unbroken alphanumeric run of 24 characters or
   more is `station_config_secret`.** Derived names break on every
   separator — `voxgig_solardemo.apikey` runs 6/9/6 — and a hand-written
   name for a human to read does too; a 32-character unbroken run is not
   a name anybody writes. It is a backstop rather than a grammar, and it
   is stated as one.

   **The residual, precisely.** A short lowercase secret with a
   separator in it still passes both checks. What saves that case is not
   the grammar but the consequence: station hands the value to sekreto
   as a *name*, the lookup finds nothing, and the request fails —
   loudly, at bind time, and before anything reaches the wire. So the
   accurate claim is that **a credential under `secret` cannot be used,
   not that it cannot be written.** It would still be sitting in a
   committed file, which is why the bound exists at all and why
   `check()` running in CI (§6.6) is the thing that actually finds it.
2. **At construction, station knows the descriptor**, and the
   descriptor names this API's auth prefix and header. So the
   *instance-specific* check that validation cannot do — "does this
   `options` map set anything this SDK would actually send as a
   credential?" — happens where the answer is knowable: at bind time,
   and eagerly for every instance under `station.check()` (§6.6).
3. **The value never survives anyway.** A credential option that got
   past both is taken out of the options every construction path
   builds, and hoisted into the broker, before the SDK is constructed
   (`station.md` §3.6); one the instance did not need is dropped, and
   either way a warning event names it.

**The residual, stated.** A determined author can still put a working
credential in `options` under a key none of the above recognises and
that the SDK forwards — a custom header the descriptor does not model,
say. Nothing short of validating `options` against a per-SDK schema
closes that, and station has no descriptor at validation time. So the
honest claim is the one this section is now titled with: **the grammar
cannot express a credential, and `options` is scanned rather than
proven.** A project that wants the proof restricts `options` to the
empty map and passes everything in code.

A project that genuinely needs a non-credential option matching one of
those names sets it in code (`create(name, {options})`, precedence step
9) — the config file is the wrong place for it either way.

### 5.3 One sekreto per station, not one per instance

At 20 SDKs this stops being a detail. The station builds **one** sekreto
instance from the profile's provider chain and every plugin resolves
through it, so a Vault login, a token renewal and a provider cache are
paid once per process rather than 26 times.

The broker's internal keying is corrected while it is being touched.
Today `SecretBroker` caches by slug (`typescript/src/secrets.ts`), which
at instance granularity is simply wrong. The decomposition is:

- **hoisted overrides keyed by instance** — a credential construction
  took out of one client's options is a property of that one client;
- **the resolution cache keyed by secret name** — so several instances
  naming one secret share a single resolution, which is the behaviour
  the api-level `secret` key implies;
- **the scrub list** unchanged: every value the broker ever held, exact
  match, no length floor (`station.md` §7).

### 5.4 No interpolation, and why

The config carries no `${ENV_VAR}` expansion, no `!file` includes and
no expressions. It is JSON that means what it says. Interpolation would
be a second secret-fetching mechanism sitting beside sekreto, with none
of sekreto's provider chain, miss/error distinction, plaintext refusal
or redaction — and it is how credentials end up in config files in the
first place. Naming a secret and letting sekreto resolve it is not a
restriction here; it is the feature.

### 5.5 Coordinating with the generated SDKs

Generated SDKs have their own credential story — one env var,
`<NAME>_APIKEY` — and station must compose with it rather than race it.
Four rules:

1. **Bound instances never resolve their own secret.** The SDK holds
   the placeholder, station's broker holds the value, injection happens
   at the transport seam (`station.md` §5.3, unchanged). If an SDK ever
   grows a direct sekreto integration it must be inert while a station
   binding is present, or the same secret gets resolved twice by two
   caches with two lifetimes.
2. **Unbound SDKs are untouched.** R0 is today's behaviour: the SDK
   reads its env var. Station changes nothing for code that does not use
   it.
3. **The name is the bridge.** `envkey(secretname) == envName(slug)` for
   the default single-instance case, pinned in the corpus in both
   directions. A project migrating from R0 to R1 changes no environment.
4. **Batch on demand.** `station.warm()` resolves secrets in one
   `sekreto.all(names)` call. At 20 instances against a remote vault,
   lazy per-first-request resolution is 20 sequential round-trips
   spread over the first minute of process life; `warm()` makes it one,
   at a moment the application chooses. It is opt-in — `open()` does no
   I/O (§6.5) — and it is the mechanism `station.md` §5.3 already
   reserved for multi-credential plugins.

   **The no-argument form warms *active* instances only.** In the §3.2
   prod profile `stripe$test` is deliberately inactive; warming it would
   ask the production provider chain for `stripe_test.apikey` — a secret
   that deployment has no business holding, and whose absence would turn
   a convenience call into a startup failure. Reaching for a credential
   belonging to a disabled integration is the wrong default in both
   directions. `warm(names)` warms exactly what it is given, inactive
   included, because an explicit name is an explicit request.

   **A hoisted credential answers for its own instance alone.** An
   instance whose resident credential was hoisted (`station.md` §5.3) is
   warmed by that credential and asks the provider chain nothing. The
   instances that share its secret name are warmed only when the chain
   holds the secret: resolving the shared name through the hoisted
   instance would report each of them warmed off a credential none of
   them can read.


## 6. Getting an SDK

### 6.1 The surface

```ts
const station = Station.open()          // declarative init; no SDKs constructed
const stripe  = station.sdk('stripe')   // built on first ask, cached, ready
const test    = station.sdk('stripe$test')
```

| call | does |
|---|---|
| `station.sdk(name)` | the instance, constructed on first call and cached; same name → same object |
| `station.create(name, overrides?)` | an uncached client from the same resolved config plus overrides |
| `station.instances()` | every **declared** instance: name, api, active, live, rung |
| `station.features(filter?)` | the fleet feature view: instance × feature, effective options, and which config level set each (§8.7) |
| `station.plugins()` | every **live** plugin — as today, now one entry per instance |
| `station.check()` | eagerly resolve and construct every active instance; for CI (§6.6) |
| `station.warm(names?)` | batch-resolve secrets for active instances (§5.5) |
| `await station.load()` | ts/js only: preload ESM packages into the factory table (§6.3) |
| `Station.provide(api, factory)` | register an api's `{construct, config}` pair (§6.2) |

Retained unchanged in kind, because the imperative path is still the
retrofit path and still how a project with no config file starts:

- `station.connect(SDK, opts?)` — constructs an anonymous instance named
  by the api slug. Identical to today.
- `station.connect(SDK, { as: 'eu' })` — **`as` is a tag, not a free
  name.** The api comes from the SDK being passed, so the resulting ref
  is `<api>$<tag>` — `voxgig-solardemo$eu` — and multi-instance works
  imperatively too. A full ref is also accepted, and is validated: its
  name must equal the SDK's api slug, or it is
  `station_instance_api`. Both forms are needed because the imperative
  path is where the api is implicit in an argument rather than written
  in a key, and an `as` that took an arbitrary name would reintroduce
  exactly the second-identity problem the ref re-key removed — under
  the ref invariant `as: 'solar-eu'` would denote the untagged
  `solar-eu` *definition*, not an instance of the SDK just handed in,
  and registry grouping, api defaults and every ref consumer would
  disagree about what it is.
- `station.adopt(SDK, opts?)` — unchanged (`station.md` §3.1).
- `station.options(instanceName?, extra?)` — the inverted binding for
  static languages, now able to say which instance it is building.

`sdk(name)` caching is what makes "get it where you need it" a real
instruction: call it in a request handler, in a worker, in a test — the
first call pays construction, the rest are a map lookup. `create()`
exists for the case that genuinely wants a distinct client (a
per-request credential scope, a test double) and is deliberately the
longer name.

**`create()` needs its own registry identity**, or it cannot do what it
says. §7.5 registers every constructed adapter under its instance name
and §6.4 keeps `station_bound_twice` for a second binding of one name,
so a second `create('stripe')` — or the first one after `sdk('stripe')`
— would throw, which is exactly the per-request case the row above
promises. So a client from `create(ref)` registers under an
**auto-assigned tag**: plugin's `tag: '?'` (§4 rule 3 there) takes the
lowest unused positive integer, giving `stripe$1`, `stripe$2`, … and
returning the assigned ref.

An earlier draft invented a `name#<n>` derived identity for this, with
`instance: name` naming the declared instance it came from. The
reconciliation replaces it (§16): an auto-tagged instance is an
**ordinary instance**, not a parallel identity scheme, so `plugins()`,
the placeholder, the event stream and `station_bound_twice` all keep
working on one identity model rather than two. Everything the derived
form bought still holds:

- the registry key is unique, so `station_bound_twice` keeps meaning
  what it means: one *binding* per identity, never a cap on clients;
- `plugins()` and the event stream distinguish the clients, which is
  what you want when one of them is misbehaving;
- the placeholder follows the identity (§7.2), so injection is never
  ambiguous;
- the **secret name does not** — it is resolved from the declared
  instance the tag was assigned under, so every client of one instance
  shares one broker cache entry (§5.3) rather than re-resolving per
  request;
- nor do its **features**: `featuresOf()` asked about `stripe$1`
  answers with the features of the declared instance the tag was
  assigned under, which are what the client was built with.

`instances()` reports declared instances; `plugins()` reports live
identities. At 20 SDKs with a per-request `create()` somewhere, that
distinction is the difference between a readable status page and an
unbounded one.

**The summary belongs to the status view, not to `plugins()`.** An
earlier draft made the collapse `plugins()`' default, which quietly
broke its own contract two sections up — one entry per live instance —
and left inspection, health reporting and cleanup unable to enumerate
the clients `create()` produced, which is when you most want them.
So: **`plugins()` is exhaustive, always.** `status()` and the CLI's
instance view collapse auto-tagged entries to a count and expand on
request, because those are presentation surfaces and truncation is a
presentation decision. Auto-tagged entries are recognisable because
their tag is an integer the host assigned, which is also why a
hand-written config should not use bare integer tags.

Static languages need one accommodation: `sdk()` returns the language's
dynamic form, and each port ships the idiomatic typed accessor over it —
`station.Get[T](st, "stripe")` in Go, `st.sdk("stripe",
StripeSDK.class)` in Java, and so on. The contract is the untyped one;
the sugar is per-port and specified in the port's README.

### 6.2 How station gets a constructor — the factory table

The universal mechanism, present in all 22 targets: a **process-global
table from api slug to factory**. It is station-independent — populated
before any `Station.open()`, shared by every station in the process, and
holding no configuration, only "here is how to construct this api".

**A factory is a constructor *plus* the SDK's static config**, not a
bare function:

```ts
Station.provide('stripe', { construct: (options) => new StripeSDK(options),
                            config:    StripeSDK.CONFIG })
```

That second field is what makes §8.4 and §8.5 possible at all, and
leaving it out was a hole in the first draft of this section: station
composes the ordered feature array *for* the constructor, so it needs
the transport roles and the feature option schemas **before**
construction — but §7.5 has the adapter build and register its
descriptor *during* construction. Nothing would be known in time.

The config is available, though: `configDefinition` emits it as a
module-level constant in the generated package (`ts/src/utility.ts`),
so it exists as soon as the package is linked and long before any
instance is built. Station normalizes the descriptor **at provide
time** and construction then has everything it needs. Three
consequences worth stating:

- §7.4's per-api descriptor cache is populated at registration rather
  than on first construction;
- `station.check()` (§6.6) can validate every instance's feature
  config **without constructing anything**;
- the adapter's registration during construction becomes a
  reconciliation — same descriptor, now bound to a live client —
  rather than the first sighting.

The factory table is filled three ways, in this order of preference:

1. **The generated adapter self-registers** its `{construct, config}`
   pair, where the language has a module-init hook that actually runs: Go `func init()` on a blank
   import, a TypeScript/JavaScript module side-effect, a Python module
   import, a Ruby `require`. There, *linking the SDK package is the
   whole bootstrap* and the config's `api` map needs no `package` key.

   **Java, C# and Swift are not in that list, and saying they were
   would be a bug.** A Java `import` is a compile-time name alias: it
   loads nothing and runs no static initializer, so an adapter relying
   on one would leave the factory table empty and every
   `station.sdk(name)` failing `station_no_factory`. Those targets need
   an executable bootstrap, and the idiomatic one is a **service
   loader** — `ServiceLoader<StationFactory>` over a
   `META-INF/services` entry in Java, `[assembly:]`-attribute discovery
   or an explicit registrar in C#. sdkgen generates the service file
   alongside the adapter, so it stays one line of build output rather
   than one line of application code. Where a port has no service
   mechanism worth the weight, it uses path 2 and its README says so
   plainly instead of implying an import is enough.
2. **`Station.provide(api, factory)`.** One line per api, for SDKs
   generated before this lands and for anything hand-rolled. In Go
   that is a 20-line `sdks.go`, and every other line of configuration
   stays in JSON.
3. **The loader** (§6.3), which removes even that in languages that can
   import by name.

Registration is idempotent per api; a second registration for the same
api with a different factory is `station_factory_conflict`, because
silently picking one of two SDK builds is not a thing to do quietly.

### 6.3 The loader, where the language allows it

In ts, js, py, rb, php, perl, lua, elixir and clojure a module can be
imported by name at runtime, so `api.<slug>.package` closes the loop:
station imports the package (which triggers self-registration, path 1)
and then looks up the factory. `export` is the fallback for a package
whose SDK predates the station feature and therefore self-registers
nothing — station reads the module and builds the `{construct, config}`
pair of §6.2 from it. Both halves are there: a generated main module
exports its constructor **and** the `config` singleton beside it
(`Main.fragment.ts` exports `ProjectNameSDK`, the fixed alias `SDK`, and
`config`), and that config is the module-level constant the descriptor
normalizes from. So the retrofit path is not descriptor-blind. The other
targets keep it behind `shared_config()`: python in a `config`
submodule, ruby, perl and php in a `<Name>Config` holder beside the
`<Name>SDK` class, and the loader reads it there.

`export` therefore defaults to the fixed **`SDK`** alias rather than to
a derived class name — it is the same identifier in every generated
package, where `camelify(slug) + 'SDK'` is a rule that has to be
recomputed and can be wrong. The derived name is the second attempt,
and an explicit `export` the third. `package` has **no** default:
sdkgen's published name is derivable *most* of the time but a target
may override it outright (`publish.registry.package`,
`ts/src/helpers/packageMeta.ts`), and a guessed package name that
resolves to the wrong thing is worse than a required key.

Compiled targets (go, java, csharp, rust, swift, dart, kotlin, c, cpp,
zig) ignore `package`/`export` — a warning event at open, not an error,
so one config file serves a polyglot fleet. Those targets use paths 1
and 2 from §6.2.

**`sdk()` is synchronous, and in ts/js that bounds what the loader can
import.** A CommonJS package loads synchronously through `require`; an
ESM-only package, or one with top-level `await`, only loads through
`import()`, which is a promise. Making `sdk()` async to cover that
would put an `await` in front of every call site in every language for
a cost only two of them pay — the wrong trade, and it would break the
chained call in §10.2's test. So the rule is explicit rather than
discovered at runtime:

- **the synchronous loader handles CommonJS.** That covers every SDK
  sdkgen generates — the ts target is `"type": "commonjs"` — which is
  the case the loader exists for;
- **ESM packages load through an explicit preload**, `await
  station.load()`, which imports every declared `package` and fills the
  same factory table §6.2 describes. After it resolves, `sdk()` is
  synchronous again for everything. An application with ESM SDKs adds
  one `await` at startup rather than one per call site;
- **a package that only `import()` can load, reached through `sdk()`
  without a preload, is `station_sdk_load`** with a message naming
  `station.load()`. It fails at first use with the remedy in the error,
  which is the §6.4 split working as intended — never a silent
  half-loaded client.

**The loader is a code-loading surface driven by a config file, so it
has rules:**

- Only **module names** resolved by the host language's ordinary
  resolution from the application root. Never a filesystem path, never a
  URL, never anything relative. The application root is the `folder`
  given to `open()`, else the working directory: the folder the search
  for `station.json` starts from, wherever station itself is installed.
  An SDK the application installed resolves, then, as the
  application's own `require` would resolve it, and under the preload as
  its own `import` would: there a package's `exports` are read with
  `import`'s conditions, so a package with separate `import` and
  `require` entries loads its `require` entry through `sdk()` and its
  `import` entry through `station.load()`.
- **`package` and `export` are honoured only from repo-scoped config.**
  `station.json` is found by walking cwd upward to the repo root and
  then falling back to `~/.voxgig/station.json`
  (`typescript/src/profile.ts`). A user-level file is outside the repo's
  review boundary, so a `package` key arriving from it is **ignored with
  a warning event** rather than imported. Everything else in a
  user-level config still applies.
- **`Station.open({ load: false })`** disables the loader outright;
  only self-registered and explicitly provided factories are used.

### 6.4 Failure, split by when it can be known

- **Shape errors are fatal at `open()`**, and so are the two
  whole-file checks that only `open()` can make: a derived secret-name
  collision (§5.1) and a `secret` name sekreto would reject. The file
  is malformed, and it is the file that decides which credential
  reaches which host.
- **The text is read the same way in every language before any of
  that.** A file that is not JSON is `station_config_invalid`, and
  JSON is what JavaScript's `JSON.parse` takes, whatever the port's
  language (D-2026-12-23-1). So is a file whose text holds a `\u`
  escape for a surrogate that is not half of an escaped pair, which
  I-JSON (RFC 7493 §2.1) forbids. Decoders disagree about such an
  escape: one keeps it, one replaces it with U+FFFD so that two keys
  merge into one, one refuses the file. So each port scans the text
  before it decodes it, and the refusal quotes the first string
  literal holding one, escapes and all, as the file spells it. An
  escaped pair is one character, in every port.
- **The file is UTF-8** (RFC 8259 §8.1), in the strict form, and bytes
  that are not are `station_config_invalid` too: `station.json at
  <file> is not UTF-8`. An overlong sequence, an encoded surrogate, a
  code point past U+10FFFF and a truncated sequence are all refused.
  Before this was the rule, one port or another replaced such bytes with
  U+FFFD, read them as Latin-1, or took the file for no file at all. A
  byte order mark is not stripped: it stays part of the text, so a file
  that begins with one is not JSON.
- **A file nested no deeper than 64 levels reads in every language.**
  `JSON.parse` has no limit, RFC 8259 §9 lets a reader set one, and the
  ports share none: each keeps its library's, of which csharp's 64 is
  the lowest. A deeper file is `station_config_invalid` where the limit
  is passed.
- **Availability errors are fatal at first use.** A package that will not
  import, an api with no factory, an instance marked inactive — these
  fail at `station.sdk(name)`, not at `open()`. At 20 SDKs a process
  that touches three of them must not die because the eighteenth has a
  typo'd package name.

New error codes for `station.md` §14's catalog:

| code | when |
|---|---|
| `station_config_invalid` | the text is not UTF-8, is not JSON or holds an unpaired surrogate escape, struct validation failed, or a `secret` lists more than two names (§5.1); message carries every error with paths |
| `station_config_secret` | a credential-shaped key in an `options` block (§5.2) |
| `station_no_instance` | `sdk(ref)` for an undeclared ref; message lists the declared ones |
| `station_instance_api` | `connect(SDK, {as})` given a full ref whose name is not the SDK's api slug (§6.1) |
| `station_instance_inactive` | the instance is declared with `active: false` |
| `station_sdk_load` | `package` could not be imported, `export` is absent from it, or it is ESM-only and `station.load()` was not awaited (§6.3) |
| `station_secret_collision` | two resolved secret names are equal, first or second, and at least one of them is derived (§5.1) |
| `station_feature_unknown` | a configured feature the SDK does not have; message lists what it does (§8.5) |
| `station_feature_option` | an option key the feature does not declare, or the wrong type (§8.5) |
| `station_feature_order` | a constraint cycle, a `base` feature resolved anywhere but innermost, or an ordering that would move the pinned station wrap (§8.4) |
| `station_feature_reserved` | a `feature.station` key, or `options.feature` in a declarative config (§8.4, §8.6) |
| `station_no_factory` | no factory for the api; message names both remedies |
| `station_factory_conflict` | two different factories registered for one api |

Amended: `station_bound_twice` is now keyed by **instance name**. Two
clients of one api is the normal case; two bindings of one instance is
still the error it was.

With `station.md` §14's sixteen — `station_open_conflict` and
`station_bound_twice` included, and five codes reserved for the proxy
— the two tables are the complete 29-code catalog, pinned exactly by
the `errors` corpus section.

### 6.5 What `open()` costs

Stated as a budget because 20 SDKs is the design point:

> **`Station.open()` performs exactly one file read and no other I/O.**
> No module is imported, no SDK is constructed, no secret is resolved,
> no socket is opened.

Its cost is the config read plus normalize-and-validate (§4.6) — ~15 ms
at 20 instances — and building the instance table, which is a map
comprehension. Everything expensive is deferred to the instance that
asks for it. The proxy probe stays deferred exactly as today
(`station.md` §2.1).

### 6.6 `check()` — the CI counterpart

Deferring availability errors to first use is right for production and
wrong for CI, so it is a verb: `station.check()` (and
`voxgig-station check`) walks every active instance, resolves its
factory, checks its feature config against the api's declared schema —
which needs no construction at all, since the config arrives with the
factory (§6.2) — then constructs it and reports per-instance status,
all without sending a request. It is what a project runs in CI to learn that
`@acme-sdk/stripe-sdk` was never added to `package.json` — at build
time, rather than at 3am from the one code path that uses it.


## 7. What this changes in the shipped design

### 7.1 Registry and identity

`Map<slug, PluginEntry>` → `Map<instanceName, PluginEntry>`, with
`PluginEntry` carrying both `name` (instance) and `api` (slug).
`_register` takes the instance name; its `station_bound_twice` check
moves to that key.

### 7.2 Placeholder

`placeholderFor(instanceName)` → `[station:stripe$test]`. Two live
instances of one api **must** have distinct placeholders or the
injection seam cannot tell which credential a header wants. This is a
corpus change (`placeholder` section) and a required change in every
port.

### 7.3 Events

`StationEvent.plugin` keeps its name and carries the **instance name**;
a new `api` field carries the slug. Additive, so `station.md` §8.6's
wire compatibility rule holds, and a consumer that only knows `plugin`
keeps working — it simply sees instance-grained events, which is what
it wants at 20 SDKs anyway. `station.md` §6's per-plugin views become
per-instance, with api available for grouping.

### 7.4 Descriptor

**Shared**: it describes the api, so `normalizeDescriptor` runs once per
api and every instance of that api holds a reference to the same object.
At 26 instances over 20 apis that is 20 normalizations, not 26, and the
canonical serialization the proxy dedupes registrations by is computed
once per api. `descriptorOf()` accepts an instance name and returns its
api's descriptor.

**One field has to move, and it is the one §5.1 touches.** The
descriptor carries `auth.secretname` — `station.md` §4 calls it
`secretname-default` — derived today from the slug. A single descriptor
shared by `pad-a` and `pad-b` cannot hold two different instance-derived
names, so whichever instance built the cached copy would report the
other's secret metadata wrongly. The split:

- **the descriptor keeps the api-level default**, slug-derived, exactly
  as `normalizeDescriptor` computes it today. It is a property of the
  API — the conventional env var its README documents — and it is
  correct for every instance to share it, because it describes the API
  rather than any use of it;
- **the instance's effective secret name lives in `Binding.secretname`**,
  which is already per-registration (`typescript/src/types.ts`) and is
  already what `_transport` resolves through. That is the authority; the
  descriptor field is documentation.

So `descriptorOf(instance)` reports the api's conventional name and
`plugins()` reports each instance's effective one, and neither is a
guess about the other.

**One field has to arrive, too.** The descriptor's `features` list is
`{name, active}` today, which throws away what the SDK already embeds:
`config.feature[name].options`, the feature's declared option keys with
typed defaults (§8.1). It gains `options` (the declared defaults),
`optspec` (the declared types) and `strict` (whether the SDK closes the
key set), which are the schema §8.5 validates against, and `transport`
(the role from §8.4), which §8.4 orders by. All four are already inside
the SDK; the descriptor stops discarding them. Additive, so
`station.md` §4's descriptor v1 consumers are unaffected. The `descriptor` corpus section gains a case
asserting the shared descriptor is byte-identical across two instances
of one api.

### 7.5 Registration is now driven by station

Today the SDK constructs itself and the feature registers it. With
`sdk(name)`, station constructs the SDK, so it knows the instance name
before construction begins and passes it through the feature options
(`feature.station.instance`). The adapter reads it and registers under
it. Nothing about the plugin contract — wrap ordering, position guard,
copy-on-inject, hook bridge — changes; only where the name comes from.

For the inverted binding, `st.options('solar-eu')` puts the instance
name in the same place. For a bare `connect(SDK)` with no name, the
adapter falls back to the descriptor slug, which is today's behaviour.

Station constructing the SDK is also what makes §8 possible: the
ordered feature array it already builds for its own wrap placement now
carries the whole resolved feature set. No new seam — the same
`options.feature` array form, with more in it.

### 7.6 `close()`

The `close()`-time warning for profile keys that matched no registered
plugin narrows to what validation cannot see. With declarative
instances, station creates what the config declares, so an `sdk` key
is no longer a typo: `station.sdk()` of an undeclared ref fails with
`station_no_instance`. Two warnings remain, each a `station` event
whose `meta.warn` is the text:

- `declared instance "<ref>" was never built`, for a declared ref no
  instance was built for, unless its block says `active: false`. An
  instance `create()` builds under an assigned tag counts for the ref
  it was created from.
- `api block "<slug>" is referenced by no instance`, for an **`api`
  block that no instance references** — a real typo case that
  validation cannot catch, since an api block key is a free-form slug.
  A declared ref references its api whether or not it was built.

Every port emits the instance warnings first, sorted by ref, then the
api-block warnings, sorted by slug.


## 8. Managing SDK features

Every generated SDK ships the same feature set — `log`, `debug`,
`telemetry`, `metrics`, `audit`, `clienttrack`, `retry`, `cache`,
`ratelimit`, `timeout`, `proxy`, `netsim`, `paging`, `streaming`,
`idempotency`, `rbac`, `test`, and station's own adapter. Today each one
is configured by hand, per SDK, in application code. At 20 SDKs "turn on
retry everywhere, and debug only in staging" is 20 edits in 20 call
sites, and there is no way to ask what is currently on.

Features belong in the declarative config for the same reason base URLs
and secret names do, and station is the only component positioned to
manage them across a fleet.

### 8.1 What is already there

More than expected, again, and it decides the design:

- **The activation seam is one option.** A feature is on when
  `options.feature.<name>.active` is true, and its settings are the
  other keys of that same map
  (`ts/project/.sdk/tm/ts/src/utility/MakeOptionsUtility.ts`).
- **The ordered form already exists.** `options.feature` accepts an
  ordered **array** of `{name, ...opts}` entries whose position *is* the
  init order, as well as the plain map. Station already passes the array
  form for its own wrap placement (`station.md` §3.3), so declaring the
  whole feature set is the same seam carrying more.
- **The default order is test-first, then alphabetical, with station
  hoisted to just after test.** That special case has landed in the
  shipped `makeOptions`, so `station.md` §9.3's featureorder change is
  done rather than pending.
- **Every feature's option schema is already inside the SDK.**
  `configDefinition` embeds `featureDefs[name] = feature.config`
  (`ts/src/utility.ts`), and each feature model declares
  `config.options` with its keys *and typed defaults* —
  `retry` carries `{active, retries, minDelay, maxDelay, factor,
  statuses}`, `cache` carries `{active, ttl, max, methods}`. So the SDK
  knows exactly which options it accepts, and station is currently
  throwing that away: `normalizeDescriptor` reads the feature key set
  and drops the config (`typescript/src/descriptor.ts`).
- **sdkgen validates options with struct too.** `makeOptions` runs
  `struct.validate` against an `optspec`, in which features are
  `` {'`$CHILD`': {'`$OPEN`': true, active: false}} `` — open per
  feature. Station and the SDK are already using the same validator;
  §8.5 is about closing that one map.

So this section adds a config surface and a checker. It adds no new
runtime mechanism at all.

### 8.2 The config surface

`feature` is a block key like any other, valid at **three** levels:

```json
{ "station": 1,
  "profiles": {
    "default": {
      "feature": { "retry": { "active": true, "retries": 3 } },

      "api": {
        "stripe": { "feature": { "idempotency": { "active": true } } }
      },

      "sdk": {
        "stripe":      { },
        "stripe$test": {
                         "feature": { "netsim": { "active": true, "latency": 50 } } }
      }
    },

    "staging": {
      "feature": { "debug": { "active": true, "max": 500 } }
    }
  }
}
```

Read out, because the three levels are the point:

- **profile-level `feature`** is the fleet default — `retry` on for all
  20 SDKs, one block. This is the "universally" in the request.
- **api-level** is per-API — `idempotency` for every stripe instance,
  because it is a property of that API's semantics.
- **instance-level** is per-use — `netsim` on the test instance only.
- and the `staging` overlay turns `debug` on across the fleet without
  touching a single instance block, which is the thing that is 20 edits
  today.

### 8.3 How feature blocks merge

§3.3's rule is that a block merges **shallow, per key**. `feature` is
the one key where that is wrong, and rather than leave the exception
implicit, the whole merge behaviour is one table:

| key | merge | why |
|---|---|---|
| scalars (`base`, `secret`, `resolve`, `active`, `package`, `export`) | replace | last writer wins; the §3.3 order decides who that is. A `secret` list replaces whole, never by position (§5.1) |
| `policy` | **replace wholesale** | an allowlist that silently widens because two levels merged is the failure mode worth designing against (§3.2) |
| `options` | replace wholesale | opaque passthrough; station cannot merge what it cannot interpret |
| `feature` | **merge per feature name, then per option key** | composition is the entire point: a fleet default plus a per-instance tweak |

So `feature` is a two-level merge — the same shape as api-defaults ⊕
instance, applied one level down — and it runs across all six sources in
§3.3's order, extended by the profile level:

1. base profile — `feature`
2. base profile — `api.<slug>.feature`
3. base profile — `sdk.<name>.feature`
4. overlay profile — `feature`
5. overlay profile — `api.<slug>.feature`
6. overlay profile — `sdk.<name>.feature`

Per-call features, the `feature` of `create(name, overrides)`, are a
seventh source above all six (§3.3 step 9), merged the same way, so a
per-call key tunes a declared entry without replacing it, and the
resolver places what the call adds. Either form is read, a map or
sdkgen's list by entry name. The §8.5 check reads this merge, so a
feature passed to `create()` that the SDK does not have, or an
undeclared option on a feature it closes, is refused before anything
is built, as one from `station.json` is. Station's own entry, which
the adapter reads, is left out of the check.

Same principle as §3.3: profile specificity outranks block specificity,
and within a profile the narrower block wins. Same defaults-after-merge
rule too — a `feature` entry mentioned at one level with only a tuning
key must not synthesize `active` and switch a feature on that a broader
level turned off. The `feature` corpus section pins that case explicitly,
because it is the §3.3 defect one level down.

### 8.4 Activation and order

Station composes the merged feature map into the **ordered array form**
and hands it to the constructor. No new seam: the generated
`makeOptions` already takes that form, and a map would not do, because
`makeOptions` orders a map by name. The array is init order, innermost
first: the reverse of the resolved onion, which runs outermost first,
the direction plugin's chain composes in. `connect()`, `adopt()` and
`options()` take the array form from a caller too, and put station's
entry in its pinned place in it: after `test`, or first.

Order matters only for the features that wrap the transport, and it
matters a lot — nesting decides whether a cache hit skips a retry or
each retry attempt consults the cache. Today that nesting is decided by
**alphabet**, which is deterministic but arbitrary: `cache` sorts before
`retry`, so cache inits first and ends up *inside* retry. Whether that
is right is a per-project question, and there is currently no way to
answer it. So:

- **Ordering is per feature, by constraints and bands** — plugin's §7
  model, adopted whole (`station-and-plugin.md` §1). A feature entry
  gains a reserved `order` key beside its reserved `active`:

  ```json
  "feature": {
    "retry": { "active": true, "retries": 3 },
    "cache": { "active": true, "order": { "after": "retry" } }
  }
  ```

  `before` and `after` take a feature name or a list of them and are
  **satisfied vacuously** when the named feature is absent — `after:
  "test"` loads fine in a project with no test feature, which is
  sdkgen's `__after__` behaviour kept rather than reinvented. `band` is
  an integer, default 0, and higher is further *in*; bands break ties
  that no constraint decides. Constraints beat bands, and remaining
  ties break by the feature's position in the merged map, so the result
  is a stable topological sort with no alphabetical accident in it.

  **The profile-level `order: string[]` list is removed, not
  supplemented.** A total list and a constraint set are two grammars
  for one decision, and the list's failure mode is that adding a
  feature silently changes where every later one sits. What the list
  bought — "I want cache inside retry" — is one constraint, written on
  the feature that cares.

  **The default is today's behaviour, expressed in the new model rather
  than as a special case.** `test`, when active, substitutes the base
  transport, so it takes the innermost band; `station` sits immediately
  outside it, pinned (below); everything else is band 0, outside
  station. A project that writes no `order` anywhere sees exactly
  today's nesting, and the two `makeOptions` special cases sdkgen grew
  (`test`, then `station`) become two band values rather than two
  branches.
- **Features declare their transport role.** A feature model gains
  `transport: 'base' | 'wrap' | 'none'`. **`test` alone is `base`** —
  it *replaces* the slot (`ctx.utility.fetcher = testFetcher`) —
  while `station`, `netsim`, `retry`, `cache`, `ratelimit`, `timeout`
  and `proxy` all `wrap` (`const inner = utility.fetcher; …`), and the
  hook-only features are `none`. netsim is a wrapper, not a base: it
  is what `station.md` §3.3 names among the features station must sit
  *inside*, and `NetsimFeature.ts` takes the wrap form. Classifying it
  as a base would either invalidate the documented default order or
  push station outside it, breaking the pinned wrap-position guard.
  The roles cannot be inferred: the obvious signal, an empty
  `hook: {}`, is wrong for station, which both wraps *and* dispatches
  hooks. It is a listed sdkgen change (§11).

  **Staged by the reconciliation** (§16,
  `station-and-plugin.md` §2.10). The `transport` field **stays for the
  native phase and is deleted when features become bindings**, not
  now. Under plugin's ordering *which point a feature binds to* carries
  the role structurally — a `chain` binding is in the wrap chain, a
  `hook` binding is not — and a feature that *replaces* the transport,
  `test` assigning `ctx.utility.fetcher`, is the innermost chain link
  declining to call `next`. But that only reads a role off a binding
  once features *are* bindings. Through Stage 3b they are an ordered
  array composed from `FEATURE_CLASS`, with no point to read, and the
  paragraph above is explicit that the roles cannot be inferred. So the
  field is carried until plugin's P3 bridge or sdkgen adoption supplies
  the binding points, and the seventeen-model sdkgen change is deferred
  to that point rather than cancelled.
- With the role declared, station **validates the resolved order** —
  a `base` feature anywhere but innermost, or a constraint cycle, is
  `station_feature_order`; a recording feature placed inside station's
  wrap gets the warning `station.md` §3.3 already demands — and
  **explains the resulting onion** in `instances()` and `check()`, so
  the nesting is inspectable rather than folklore. Note the dependency:
  role validation needs `transport`, which arrives with §11 items 6–7,
  so through early Stage 3b the order is composed and honoured but the
  role checks degrade to nothing (§13).

Station's own position stays pinned by `station.md` §3.3 and is not
orderable: an `order` that moves `station` away from immediately-after-
base is rejected, not honoured. Under plugin this is a **host pin**
(`host.point(name, {pin})`, `plugin_order_pinned`) rather than a
station-specific validation rule — station's need is what put the
mechanism in plugin, because position *verification* only tells a
binding it was misplaced after the fact, where a pin makes the
misplacement inexpressible (`station-and-plugin.md` §2.9).

**The pin is `innermost`, and the spelling matters.** Plugin composes a
chain with the *first* binding outermost, so a pin written in sort
terms — "station first" — would place every other wrapper between the
adapter and the base: the exact inversion of S§3.3's
immediately-outside-the-base invariant, and one that would leave
station's wire-truth events observing the wrong boundary while still
looking ordered. Plugin's pin vocabulary is positional for that reason
(`outermost`/`innermost` for a chain), and station pins `innermost`.

**And `feature.station` is reserved outright.** Station's adapter is a
feature like any other, so the generic surface would otherwise let a
config file set `feature.station.active: false` (binding silently off),
`register: false`, or the `instance` option §7.5 introduces (an SDK
registered under the wrong identity, breaking placeholder injection and
the registry both) — and §3.3's precedence puts those *above* the
values station itself passes at construction. A config file that can
switch off the component reading it is not a surface, it is a trap.

So: **`feature.station` in a `station.json` block is
`station_feature_reserved`**, for every key, in v1. Station composes its
own entry after the user merge and it always wins. This closes what §15
previously left open as "which subset should be settable" — the answer
is none, and a specific key can be opened later if a real need appears,
which is the safe direction to be wrong in.

### 8.5 Validation against the SDK's own schema

This is what makes feature management worth doing declaratively rather
than leaving it in `options`.

Statically, the shape can only check that `feature` is a map of name →
map: station does not know at `open()` which SDK an instance names, and
different SDKs carry different features. But **from the moment the api's
factory is registered station holds that api's config** (§6.2), which is
before any construction and therefore in time to both order and check —
§8.1's
`config.feature[name].options` is the feature's own declared key set
with typed defaults. So station builds the checker *from the SDK's own
declaration*:

- **an unknown feature name** → `station_feature_unknown`, with the
  SDK's actual feature list in the message;
- **an undeclared option key** → `station_feature_option`, with that
  feature's declared keys, **on a feature the SDK closes**. A feature
  declares its keys in two places: `options`, keys with a default, and
  `optspec`, a type for a key with no default or whose default
  understates it (a callback, `paging.limit`, the `test` feature's
  `entity` and `net` seeds). A key in either is declared. Whether an
  undeclared key is refused follows the SDK's own option spec: sdkgen's
  `featureOptionSpec` leaves a feature `` `$OPEN` `` unless it declares
  `strict: true`. So station refuses an undeclared key only under
  `strict: true`; `strict: false`, and a feature with no `strict`,
  accept it, because the SDK accepts it and station must not refuse
  what the SDK it configures would take;
- **a wrong kind** → checked against the key's `optspec` type when it
  has one, else against its default's kind (`retries: 2` a number,
  `fromEnv: false` a boolean). **The type outranks the default**, as in
  sdkgen's own spec: a key in both is one the author gave a default and
  a type, and the type is the more specific statement (`netsim.latency`
  defaults to `0` and admits a map). **Null is never the wrong kind for
  a declared option**: sdkgen's `optionalSpec` widens every declared
  option, by default or by type, with `` `$NIL` ``, so `retries: null`
  and `sleep: null` are taken; and a `null` default constrains nothing,
  as sdkgen's `byExampleSpec(null)` is `` `$ANY` ``, though an `optspec`
  type still outranks it. A token names one kind —
  `` `$MAP` ``, `` `$STRING` ``, `` `$NUMBER` `` (with `` `$INTEGER` ``
  and `` `$DECIMAL` ``), `` `$BOOLEAN` ``, `` `$FUNCTION` ``,
  `` `$ARRAY` `` or `` `$LIST` ``, `` `$NULL` ``. `` [`$NOF`, count, …] ``
  admits each alternative's kind when its count requires at least one
  alternative to admit the value, and any kind when it does not, and `` [`$EXACT`, …] `` the kinds of
  its values, the values themselves being the SDK's to check.
  `` `$ANY` ``, and a token station does not know, admit everything, so
  a token sdkgen adds later is never a refusal. A function is the
  port's own callable: anything `callable` in Python, a Proc, lambda or
  Method in Ruby, a func in Go, a lambda, method reference or
  functional-interface object in Java (the generated features take a
  `Consumer` or a `Supplier` as readily as a `Function`), a CODE ref in
  Perl, and a `Closure` in PHP, where a callable *string* stays a
  string, as struct's PHP `typify` has it. The C, C++ and Rust checkers
  see configuration as JSON, which carries no function.

**Compound options are checked to kind only, and that limit is real.**
A default establishes that `statuses` is a list and `noProxy` is a
list, but an *empty* default — or one whose elements happen to be
homogeneous by accident — says nothing reliable about the element type,
and a nested map default says nothing about its value shapes. So
`methods: [{}]` on a feature whose default is `['GET']` is caught,
while a feature with `noProxy: []` accepts anything list-shaped. The
honest statement is therefore narrower than "agreement by
construction": **scalars agree by construction; compound options are
kind-checked, and closing that needs the feature model to declare an
explicit option schema rather than only a default** — a further sdkgen
change, listed in §11 item 8 and deliberately not pretended away here.

What *is* true by construction is the key set of a strict feature: an
option it does not declare is rejected whatever its type. **No feature
sdkgen generates is strict today** — its feature model defaults
`strict` to `false` — so for a generated SDK `retry.retires: 5` passes,
as the SDK itself takes it. Refusing that typo is the feature model's
call, made by declaring `strict: true`, not station's. The checker is a struct spec **derived from the
descriptor**, not hand-written, so it cannot drift — when a feature
gains an option, the next regeneration teaches station about it with no
station change. And it runs through the same `struct.validate` the
SDK's own `makeOptions` uses.

`station.check()` (§6.6) runs this for every declared instance, so a
feature typo is a CI failure rather than a setting that quietly did
nothing in production — and because the schema arrives with the factory
rather than with a live client, `check()` needs no construction and no
network. That is the same fatal-at-open / fatal-at-first-use split as
§6.4: the *shape* is checked at `open()`, the *SDK-specific* part as
soon as the SDK is known, which is registration rather than
construction.

### 8.6 Credentials in feature config

Moving feature settings into the config file opens a credential path the
§5.2 scan must cover, and one of them is real rather than theoretical:
**`proxy.url` accepts `http://user:pass@proxy.internal:8080`**. A
config file that cannot hold an API key would then happily hold proxy
credentials.

So the §5.2 scan extends to `feature` blocks, with one addition beyond
the key deny-list: **any string value that parses as a URL carrying
userinfo is `station_config_secret`**, wherever it appears. The
remediation names the alternative — `fromEnv: true`, which the proxy
feature already supports, with sekreto resolving the value.

This is a net *improvement* to §5.2's residual, not a new hole. Feature
settings written through the opaque `options` passthrough can only be
scanned heuristically; written as `feature`, they are a structured,
descriptor-checked surface where station knows every key's name, type
and meaning.

**Which is why `options.feature` is rejected outright.** `options` is a
passthrough to the constructor, and the constructor's option map has a
`feature` key — so without a rule, one block could carry
`options.feature.retry.active: false` beside `feature.retry.active:
true`, and nothing in §8.3 says which reaches the constructor. Two
representations of one setting, resolved differently by 22 independent
ports, is the drift this design exists to prevent. So
**`options.feature` in a declarative config is
`station_feature_reserved`**, with a message naming the `feature` block
as the place to put it. There is exactly one way to configure a
feature.

### 8.7 The fleet view

The management half. One question, one call, across 20 SDKs:

| call | answers |
|---|---|
| `station.features()` | every instance × every feature: active, effective options, and which config level set each |
| `station.features({feature: 'debug'})` | "is debug on anywhere?" — the question that is 20 greps today |
| `station.features({instance: 'stripe'})` | one instance's resolved feature set and wrap order |

Reporting **which level set a value** is the part that earns its keep: a
setting that arrives from a profile-level default two files up is
exactly the one nobody can find by reading the instance block. The
resolver knows the provenance because it did the merge, so it costs a
field, not a search.

On the agent surface (`station.md` §7), `station_features` is the same
data, and it makes a question like "why is this integration slow" answerable
without reading any code: the tool shows `retry` on with four attempts
and `timeout` at 30 s.

### 8.8 What this is not

**Not runtime toggling.** Features are installed at construction — a
wrap feature's `init()` is what puts it in the transport chain — so
changing a feature means constructing a client, and there is no
supported late-attach in v1 (`station.md` §3.1, and the
`client.extend()` seam listed in `station.md` §18). The declarative
contract is therefore: **feature config takes effect at construction**,
and `station.create(name, {feature: {...}})` (§6.1) is the supported way
to get a differently-featured client — a debug-enabled one for a single
suspicious code path, without disturbing the cached instance everyone
else uses. Saying so plainly is better than a `setFeature()` that half
works.

**Not a feature registry.** Station configures the features an SDK
already has. Adding a feature to an SDK is sdkgen's job
(`package add`, `add-feature`), and station reporting a feature the SDK
lacks is an error (§8.5), never an install.

**Not per-request.** Feature config is per instance, resolved once.
Per-request behaviour is what the SDK's own operation options are for.


## 9. Every language

`ts` is the tracer bullet and the reference, as it is for the SDK
targets. The porting surface, honestly:

**What is data, and therefore free per port** — the config grammar, the
shape file, the normalizer's defaults, the resolution order, the
placeholder format, secret-name derivation, and every case in the
corpus. A port implements the mechanism; it never restates the rules.

**What each port must write:**

| piece | size | notes |
|---|---|---|
| `normalizeConfig` | ~30 lines | pure data-in/data-out |
| `validateConfig` | ~20 lines | calls the port's struct `validate`, plus the recursive `options` scan |
| the §3.3 block merge | ~30 lines | replaces the two-way plugin merge; api resolved first, defaults applied last |
| derived secret-name collision check | ~10 lines | §5.1 |
| feature merge + order composition | ~50 lines | §8.3, §8.4; emits the array form the constructor already accepts |
| descriptor-derived feature checker | ~40 lines | §8.5; a struct spec built from the descriptor, then the port's own `validate` |
| instance table + lazy cache | ~60 lines | plus the port's concurrency idiom |
| factory table + `provide` | ~45 lines | process-global; entries are `{construct, config}` and the descriptor is normalized at provide time (§6.2) |
| loader | ~30 lines | dynamic-import languages only |
| re-keying to instance | — | registry, placeholder, broker, events |

Call it 265–315 lines added per port against `station.md` §10.1's
1–2k budget for a tier A library. Feature management is the largest
single piece and also the most mechanical — a two-level map merge and a
spec built from data — which is exactly the kind of work the corpus
keeps honest across 22 ports. It fits, and it is mostly the same
shape in every language because it is mostly map manipulation.

**The one new dependency question.** Station libraries take exactly one
dependency, sekreto (`station.md` §10). This adds struct — in the nine
of ten ports where sekreto is dependency-free, struct is the same kind
of addition: a voxgig sibling with a shared corpus and no transitive
tree. Two positions need naming rather than assuming:

- **Tier C (c, cpp, zig, lean)** vendors its libraries already
  (`station.md` §9.2). struct has c, cpp and zig ports, so this is the
  established vendoring path, not a new one. Lean is deferred with the
  rest of its tier.
- **Rust** already carries a real tree through sekreto's rustls
  (`station.md` §10); struct-rust adds to it. The tier budget note
  stands.

**Order.** `ts` first and complete. Then `js` and `py` (loader
languages, cheap second and third proofs). Then `go` and `java` — the
factory-table path with no loader, which is the shape that proves the
design is not TypeScript-flavoured. Then the rest in `station.md` §17's
demand order. The rule from `station.md` §9.6 is unchanged and unchanged in force:
**an adapter never ships for a target before that target's station
library exists.**


## 10. Testing

### 10.1 Corpus

`spec/station.json` gains and amends:

- **`config` (new)** — normalize-then-validate over the §4.5 table: each
  case is a raw config in, and either the normalized output or the
  expected error set out. **The whole of §4.5's table lives here**,
  including the three rows this section once assigned to `feature`
  (`feature.station`, `options.feature`, and the element-0 rows).
  They are `validateConfig`'s behaviour, they need no feature merge to
  evaluate, and Stage 1's exit cannot be met without them; `feature`
  re-pins the feature-side halves against the three-level merge, which
  is a different assertion about the same rules. This is the section that makes the grammar
  identical in 22 languages. It carries §5.2's `secret`-key rule as
  four cases that a character-class check alone would get wrong: a real
  name accepted (`voxgig_solardemo.apikey`), a multi-word name accepted
  (`acme_internal_billing_service.apikey` — the false positive a naive
  length bound would produce), a hyphenated credential rejected by
  `validname()`, and a lowercase 32-character token rejected by the run
  bound *after* passing `validname()`. The fourth is the one that
  proves the bound is doing work.
- **`instance` (new)** — the merge of §3.3: api ⊕ sdk across base ⊕
  overlay, ref parsing (`stripe$test` → api `stripe`, tag `test`, and
  the untagged case), `active: false`, and the
  shallow-merge-replaces-`policy` consequence. Two regression guards
  rather than examples: **defaults applied after the merge** — a
  one-key overlay block must not overwrite the base's `active`, which
  is still live and still the defect worth guarding — and **a name and
  an untagged ref are the same key string**, so an `api` block and an
  `sdk` block may both exist for one name and are told apart by the map
  they are in, never lexically. An entry with a `ref` asks for the
  options that instance is constructed with — the block's `options` and
  `base` under the entry's `opts` — which holds every construction path
  to `station.md` §3.5's merge.

  The section previously also guarded *the api resolved before its
  defaults are looked up*. That case is **deleted rather than moved**:
  the api is now the ref's own prefix, so no merge order can produce
  the wrong one, and a guard against an impossible state is a test that
  can only rot.
- **`secretname` collisions (new cases)** — two instances deriving one
  name is `station_secret_collision`; two instances *naming* one secret
  explicitly is legal. The derivation cases carry the `$`-versus-`-`
  pair specifically (`stripe$test` against a `stripe-test` api), since
  that is the collision refs make likely rather than theoretical, and
  the migration case that depends on the same insensitivity — an
  instance renamed from `stripe-test` to `stripe$test` keeps its
  environment variable (§3.4). W11.4 carries the rule over both
  credential positions: `instance` pins a second name colliding with a
  first, two derived second names, one instance's two names, and the
  first names read before the second; `secretname` pins a block's list
  and the feature option's against each position; `config` pins a list
  at `open()`.
- **`feature` (new)** — the three-level merge of §8.3 (profile ⊕ api ⊕
  instance, across base ⊕ overlay), per-name and then per-option-key,
  **including the depth boundary**: a map-valued feature option
  replaces wholesale rather than merging key-by-key with the level
  below it, which is what `{"$MERGE": {"deep": 2}}` on `feature` states
  and what a port defaulting to a deep merge would silently get wrong;
  the defaults-after-merge guard one level down (a tuning-only entry
  must not synthesize `active` and switch on a feature a broader level
  turned off); and the §8.4 **order resolution** — the default nesting
  with no constraints written, `before`/`after` honoured, a constraint
  naming an absent feature satisfied vacuously, bands breaking a tie no
  constraint decides, constraints beating bands where both apply, a
  cycle rejected, and an ordering that would move the pinned station
  wrap rejected. That set is deliberately the same shape as plugin's
  `order` corpus section, because it is the one station holds itself to
  under C4 (`station-and-plugin-plan.md` §3). Feature *option* checking
  (§8.5) is pinned here too, by a third entry shape: `check` holds a
  merged feature map and `features` the descriptor rows it is checked
  against, so the checker is held to data without a factory. Three rules that
  *are* pure data are pinned by the **`config`** section rather than
  here, because they are `validateConfig`'s behaviour and Stage 1's exit
  criterion binds them: `feature.station` reserved, `options.feature`
  reserved, and a bad element 0 in `order` and `policy.hosts`. The
  last was station's own explicit check until struct checked element 0
  itself, and W4.8 removed it (§4.4).
- **`profile` (rewritten)** — `plugin` → `sdk`, and the existing cases
  restated in the new grammar.
- **`secretname` (extended)** — instance-name derivation and the
  `envkey` ↔ `envName` round-trip for both the degenerate and
  multi-instance cases.
- **`placeholder` (amended)** — keyed by instance.

A guard test asserts the two block specs in `config-shape.json` are
**identical** (§3.1) — the sdkgen discipline for data that must
be duplicated.

### 10.2 The integration test that is the requirement

`typescript/test/declarative.test.ts`, against the real generated
taskpad SDK and two live servers. `test/api/taskpad/server.js` already
takes `TASKPAD_PORT` and `TASKPAD_APIKEY`, so:

- run taskpad twice — `:8902` with key A, `:8903` with key B;
- one `station.json` declaring one api and two instances, `pad-a` and
  `pad-b`, with different `base` and different `secret`;
- `Station.open()`; assert **no** SDK constructed and **no** secret
  resolved;
- `station.sdk('pad-a').Todo().list()` and the same for `pad-b`;
- assert: each reached its own port; each authenticated with its own
  key; `sdk('pad-a')` twice is the same object; events carry
  `plugin: 'pad-a'` / `'pad-b'` with `api: 'taskpad'` on both;
  `ctrl.explain` on both still holds only that instance's placeholder;
  neither key appears anywhere in the event stream.

That single test is requirement "SDKs are not singletons" made
executable, and it runs against a real generated SDK rather than a mock.

### 10.3 Feature management, end to end

Against the same generated taskpad SDK, because §8's claims are all
checkable:

- a profile-level `feature: {retry: {active: true, retries: 3}}` reaches
  an instance that names no feature block at all;
- an instance-level `{retry: {retries: 1}}` tunes it without turning it
  off, and `features()` reports `retries` as instance-set and `active`
  as profile-set;
- on a feature declaring `strict: true`, `feature.retry.retires: 5`
  fails `check()` with `station_feature_option` naming the declared
  keys; on one that does not, it passes, as it does in the SDK;
- an unknown feature name fails with the SDK's real feature list;
- an `after` constraint on one feature produces that wrap nesting, a
  constraint naming an absent feature is satisfied vacuously, and one
  that would displace the pinned station wrap is rejected;
- a `proxy.url` with userinfo fails validation at `open()`, while
  `feature.station.secret` holding a valid sekreto name does not (§5.2);
- `check()` validates every instance's feature config **without
  constructing a single SDK**, which is what the §6.2 factory-config
  change buys.

### 10.4 Scale test

A generated 20-api / 26-instance config: `open()` under the §4.6 budget,
`instances()` complete, exactly the touched SDKs constructed, and
`warm()` issuing one batch resolve rather than 26.

### 10.5 Negative tests

Every §4.5 failing case as a unit test, plus: a credential in
`options`; a `package` key arriving from a simulated `~/.voxgig`
config; `load: false`; a `provide()` conflict.

### 10.6 Upstream

File the `` `$CHILD` ``-skips-element-0 defect against voxgig/struct
with the minimal reproduction from §4.4. When it is fixed, `hosts[0]`
starts being checked and the corpus case flips from documented-gap to
enforced.

Done: filed as voxgig/struct#113 and fixed there, and W4.8 removed
station's explicit checks. The corpus cases now pin struct's own
wording.


## 11. sdkgen and sdkgen-station

Small, because the plugin contract does not move. What this design
asks of the generator side, and where each stands; the
[`upstream.md`](../plan/upstream.md) rows named here carry the current
state.

1. **`feature.station.config.options` gains `instance: ''`** — how the
   instance name reaches the adapter (§7.5). One key in
   `model/feature/station.aontu`. Done.
2. **The adapter self-registers its `{construct, config}` pair at module init** (§6.2) in
   every target where that is expressible — the one genuinely new
   per-target code in the sdkgen-station overlay, and it is a handful of
   lines each. sdkgen generates it for ts and js only (`sdkgen-7`,
   W3.10), so this is what station still needs from sdkgen here.
3. **`ReadmeStation` gains the declarative quickstart** — the
   `station.json` block and `station.sdk()` beside the existing
   `connect()` form, plus the instance-derived env var name. Done
   (`sdkgen-3`).
4. **The generated `AGENTS.md` station paragraph** says that
   integrations are declared in `station.json` and that an agent should
   read that file to learn what the application talks to. Done
   (`sdkgen-3`).
5. **`docs/how-to/use-station.md`** (sdkgen, `station.md` §9.4) leads
   with the declarative flow. Done (`sdkgen-3`).
6. **Every feature model declares `transport`** — `'base' | 'wrap' |
   'none'`, defaulting to `'none'` (§8.4). It cannot be inferred — the
   obvious signal, `hook: {}`, is wrong for station. Done (`sdkgen-1`):
   twenty bundled models carry it, `test` the only `base`, eight
   `wrap` (`cache`, `cost`, `netsim`, `proxy`, `ratelimit`, `retry`,
   `secrets` and `timeout`) and the rest `none`, and station's own
   model declares `wrap`.
7. **`configDefinition` carries `transport` beside each feature's
   `config`** (`ts/src/utility.ts`, where `featureDefs[f.name] =
   f.config` already embeds the options). Additive. Done (`sdkgen-1`).
8. **An explicit option schema per feature.** Defaults type scalars but
   not the inside of lists and maps (§8.5), so this was planned for
   later. It shipped as `optspec` (`sdkgen-2`), and a feature's spec is
   closed unless its model says `strict: false`, so a misspelled
   option is refused (`sdkgen-5`). Station's model types the keys its
   connect adds.

What `station.md` §9.3 once listed as pending is in the tree too: the
`makeOptions` featureorder special case for station, `configDefinition`'s
`main.slug`/`version`/`target` in every `Config_*` component, and the
`extend` tolerance `adopt()` needs. `station.md` §9 says what station
still needs from sdkgen.


## 12. Implementation plan

Five stages. Each ends in a state where `make test` is green and the
repo is coherent; nothing here is a long-lived branch.

> **Cross-repo sequencing lives in
> [`station-and-plugin-plan.md`](./station-and-plugin-plan.md).** The
> stages below stay authoritative for their own contents; what they
> cannot state from inside this repo is where they sit against
> voxgig/plugin's P0–P6, what plugin owes this repo and when, and the
> two conclusions neither per-repo plan reaches — that **Stage 5 should
> stop after ts and js until plugin's P4 has settled the canonical**,
> and that Stage 5's `py`/`go` ports should be paired with plugin's P4
> rather than run independently.

### Stage 1 — the grammar, as data (no behaviour change)

- `spec/config-shape.json` — §4.3, verbatim.
- `spec/station.json`: add the `config` section from §4.5; rewrite
  `profile` for `sdk`/`api`.
- `typescript/src/shape.ts` — one defaults table with two callers
  (§4.2): `normalizeConfig` producing the **validation form**, and
  `validateConfig` (struct `validate` with `errs`, plus the recursive
  `options` scan of §5.2), raising `station_config_invalid` /
  `station_config_secret`. The `secret`-key rule is two checks, not
  one: sekreto's `validname()` **and** §5.2's 24-character unbroken-run
  bound. A port implementing only the first inherits the gap the bound
  exists to close, so both live in the same three lines and the corpus
  pins each independently.
- `typescript/src/profile.ts` — the §3.3 merge over **raw** blocks with
  defaults applied to the merged instance, and the api read from the
  ref's own prefix rather than from a merged field — the phasing that
  used to be required here is *removed* by the ref re-key, not
  reordered; `ResolvedProfile` becomes
  `{ name, providers, api, sdk }`; `validname` per instance; the
  derived-secret-name collision check.
- `selectProfile` — no change; §3.3 documents what it already does.
- `@voxgig/struct` added to `typescript/package.json`.
- Guard test for the two block specs.

*Exit:* the corpus `config` and `instance` sections pass in ts,
including both defaults-after-merge regression guards; a malformed
`station.json` fails `open()` with every error at once.

### Stage 2 — instances (the identity change)

- `types.ts` — `SdkBlock`, `ResolvedInstance`; `PluginEntry` gains
  `name` + `api`; `Binding` gains `instance`.
- `Station.ts` — registry keyed by instance; `_register` takes the
  instance name; `_transport` and `_opEvent` take it; placeholder and
  profile lookup follow.
- `descriptor.ts` — `secretnameDefault(instanceName)` for the
  instance default; the descriptor keeps the **api** default and the
  effective name moves to `Binding.secretname` (§7.4); descriptor cache
  per api.
- `secrets.ts` — overrides by instance, resolution cache by secret name.
- `adapter.ts` — read `fopts.instance`, fall back to the slug.
- Events gain `api`.

*Exit:* the amended `placeholder` and `secretname` corpus sections pass;
`connect(SDK, {as})` binds two instances of one api; the existing
suites are green with no behaviour change for single-instance projects.

### Stage 3 — the declarative front door

- `typescript/src/factory.ts` — the process-global table, `provide`
  taking `{construct, config}`, descriptor normalization at provide
  time (§6.2), `station_factory_conflict`.
- `typescript/src/loader.ts` — synchronous `require` for CommonJS, the
  `await station.load()` ESM preload, repo-scoped-only rule, `export`
  fallback and its default, `station_sdk_load` (§6.3).
- `Station.ts` — the instance table built at `open()`; `sdk()`,
  `create()` with its auto-tagged registry identity (§6.1),
  `instances()`, `check()`, `warm()` over active instances only;
  `options(instanceName, extra)`; the deferred-availability errors.
- `index.ts` exports.

*Exit:* §10.2's two-instance integration test is green, and §6.5's
`open()` budget is asserted.

### Stage 3b — features

Sequenced after Stage 3 because it needs the instance table and the
construction path, and before Stage 4 because the generator work in
§11 items 6–7 is what unblocks ordering and checking.

- `typescript/src/feature.ts` — the §8.3 three-level merge; the §8.4
  **constraint-and-band resolver** (topological sort, vacuous
  satisfaction, bands as tie-break, the station pin) composing into the
  array form; and the descriptor-derived checker of §8.5
  (`station_feature_unknown` / `station_feature_option` /
  `station_feature_order`). The resolver is written to plugin's §7
  semantics so plugin can extract it — this is one of the pieces
  `station-and-plugin-plan.md` §0 means by "builds natively to plugin's
  semantics". Since W8.2 `feature.ts` hands the ordering to plugin's
  own `resolveorder`, and keeps the merge and the checker
  (`station-plugin-adoption.md` §3.2).
- `shape.ts` — the `feature` shape additions including the per-feature
  `order` object, the feature-level `active` default, and the
  URL-userinfo rule of §8.6.
- `descriptor.ts` — carry each feature's declared `options` and
  `transport` instead of discarding them (§7.4).
- `factory.ts` — the entry becomes `{construct, config}` and the
  descriptor is normalized at provide time, so ordering and checking
  have their inputs before construction (§6.2). This lands in Stage 3
  rather than here; it is called out because Stage 3b is unimplementable
  without it.
- the reserved rules: `feature.station` and `options.feature`
  (`station_feature_reserved`), and the explicit first-element checks
  for `order` and `policy.hosts` (§4.4), since removed by W4.8.
- `Station.ts` — `features(filter?)` with per-value provenance;
  `check()` runs the feature checker for every active instance.

*Exit:* §10.3 is green — a fleet-wide feature default reaches an
instance that never mentions it, a per-instance tweak composes with it,
and `retry.retires` on a strict feature fails `check()` naming the real
keys.

### Stage 4 — the generator side

- sdkgen-station: `instance` feature option; adapter self-registration
  for ts and js (module side-effect); ReadmeStation and AgentGuide copy.
  The generated service-loader entries for java and csharp (§6.2) land
  with those ports in Stage 5, not here.
- sdkgen: `docs/how-to/use-station.md` leads with the declarative flow.
- The package-side CI fixture flow (`station.md` §9.5) covers the ts/js
  adapters.

*Exit:* a generated SDK is reachable through `station.sdk()` with no
import in application code.

### Stage 5 — ports

`js`, `py`, then `go`, `java`, then `station.md` §17's order. Each port
is one independent deliverable: the pieces in §9's table, the
corpus green, its own README updated. The corpus is what makes them
parallelizable and what makes "it works in every language" checkable
rather than claimed.

**Docs.** `station.md`'s §16 amendments are applied (2026-08-24), so
the two documents agree in `main`. The repo README's status table
carries a declarative-config column, updated as ports land.


## 13. Risks

- **The struct optional-container trap (§4.2) is easy to reintroduce.**
  Someone adds an optional key, wraps a container in `` `$NOF` ``, and
  quietly reopens a map. Mitigation: the `config` corpus section carries
  a typo case for **every** map level, so reopening one fails a test
  rather than passing silently.
- **`plugin` → `sdk` is a breaking rename** across 17 ports and the
  corpus. Mitigated by being pre-1.0 and by the rename being mechanical;
  the alternative — an alias — is worse and permanent.
- **The loader is config-driven code loading.** Bounded by §6.3's three
  rules. The residual is that a repo-scoped `station.json` can name a
  package, which is the same trust level as `package.json` naming a
  dependency — and the user-level config, which is *not* that trust
  level, is excluded.
- **Instance-derived secret names surprise someone.** Rename an instance
  and its default env var changes. Mitigated: `secret` pins the name
  explicitly, api-level `secret` covers the shared-key case, and
  `station_secret_no_value` already names the env var that would have
  answered.
- **The defaults-timing rule (§3.3, §4.2) is invisible until it
  bites.** A port that materializes block defaults before merging looks
  correct on every single-profile test and silently picks the wrong api
  under an overlay. Mitigation: it is a named regression guard in the
  `instance` corpus section, not a prose warning.
- **`options` is scanned, not proven** (§5.2). The residual is stated
  in the doc and in the error message; a project that needs the proof
  empties `options`.
- **A documented workaround is easy to forget to apply twice.** The
  struct element-0 gap was documented in §4.4 and then reintroduced by
  adding `order` as a second string list without revisiting it. Two
  mitigations, because the prose evidently was not one: the explicit
  first-element check is a named rule rather than a note, and both lists
  are corpus cases that fail if the check is dropped. struct now checks
  element 0 itself (§4.4), and those cases stayed, pinning its
  wording. A case in each block joined them when dropping the check
  showed the blocks' `feature` maps had no `order` in the shape.
- **Feature order is a semantic decision wearing a mechanical hat.**
  Making `order` configurable lets a project get the retry/cache nesting
  it wants — and lets it get one it did not intend. Mitigated by keeping
  today's default when `order` is absent, by validating against the
  declared `transport` roles, and by `instances()` printing the
  resulting onion rather than leaving it to be inferred.
- **Two Stage 3b features depend on descriptor fields that do not
  exist yet.** Until §11 items 6–7 land, station knows feature *names*
  but neither their option schemas nor their `transport` roles. So §8.5
  degrades to name-checking, **and §8.4's order validation degrades
  with it** — an explicit `order` is still honoured and still composed,
  but the base-must-be-first and station-wrap-position checks cannot
  run until the roles arrive. Both are strictly-better-than-today
  states rather than broken ones, and both lift at the same moment.

  This is the reason items 6–7 are **not** deferred to the plugin
  bridge (§16): the native phase is precisely what consumes them, so
  deferring their arrival while retaining the field would leave Stage
  3b with a role it requires and no source for it. Only their *removal*
  waits on features becoming bindings.
- **A 22-port change of this size drifts.** The corpus is the control,
  and CI already runs every port against it.


## 14. Non-goals

Everything in `station.md` §19 still holds. Added:

- **No expressions in the config.** No interpolation, includes,
  conditionals or templating (§5.4).
- **No dependency injection container.** `sdk(name)` resolves *SDK
  instances* from station's own config. It is not a service locator for
  application objects and will not grow into one.
- **No hot reload of `station.json` in v1.** Config is read once at
  `open()`. Live policy updates are the proxy's long-poll
  (`station.md` §17 Phase 3), which is where a change of mind should
  arrive from.
- **No cross-instance orchestration.** Station configures and observes
  20 SDKs; it does not sequence, transact or fan out across them.


## 15. Open questions

- **Should an api block be able to declare its instances?** A
  `"instances": ["eu","us"]` shorthand would shorten a fleet where
  instances differ only by name. Deferred: the explicit `sdk` map is
  more readable at 26 entries and there is exactly one place to look.
  The reconciliation sharpens the reason — an `api` block is plugin's
  `default` map and **declares nothing** (§3.1), so letting it declare
  instances would give one key two jobs, which is what the `default`
  map was introduced to stop.
- **Per-instance `resolve: proxy` grant scoping.** `station.md` §5.3's
  grant is plugin-scoped; with instances, is the grant per instance or
  per api? Per instance is the obvious answer and costs the proxy a
  wider grant table. Settle before R2 ships (Phase 1 of `station.md`
  §17).
- **A `station.json` fragment per package.** At 20 SDKs a monorepo may
  want each service to contribute its own instances. Composition rules
  (precedence, conflict) are a real design, not an afterthought;
  deferred until someone has the problem.
- ~~**Adopting voxgig/plugin as the instance model.**~~ *Settled* —
  `station-and-plugin.md` is now the reconciled position between the
  two designs: take the semantics now, take the dependency when plugin
  reaches tier 3. The `name$tag` re-key lands in Stage 2, and the five
  amendments this implies are listed in §16. What remains open is not
  station's: whether **sdkgen** adopts plugin (plugin's §17.2), which
  everything nested-host waits on.
- **Runtime feature toggling.** §8.8 makes feature config
  construction-time, which is what the shipped pipeline supports. A
  live toggle needs the `client.extend()` late-attach seam
  (`station.md` §18) — worth revisiting together, since "turn debug on
  for the next five minutes without a redeploy" is the single most
  requested version of this.
- **Whether any `feature.station` key should ever become settable.**
  §8.4 reserves the whole block for v1 — the safe default, since the
  alternative lets a config file disable its own reader. `profile` and
  `capture` are the plausible candidates if a need appears; neither has
  one yet.
- **`instances()` for an agent** — should `station_integrations` list
  declared-but-never-built instances, or only live plugins? Declared, on
  the argument that an agent asking what the app integrates with wants
  the config's answer, not the current process's; needs a field to
  distinguish them.


## 16. Amendments to `station.md`

**Applied** (2026-08-24) — `station.md` now carries every row below in
its own prose, so the two documents agree in `main`; the table stays
as the record of what moved and why:

| section | amendment |
|---|---|
| §3.1 | binding forms gain `sdk()`/`create()`; `connect` gains `as`; `options()` gains an instance name |
| §3.2 | the registry is keyed by instance; `plugins()` returns one entry per instance |
| §3.5 | the resolution order becomes §3.3 of this document; "deep-merge per plugin" corrected to **shallow**, matching every port; profile selection completed to `open({profile})` > env > `default`, matching every shipped `selectProfile` |
| §4 | the descriptor is shared per api, normalized at factory-registration time rather than at construction (§6.2), and looked up by instance name; it carries each feature's declared options and transport role (§7.4); `secretname-default` stays the **api** default and the instance's effective name moves to `Binding.secretname` (§7.4) |
| §5.1 | secret names derive from the **instance** name; the degenerate case is unchanged |
| §5.2 | `station.json`'s `plugin` map becomes `sdk` + `api`; providers validated as a list only |
| §5.3 | broker keying corrected: overrides by instance, resolution cache by secret name |
| §6 | events carry `plugin` = instance name and a new `api` field |
| §9 | two items listed as pending are already shipped (the `makeOptions` station featureorder case, the three `configDefinition` fields); feature models gain `transport` and `configDefinition` carries it — retained for the native phase, and removed once features are bindings and position carries the role (§8.4, §11 items 6–7) |
| §11 | the declarative quickstart leads; the two-line imperative form stays as the retrofit path; features are configured in `station.json` rather than per call site (§8) |
| §13 | the `config`, `instance` and `feature` corpus sections; `profile`, `secretname`, `placeholder` amended |
| §14 | thirteen new error codes (§6.4); `station_bound_twice` re-keyed to the instance, and explicitly not a cap on clients per instance (§6.1); `station_open_conflict` and `station_bound_twice` join the catalog, which §6.4's table and §14's are jointly complete over |
| §17 | Phase 1 gains Stages 1–4 of §12; Phase 2's `station.json` schema item is satisfied by the struct shape |

**Amendments to this document, from the voxgig/plugin reconciliation**
(`station-and-plugin.md`), applied in the same change as Stage 2:

| section | amendment |
|---|---|
| §2, §3.1 | `sdk` keys become `name$tag` refs; `sdk.<n>.api` is deleted, the name before `$` being the api |
| §3.1 | the `api` block is retained and redefined as plugin's name-keyed `default` map — inherited by every instance of the api, declaring none itself |
| §3.3 | the shallow-per-key rule is preserved by declaring `policy` and `options` as `$MERGE: replace` in the SDK definition shape, rather than as a global merge rule |
| §6.1 | `create()` uses plugin's `tag: '?'` auto-tagging in place of the `name#<n>` convention |
| §8.4 | the profile-level `order` list is removed and replaced by per-feature `order: {before, after, band}`, resolved by topological sort with vacuous satisfaction; station's wrap position becomes a host pin; the `transport` field is **deferred** until features are bindings, not dropped |
| §4.3, §4.4 | the shape carries the per-feature `order` object instead of the profile-level array, and the first-element workaround narrows to `policy.hosts` |
| §11 | items 6–7 (`transport` on every feature model, `configDefinition` carrying it) **still land** — the native phase is what consumes them; what defers to plugin's P3 bridge or sdkgen adoption is their **removal**, once position carries the role |
| §15 | the per-definition-defaults question is settled by the `default` map; the `feature.station` question stays settled as reserved, now by plugin's `reserved` mechanism |
