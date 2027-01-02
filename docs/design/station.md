# Design: voxgig/station — one control surface for outbound integrations

Status: **proposal** (2026-08-17). Revised same-day after an adversarial
design review against the codebase; the review's corrections are folded
in throughout (wrap ordering, adopt semantics, identity fields, support
tiers, proxy-side policy authority). Revised again to make
[voxgig/sekreto](https://github.com/voxgig/sekreto) the secrets
subcomponent: station no longer defines a secret-reference grammar or
any store client of its own (§5). Revised again (2026-08-18) after
a second automated review on the move PR: redirect policy on
`/v1/forward`, register-cache scoping to app identity, exact-value
credential scrubbing on the agent boundary, per-header upstream
metadata, a wire home for the proof-of-token challenge,
bounded-blocking event flush named as such, lossy-capture replay
refusal, the prod examples' provider order, and `require` failure
timing aligned to §2.1. Revised again (2026-08-24), after the
declarative-config work landed in TypeScript: the amendments collected
in [`station-declarative-config.md`](./station-declarative-config.md)
§16 are folded in throughout — the instance-keyed registry and events,
the shallow four-source config merge, the shared per-api descriptor,
instance-derived secret names, the `sdk`/`api` config grammar, the
enlarged error catalog, and §17's phasing updated to what has shipped.

Moved here from `voxgig/sdkgen` (`docs/design/voxgig-station.md`), which
is where it was drafted; this repo is now its home. Unqualified source
paths below — `ts/src/...`, `ts/project/.sdk/...`, `docs/reference/...`
— are relative to the [sdkgen repo](https://github.com/voxgig/sdkgen),
the codebase this design reads against.

Station is the component that sits between an application and all of its
generated SDKs. Every sdkgen SDK an application uses registers with a
local `Station` as a **plugin**, and station becomes the single place
where outbound integrations are configured, credentialed, observed,
policed, and debugged — for the developer and, just as importantly, for
an AI agent working on or through the application.

Five architecture decisions are settled and everything below follows
from them:

- **D1 — Library-first core.** Station's core is a per-language library.
  It is fully functional in-process with no other component running.
- **D2 — Companion proxy.** `voxgig/station` also ships one optional
  companion binary (Go), runnable locally or deployed remotely. When a
  station library attaches to it, the proxy provides consolidated
  cross-process/cross-language observability, debugging (capture,
  replay, mock), proxy-boundary credential injection, and the MCP agent
  surface. The proxy is an amplifier, never a required dependency.
- **D3 — Generated adapter.** SDKs become plugins via a `station`
  sdkgen **feature**: generated per-target adapter source plus a
  machine-readable descriptor derived from the config every SDK already
  embeds. Deep integration, not transport-sniffing.
- **D4 — Secrets are brokered with isolation, over sekreto.**
  Application code names a secret, never a value.
  [voxgig/sekreto](https://github.com/voxgig/sekreto) — the sibling
  component that already speaks env, dotenv, mounted files, Vault,
  boru, AWS, GCP, Azure, 1Password, Doppler and Infisical in ten
  languages — does the resolving; station decides which plugin gets
  which secret and injects at the last possible boundary: the
  transport seam in-process, the proxy hop when attached (§5).
- **D5 — Hand-written libraries.** The per-language station libraries
  are hand-written idiomatic code, *not* generated. What makes that
  sustainable is a deliberate design constraint (§10) and a shared
  conformance corpus (§13), the same discipline that keeps the SDK
  targets honest today.

Developer and agent experience are the fundamental values: every
mechanism in this design has to earn its place in a two-line quickstart
(§11) or an agent transcript (§12).


## 1. How much of this already exists

More than expected. The generated SDKs already contain nearly every seam
station needs; what is missing is the thing on the other side of those
seams — a consolidated consumer. The inventory, with receipts:

- **A uniform transport seam in every language.** All SDK traffic flows
  through one function slot, `utility.fetcher`. The `test` feature
  installs the base (mock) transport by replacing that slot; `proxy`,
  `retry`, `cache`, `ratelimit`, `timeout`, and `netsim` wrap whatever
  is current, onion-style, in their `init()`
  (`ts/project/.sdk/tm/ts/src/feature/proxy/ProxyFeature.ts`). Wrap
  nesting is *feature init order* — first-inited is innermost — and the
  default order is `test` first, then **alphabetical**
  (`ts/project/.sdk/tm/ts/src/utility/MakeOptionsUtility.ts`). That
  default would place a `station` wrap outermost, which is the wrong
  place (§3.3); ordering is therefore a mechanism this design must pin,
  not a property it inherits. The wrap sees **all** traffic, including
  the `direct()`/`graphql()` escape hatches, which bypass the *hook
  pipeline* but not the transport.
- **A 14-stage hook pipeline in every language.** `init`,
  `PostConstruct`, `PostConstructEntity`, entity-state hooks, then
  per-operation `PrePoint → PreSpec → PreRequest → PreResponse →
  PreResult → PreDone`, with `PreUnexpected` on escaped errors
  (`docs/reference/hooks.md`,
  `ts/project/.sdk/tm/ts/src/feature/base/BaseFeature.ts`). Hooks give
  station *operation semantics* (which entity, which op); the transport
  wrap gives it *HTTP truth*. Station uses both.
- **A ready-made plugin descriptor.** `configDefinition(model)`
  (`ts/src/utility.ts`) builds the machine-readable object every
  generated SDK embeds in all targets: name, per-feature config,
  options (base URL, server variables, auth prefix, headers), and the
  full entity/op/points map including HTTP methods and path templates.
  A station descriptor is a view over this, not a new artifact (§4).
- **Observability features with nowhere to send anything.** `log`,
  `debug`, `telemetry`, `metrics`, `audit`, `clienttrack` all exist per
  language, and all buffer in-process on the client
  (`client._debug.entries`, `client._telemetry.spans`, …) with only
  per-feature callbacks (`onEntry`, `exporter`) as egress. There is no
  consolidated sink, no cross-SDK view, no cross-process view. Station
  is that sink (§6).
- **A redaction list.** The `debug` feature's `redact` header list
  (`authorization`, `cookie`, `set-cookie`, `api-key`, `apikey`,
  `x-api-key`, `idempotency-key` —
  `ts/project/.sdk/model/feature/debug.aontu`) is the current source of
  truth for what must never appear in captured traffic. Station adopts
  and extends it (§15). The *body*-field equivalent (`clean.keys`) is
  currently disabled in the reference implementation
  (`CleanUtility.ts`'s redaction body is commented out) — reviving it
  is a station prerequisite (§15).
- **A vault shape, and a sibling that fills it.** Runtime secret
  management does not exist *in sdkgen* — the entire consumer secret
  story is one env var, `<NAME>_APIKEY`. Publish-time credentials do
  have a modeled shape: `publish.registry.vault` `{recipe, alias,
  env}` and `publish.tag.vault` `{recipe, alias}`, with the stated
  principle "credentials are always injected by the aql key vault
  (never on disk or argv)" (`model/sdkgen.aontu`). The runtime half is
  where [voxgig/sekreto](https://github.com/voxgig/sekreto) comes in
  (§5) — and since sekreto ships a `boru` provider reading a boru
  vault, runtime and publish-time credentials can eventually come from
  one vault story rather than two. (Exactly how the `aql` recipe/alias
  mechanism and boru's vault relate is a wiring question for whoever
  lands that, not an assumption this design makes.)
- **An agent surface precedent.** `go-mcp` is a consumer target that
  turns one generated Go SDK into an MCP server: slug-prefixed tools,
  generic tools with an `entity` argument rather than per-entity tool
  explosion, stdio + streamable-HTTP transports, env-var-only config
  explicitly annotated "injectable by a secrets vault"
  (`ts/project/.sdk/src/cmp/go-mcp/`). Station's MCP surface (§7)
  generalizes this pattern across *all* registered plugins — and,
  unlike go-mcp, without needing a language runtime per SDK.
- **Distribution machinery.** The sdkgen package system
  (`docs/design/sdkgen-packages.md`) lets an external package ship a
  feature plus per-target source overlays for every language,
  installable with `package add`, with provenance stamping and doctor
  drift-detection. The `station` feature ships this way (§9).
- **Env-var grammar.** `<NAME>_APIKEY`, `<NAME>_TEST_LIVE`,
  `<NAME>_TEST_<ENTITY>_ENTID` (`ts/src/helpers/packageMeta.ts`
  `envName`/`envToken`) and the proxy feature's
  `HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY` handling define the naming
  conventions station's own env surface composes with (§8).

What does **not** exist in *sdkgen* today: named environments
(dev/staging/prod), any runtime secret provider beyond a raw env var,
any consolidated or remote collection point for the observability
features, any cross-SDK control surface, and any way for an agent to
see what an application's integrations are *doing*. That is station's
job description — minus the secrets half, which is sekreto's and is
already built (§5). Station's job there is narrower and more
interesting: deciding which plugin gets which secret, and making sure
the value never turns up anywhere it shouldn't.


## 2. The shape

Three parts, one contract:

```
┌────────────────────────── application process ──────────────────────────┐
│                                                                         │
│   app code ──► SolardemoSDK ──┐   (generated station feature:           │
│                               │    descriptor + hooks + fetcher wrap)   │
│   app code ──► PaymentsSDK ──┤                                          │
│                               ▼                                         │
│                        Station (library)                                │
│                • plugin registry   • profiles/policy                    │
│                • event buffer      • in-process injection               │
│                          │                                              │
│                          ▼                                              │
│                   sekreto (library)  ── env / dotenv / file /           │
│                   names → values        Vault / boru / AWS / GCP /      │
│                                         Azure / 1Password / Doppler     │
└───────────────────────────────┼─────────────────────────────────────────┘
                                │ station wire protocol v1 (optional)
                                ▼
                 voxgig-station proxy (one Go binary)
          • consolidated capture across processes/languages
          • proxy-boundary credential injection (grants)
          •   └─ sekreto (go) — the chain, proxy-side, R2
          • proxy-side policy authority   • replay / mock / record
          • MCP server (stdio + HTTP)     • OTLP export
          • tap/status/secrets/approve/revoke CLI
                                │
                                ▼
                        upstream APIs (outbound only)
```

- **The station library** (per language, hand-written): the in-process
  hub. Owns the plugin registry, profile/config loading, the secret
  broker, policy application, the event buffer, and the transport
  middleware that the generated station feature installs into each SDK.
  Complete on its own — this is D1.
- **The generated station feature** (sdkgen feature, per target): the
  adapter that connects a generated SDK to the library — registers the
  descriptor, bridges hooks to events, wraps the transport. Thin by
  design; all logic it calls lives in the library.
- **The proxy** (`voxgig-station`, one Go binary): everything that
  benefits from living outside the application process or being shared
  across processes and languages. Also the *only* place heavyweight
  integrations (OTLP, capture storage, TLS termination for remote
  mode) are implemented — so the libraries never grow N copies of
  them. It runs sekreto too (the Go port), which is what lets a
  language with no sekreto port still reach a vault (§2.2), and what
  keeps provider credentials out of every app's deployment config
  (§5.3, R2).

### 2.1 Attachment modes

A station instance is always in exactly one of:

- **`solo`** — no proxy. Everything in-process: env/file secret
  resolution, in-process credential injection, ring-buffer events,
  in-process tap.
- **`attached`** — a proxy was configured or discovered (§8). Traffic
  is enveloped through the proxy's data plane, events stream to it,
  secrets may be proxy-held (grants), and the plugin appears on the
  proxy's MCP and CLI surfaces.

Mode is chosen at `Station.open()` from config (`proxy: 'auto' | 'off'
| <url> | 'require'`). `auto` (the default) probes and degrades to
`solo` with a single warning event; `require` fails closed
(`station_no_proxy`) for deployments where unproxied egress is not
acceptable. Degradation semantics are in §14 — they interact with
secrets.

`open()` is **non-blocking** in every language (JS cannot do
synchronous network I/O, so no language gets to depend on it): probe
and registration run in the background. Under `auto`, operations that
need only library-resolved secrets proceed immediately in the
meantime; the first operation that needs a proxy-issued grant awaits
registration with a bounded timeout and then fails per §14. Under
`require`, fail-closed means *traffic*, not just construction: every
operation — whatever its secret provider — awaits successful
attachment with the same bounded timeout, so no request leaves the
process unproxied while the probe is pending; timeout or refusal is
`station_no_proxy`. The `degrade` conformance-corpus section pins
these transitions.

### 2.2 Support tiers

"~23 languages" is not one capability level, and pretending otherwise
was the biggest defect of this doc's first draft. The template trees
disagree per target on five axes: whether the platform/stdlib provides
an HTTP client (C has none at all — the C SDK ships no HTTP and
requires an app-supplied `system.fetch`; Lua's fetcher pcall-requires
optional luasocket; Haskell's target prides itself on zero non-boot
dependencies), whether a package manifest exists to declare the
library dependency in (`Package_c` is an explicit no-op; zig hardcodes
empty dependencies), whether the `options.extend` seam exists (absent
in c, zig, haskell, ocaml, lean), whether feature source is
per-feature files or one monolithic module (§9.1), and whether
**sekreto has a port** for the language (§5).

Station therefore ships with an explicit tier table, referenced
wherever this doc says "every language", maintained in the station
repo, and assessed per target at implementation time. The starting
assessment from today's trees:

| tier | targets (initial assessment) | solo | attached | mechanism notes |
|---|---|---|---|---|
| **A** | ts, js (node), go, py, rb, php, java, kotlin, scala\*, clojure\*, swift, dart, csharp, elixir, perl | full | full | platform/core HTTP stack; deps via manifest |
| **B** | rust, lua, haskell\*, ocaml\* | full | with one declared, well-known dependency (client crate; luasocket; http-client; …) | deps via manifest; \* single-module/static constraints in §9.1 |
| **C** | c, cpp, zig, lean | solo only in v1 (no wire client) | — | no manifest (c/cpp/zig: library vendored, §9.2); c/zig SDKs also have **no default transport** — see below |
| n/a | go-cli, go-mcp, py-data, seneca-provider | consumer targets, out of scope as plugins | | |

Remote-proxy attachment (TLS) is a stricter cut of the same table:
targets without platform TLS (perl's core HTTP::Tiny, lua) attach
locally only, or reach a remote proxy through a local `voxgig-station`
forwarding to it — a supported topology.

**Secrets coverage is its own cut, and it is mostly good news.**
The station libraries for ts, js, py, rb, php, perl, go, rust, java,
csharp, dart, swift, elixir, lua, c and cpp take sekreto — eleven of
tier A outright, dart's and swift's by carrying sekreto's port for the
language inside their own packages, as neither pub nor SwiftPM can
fetch it, rust in tier B and c in tier C, while elixir's,
lua's and cpp's resolve
through the sekreto a generated SDK carries for its own `secrets`
feature, and are env-only in an SDK without one; the JVM targets (kotlin, scala,
clojure) reach the Java port through ordinary interop. That leaves
haskell and ocaml in tier B, and the rest of tier C
without it today, although sekreto itself now ships a port for each of those
languages. For the tier B members of that list, being port-less is
not being cut off from vaults, because **the resolution that matters
can happen proxy-side**: attached, with `resolve: proxy`, the proxy's
Go sekreto runs the chain and the application language resolves
nothing, so an OCaml app can reach Vault, AWS and 1Password with
no sekreto in its own process. Their gap is precisely *solo
mode with a non-env store*: the library asks the chain's `env` stores
itself, the one kind that needs no library, and a lookup that reaches
any other fails, saying so, rather than pretending (§5.2).

**Tier C is the exception, and it compounds.** c, cpp, zig and lean
have no wire client in v1, so proxy-side resolution is not available to
them: a tier C library that takes no sekreto port is env-only, full
stop, until it gains one or the other. Whichever arrives first closes
it — a sekreto port unlocks solo, a wire client unlocks everything
through the proxy — and a target with neither should not be sold as
covered. c has closed it in solo: its library resolves through
sekreto's C port, vendored at a pinned commit, and reaches the mini
vault as a plugin kind the application links (§10). Its copy in a
generated SDK resolves through the sekreto that SDK compiles for its
own `secrets` feature, and is env-only in an SDK without one. cpp's
library, which has no copy of its own, takes the same road: in a
generated SDK it resolves through the sekreto that SDK compiles for its
`secrets` feature, and it is env-only without one. zig and lean, whose
libraries are deferred, have ports waiting for them. The permanent fix
everywhere is a sekreto port, contributed to sekreto; the tier table
records who has one.

One honesty note the tiers force. In **c and zig** the SDKs' default
fetcher returns "live transport unavailable" unless the application
supplies `options.system.fetch` — so there, station's "HTTP truth" is
whatever that app-supplied callback does, and R1 injection necessarily
hands the credential back into app code (§5).

**The browser is not a target.** Station is server-side only. An
earlier version of this section required the ts/js library to ship
browser-safe entry points — conditional exports, no unconditional
`node:` imports for the file provider, token file or socket probe — on
the premise that bundlers consume the ts package for browsers today.
That premise does not hold, and the machinery it justified (a `browser`
export condition, a second `index.browser.ts` entry, a `ConfigFileIO`
seam keeping `node:fs` off that entry's graph, and a `profilecore.ts`
split feeding it) has been removed.

The honesty note the requirement carried is worth keeping as a reason,
not a caveat: in a browser R1/R2 isolation does not exist at all — any
injected credential is readable by page code and DevTools — so a
browser station could only ever have been observability-only with
app-held credentials, with a same-origin proxy endpoint as the sole
upgrade path. A target that cannot hold a credential is not one station
serves. Should that change, a browser entry is re-addable; nothing in
the surface below assumes its absence.


## 3. The plugin contract

A **plugin** is a generated SDK bound to a station. The binding is made
by the generated station feature and consists of:

1. **Registration.** At SDK construction (`init` + `PostConstruct`),
   the feature builds the descriptor (§4) and registers it with the
   station, receiving a `Binding`: resolved base URL and server
   variables for the active profile, the credential plan (§5), the
   effective policy (§16), and capture settings.
2. **Transport middleware.** The feature wraps `utility.fetcher` with
   the station middleware, positioned per §3.3. The wrap covers
   `direct()` and `graphql()` traffic, which skip the hook pipeline
   but not the transport. In `attached` mode with proxied egress, this
   middleware is also where requests are enveloped to the proxy.
3. **Semantic events.** `PrePoint`, `PreDone`, and `PreUnexpected`
   hooks emit operation-level events (entity, op, outcome, duration)
   correlated with the HTTP-level events from the middleware via a
   per-operation id carried on the SDK's own `ctx`. **One `op` event
   per operation:** `PrePoint` opens the operation, and the first
   terminal stage after it closes the operation and emits. A failure
   reaches `PreDone` with its error result and then `PreUnexpected` as
   the pipeline throws it, so it emits once, with the outcome `err`. A
   terminal stage for an operation station never opened, or has
   already closed, emits nothing. sdkgen's `metrics` feature counts
   operations the same way.
4. **Credential placement.** The feature never handles secret values.
   The SDK is constructed holding a placeholder, or no credential, and
   the middleware places the placeholder where the SDK placed nothing
   and performs injection (§3.6, §5).

### 3.1 Binding forms

Four, all producing the identical binding (the credential is taken
out of the options at construction in each, §3.6), because one shape
does not fit 20 languages:

- **`station.sdk(name)` / `station.create(name, overrides?)`** — the
  declarative front door
  ([`station-declarative-config.md`](./station-declarative-config.md)
  §6): the instance is declared in `station.json`, station resolves its
  api's factory and constructs it on the first ask. `sdk()` caches by
  name — same name, same object — and `create()` returns an uncached
  client registered under an auto-assigned tag. No import and no class
  in application code.
- **`station.connect(SDK, opts?)`** — where passing a
  class/constructor is idiomatic (ts, js, py, rb, …). Station
  constructs the SDK itself: merges the active profile's options,
  activates the station feature with explicit ordering (§3.3), takes
  the credential out of the options and holds it (§3.6), returns the
  client. `connect(SDK, { as: 'eu' })`
  binds a second instance of the same api imperatively — **`as` is a
  tag, not a free name**: the api comes from the SDK being passed, so
  the resulting ref is `<api>$<tag>`, and a full ref is accepted only
  when its name equals the SDK's own slug (`station_instance_api`
  otherwise).
- **Inverted binding** — where it is not (go, java, csharp, swift,
  c, zig): the app constructs the SDK through its **existing
  generated constructor** and hands it station-built options —
  `solardemo.NewSolardemoSDK(st.Options())` in go, `new
  SolardemoSDK(st.options())` in java — where `Options()` is the
  station library merging the handle, the activation entry, and the
  §3.3 feature order into the plain options map every generated
  constructor already accepts. `Options()` takes an optional leading
  instance name — `st.options('stripe$eu', extra)` — so the inverted
  binding can say which instance it is building too. The generated feature reads the
  handle from its feature options and performs the same registration
  during construction, and its transport wrap the same placement on
  each request. The options are the app's, to print or serialise, so
  the entry holds nothing secret: the caller's options it carries keep
  no credential, and nothing a printer reaches through the handle
  shows a resolved value. This is the *primary* binding
  form for static languages, not a fallback. (Sweeter per-language
  sugar — functional options in go, a builder in java — would be
  generator changes to the SDK targets themselves; deliberately not
  required for v1.)
- **`station.adopt(SDK, opts?)`** — the retrofit path for projects
  whose generated SDK predates the station feature. This is
  **construction-time sugar, not post-hoc attachment**: the first
  draft claimed `options.extend` could instrument an existing client
  instance, and the review killed that — `extend` is consumed exactly
  once, inside the constructor, and an extend-supplied feature's
  `init()` (where the transport wrap happens) only runs when a
  matching `feature.station.active: true` options entry exists.
  `adopt(SDK, opts)` therefore constructs the client itself with
  `extend: [station.adapterFeature()]` plus the activation entry and
  an anchor that places the adapter where §3.3 needs it, using the
  library's carried copy of the adapter. One core prerequisite makes
  this work: the constructor's featureorder loop sees the activation
  entry, and on its own would call `Config.makeFeature('station')` —
  which fails in an SDK whose generated `FEATURE_CLASS` has no
  station — *before* `extend` is processed. So the generated
  constructor gives a featureorder name with no registered class to
  the extend-supplied instance that carries it, in the slot the order
  gives that name (§9.3). Fifteen targets' base templates carry the
  tolerance, so there `adopt()` works on any SDK generated since it
  landed, with or without the station feature installed; for an older
  SDK, regeneration is the retrofit. There is no
  supported late-attach of a live client in v1; a public
  `client.extend(feature)` runtime seam is noted in §9 as a possible
  future sdkgen change. In the targets with no `extend` seam at all,
  regeneration with the feature is the only retrofit either way: c,
  cpp, ocaml and rust, whose options are a closed value union that
  cannot hold a feature, and haskell and lean, which had none when
  they were last read.

A real credential resident in the options a construction path is
given is taken out before the SDK sees it, as §3.6 says, so
`options()` and `prepare()` never carry it, and the residual exposure
is only "the value existed in app code beforehand". The plugin's
isolation rung (§5) is a visible
property everywhere plugins are listed — `station.plugins()`,
`voxgig-station status`, `station_integrations`, `station_secrets` —
never a silent downgrade.

An activated station feature with **no opened station** in the process
is an inert no-op that emits nothing and fails nothing (one warning
event once a station does open). Binding is never implicit: the
ambient instance exists (§10.2), but only `Station.open()` creates it.

### 3.2 Registry

The registry is keyed by **instance** — the `name$tag` ref
([`station-declarative-config.md`](./station-declarative-config.md)
§2) — not by API. Two configured uses of one api, `stripe` and
`stripe$test`, are two entries, each with its own placeholder, secret
name and policy; binding one *instance* twice is `station_bound_twice`,
while two instances of one api is the normal case rather than the
prohibited one. An untagged ref *is* an api slug, so a single-instance
project sees exactly the registry it always had.

The registry is explicit and queryable: `station.plugins()` returns one
entry per **live** instance — descriptors + live status + isolation
rung — and `station.instances()` answers the different question of what
is *declared*, built or not. Nothing about the binding is ambient
magic; `sdk`/`connect`/`adopt` are sugar over documented seams.

### 3.3 Wrap ordering — a pinned mechanism, not an assumption

Station's middleware must sit **immediately outside the base
transport** (i.e. inside `retry`, `cache`, `ratelimit`, `netsim`):
that position is what makes its `http` events wire-truth (each retry
attempt seen individually; cache hits *not* recorded as wire traffic)
and what keeps the injected credential below every
recording/buffering feature. The default feature order —
test-first-then-alphabetical — produces the *opposite* placement, and
the `__before__`/`__after__` controls are unusable for
config-constructed features (`makeFeature` builds instances without
`_options`). So the mechanism is explicit:

- `connect()`/`adopt()` pass the map form. A generated config activates
  no feature by default, so the caller's map names every active one,
  and `makeOptions` derives the order from it;
- for any map-form activation (connect, adopt, inverted binding,
  hand-written options), the generated `makeOptions` gains a station
  special case mirroring test's — a required sdkgen change listed in
  §9.3. It places a *generated* station feature;
- an SDK generated without the feature has no station to place, and
  the constructor adds the `extend`-carried adapter after every other
  feature, at the adapter's anchor or else last. So the adapter
  computes its anchor from the caller's feature map: immediately after
  `test` when `test` is active, otherwise before the first active
  feature by name, which is the one `makeOptions` puts first. A feature
  the caller supplies through `extend` is not counted;
- the binding verifies its position when it binds, from the
  features' names in init order, and fails loudly with
  `station_wrap_order` rather than silently reporting non-wire
  events;
- injection is skipped entirely when the base transport is a mock
  (`test`, `netsim` replay), so real credentials never enter
  in-memory mock stores;
- the `order` conformance-corpus section pins the guard and what the
  position buys (a retried op yields N station `http` events; a cache
  hit yields none). The adapter's anchor is pinned by the suites of
  the ports that carry an adapter.

### 3.4 Lifecycle

Birth is §3-items-1-4. Death and duration, equally specified:

- **`station.close()`** — flush events with a bounded timeout,
  release grants, end the proxy session (`DELETE /v1/session`).
  Libraries hook the runtime's natural exit point where one exists;
  close is idempotent.
- **Sessions expire.** The proxy expires sessions on TTL; liveness
  piggybacks on `/v1/events` batches (no separate heartbeat
  endpoint). `status`/`station_integrations` therefore show truthful
  liveness, not ghosts.
- **Grants renew by re-registration.** On grant expiry the middleware
  re-registers (same descriptor, fresh session) transparently;
  reattachment after proxy loss is always a full re-register.
- **Process-per-request runtimes** (php, CGI perl) run solo by
  default; attached mode uses a cheap rejoin handshake (the register
  response is cacheable across requests, keyed by the authenticated
  app identity *plus* descriptor hash — hash alone would hand one
  app's `{ session, binding }` to another app that registered a
  byte-identical descriptor, straight through the per-app grant
  boundary of §8.4 — and the cached entry expires with the session
  TTL above) — specified so the per-request cost is one conditional,
  not one registration.

### 3.5 Config resolution

One total order, lowest to highest precedence, identical in every
library and pinned by the `instance` corpus section:

1. generated SDK `Config` defaults (including the feature's model
   defaults),
2. station feature options passed at SDK construction (in-code
   defaults),
3. `station.json` base (`profiles.default`) — **`api`** block,
4. `station.json` base — **`sdk`** block,
5. selected profile overlay — **`api`** block,
6. selected profile overlay — **`sdk`** block,
7. `VOXGIG_STATION_*` env vars,
8. `Station.open(opts)`,
9. per-call overrides — `connect`/`adopt` opts,
   `create(name, overrides)`.

Steps 3–6 are **one flat left-to-right merge** —

`base.api[<api>]` ⊕ `base.sdk[<ref>]` ⊕ `overlay.api[<api>]` ⊕ `overlay.sdk[<ref>]`

— interleaved so that **profile specificity outranks block
specificity**: a `prod` api-level `base` beats a `default`-profile
instance-level one, because that is what an environment overlay is for,
and within one profile the instance beats the api default, because that
is what an instance is for. It must not be reorganized into "collapse
each namespace, then put instance over api", which inverts that rule
and silently keeps a wider allowlist in production —
[`station-declarative-config.md`](./station-declarative-config.md)
§3.3 works the failure through.

Merging within a block is **shallow, per key** — an overlay's `policy`
replaces the base's wholesale rather than merging `hosts` into it,
which is the safer reading for an allowlist (an earlier revision of
this section said "deep-merge per plugin"; every shipped port
implements the shallow merge and the shallow rule is the settled one).
`secrets.providers` replaces wholesale at the profile level, as ever.
Block defaults (`active` → `true`) are applied **once, to the fully
merged instance**, never per layer — a synthesized default in an
overlay block would silently re-enable an integration the base
declared inactive.

**Every construction path takes the block's options.** `sdk(name)` and
`create(name, overrides)` construct with the merged block's `options`,
then its `base`, under the caller's options, one top-level key at a
time: a caller's `headers` replaces the block's `headers` whole, which
is the shallow rule again. `connect(SDK, opts)`, `adopt(SDK, opts)` and
the inverted binding `options(name, extra)` apply the same merge when
the caller names the instance before construction — the leading name,
`instance`, or an `as` that is a full ref, at the top of `opts` or in
`feature.station`. A bare tag, or no name, leaves the instance unknown
until the SDK's own config is read during construction, which is too
late to change what the SDK was constructed with (§3.6); when that
instance declares `options` or a `base` the caller did not pass,
`connect` and `adopt` emit one `station` warning naming the keys and
the fix, `{ instance: "<ref>" }`. An unnamed `options(extra)`
constructs nothing itself, so it has no moment to warn. An `instance`
corpus entry with a `ref` pins the merge: it asks for the options that
instance is constructed with.

`station.json` is looked up from cwd upward to the repo root, then
`~/.voxgig/station.json`. The profile is `Station.open({profile})`,
else `VOXGIG_STATION_PROFILE`, else `default` — the explicit option
outranks the environment, as steps 7 and 8 require and as every
shipped `selectProfile` implements. All station env vars are namespaced
`VOXGIG_STATION_*` (`VOXGIG_STATION_URL`, `VOXGIG_STATION_PROFILE`) —
one prefix, stated as a rule so future vars don't drift.

### 3.6 What station changes in an SDK, and when

**Station's feature init writes nothing into the SDK's options.** A
generated SDK reads its options once, into an option table, when it is
constructed: the ts and js SDKs since sdkgen 4.67.0, and the other
targets as each took the table. From then on a write to the options
reaches nothing the SDK does, and a feature's `init` runs after that
read. Station's init used to set `apikey`, `base` and `allow` there, and
in such an SDK none of the three reached a request: no credential was
placed, the profile's `base` and allowlist were ignored, and a
resident key went out as the caller gave it while station reported it
hoisted. So everything station changes goes in at one of two places,
both of which every sdkgen SDK honours, before and after the table:

- **Construction.** Every path that builds an SDK's options, `sdk()`,
  `create()`, `connect()`, `adopt()` and `options()`, builds them
  before the constructor runs (the `construct` corpus section). It
  merges the profile's options and `base` where the instance is known
  then (§3.5). It takes every credential out: the five option names
  any sdkgen SDK has used for one, `apikey`, `token`, `username`,
  `password` and `secret`, and, where the instance is known, the
  options its descriptor's `credential` lists (§4). A value it takes
  out is hoisted into the broker as that instance's credential, by
  position, where the descriptor lists it and the instance has a rung,
  and dropped otherwise. Where the instance is known and its scheme is
  an API key or a bearer token, the placeholder goes in at each of
  those options, so the SDK places it itself, wherever and however its
  own auth places a credential. A value taken out before the instance
  is known waits, held privately, for the registration that names it.
- **The transport wrap**, on each request (the `fill`, `allow` and
  `inject` corpus sections): the allowlist (§16), the placeholder where
  the SDK placed no credential (§5.3), then the value in place of the
  placeholder, in the copy that goes on.

Registration reads the SDK's options, never writes them, and emits
one `station` warning naming what it found: an option of the
descriptor's `credential` list holding a value station did not put
there, which the SDK places itself and station holds only to scrub
(`kept`), and a value construction took out that the instance turned
out not to need (`dropped`). A Basic SDK sends the pair it keeps as
one composite, which neither value matches inside it, so the scrub
holds that too (§5.3). An unnamed `connect()` cannot know an
instance's own option names before registration, so a name sdkgen
derives from a scheme's name (`partnerkey`) stays in the SDK and is
`kept`. And an unnamed construction of an hmac SDK sdkgen generated
before 5.0.0, whose signing key is `apikey` and `secret`, takes both
out, after which the SDK refuses to sign; named, the SDK keeps them.
Naming the instance (`{ instance: "<ref>" }`) is the fix each warning
gives.


## 4. The descriptor

The descriptor is the machine-readable answer to "what is this
integration and what can it do?" — consumed by the station library,
the proxy, the MCP tools, and any agent that asks.

**Rule: the descriptor is a view over the embedded config, not a
second model.** Every generated SDK already carries the
`configDefinition()` output in every language. The station feature
exposes it; the library normalizes it into:

```
descriptor v1
├─ station: 1                    (descriptor schema version)
├─ name, slug, envtoken          (identity — slug carried, not derived; see below)
├─ version                       (SDK package version)
├─ target                        (language target id, e.g. 'ts', 'go')
├─ base, server[]                (base URL + server-variable spec)
├─ auth: { active, prefix, name?, in?, kind?, credential[],
│          secretname-default }
├─ entities: { <name>: { fields: { <field>: { kind, req? } }, ops: { <op>:
│      { points: [{ method, path, params, select? }] } } } }
└─ features: [ name + active state + declared options + transport role ]
```

The descriptor describes the **api**, not any use of it, and with
instances
([`station-declarative-config.md`](./station-declarative-config.md)
§7.4) it is **shared**: `normalizeDescriptor` runs once per api and
every instance of that api holds a reference to the same object.
Where a factory has been provided, normalization happens at
**registration time** rather than at construction — a factory is
`{construct, config}`, so the descriptor exists before any instance is
built, which is what lets `station.check()` validate feature config
with no construction at all — and `descriptorOf()` takes an instance
name and returns its api's descriptor. Two consequences are
load-bearing. `auth.secretname-default` stays the **api-level**
default, slug-derived — the conventional env var the generated README
documents, correct for every instance to share — while each instance's
*effective* secret name lives in `Binding.secretname`, which is
per-registration and is what the transport resolves through: the
binding is the authority, the descriptor field is documentation. And
the `features` list carries each feature's declared option keys with
typed defaults, plus its `transport` role where the model declares one
— the schema the feature checker validates against and the role order
validation needs — instead of discarding them. Both are additive, so
descriptor v1 consumers are unaffected.

Three small sdkgen changes fell out (all additive, all in
`configDefinition()` in `ts/src/utility.ts`, the single place the
embedded config is built), and all three have since landed for every
target station targets first (§9 item 3):

- add `main.version` (the target's `publish.version`), so a running
  plugin can report what it is;
- add `main.target` (the generating target name), so the proxy can
  label cross-language traffic;
- add `main.slug` (= `model.name`, the hyphenated slug). Today the
  embedded config's only identity is the camel `Name`, and deriving
  an env token from the camel form *swallows hyphens* — the exact
  defect `packageMeta.ts` documents (`voxgig-solardemo` yielding
  `VOXGIGSOLARDEMO_…` instead of `VOXGIG_SOLARDEMO_…`). The slug is
  carried, `envtoken = envToken(slug)`, and `secretname-default` is
  then the **sekreto name** `<envToken(slug) lowercased>.apikey` —
  `voxgig_solardemo.apikey`, never an `env:`-prefixed reference,
  since §5 deleted that grammar and sekreto would reject the string
  as a malformed name. Without this field the "a project that does
  nothing gets current behavior" promise in §5 silently breaks.

For SDKs generated before these fields existed (`adopt()` targets),
the normalizer emits fixed sentinels — `version: "0.0.0"`, `target:
"unknown"`, `slug` derived best-effort from `name` with the hyphen
caveat surfaced as a warning event — and the corpus carries a
legacy-config case so all libraries agree.

Ops keep the **points array** (an op can multiplex several routes —
apidef folds `$action` routes into `create` today, e.g. `POST /planet`
and `POST /planet/{id}/terraform` under one op with `select.$action`).
`station_call` v1 targets each op's canonical point (the `opShape`
canonical-point rule); action routes via station are an open question
(§18), but the descriptor does not throw the information away.

**Read from the config sdkgen writes.** A point's `params` are the
names its `parts` carry, in order: a part written `{name}`, as sdkgen
writes one, gives `name`, and so does one written `:name`. A field's
`kind` is its config's `kind` where that is a non-empty string, and
otherwise its `type` read as a kind: a struct sentinel such as
`` `$STRING` `` gives `STRING`, any other string gives itself, and
`` [`$ONE`, [members]] `` gives its members' kinds joined by `|`. A
field carries `req: true` only where its config's `req` is `true`,
which is what `station_describe` reports as requiredness. And where
auth is active, `auth` carries the config's `name` and `in` when each
is a non-empty string. sdkgen writes them only where the credential
is not a header named `Authorization`, and `in` is `header`, `query`
or `cookie`; sdkgen 5.0.0 writes `in` on the scheme rather than in
`options.auth`, so `in` is read from the primary scheme where
`options.auth` has none. The primary scheme is the one whose `needs`
equals the config's `needs`, else the first. The proxy places a
credential it injects where they say, as the SDK's own `prepareAuth`
does: in a header, under its name and with the prefix, or raw in a
query parameter or a cookie (§7), and station's transport wrap places
the placeholder by the same rules (§5.3). Auth is active where the
config has `options.auth` and its `active` is not `false`, which
sdkgen 5.0.0 lets a project write. Server variables are
`options.server.variable` where sdkgen 5.0.0 writes them there, else
`options.server`.

Two fields say what the credential is, whichever sdkgen wrote the
config, so a reader never has to ask which one did: `kind` while auth
is active, and `credential` always, empty while auth is inactive.
`kind` is how the credential is placed: `apikey`, `bearer`, `basic` or
`hmac`, the primary scheme's kind where it is one of those four;
otherwise `basic` where `options.auth.basic` is `true`, which is how
sdkgen before 5.0.0 marks Basic; otherwise `bearer` where the prefix
is `Bearer`, in any case, and the credential goes in a header;
otherwise `apikey`. (sdkgen before 5.0.0 writes `key` for both an API
key and a bearer token, which is why the prefix decides.) `credential`
lists the SDK options that hold the credential, in order, each with
its secret name: the first two of the config's `needs` where it is a
non-empty list, else `apikey` and `secret` for `basic`, else `apikey`
alone, and none while auth is inactive. The names are what each
sdkgen calls them: 5.0.0 calls a bearer token `token`, Basic's two
`username` and `password` and hmac's `key.id` and `key.secret`, where
4.x called them `apikey` and `secret`, and where a model declares two
schemes of one kind 5.0.0 names each after its scheme (`partnerkey`,
`admin.user`). A secret name is the api's default, as
`secretname-default` is, by position: `<envtoken>.apikey` for the
first and `<envtoken>.secret` for the second (§5.1). The corpus pins
each rule with an entry in sdkgen's own shape
(`descriptor#sdkgen-shape`, `#field-kinds`, `#auth-in-query`,
`#auth-renamed-header`, and the `#sdkgen5-*` and `#sdkgen4-*`
entries, each from a config the two generators wrote). The two fields
are additive, so the descriptor stays version 1.

**A value that is not text.** A text field holds what JavaScript's
`String(value)` gives for one, in every language: `true`, `null`, a
number with the fewest digits, a list's items joined with commas, and
`[object Object]` for a map. In `name`, `base`, the auth `prefix` and a
point's `method` and `path`, null, `false` and 0 are none, so such an
`orig` leaves the path to the config's `path`. An absent `version` or
`target` is its sentinel, and a slug with no text is derived from the
name. The corpus pins each rule, from
`descriptor#booleans-and-null-as-text` on.

**Canonical form.** "Byte-equivalent descriptors across languages" is
only meaningful with a serialization spec, so descriptor v1 defines
one: UTF-8, object keys sorted bytewise, no insignificant whitespace,
integers only in descriptor-defined numeric fields, minimal JSON
escaping. Within that form each number and each string is written as
JavaScript's `JSON.stringify` writes it, in every language
(D-2026-12-23-1). `canonical-serialize` is its own corpus section with
adversarial cases (non-ASCII entity names, large ints), because Lua's
`pairs()` and friends guarantee nothing without it. The proxy depends
on this when it synthesizes requests (§7) and when it dedupes
re-registrations by descriptor hash (§3.4).


## 5. Secrets: sekreto resolves, station places

The design principle: **application code names a secret; sekreto
resolves it; station places the value where the application cannot
reach it and the wire still gets it.**

Station does not implement secret access, because
[voxgig/sekreto](https://github.com/voxgig/sekreto) already does — one
interface over environment variables, `.env` files, mounted-secret
directories (Kubernetes, Docker, systemd credentials), HashiCorp Vault
and OpenBao, boru vaults, AWS Secrets Manager and SSM Parameter Store,
GCP Secret Manager, Azure Key Vault, 1Password Connect, Doppler and
Infisical. Ten language ports, all pinned to one shared conformance
spec (`spec/sekreto.json`, run by every port through voxgig/omni), all
with zero third-party dependencies except Rust's rustls for TLS. That
is precisely the discipline §10 and §13 ask of station's own
libraries, already done — for the half of the problem with the most
surface area and the worst failure modes. Rebuilding it inside station
would be the same code, less tested, in more languages.

The division of labour:

| concern | owner |
|---|---|
| what a secret is called, where it lives, how it is fetched | **sekreto** |
| which plugin needs which secret, in which profile | **station** (§5.2, §11) |
| keeping the value out of app code, captures, and agent context | **station** (§5.3) |
| resolving without the process ever holding the value | **station's proxy**, resolving through sekreto (R2) |

A want that is really a *store* want — an OS keychain provider, say,
which sekreto does not have today — belongs in sekreto as a provider
kind, not in station. That is what having a subcomponent means.

### 5.1 Naming — the mapping is already the SDK's

A sekreto name is dot-separated lowercase segments matching
`[a-z0-9_]+` (`api.token`, `db.pass.main`). Station's default name for
a plugin is **`envToken(instanceName)` lowercased, plus `.apikey`** —
the *instance* name, not the slug, because each instance is a separate
credentialed use of the API
([`station-declarative-config.md`](./station-declarative-config.md)
§5.1). For an untagged instance the two are the same string, so the
degenerate case is unchanged to the byte: `voxgig-solardemo` →
`voxgig_solardemo.apikey`. Multi-instance follows the same rule with no
special case — `stripe$test` → `stripe_test.apikey` →
`STRIPE_TEST_APIKEY`, derivable from the name the developer chose.
Because `envToken` collapses `$` and `-` alike, derived names can
collide across a fleet; two instances whose *resolved* names are equal,
at least one of them derived, fail `open()` with
`station_secret_collision`, while two instances that *explicitly* name
one secret are the shared-key case the api-level `secret` exists for.

An instance whose credential is two values, which is Basic's username
and password, resolves its second under the same stem with `.secret`
in place of `.apikey` — `lob` → `lob.secret` → `LOB_SECRET` — and the
`secretname` corpus section pins it with `index: 1`. A profile's
`secret` names them by position: a string names the first, and a list
of at most two names the first and the second, `secret: ["lob.user",
"lob.pass"]`. A position the profile does not name keeps its derived
name, so `["lob.user"]` reads as `"lob.user"` does, and `[]` derives
both. An instance's `secret` replaces its api's whole, as every block
key does (§3.5): `"lob_eu.user"` on `lob$eu` under an api's
`["lob.user", "lob.pass"]` gives `lob_eu.user` and `lob_eu.secret`,
never `lob.pass`. The station feature's own `secret` option, which
§9's generated feature carries, takes a name or a list of names, as
the profile's `secret` does, and replaces the profile's names whole in
the same way wherever it is set; its unset default is the empty
string. The generated SDK passes it through untyped, so station checks
it at construction as it checks a profile resolved without validation
(below), with the same codes and words after
`instance "<ref>" feature "station" option "secret": `; a number or a
map there is `station_secret_name`, as a list entry that is not a
string is.

Every name a profile writes, in either position, is checked as sekreto
checks a name, and an empty string is never one. `open()` refuses a
name sekreto rejects as `station_config_secret`, with the position in
its path ([`station-declarative-config.md`](./station-declarative-config.md)
§5.2), and an empty string, or an entry that is not a string, by the
shape; a profile resolved without validation refuses either as
`station_secret_name`, which names the position of a name in a list.
A list of three or more is `station_config_invalid`. The collision
rule covers every resolved name, first and second, written or derived:
two equal names, at least one of them derived, fail `open()` with
`station_secret_collision`. That takes in two instances whose derived
second names alone are equal, a name one instance writes in either
position that another derives in either, and one instance whose
written first name is its own derived second, `"lob.secret"` on
`lob`, which would make its two values one. Equal names that are all
written stay legal: that is the shared key. Every first name is
checked before any second, so a collision of first names is reported
as it was before the list existed. The registry keeps both names, and
typescript's `secrets()` lists them as `secrets` for an instance that
has two, beside `secret`, the first; `plugins()`, the binding and
`warm()` report and warm the first alone.

Deriving it from `envToken` rather than by replacing hyphens is the
load-bearing part. The model's `name` is an unrestricted string, so a
slug may carry uppercase or punctuation that is not a hyphen; a
narrow hyphen swap would then produce either an invalid sekreto name
or a valid one whose `envkey()` no longer equals the SDK's
`envName()`, which is the whole promise. `envToken` already
normalizes every non-alphanumeric and the case, in one place, and
this rule must call that same helper rather than restate it — the
"one rule, one place" discipline sdkgen has spent several fixes
enforcing.

The result is not a compromise but a coincidence worth keeping: it
lands character-for-character on the convention generated SDKs
already document. sekreto's `envkey()` joins segments with `_` and
upper-cases, so `voxgig_solardemo.apikey` → `VOXGIG_SOLARDEMO_APIKEY`,
which is exactly what sdkgen's `envName()` emits for the slug
`voxgig-solardemo`. The `secretname` corpus section (§13) pins the
round-trip in both directions, precisely because two independently
maintained grammars meet here. A
project that installs station and configures nothing keeps reading the
same environment variable it reads today, now through sekreto's `env`
provider: §11's "a project that does nothing gets current behavior"
with a named mechanism behind it rather than a promise.

Every other store follows from the same name by sekreto's own
mappings, with no station involvement: `vaultref()` → path
`voxgig_solardemo`, field `apikey`; `awsparam()` →
`/voxgig_solardemo/apikey`; `flatname()` → `voxgig_solardemo_apikey`
for GCP and, because Azure Key Vault's alphabet is letters, digits and
hyphens only, `voxgig-solardemo-apikey` for Azure — which lands back
on the project's own hyphenated slug. Station writes no store mapping
of its own, and the descriptor's `secretname-default` (§4) carries the
name, not a location.

### 5.2 The provider chain lives in station.json

A profile carries a sekreto **provider chain** verbatim — the
declarative `ProviderSpec` form sekreto already accepts in config —
plus each instance's secret name, in its `sdk` block
([`station-declarative-config.md`](./station-declarative-config.md)
§3.1; `api` blocks name a secret once for every instance of an api):

```json
{ "station": 1,
  "profiles": {
    "dev": {
      "secrets": { "providers": [
        { "kind": "env" },
        { "kind": "dotenv", "file": ".env.local" } ] } },
    "prod": {
      "secrets": { "providers": [
        { "kind": "hashicorp", "addr": "https://vault.example.com",
          "auth": { "method": "kubernetes", "role": "solar" } } ] },
      "sdk": { "solardemo": {
        "secret": "voxgig_solardemo.apikey",
        "resolve": "proxy" } } } } }
```

Station checks that `providers` is a **list** and nothing more — the
struct shape carries it as a bare `` `$LIST` `` — because station
neither extends nor validates sekreto's `ProviderSpec` grammar (§19):
every provider sekreto gains is available the day it lands, and
sekreto's own error message is the one the developer sees.

Station rewrites one thing in it. A provider's `values`, the map a
memory store answers from, may hold any JSON, and a credential is text.
So each value there that is not text becomes JavaScript's
`String(value)`, `12345678` as the text `12345678`, whatever the
provider's kind. A null stays a null: the store has no such value, and
the next one is asked. Station does this where it resolves the profile,
before any store is built, in every port and in the daemon. A provider
an application passes in as an object, with a `lookup` of its own, is
handed on as it is.

Transparent resolution is the default and the reason sekreto exists:
the first store that has it wins, and moving a secret from `.env` to a
vault is a config change, not a code change. Station adds nothing to
that. Where *which* store answers is part of the meaning — promoting a
value between environments, or checking that a secret really landed in
the vault — a plugin may name a store and station calls `getfrom`
instead of `get`.

Two sekreto semantics station must not paper over, both load-bearing:

- **A miss is not an error.** A store that does not hold the secret is
  a miss and the chain carries on; a store that *could not answer* — a
  locked vault, a refused login, an unreachable host — raises, because
  falling through there would quietly reach for a weaker store.
  Station surfaces the first as `station_secret_no_value` and the
  second as `station_secret_error` with sekreto's message intact, and
  never retries an error against a lower-trust provider. A `file` or
  `dotenv` store misses where its file is not there. One that cannot be
  read could not answer: beneath a folder the process may not enter,
  behind a loop of links, or with a folder in the file's place.
- **Plaintext refusal.** sekreto raises before a socket is opened if a
  token would ride `http://` to anything but loopback. Station does
  not soften that for local-dev convenience; the profile is wrong, not
  the guard.

### 5.3 Isolation rungs — what each one actually is

- **R0 (legacy, no station):** `options.apikey` as today. Unchanged.
- **R1 (solo): hygiene, not a security boundary.** Station asks
  sekreto for the plugin's secret and holds the returned value
  privately; the SDK holds the inert placeholder where construction
  could put one (§3.6), or no credential at all; `prepareAuth` runs
  normally and places what it holds where the API's auth model puts a
  key, usually an `authorization` header and for some APIs a query
  parameter; the middleware places the placeholder there itself where
  the SDK placed nothing (Placement, below), and swaps in the real
  value at send time, in header values and in the URL query, where it
  writes the value percent-encoded (the `substitute` corpus section).
  What R1 buys, by construction: `client.options()`
  never exposes the value; `client.prepare()` output is safe to log or
  hand to an agent (today it carries the real key); captures, events,
  and `ctrl.explain` never contain it. What R1 does **not** buy —
  stated plainly because an earlier draft overclaimed it: protection
  against hostile in-process code. In dynamic runtimes closures are
  introspectable (`__closure__`, `debug.getupvalue`), transport slots
  are reassignable, and with the default `env` provider the value sits
  in process environment regardless. R1 keeps secrets out of the
  places they *leak by accident* — logs, captures, diffs, agent
  context windows. R2 is the rung that removes the value from the
  process.
- **R2 (attached, `resolve: proxy`):** the application process never
  runs the chain at all — the **proxy** holds the sekreto instance and
  the provider credentials (the Vault token, the AWS keys), which is
  also why those credentials stop being per-app deployment config.
  Registration yields a **grant**: a token bound to the registration
  session, plugin-scoped, TTL'd (default 15m, renewed by
  re-registration, §3.4), revocable (`voxgig-station revoke <plugin>`
  / `DELETE /v1/grants/{plugin}`; `mode: block` is the hammer), and
  void once the instance's policy changes, so the library registers
  again under the policy in force. The
  middleware sends the envelope with the grant; the proxy swaps in the
  real credential on the outbound hop. On a single-user local machine
  the register token file is the true boundary — a process that can
  read it can mint grants — so R2's honest local value is that **the
  secret value never enters or persists in the application process**;
  containment of a live local attacker is not claimed. Plugin-scoping
  becomes a real boundary on a remote proxy, where registration is
  authenticated per app identity (§8.4).

The broker's internal keying follows the instance split
([`station-declarative-config.md`](./station-declarative-config.md)
§5.3): **hoisted overrides are keyed by instance** — a credential
construction took out of one client's options is a property of that
one client — while
**the resolution cache is keyed by secret name**, so several instances
naming one secret share a single resolution, which is the behaviour the
api-level `secret` key implies. The scrub list is unchanged: every
value the broker ever held, exact match, no length floor (§7). One
sekreto instance serves the whole station, so a vault login and a
provider cache are paid once per process rather than once per instance.

A refresh reaches every lookup, including one already waiting on a
store when `refreshSecrets()` comes: that lookup still answers its
caller, and the scrub still holds its value, but nothing caches it,
so the next lookup asks the stores again. A broker whose lookup can
overlap a refresh, across an await or on another thread, therefore
runs sekreto with its read cache off, as sekreto caches an answer
when it arrives, refreshed or not. The broker's own cache is then the
only one, and it caches a value only if no refresh came while the
value was read. A broker that holds one lock across the lookup, which
a refresh takes too, keeps both caches and drops them together under
that lock.

sekreto draws the same R1/R2 line from the other side, and says so in
its own README: "an app calling `secrets.get()` necessarily *holds*
the secret. If the caller is untrusted, boru's broker is the better
tool and sekreto is the wrong layer." R1 is sekreto used exactly as
intended, with station keeping the returned value out of the
accident-prone surfaces. R2 is the broker case, and station's proxy is
that broker for SDK-shaped traffic — using sekreto as its provision
layer rather than replacing it. Where an agent only needs to call an
HTTP API with a credential it must never hold, and no SDK semantics,
capture, policy or cross-language plugin registry are wanted, boru's
own `vault proxy` / `vault mcp` is the smaller correct tool and
station is over-specified. A design that cannot say when not to use it
is not finished.

**Copy-on-inject is mandatory.** The generated request machinery
shares object references — `fetchdef.headers` *is* `spec.headers`,
and `ctrl.explain` stores `fetchdef`/`spec` by reference before the
fetcher runs — so an in-place header swap would leak the real value
into `ctrl.explain`, `ctx.spec`, and every post-request hook. The
middleware clones the fetchdef and its headers map before swapping;
the object graph reachable from `ctx`/`spec`/`ctrl` holds only the
placeholder, ever. The `inject` corpus section asserts exactly this
in every language: the request goes out with the value, and the
fetchdef the SDK holds, the one `ctrl.explain` stores, still carries
what the SDK put there, the placeholder or no credential. Where
generated code makes the copy (swift, rust, c, cpp), the section reads
the plan the library hands it.

**A placed query reaches error text.** A header never appears in an
error message, but a URL does: an HTTP client that fails quotes the URL
it was given (Go's `*url.Error`, Python's requests, Ruby's net/http).
So once a value is placed in a query — of the URL the request goes to,
or of the fetchdef's own `url`, which an inner transport may quote
instead — a transport failure is passed back up with its text scrubbed
by the same exact-value scrub events use, which also removes the
value's percent-encoded form. That scrub matches every form of every
held value against the original text and redacts the union of the
matches: replacing one form at a time lets an earlier replacement break
a later form apart (a held `%` turns `secret%21` into
`secret[redacted]21`, and `secret!` is no longer found), and no order
of replacements avoids that for two forms that overlap. sekreto's own
raw-value redact runs after it, for the same reason. A port whose
errors are immutable returns an equivalent error carrying the scrubbed
text, and only when scrubbing changed it. The `scrub` corpus section
pins the union and when each error is scrubbed: the error event always,
the error the SDK gets back only once a value was placed in a query.

**The scrub reaches the whole chain behind the error**, because a
cause can quote the URL when the error itself does not: Node's
`ERR_INVALID_URL` keeps it in `input`, urllib3's `MaxRetryError` in
`url`, and Dart's `FormatException` in a `source` its text shows only a
slice of. Each link has its message and every string field of its own
scrubbed where the language lets them be rewritten: typescript and
javascript walk `cause`, python `__cause__`, `__context__` and the
exceptions it holds, php `previous` (and the arguments a trace captured,
which a development `php.ini` records), ruby, perl, lua and elixir each
the fields their errors carry. A link that cannot be scrubbed is cut off
its chain or replaced by its scrubbed text, never kept. Where errors
cannot be rewritten at all (go, java, csharp, swift, dart, cpp), the
equivalent keeps a cause only when every link behind it reads clean. In
c and rust the transport error is text, so there is no chain to walk.

**Placement.** Where the SDK placed no credential, the transport wrap
puts the placeholder where the instance's auth says, before it swaps
in the value, in the copy that goes on (the `fill` corpus section): in
a header, under its name and with the prefix; in a query parameter,
strictly encoded, in front of the fragment, in each URL on its own; or
as a cookie. The rules are the proxy's, which fills a credential the
same way (§7). It places nothing where the request already carries the
placeholder anywhere `substitute` would find it, or carries a value
in that place, so a credential the caller set, or the SDK placed, is
never replaced. A placeholder in a test-mode request is harmless, and
the request then has the shape it would have live, so the fill runs in
every mode; only the swap waits for a live request. The name, prefix
and switch the SDK's own options give win over the descriptor's
(`construct`'s `place`).

**Basic** is placed as one composite. The broker holds the instance's
two credentials by position, and the value it hands the swap is the
Base64 of the first, a colon and the second. A second missing from
every store reads as empty, as the SDK reads an unset password (RFC
7617); a store that cannot answer still fails the request (§5.2).
A pair the SDK keeps in its own options (§3.6) it places itself, by
the same rule: every sdkgen generation sends the Base64 of the first
option of its `credential` list, a colon and the second, the second
empty where unset, and no header without a first. Where the first is
kept, the scrub holds that composite beside the kept values, its
second empty where the second is not kept, so a transport failure that
quotes the header reads clean in its error event (the `scrub` corpus
section).

**hmac is the SDK's.** A signature is computed from each attempt as
every feature has shaped it, by the SDK's own `hmac` feature, after
the transport wrap, so station has no value to swap in and nothing to
place. An hmac instance's rung is `none`: construction leaves its key
in the SDK's options once the instance is known, registration names
it `kept` with a warning that station does not hold an hmac key, and
the scrub holds its values.

**Injection placement:** below every recording feature and never into
mock transports (§3.3). In c/zig, where the app supplies the base
transport, the injected value necessarily crosses into that
app-supplied function — R1 there is conditional, and the tier table
(§2.2) says so.

SDKs whose model opted out of auth (`isAuthActive` false), and
clients whose options switch auth off, skip credential planning
entirely but get everything else. The model's reality (one scheme in
use at a time, at most two values, no OAuth flows, no rotation) keeps
v1 honest: at most two secret names per plugin, by position; the
`Binding` reserves a keyed name map for when the model grows
multi-scheme auth, where sekreto's `all(names)` fetches the set in one
call (§18). A client that picks a scheme other than the primary one
(sdkgen 5.0.0's `auth.scheme` option) is outside what station manages:
its credential is the caller's. Rotation,
when it comes, has a mechanism waiting too — `refreshSecrets()` drops
what the broker and sekreto cache, so the next resolve asks the
stores again, even for a lookup already under way (§5.3).


## 6. Observability and debugging

Station defines one normalized event stream and makes everything else
a producer into it or a consumer of it.

**`StationEvent` v1** (schema pinned by the `event` corpus section;
evolves additively — unknown fields are ignored):

```
{ t, session, plugin, api, corr,
  kind: construct | op | http | error | feature | station,
  op?:   { entity, op, outcome, durationMs },
  http?: { method, host, path, status, durationMs, bytes },
  err?:  { code, status, message },
  meta?: { … } }
```

`plugin` carries the **instance** name and `api` the slug, for grouping
([`station-declarative-config.md`](./station-declarative-config.md)
§7.3). `api` is additive under §8.6's wire rule, so a consumer that
only knows `plugin` keeps working — it simply sees instance-grained
events, which is what it wants at 20 SDKs anyway; the per-plugin views
below are per-instance, with `api` available for grouping siblings.

`http.path` is the request URL's path exactly as sent, as the
canonical port's `URL.pathname` reads an SDK-built URL: every
percent-escape is kept and nothing is decoded, so `/vault/a%2Fb` (one
file) and `/vault/a/b` (a file in a folder) stay distinct. An empty
path reads `/`, and a relative reference is reported whole as the path,
with an empty `host`. The rule covers what a working transport sends:
an `http` or `https` URL with a host, built from the block's base and
the SDK's percent-encoded parameters. For such a URL, `http.host` is
its host as `URL.host` reads it: no userinfo, an IPv6 address in
brackets, an ASCII host in lower case, and a port only when it is not
the scheme's default, 80 for `http` and 443 for `https`. The port is
read as a number, so `0443` is the default and `08443` reads `8443`,
and an empty port is dropped. Other forms are outside it, and the ports
may read them differently:
- a hostless absolute URL;
- a scheme with no authority;
- a dot segment, which WHATWG normalizes and other HTTP stacks send as
  written;
- a long-form IPv6 address, which `URL.host` compresses
  (`[0:0:0:0:0:0:0:1]` reads `[::1]`) and the ports without an address
  parser report as sent (D-2026-11-11-2).
None of these comes from an SDK given an `http` or `https` base with a
host; a base that is not one fails every request anyway. A dot segment
in a parameter is the SDK's to encode. The corpus's `event` section
(§13) holds every port to the rule.

`http.durationMs` runs to the response's headers. `http.bytes` is the
response body's `Content-Length`, and a body that declares none is
counted as the SDK reads it, in bytes: its event waits for the body's
end, for the operation's next request or end, or for `close()`, and
counts what was read by then. A call outside an operation, as
`direct()` and `graphql()` make, waits for its body's end or for
`close()`: two such calls can run at once, so the next one ends
nothing.

Producers: the transport middleware (`http` events — wire truth,
including `direct()`/`graphql()`, one event per attempt); the hook
bridge (`op` events, correlated via `corr`); and the existing features
when active — `debug.onEntry`, `telemetry.exporter`, the `metrics`
counters, the `log` feature's injectable logger, `audit` entries
(bridged as `feature`-kind events; audit is the compliance-flavored
stream, so consolidation matters most there), and `clienttrack`'s
correlation ids (folded into `corr`). Projects already using those
features get consolidation for free; station requires none of them.

**Delivery semantics** are per execution model, stated because
"fire-and-forget" assumes concurrency some targets lack: threaded and
async runtimes flush batches in the background; synchronous
single-threaded libraries (c, lua, perl) flush inline at operation
boundaries under an explicit time/size budget that §14's latency
budget includes; process-per-request runtimes use the §3.4 rejoin
path or stay solo. In every model: events never fail an operation,
and never delay one beyond the stated budget — zero for threaded
and async runtimes, the explicit inline budget for the synchronous
single-threaded targets, which is *bounded blocking* and is named
as such rather than promised away as non-blocking (§14 line-items
it); buffers are bounded, overflow drops oldest, and drop counts
are visible in `status`.

Consumers: **solo** — a bounded ring buffer (`station.events()`), a
live subscription (`station.tap(fn)`, callbacks serialized), nothing
else. **attached** — NDJSON batches to the proxy, which holds the
cross-process capture store and exports **OTLP** from one place.

Capture depth is policy, not code: `capture: meta | headers | full`
(default `meta`; `headers`/`full` apply redaction, §15).

Debugging is a loop on top of the capture store:

- `voxgig-station tap [plugin]` — live redacted traffic across every
  attached process, any language (CLI-only surface; the MCP
  equivalent is cursor-based `station_traffic`).
- `voxgig-station traffic --plugin solardemo --since 5m --grep 404`.
- `voxgig-station replay <capture-id> [--set query.id=42]` — re-issue
  a captured request through the same policy/injection path.
  **Replay semantics per header class** (these two decisions collide
  otherwise): redacted auth headers are re-injected through the
  credential path; one-time headers (`idempotency-key` and
  project-configured equivalents) are stripped and freshly minted,
  with the response annotated that dedup identity changed; replaying
  a *mutating* capture refuses by default and requires an explicit
  flag — and, from the agent surface, the `agent.write` gate (§16).
  `--set` mutations are bound to query/params/body — never method,
  host, or path root.
- `voxgig-station mock --record` / `--replay` — record real traffic,
  serve it back; the complement of `netsim` (netsim fabricates
  conditions; mock replays reality).

The CLI and MCP tools are two skins over one proxy API. Parity is
enumerated, not aspirational: every query/replay/secrets/policy/call
verb exists on both; `tap` live-follow and `mock` control are
documented CLI-only surfaces in v1.


## 7. The agent surface (MCP)

The proxy is an MCP server (`voxgig-station mcp`, stdio for `claude
mcp add`; streamable HTTP on the daemon for shared use — the two
transports go-mcp already established, same official Go SDK).

**Design choice: few generic tools driven by descriptors, not tool
explosion.** go-mcp's precedent (generic tools with an `entity`
argument) scales to N plugins as station-prefixed tools; per-entity
registration would blow MCP hosts' tool budgets by the second SDK.

| tool | does |
|---|---|
| `station_status` | is station itself healthy: proxy version, per-plugin mode + isolation rung + secret resolution state, drop counters |
| `station_integrations` | list plugins with a compact entity/op summary — one call answers "what can I call" |
| `station_describe {plugin, entity?}` | drill into a descriptor: entities, ops, params, field types and requiredness |
| `station_call {plugin, entity, op, query?, data?}` | execute an operation (canonical point, §4); the result's `credential` says whether one was sent, and if not, why (R1, or not yet approved) |
| `station_traffic {plugin?, since?, grep?, before?, cursor?}` | query recent redacted captures, newest first, paging back with `before`; `cursor` reads forward instead, to follow new traffic (the MCP skin of tap) |
| `station_replay {id, mutate?, set?}` | replay a capture, under §6's per-class semantics and §16's gates; `set` changes the query, a path parameter or the JSON body, and the replay is a new capture |
| `station_secrets {plugin?}` | resolution *status* per plugin — which store answered, never values, straight from sekreto's `sources()`/`stores()`/`has` (`describe()` returns `env:<prefix>`, `dotenv:<file>`, `hashicorp`, … — safe by construction) — plus secret-free remediation for anything unresolved ("set env var `VOXGIG_SOLARDEMO_APIKEY`"; "`hashicorp` is in the chain but returned a miss") |
| `station_policy {plugin?}` | effective policy view |

Agent-facing affordances are specified, not hoped for: entity/op
matching is case-insensitive with the canonical form echoed back;
unknown plugin/entity/op errors list the valid candidates in the
error payload; every error carries a §14 catalog code.

`station_call` is the significant one: the proxy synthesizes the HTTP
request directly from the descriptor and sends it through the same
policy, injection, and capture path as library traffic. It places the
credential where the descriptor's `auth` says (§4), and the capture
holds the placeholder in that place. **The agent
surface therefore has no dependency on any language runtime** — a
Python app's integrations are callable by an agent whether or not
Python is installed where the proxy runs. This is what the canonical
descriptor (§4) buys.

Safety defaults, because agents are a first-class *threat* as well as
a first-class user: `station_call` allows `load`/`list` by default;
mutating ops require the plugin's policy to opt in (`agent.write:
true`), and `station_replay` of a mutating capture sits behind the
same gate. An `agent.read` knob exists too — default true on a local
proxy, default false on a remote one (§8.4). Tool *output* is
untrusted content: `station_traffic` and `station_call` feed
upstream-controlled response bodies into the agent's context, and the
threat model (§15) names prompt injection through that channel
explicitly — the MCP server labels tool results as external data and
never embeds instructions in them.

Secrets are structurally invisible on this surface — with one caveat
handled rather than hand-waved: no tool *emits* a value by design,
but an upstream can echo an injected credential back (a 401
diagnostic, a token exchange), and `station_call`'s live result is
not the capture store, so capture-time redaction alone would not
cover it. Tool responses therefore pass the same credential-aware
scrub as captures before entering the agent's context: redact-list
headers, plus sekreto's own `redact(text)`, which replaces every
value *that* sekreto instance resolved — and without sekreto's
four-character readability floor, which is right for logs and wrong
here. On this boundary and in capture redaction, station scrubs
every resolved credential exactly, whatever its length, because the
promise is absolute. An echo may stand inside JSON, whose writer can
escape any character of it (`/` as `\/` in PHP, `+` as `\u002B` in
.NET), so a value is found with a JSON string's escapes too, as it is
or percent-encoded. With that in place, an agent given full
station access can
operate every integration without being *able* to read a credential
— the §5 caveats about in-process code do not apply on the MCP side
of the proxy.


## 8. The wire protocol and the proxy

What each library decides within this section, from timeouts to error
mapping, is in [`station-attach.md`](./station-attach.md).

**Protocol v1: HTTP/1.1 + JSON**, versioned in the path (`/v1/…`) and
a `Station-Protocol: 1` header; NDJSON for event batches. Tier A
languages implement it with their platform stack; tier B with one
declared dependency; tier C not at all in v1 (§2.2).

### 8.1 Discovery and local auth

1. explicit `proxy: <url>` in config;
2. `VOXGIG_STATION_URL`;
3. `auto` probe: the unix socket `~/.voxgig/station/station.sock`
   first **where the library's HTTP stack supports it** (an optional
   per-library optimization — several stacks can't speak HTTP over
   UDS), else loopback TCP (default `127.0.0.1:8299`, configurable
   via `--listen`/`VOXGIG_STATION_URL`).

The daemon listens on both: the socket beside its token file, 0600 in
that file's 0700 directory, and loopback TCP. Its own CLI tries the
socket first.

Local auth is a token file (`~/.voxgig/station/token`, 0600, in a
0700 directory, created by the proxy on first run). But a fixed
loopback port is not the Docker-socket model — any local user can
bind it first — so the client **authenticates the proxy before
sending anything sensitive**: on TCP, a challenge-response
proof-of-token precedes the bearer token, envelopes, and events —
and it has a wire home rather than an out-of-band hand-wave: the
client sends its nonce on the already-exempt health endpoint
(`GET /v1/health?nonce=…`) and the proxy's response carries a
`Station-Proof: HMAC(token, nonce)` header (both sides hold the
token file), so the unauthenticated surface stays exactly one
endpoint long. Probe failures — including
auth/proof failures against an imposter — degrade exactly like
absence, with the cause named in the warning event. Every request on
every transport requires the bearer token (only `/v1/health` is
exempt, and it returns nothing sensitive); the daemon validates
`Host` against expected local values and rejects unexpected `Origin`s
(the MCP endpoint per the MCP spec) — a loopback JSON daemon is the
classic DNS-rebinding target and is hardened as such.

### 8.2 Control and data planes

Control:

- `POST /v1/register` — descriptor + process identity `{ pid, lang,
  app }` + reserved `identity: { org?, app?, principal? }` (ignored
  by a local proxy, load-bearing on a remote one — reserved *now* so
  remote does not force a wire v2) → `{ session, binding }`
- `POST /v1/events` — NDJSON batch; carries session liveness
- `DELETE /v1/session` — clean shutdown (§3.4)
- `DELETE /v1/grants/{plugin}` — revocation
- `GET /v1/policy/{plugin}` — long-poll for policy updates
- `GET /v1/health`

Data:

- `POST /v1/forward` — an explicit request **envelope**: `{ url,
  method, headers, body }` plus `Station-Session` /
  `Station-Plugin` / `Station-Corr` headers, and `Station-Redact`
  naming which envelope headers carry credentials the library itself
  resolved, so the proxy can scrub them from its own capture of the
  exchange without ever storing them (§15). The body is a JSON
  string, or `{ "base64": … }` for bytes that are not UTF-8. A
  credential the library resolved for the URL query rides in
  `Station-Credential`, percent-encoded as a query value is, while
  the envelope's URL keeps the placeholder: the proxy places the
  value as it sends, so the URL it captures never held it. Both are
  additive within protocol 1, and the registration's binding says
  whether the proxy takes them (`carries`), so a library never sends
  either to a proxy that would not understand it. The proxy applies
  policy, injects credentials (R2, in headers and in the URL query),
  sends upstream, and captures.
  The response is deliberately *not* a JSON wrapper — a JSON `body`
  field can neither stream nor carry binary without escaping — so
  the upstream status and headers ride back as response metadata —
  `Station-Status` for the status; the upstream headers themselves
  individually, each prefixed `Station-Up-`, repeats preserved. (One
  aggregated base64-JSON header was rejected: a third of encoding
  overhead, and a large-but-valid set — several sizable `Set-Cookie`
  values, say — would blow a single-header limit in some attached
  language's HTTP stack even though the original response was fine.)
  The raw upstream body is the response body itself, passed through
  chunked and binary-safe. A body the proxy fails to read, one that
  ends before its declared length or does not decode, ends the
  response cut short, as its status has gone, so the library's read
  fails as a direct read would. The proxy's upstream client **never
  follows redirects**: a 3xx rides back like any other response, so
  a `Location` pointing off the `policy.hosts` allowlist cannot pull
  an automatic follow-up request — injected credentials attached —
  to a host no policy decision ever approved. A caller that chooses
  to follow issues a new envelope, policed, credentialed, and
  captured like any other. Request bodies are buffered in v1 with a
  size limit (below); streaming uploads are an open question (§18).

A transparent HTTP forward proxy (the existing `proxy` feature's
`fetchdef.proxy` seam) was considered and **rejected** for the data
plane: HTTPS through a forward proxy means `CONNECT`, and a `CONNECT`
tunnel is opaque — no injection, no capture — unless the proxy
terminates TLS with an installed MITM CA, which is a developer-trust
and operational disaster. The envelope keeps the proxy a first-party
recipient, not an interceptor. (The `proxy` feature remains what it
is — egress routing through corporate proxies — and composes: the
station proxy's own upstream calls honor `HTTPS_PROXY`.)

### 8.3 Proxy-side policy authority

The review's most important finding: **everything a client registers
is untrusted input.** The descriptor is built client-side; the secret
name comes from client-side profile loading; process identity is
self-reported. If the proxy derived the egress allowlist and the
plugin→secret binding from registration, a compromised (or merely
local, token-holding) process could register `slug: solardemo, base:
https://evil.example, secret: voxgig_solardemo.apikey` and have the
proxy resolve that name through its Vault-backed chain and inject the
real credential into a request to the attacker's host. Note what is
*not* the flaw: sekreto resolved exactly the name it was asked for,
correctly. Choosing the name and the destination is station's half,
and station must not take either from the client.

So, as policy: under `resolve: proxy`, the plugin→secret-name mapping,
the provider chain, and the `hosts` egress allowlist all come from
**proxy-side configuration** — the proxy loads `station.json` profiles
itself and builds its own sekreto instance from them. Where no
proxy-side profile covers a plugin, there is no first-seen shortcut
(trusting the first registration would just move the race to whoever
registers the slug first): the plugin parks in a **pending** state —
registered, visible in `status`, capture and library-resolved traffic
working — but proxy-side resolution and its hosts default stay
unusable until `voxgig-station approve <plugin>` explicitly blesses
the base/hosts/name triple, and any later change to that triple
re-enters pending. The triple's base has no `user:password@`: that is a
credential, which the proxy neither stores nor shows, and an agent's
call takes it from the profile, or from the live registration of that
same base. A registered descriptor can only *narrow* what
approved proxy-side policy allows, never widen it, and never selects
which secret is resolved. Plugins resolving in-process (R1) don't
route secrets through the proxy, so registration for them is
lower-stakes — capture and policy still apply.

### 8.4 Remote mode

Remote is the same binary behind TLS with per-app bearer tokens, and
in v1 it is **explicitly single-team and fully mutually trusting**:
every attached app can see every capture, and `agent.read` defaults
off (§7). Grants bind to the authenticated app identity, which is
where plugin-scoping becomes a real boundary (§5.3). Visibility
partitioning, per-principal authz on call/replay/secrets, and tenant
isolation are the open question that gates any shared deployment
(§18) — the `identity` field in `/v1/register` and per-app tokens are
reserved now precisely so answering it doesn't break wire v1.

### 8.5 Bounds and storage

Named defaults, all configurable, all visible in `status`: library
ring 1k events; proxy capture store 10k entries / 256 MB LRU;
`capture: full` bodies truncated at 64 KB with a `truncated` marker;
`/v1/forward` request-body limit 32 MB with a structured error (the
limit is the envelope's, so a body carried as base64 holds about
24 MB).
Truncation and redaction make some captures lossy, and a lossy
capture is not a replayable one: each capture records `replayable`,
false when the request body was truncated, was bytes, which a capture
records by size alone, or redaction replaced part of the URL, of the
body or of a header (one redacted for its name is the exception —
replay restores the credential's own through the credential path, §6,
mints an `Idempotency-Key` afresh, and refuses a capture with another),
and `replay` refuses a `replayable: false` capture with
`station_replay_lossy` rather than silently re-issuing a corrupt
request.
In-memory by default; the optional SQLite capture store (for
replay/record across restarts) carries age/size retention config;
secret values live in memory only — every sekreto provider is a
*reader*, and station adds no store of its own, so there is no
station-written copy of a credential anywhere on disk. The broker's
cache, and sekreto's where a broker keeps it (§5.3), are in memory
only, and `refreshSecrets()` drops both.
Encryption at rest for the SQLite store: §18.

### 8.6 Compatibility

Four artifacts version independently — wire protocol, descriptor
schema, StationEvent schema, and the generated adapter frozen into
consumer repos at add time. The libraries do not: every port shares
one semver, the one in the repository's `VERSION` file, and a release
ships every port that has a release route at it. The policy: the proxy
accepts wire and descriptor versions N and N−1 and rejects unknown
versions with a structured error (`station_protocol`) the library
surfaces; descriptor and event schemas evolve additively within a
major (unknown fields ignored); an adapter names its library through
the feature model's `deps.<lang>` entry, which carries the shared
version and moves with the ports (`make version-set` rewrites it with
them), and keeping it there is the station repo's job (it owns the
sdkgen-station package). Skew is the steady state — `add` is
overwrite and adapters live for years in consumer diffs — so
compatibility is designed, not hoped.


## 9. The sdkgen integration

What lands in sdkgen or the sdkgen-station package — the
generator-side half. Each item says what station needs. Where each
stands is in the register: [`upstream.md`](../plan/upstream.md)'s
`sdkgen-*` rows for sdkgen, and W3 and W7 of
[`progress.md`](../plan/progress.md) for sdkgen-station.

1. **The `station` feature.** A feature model
   (`model/feature/station.aontu`) declaring top-level `active: true`
   like every shipped feature (model-level `active: false` would
   exclude it from the embedded config and strip its source at
   generation — the off-by-default convention lives at
   `config.options.active: false`, which station follows), hooks
   `PostConstruct`, `PrePoint`, `PreDone`, `PreUnexpected` active,
   `transport: 'wrap'`, and `config.options`: `{ active: false,
   url: '', fromEnv: true, profile: '', secret: '', instance: '',
   register: true, capture: 'meta' }`. A generated SDK refuses an
   option its feature does not declare, so `config.optspec` also
   types the three keys a Station's connect puts beside those:
   `station`, `calleropts` and `as`. It types `secret` as
   `` `$ANY` `` too, the form it gives `station`, which the three
   generations the fixtures cover read, so a name or a list of names
   passes through the SDK and station checks it (§5.1).
   Per-target adapter source lives in each target's feature container,
   wherever the discovery walk (`ts/src/helpers/featureSource.ts`)
   finds it — `src/feature/station/` for ts/js, `feature/
   station_feature.go` for go, `pkg/feature/` for py, `lib/feature/
   station/` for dart, and so on; the walk exists precisely because
   the container path differs per target. Five targets declare
   `feature.trim: false`, in two distinct shapes: **zig and scala**
   keep per-feature files but statically reference every feature
   (root.zig/build.zig; SdkTestMain.scala) — a station adapter there
   is a new file plus edits to those reference points; **clojure,
   haskell and lean** hold all feature code in one monolithic
   module an external package cannot safely overlay (a whole-file
   overlay would fork the base scaffold's copy and resync-clobber —
   the exact defect class CLAUDE.md warns about). haskell and lean
   now ship in sdkgen's language pack, and ocaml, which held its
   features the same way, trims now. None of those five, nor ocaml,
   has an adapter: each waits until its module becomes
   model-driven, its target can say which features it takes, or
   station graduates into the bundled scaffold where the module has
   one owner — consistent with their tier-B/C placement and Phase 3
   (§17). W7.3 holds them.
2. **A per-language dependency on the station library.** The
   generated SDK depends on the station library only; sekreto is the
   station library's own dependency, declared there
   (`@voxgig/sekreto`, `@voxgig/sekreto-js`, `voxgig-sekreto`,
   `github.com/voxgig/sekreto/go`, `voxgig_sekreto`, …) and never
   named in a generated manifest — one edge per language, not two,
   and sdkgen learns nothing about secret stores. The feature model's
   `deps.<lang>` blocks flow the dependency into generated manifests:
   twelve targets' `Package_<lang>` components read them through
   `collectDeps`, and ts and js read them inline. Where the SDK
   compiles without station, the application installs it, so the ts,
   js, py, rb, php and elixir entries say `optional: true`: ts and js
   write an optional peer (the `log` feature's pino precedent), php a
   `suggest` entry, and py, rb and elixir nothing. go, java, kotlin,
   csharp, dart, rust and swift import station when the SDK compiles,
   so theirs stay required ([`station-dependencies.md`](station-dependencies.md)
   §6). An sdkgen that does not read the mark writes each entry as it
   did before: a peer for ts and js, a requirement elsewhere. Targets
   whose manifests still ignore them (clojure, ocaml and scala, and
   haskell and lean in the language pack; `sdkgen-10`) need their
   Package components taught first — a listed prerequisite, not a
   footnote. Targets the station library reaches through no registry
   — c and cpp, which have none, and lua and perl, whose registries
   station does not publish to — get the library **vendored**
   through the sdkgen-station `tm` overlay, accepting the
   consequences: the vendored source falls under add-overwrite/doctor
   semantics and its release cadence couples to `package add`.
   `make vendor-check` holds each payload to its canonical port, and
   zig joins them when it has an adapter.
3. **What the generated base code does for station.** Each is in
   sdkgen's tree:
   - `configDefinition()` carries three additive fields (§4:
     `main.version`, `main.target`, `main.slug`). They are gated on a
     target passing its own name, which every `Config_*` component
     does (`sdkgen-4`).
   - The generated `makeOptions` inserts station after test in the
     *merged* featureorder, mirroring test's special case, so
     map-form activation gets the §3.3 placement without the
     ordered-array form.
   - The constructor gives an `extend`-supplied instance the slot the
     featureorder gives its name, so an active name with no generated
     class is legal — the `adopt()` prerequisite (§3.1). Fifteen
     targets do (`sdkgen-6`). clojure appends its `extend` features
     after the ordered ones, and c, cpp, ocaml and rust have no
     `extend` seam.
   - Every feature model declares its `transport` role
     (`'base' | 'wrap' | 'none'`; `test` is the only base) and
     `configDefinition` carries it beside each feature's `config`
     (`sdkgen-1`), the tranche from
     [`station-declarative-config.md`](./station-declarative-config.md)
     §11 items 6–7. The role is **retained for the native phase and
     removed once features are bindings** and position carries it
     ([`station-and-plugin.md`](./station-and-plugin.md) §2.10);
     station's own feature model declares `transport: 'wrap'`.
   - A feature's options are typed by its option spec, `optspec`,
     which is closed unless the model says `strict: false`, so a
     misspelled option is refused (`sdkgen-2`, `sdkgen-5`).

   - Every SDK the feature's range admits (`>=3.6 <6`, `sdkgen-station`'s
     peer and engines entries) takes station's changes at construction
     and in its transport alone (§3.6), so one adapter serves sdkgen
     before the option table, after it, and 5.0.0, whose credential
     options and scheme kinds the descriptor reads (§4). The fixtures
     generate each of the three generations (W11.7).

   What station still needs here is a generated SDK that registers
   itself with station at module load, in every target that can
   express it ([`station-declarative-config.md`](./station-declarative-config.md)
   §6.2). sdkgen generates that for ts and js only (`sdkgen-7`,
   W3.10).
4. **README, agent-guide, and repo docs.** A `ReadmeStation` section
   (composed by `Readme.ts`, gated on the feature) documenting the
   binding forms, secret names, and the proxy quickstart (pointing at
   sekreto's own docs for stores rather than restating them); a
   station paragraph
   in generated `AGENTS.md` via `AgentGuideTop`; and
   in sdkgen's own docs map: `docs/how-to/use-station.md` (the
   §11 install flow is a textbook how-to), the station feature's
   options in the model reference, and an error-code catalog page
   under `docs/reference/` that ReadmeStation links — one canonical
   catalog, seeded with the existing SDK codes. All of it is in
   sdkgen (`sdkgen-3`), and the how-to leads with the declarative
   form.
5. **Distribution: external package first.** The feature ships as
   `@voxgig/sdkgen-station` — an sdkgen package (manifest +
   `.sdk/model/feature/station.aontu` + per-target `tm/` overlays),
   installed with `voxgig-sdkgen package add @voxgig/sdkgen-station`.
   This exercises the package system's feature-overlay path with a
   real external package, as sdkgen's language and infrastructure
   packs now exercise its target path, and keeps station's release
   cadence off sdkgen's. The package is not on npm yet: its release
   route waits on a maintainer (W3.11), so the how-to's first step,
   an `npm install`, fails until it is published. Because the bundled
   test suites cannot exercise a feature that isn't installed,
   **pre-graduation generator-side testing runs from the package
   side**. `make fixtures` generates SDKs with the feature from this
   checkout's sdkgen-station, and `make fixtures-test` runs the
   ports' integration suites against them (W4.3); their CI lane is a
   patch for the maintainer to apply.
   `typescript/test/feature-model.test.ts` holds the model to the
   keys a Station's connect hands the feature, and
   `voxgig-sdkgen package check` runs by hand. The bundled suites
   take over at graduation.
6. **A sequencing rule, stated once:** *an adapter never ships for a
   target before that target's station library exists* — otherwise
   the generated manifest depends on a package that doesn't resolve
   and the consumer's first five minutes is a broken build. §17's
   phases obey it.

Existing targets are repositioned, not changed: **go-mcp** stays the
right answer for "one SDK, standalone MCP server, no other moving
parts"; the station proxy is the answer for "all my integrations, one
agent surface". go-cli similarly. Neither grows a station dependency
in v1.

Constraints inherited from the feature system, stated so nobody
relearns them: feature names cannot be aliased (`station` is the
name, everywhere); `add` is overwrite, so adapter source must stay
doctor-comparable (project customization goes through options, never
edits); feature source reaches only targets present at add time, and
`package add` orders targets-then-features correctly. A possible
future sdkgen change — a public `client.extend(feature)` late-attach
seam — would upgrade `adopt()` beyond construction-time sugar; it is
deliberately not required for v1.


## 10. The libraries: the modem principle

D5 says hand-written. Twenty-odd hand-written libraries stay
sustainable only if they are small, and they stay small only if the
design *forbids* them from growing. The rule:

> **The library is a modem, the proxy is the machine.** A station
> library implements exactly: config/profile loading, the credential
> placeholder + copy-on-inject middleware, the event buffer/batcher,
> the descriptor normalizer + canonical serializer, the wire-protocol
> client (tier A/B only), the ambient instance, and, since
> D-2026-11-14-1, a host for the extensions a caller hands it, which is
> voxgig/plugin's host and not station's own code. Nothing else — no
> OTel, no storage, no TLS configuration beyond the platform default,
> and **no secret store clients**, because that is sekreto's job.

sekreto is one of exactly two dependencies a station library takes —
the other is [voxgig/struct](https://github.com/voxgig/struct), which
validates `station.json`
([`station-declarative-config.md`](./station-declarative-config.md)
§4, §9) — and both are taken rather than reimplemented for the same
reason this rule exists. (A third was accepted on 2026-11-11:
voxgig/plugin, [`decisions.md`](./decisions.md) D-2026-11-11-4.
typescript takes it to host extensions,
[`station-extensions.md`](./station-extensions.md); no other port takes
it yet.) In nine of the ten sekreto ports it costs
nothing against the budget: sekreto carries zero third-party
dependencies of its own, so `station → sekreto` adds one well-tested
library and no transitive tree at all, and struct is the same kind of
addition — a voxgig sibling with a shared corpus and no transitive
tree.
Rust is the stated exception — sekreto there takes `rustls` (plus
`webpki-roots` for trust anchors) for TLS, which brings its own crate
graph, and hand-rolling TLS in a secrets library would be far worse
than depending on an audited one. So the Rust station library, alone,
inherits a real dependency tree, and its generated `Cargo.toml` and
tier budget must account for it rather than treat sekreto as free.
Where sekreto has no port, the library falls back to reading the
environment and says so (§2.2); it does not grow a second provider.

### 10.1 Budgets, honestly

Roughly 1–2k lines for GC'd languages with a platform HTTP stack (tier
A) — the ballpark of a larger existing feature implementation. That
number does **not** hold for c/cpp/zig, where there is no substrate to
lean on (the C SDK's value/JSON machinery ships inside each generated
SDK, not as a reusable library) — which is one more reason those
targets are tier C: a solo-only station with no wire client, no
canonical serializer duty beyond the descriptor it hands the app, and
a shared vendored C core for c/cpp (the voxgig-struct precedent) if
demand pulls them further. Budgets are per tier, in the tier table's
repo home, and a library that busts its budget is redesigned, not
merged.

### 10.2 Shared contracts

- **Ambient instance:** `Station.open()` returns the process-ambient
  singleton; it is idempotent, and a second `open()` with conflicting
  options is an error (`station_open_conflict`). `new Station(opts)`
  (or the idiomatic equivalent) creates an isolated instance for tests
  and multi-tenant hosts. `adopt` and feature-driven binding target the
  ambient instance; binding one instance twice is an error
  (`station_bound_twice`, keyed by instance name — §3.2).
- **Concurrency:** all public station operations are safe to call
  from any thread; registry and buffers are internally synchronized;
  `tap` callbacks are serialized. Each library uses its idiom; the
  observable contract is fixed. The JSON corpus cannot express this,
  so per-language stress tests against the testkit proxy cover it
  (§13).
- **Layout:** the `voxgig/station` repo mirrors its sibling
  multi-port libraries, sekreto and omni — per-language directories
  by full name (`typescript/`, `go/`, `python/`, …), the proxy under
  `proxy/`, the conformance corpus under `spec/`, and
  `sdkgen-station/` holding the sdkgen package. Station is a port
  library like they are, and every voxgig engineer and agent already
  navigates that shape in both.

Rollout follows the tier table and the parity-tier spirit (§17):
reference implementation is `ts`, as it is for the SDK targets.


## 11. Developer experience

The walkthroughs the design is accountable to:

**Zero to station, declaratively (the leading form —
[`station-declarative-config.md`](./station-declarative-config.md)):**

```json
{ "station": 1,
  "profiles": { "default": {
    "sdk": { "voxgig-solardemo": {} } } } }
```
```ts
import { Station } from '@voxgig/station'

const station = Station.open()                 // reads + validates station.json
const solar = station.sdk('voxgig-solardemo')  // built on first ask, cached

const planets = await solar.Planet().list()
```

`open()` normalizes the config and validates it with voxgig/struct —
a typo'd key fails there, with every error in the file reported at
once — and constructs nothing: the instance is built lazily on the
first `sdk()` call, through the factory table a generated package
fills by self-registration, `Station.provide()`, or the loader. The
secret story is identical to the imperative form below, and features
are configured here too — fleet-wide, per api, or per instance —
rather than per call site
([`station-declarative-config.md`](./station-declarative-config.md)
§8).

**Zero to station, imperatively (existing app, two lines — the
retrofit path, and still fully supported):**

```ts
import { Station } from '@voxgig/station'
import { SolardemoSDK } from '@voxgig/solardemo-sdk'

const station = Station.open()               // profile/env/proxy all defaulted
const solar = station.connect(SolardemoSDK)  // was: new SolardemoSDK({ apikey: … })

const planets = await solar.Planet().list()
```

No proxy running, no config file: `open()` finds no `station.json`,
uses profile defaults, and asks sekreto's default one-provider chain
for `voxgig_solardemo.apikey` — which is `VOXGIG_SOLARDEMO_APIKEY`,
the env var this SDK's README already documents, unchanged. Runs solo.
Strictly better than before: the key is out of app code's way — no
longer in `options()`, `prepare()` output, captures, or logs (§5.3's
honest scope) — and `station.tap(console.log)` shows live traffic.
Point the `prod` profile at a vault later and this code does not
change, which is sekreto's whole thesis and now station's too.

**Quickstart parity** is part of the accountability, not a ts-only
demo. The same two lines in the first-wave languages:

```go
st := station.Open()                                  // go
solar := solardemo.NewSolardemoSDK(st.Options())
```
```py
station = Station.open()                              # py
solar = station.connect(SolardemoSDK)
```
```java
var st = Station.open();                              // java
var solar = new SolardemoSDK(st.options());
```

Inverted binding (§3.1) keeps these on the constructors the SDKs
already generate — no new SDK API is required for the quickstart —
and the isolation guarantees are identical in all forms.

**Add the proxy when you want eyes:**

```
$ voxgig-station run          # local daemon on 127.0.0.1:8299
$ voxgig-station tap          # live view: every SDK, every process, every language
```

Restart the app (auto-attach), and the same two lines now stream to
the consolidated surface. `voxgig-station status` shows plugins,
modes, isolation rungs, secret resolution status, drop counters. The
CLI also carries `call` and `describe` — the human skins of the §7
tools.

**Profiles (`station.json`, committable — names and stores, never
values):**

```json
{ "station": 1,
  "profiles": {
    "dev": {
      "secrets": { "providers": [ { "kind": "env" },
                                  { "kind": "dotenv", "file": ".env.local" } ] },
      "sdk": { "solardemo": { "base": "http://localhost:8000" } } },
    "prod": {
      "secrets": { "providers": [
        { "kind": "hashicorp", "addr": "https://vault.example.com",
          "auth": { "method": "kubernetes", "role": "solar" } } ] },
      "sdk": { "solardemo": {
        "secret": "voxgig_solardemo.apikey",
        "resolve": "proxy",
        "policy": { "hosts": ["api.solar.example.com"] } } } } } }
```

The `secrets.providers` array is sekreto's own declarative
`ProviderSpec` form, passed through untouched — station neither
extends nor validates it, so every provider sekreto gains is available
here the day it lands, and sekreto's documentation is the reference.
Omit the block entirely and the chain is `[{kind:'env'}]`, which is
today's behavior. An empty array is a chain with no store, so every
lookup is `station_secret_no_value` and the environment is not read, and
a profile that gives one replaces the base's chain with it.

**A profile's `secrets.providers` replaces the base array outright;
it never concatenates or merges by position** (§3.5). Chain order
decides which store wins, so a deep merge would be actively
dangerous: a `default` profile's `env` entry surviving in front of
`prod`'s Vault entry means a stale developer environment variable
quietly out-ranks the production secret, on some ports and not
others depending on how each merged. Replacement is the only rule
that reads the same in ten languages, and the `profile` corpus
section pins the resulting order. It is also why the `prod` examples
here and in §5.2 have no `env` entry at all: first-provider-wins
means an `env` entry in front of the vault would let a stale
variable on the host out-rank the production secret — the exact
failure this paragraph exists to prevent.

The `sdk` map is keyed by **ref** (`api$tag`; an untagged ref *is* the
descriptor slug, the model's hyphenated `name`), discoverable via
`station.instances()` / `station.plugins()` / `voxgig-station status`
/ `station_integrations`. A typo'd key silently configuring nothing is
the worst outcome for a secrets-and-policy file, and it is now caught
structurally rather than by a warning: the config is validated at
`open()`, so an unexpected key fails with `station_config_invalid`
naming its path, and `station.sdk()` of an undeclared ref is
`station_no_instance` listing what is declared. The residual
`close()`-time warning covers what validation cannot — a declared
instance nothing ever built, and (the remaining free-form-key typo
case, since api-block keys are unchecked slugs) an `api` block no
instance references
([`station-declarative-config.md`](./station-declarative-config.md)
§7.6). Lookup path, profile selection, and merge order are §3.5; the
JSON-Schema item this walkthrough once promised is satisfied by the
struct shape (`spec/config-shape.json`), enforced in-process at
`open()` in every port rather than shipped for editors to apply.
`VOXGIG_STATION_PROFILE=prod` or `Station.open({ profile: 'prod' })`
selects. This is where the ecosystem finally gets named environments
— the model has none, deliberately; environments are a deployment
concern and station is the deployment-facing component.

**New SDK project:** `npm install --save-dev @voxgig/sdkgen-station
&& voxgig-sdkgen package add @voxgig/sdkgen-station && npm run
generate` — the npm install comes first because `package add`
resolves from `.sdk/node_modules` and deliberately does not fetch
(only `package update` shells out to npm), and the add itself
installs the declared station feature, so no separate `add-feature`
step. The generated README now carries the "Use with Station"
section, and the generated `AGENTS.md` tells agents the station
story. The full recipe is `docs/how-to/use-station.md` (§9.4).

**Debug a failing integration:** `tap` → spot the 401 →
`voxgig-station traffic --plugin solardemo --grep 401` →
`station_secrets` shows the chain as sekreto reports it — `env` miss,
`hashicorp` miss — so the name resolved nowhere and the remediation
line names the env var and the vault path that *would* have answered
→ fix the profile → `replay` the captured request → green. No print
statements, no code changes, same loop in every language. The
distinction §5.2 preserves earns its keep here: "the vault said no"
and "the vault could not be reached" are different lines, and only the
first is a missing secret.

**CI:** `voxgig-station mock --record` against a live run once,
commit the transcript, `--replay` in CI — deterministic integration
tests that exercise the real SDK pipeline, complementing the
in-memory `test` feature and `netsim`.

## 12. Agent experience

Symmetric walkthroughs, because agents are users:

**Agent operating the app's integrations:** `claude mcp add station
-- voxgig-station mcp`. The agent calls `station_status` (is station
itself healthy), `station_integrations` (what exists, with a
per-plugin op summary — one call, not N), `station_call {plugin:
solardemo, entity: planet, op: list}` (reads allowed by default; a
wrong entity name gets the candidate list back in the error), and
`station_traffic` (what actually happened). It never connects to N
servers, never reads a credential, and cannot mutate — by call or by
replay — unless the policy says `agent.write: true`.

**Agent debugging the app:** `station_traffic {since}` and
`station_status` answer "what is this app doing over the network and
why is it failing" from *outside* the process, in any language, with
redaction guaranteed and error codes from one catalog (§14).

**Agent working on the app's code:** the generated `AGENTS.md` in
every SDK plus the station section (§9.4) tells it the seams;
`client.prepare()` output being placeholder-safe (§5) means an agent
can inspect request construction without a secret entering its
context window.

**Agent safety posture, stated plainly:** station's job is to make
the *capable* path the *safe* path — an agent with full station
access can list, describe, call, observe, and replay, but the design
gives it no operation whose output contains a secret value; writes
are a policy grant, not a default; and upstream response content
flowing through the tools is treated as untrusted input by the
server and should be by the agent's harness too (§7, §15).


## 13. Testing

The discipline that keeps N of anything honest is a shared corpus
with a zero-case guard — proven by the 22-section parity corpus and
`ts/test/parity.test.ts`. Station adopts it wholesale — and sekreto
independently arrived at the same answer (`spec/sekreto.json`, one
JSON file every port runs through voxgig/omni, with the byte-identical
error messages pinned), which is a good sign for both.

The boundary matters as much as the corpus: **station's spec does not
re-test secret resolution.** Name validity, `envkey`/`vaultref`/
`flatname`/`awsparam` mappings, `.env` parsing, chain order, miss vs
error, SigV4, redaction of resolved values — all of that is
sekreto's spec, already green in ten languages, and restating any of
it here would be the two-sources-of-truth defect sdkgen has spent
several fixes removing. Station's corpus tests only the station half:
that the right *name* was asked for, and that what came back was
placed correctly.

- **`spec/` conformance corpus** (JSON, language-neutral), sections:
  `secretname` (name → sekreto name, hyphens to underscores, the
  `envkey` round-trip that must equal sdkgen's `envName()` — the one
  place station's and sekreto's grammars meet — extended to
  instance-name derivation and the `station_secret_collision` cases),
  `placeholder` (keyed by **instance**, so two instances of one api
  are distinguishable at the injection seam), `config`
  (normalize-then-validate over the declarative grammar —
  [`station-declarative-config.md`](./station-declarative-config.md)
  §4.5 — the section that makes the grammar identical in every port),
  `instance` (the §3.5 four-source merge, defaults applied after the
  merge, and a name and an untagged ref being one key string told
  apart by their map), `instanceref` (`as`-is-a-tag resolution),
  `descriptor` (config-in → descriptor-out, including
  the legacy-config sentinel case, and the credential's `kind` and
  options from configs each sdkgen generation writes),
  `canonical-serialize`
  (adversarial: non-ASCII names, large ints), `construct` (§3.6:
  what a construction path hands the SDK, which credentials it takes
  out, hoists or drops, and where the placeholder goes), `fill`
  (§5.3's placement where the SDK placed nothing, by the proxy's
  rules), `allow` (§16's allowlist, as station enforces it), `inject`
  (§5.3 on one request: binding writes nothing into the SDK's options;
  the request is filled, then live at R1 the value goes in a copy of
  the headers and of the URLs' queries, Basic as one composite; the
  fetchdef the SDK holds keeps what the SDK put there; nothing is
  swapped in test mode, and nothing is placed at the rung `none`),
  `order` (station sees N retry attempts; cache hits produce no http
  event; `station_wrap_order` guard),
  `scrub` (the solo half of `redact`: the exact-value scrub of every
  form of every held value, no length floor, and a transport failure,
  in its error event and in the error the SDK gets back once a value
  was placed in a query; a Basic pair the SDK keeps is held as the
  composite it sends; a credential echoed in a response body reaches
  no event),
  `solo` (the solo half of `degrade`: what a station with no proxy
  refuses before a request goes out, and in which order — the
  allowlist's operation and method in any mode, then `proxy: require`
  in any mode, then, for a live request, a policy mode other than
  `live`, the hosts allowlist, and an instance that resolves its
  secret through the proxy; each refusal's error event carries the
  message of the error the SDK gets back),
  `redact` (the R1-attached `Station-Redact` case, where the
  redacting instance is not the resolving one — §15: where the
  library places the value, which headers it names, and when
  `Station-Credential` carries it),
  `envelope` (forward serialization, `Station-Redact` and
  `Station-Credential` included, a body of bytes as base64, and
  how the proxy's answer maps back),
  `event` (what one instance's traffic and operations emit, solo:
  §6's path and host rules, and one op event per operation),
  `errors` (the §14 catalog: exact
  code strings and trigger conditions),
  `degrade` (the attached transitions: discovery, the handshake,
  routing, what each of the proxy's answers leads to, reprobe and
  backoff). Its solo half, what a library that is not attached does,
  is `solo`, which every tier runs, as `scrub` is for `redact`.
  Non-blocking
  open takes a clock, so it stays in the integration suites.
  The `feature` section pins the pure half of
  `station-declarative-config.md` §8 — the three-level merge with its
  depth boundary and the §8.4 order resolution, constraints through
  the pinned station wrap — while feature *option* checking is
  descriptor-dependent and stays in the integration suites. The
  pre-rename `profile` section (the two-level `plugin`-keyed merge)
  survives for the ports that have not crossed the `sdk` grammar yet
  and is deleted when they do — `spec/README.md` carries the
  two-grammar table.
  Section applicability is **tier-scoped**: the wire's sections
  (`envelope`, `degrade` and `redact`, which hold the attached
  halves) apply to tiers A/B only. A library declares its tier; an *applicable* section that is
  empty or missing fails loudly, and out-of-tier sections sit in an
  explicit pinned pending list — the go corpus runner's
  `pendingSections` precedent, adopted so tier-C libraries neither
  fake a wire client nor run permanently red. (The zero-case guard,
  copied deliberately, declared-pending escape hatch included.)
  Concurrency is the one contract the JSON corpus cannot express —
  per-language stress tests against the testkit cover it (§10.2).
- **Proxy contract tests** in Go, plus `voxgig-station testkit` —
  the proxy binary in deterministic mode (fixed clock,
  transcript-driven upstreams) used by every library's CI to test
  attachment, forward, grants, and degradation without a real
  network. [`station-testkit.md`](./station-testkit.md) carries the
  transcript format, its matching rules and the control routes.
- **Generator-side:** pre-graduation, from the package side — the
  sdkgen-station CI fixture-consumer flow of §9.5, plus `package
  check`. Post-graduation the bundled suites add coverage but do
  **not** replace that flow: `generate.test.ts` renders components
  into memfs and asserts on generated *text* — it never invokes a
  target compiler — so the fixture-consumer lane that actually
  compiles the generated SDK + adapter per language stays in CI
  permanently; `feature.test.ts` exercises the ts template against
  the miniature pipeline.
- **End-to-end:** the solardemo validation flow (the repo's
  existing `validate-solardemo` loop) extended with station:
  generate with the feature, run apps in the shipped-library
  languages against a local testkit proxy, assert captures,
  injection, and `station_call` round-trips.

## 14. Failure modes and error codes

Specified, because "optional component" is only true if absence is
well-behaved:

- **Proxy absent at startup (`auto`)** → solo mode, one
  `station`-kind warning event naming the cause (not found, auth
  failed, proof-of-token failed — an imposter reads as absence).
  `require` → never solo, but the failure rides the operation path,
  not the constructor: `open()` stays non-blocking (§2.1), and every
  operation awaits attachment with the bounded timeout, then fails
  `station_no_proxy`.
- **Proxy dies mid-flight** → the next envelope fails; a plugin whose
  chain the library can run itself degrades to solo seamlessly (events
  buffer, capture gap noted); a `resolve: proxy` plugin fails closed
  with `station_no_proxy` — the process never held the secret and must
  not now go looking, and a silent fall back to an `env` provider
  would quietly downgrade the isolation the deployment chose.
  Reattachment is automatic with backoff and is always a full
  re-register (§3.4).
- **Events never fail an operation, and never delay one beyond
  §6's per-model budget** (zero, or the inline bounded-blocking
  budget on synchronous single-threaded targets). Fire-and-forget
  within each execution model's delivery semantics (§6), bounded
  buffers, drop-oldest,
  drop counts in `status`. An observability outage must not become
  an application outage.
- **Latency budget:** solo middleware overhead target < 0.1ms/op
  (including the synchronous-runtime inline flush amortized);
  attached envelope over loopback p50 < 1ms, p99 < 5ms —
  benchmarked in testkit CI, because a control surface that taxes
  the data path gets turned off.

**Error codes** follow the SDKs' house grammar
(`<subject>_<condition>`, absence as `no_<thing>`, gates as
`_allow` — the `point_op_allow` / `request_no_spec` /
`fetch_mode_block` family), surface through the SDK's own error path
(`err.code`), live in one catalog page (§9.4), and are pinned by the
`errors` corpus section. The v1 set:

| code | when |
|---|---|
| `station_no_proxy` | attachment `require`d but not achieved within an operation's bounded wait (§2.1), or proxy lost for a `resolve: proxy` plugin, or a policy mode only the proxy can serve (`record`, `replay`, `mock`) with none attached (§16) |
| `station_secret_no_value` | the chain ran and no store had the name (sekreto's `unknown secret`) |
| `station_secret_error` | a store could not answer — locked vault, refused login, unreachable host; carries sekreto's message verbatim and is never retried against a weaker store (§5.2) |
| `station_secret_name` | a configured secret name sekreto rejects as malformed, caught at profile load rather than first request |
| `station_host_allow` | egress denied by the hosts policy |
| `station_op_allow` | an operation the instance's `allow.op` policy does not admit, refused before its request, or any request of an SDK whose station feature names no operation to check (§16) |
| `station_method_allow` | a request whose method the instance's `allow.method` policy does not admit (§16) |
| `station_blocked` | egress refused because the instance's policy mode is `block`, the kill switch (§16). Its own code, so a caller can tell an operator's stop from a host off the list |
| `station_grant_expired` | grant TTL passed and re-registration failed *(reserved for the proxy)* |
| `station_wrap_order` | the §3.3 position guard tripped |
| `station_protocol` | wire/descriptor version rejected by the proxy *(reserved for the proxy)* |
| `station_no_plugin` / `station_no_entity` / `station_no_op` | unknown lookup in `station_call`/`station_describe`; the payload lists the valid candidates (§7) |
| `station_agent_allow` | `agent.write`/`agent.read` policy denial, on call or replay *(reserved for the proxy)* |
| `station_body_limit` | `/v1/forward` request body over the configured limit *(reserved for the proxy)* |
| `station_replay_lossy` | replay refused: the capture's request cannot be reconstructed byte-for-byte (truncated or redaction-damaged body, §8.5) *(reserved for the proxy)* |
| `station_open_conflict` | a second `Station.open()` with different options — the ambient instance is idempotent per §10.2, and a conflicting reopen must fail rather than silently answer with the first configuration |
| `station_bound_twice` | a second binding of one **instance** name (§3.2, §10.2). Keyed by instance, not by api: two clients of one api is the normal case, and this is never a cap on clients per instance — `create()` takes an auto-assigned tag precisely so it cannot trip it |

Five of these — `station_grant_expired`, `station_protocol`,
`station_body_limit`, `station_replay_lossy`, `station_agent_allow` —
are **reserved for the proxy**: defined and corpus-pinned now, so the
catalog is stable across ports, and raised by nothing until D2 ships.

The declarative front door adds thirteen more —
`station_config_invalid` through `station_feature_order` — catalogued
in [`station-declarative-config.md`](./station-declarative-config.md)
§6.4. Together the two tables are the complete catalog of 32 codes,
pinned exactly (known and unknown strings both) by the `errors` corpus
section.

## 15. Security posture

- **Redaction:** capture defaults to `meta`; `headers`/`full` apply
  the header redaction list seeded from the `debug` feature's, plus
  body-field redaction in the spirit of `clean.keys` — noting
  honestly that the `clean()` body-redaction in the reference SDK is
  currently disabled and must be revived and corpus-pinned before
  `capture: full` ships. Redaction is applied at capture time, never
  retroactively. Defense in depth comes from sekreto rather than a
  station reimplementation: `redact(text)` hides every value *that*
  sekreto instance resolved, wherever it appears in a body, with a
  four-character floor so short values do not shred the logs. Station
  runs it over `headers|full` captures and over live `station_call`
  results (§7).
- **The R1-attached capture, spelled out**, because a sekreto instance
  can only redact what *it* resolved and that leaves a real hole
  otherwise. Under R1 the **library** resolved the credential, so the
  **proxy's** sekreto has never seen it — yet the proxy is the one
  capturing the `/v1/forward` exchange, and an upstream that echoes
  the credential in a 401 body would land it, unredactable, in the
  capture store and in `station_traffic`. What closes it is that in
  this mode the credential is already crossing to the proxy by
  necessity: the library injected it into the envelope headers so the
  proxy can forward it upstream. So the envelope names its own
  secret-bearing headers in `Station-Redact`, and the proxy holds
  those values **transiently, for the duration of that one exchange**
  — redacting them from the captured request and response, then
  discarding them unwritten and unlogged. A credential bound for the
  URL query crosses the same way, in `Station-Credential`: the proxy
  places it as it sends, so the captured URL keeps the placeholder,
  and holds it transiently to scrub an echo. No new exposure (the proxy
  handled the value anyway), and no unredactable capture. No marker
  names a credential the SDK keeps in its own options (§3.6), nor one
  that an older library sends a newer proxy. The proxy looks for it
  instead: in the listed headers, where the descriptor's `auth` puts
  it, before the URL's host, and, past depth `meta`, in a body field with
  a credential's name. It takes what it finds out of its own place,
  scrubs from the rest of the capture what reads as a key rather than as
  words, and degrades that plugin's capture to `headers` rather than
  storing a body that may hold the credential in a form it cannot find,
  and says so in `status`. The
  `redact` corpus section carries the library's half of the case:
  which headers the credential went into, and so which names
  `Station-Redact` lists, and whether `Station-Credential` carries it. The proxy's half, that a credential echoed
  in the response body never reaches the capture, is pinned by the
  proxy's own contract tests, since the corpus runs libraries.
- **A credential the answer issues** is one that no part of the request
  holds: a login's token, a new API key. The proxy goes by its name, in
  the answer's headers, JSON fields and `name=value` parameters, and hides
  that value alone, since the rest of the answer is what a `full` capture
  is for. One under a name that is no credential's, in a URL that is
  percent-encoded in another, or in another form, such as XML, is kept.
- **"By construction", scoped truthfully:** §5's placement makes the
  *injected credential* absent from request headers in captures,
  events, `options()`, `prepare()`, MCP tools, and CLI output
  without scrubbing. Bodies are not covered by construction — apps
  put credentials in bodies (token exchanges, GraphQL mutations)
  and upstreams echo them in diagnostics — so body redaction remains
  load-bearing at `capture: headers|full`.
- **Local daemon:** loopback/unix-socket only by default;
  token-on-every-request; proxy authenticated by proof-of-token
  before anything sensitive is sent; `Host`/`Origin` validation
  against DNS rebinding; 0700 directory (§8.1).
- **No MITM, ever:** the envelope design (§8.2) exists so the proxy
  never needs a CA in anyone's trust store.
- **Untrusted registration:** every field of a client-registered
  descriptor is untrusted input; it may only narrow proxy-side
  policy and never selects which secret is injected (§8.3).
- **Threat model, abbreviated:** malicious/compromised agent on the
  MCP surface → no secret-bearing tool output + `agent.write`/
  `agent.read` gates + prompt injection via upstream response
  content named and mitigated (tool results labeled external, never
  instruction-bearing); hostile in-process code → *not* an R1 claim
  (§5.3); R2 bounds what a compromised process holds to a
  session-bound revocable grant, with the token file as the honest
  local boundary; imposter local proxy → proof-of-token before
  disclosure; DNS rebinding → Host/Origin checks; leaked capture
  store → redaction-at-capture; compromised proxy → it holds
  secrets, so it is the hardening focus: minimal dependencies,
  memory-only default, no execution of plugin-supplied code; supply
  chain → the sdkgen posture holds (adapter source lands in the
  consumer's diff at add time and executes only when the consumer
  builds).

## 16. Policy

Per-plugin, declared in profiles, enforced twice where possible (in
the library and again in the proxy — the proxy cannot be bypassed in
R2, the library catches early in solo). For proxy-held secrets the
authoritative copy is proxy-side (§8.3).

- `allow.op` / `allow.method` — the same vocabulary the SDKs already
  enforce (`options.allow`, and the raw-access gate every target
  implements), which station enforces itself (the `allow` corpus
  section). It once set the SDK's options from policy, which an SDK
  that reads its options once ignores (§3.6), and the options' form
  differs between sdkgen versions. An entity operation the policy does
  not admit is refused at `PrePoint`, before any request, with
  `station_op_allow`. Each request then meets the policy in the
  transport, in every mode, before `proxy: require` and every other
  check: the operation its context names (`direct` and `graphql`
  admitted only by their own names, as the SDK admits them, and the
  ts and js SDKs send `graphql()` as `direct`), then the method,
  `station_method_allow`. A go, java, kotlin or csharp SDK whose
  station feature was generated before 0.6.0 names no operation, so
  nothing can check `allow.op`: where the policy lists operations,
  every request it makes is refused with `station_op_allow`, and the
  message says to generate the SDK again. The proxy enforces the
  allowlist too, from its own profile and ahead of `block`, approved or
  not: `station_call` meets
  both lists, by the entity, the op and the canonical point's
  `$action`, and a forward or a replay meets `allow.method` alone,
  since neither the envelope nor a capture names the operation.
- `hosts:` egress allowlist — defaulted from the *proxy-side* view
  of the descriptor's base + server-variable expansion, per §8.3;
  anything else is a policy edit, not a surprise. An entry names a
  host as `URL.hostname` reads it, so an ASCII host is in lower case
  and an IPv6 host keeps its brackets (`[::1]`). Neither a port nor
  the userinfo is part of it, and the host is what follows the
  userinfo's last `@`, whatever a password holds. Every port's suite
  pins an allow and a deny for each.
- `budget:` rps/concurrency ceilings (the SDK `ratelimit` feature,
  configured by station, plus proxy-side enforcement in R2).
- `agent.write:` gates mutating `station_call` **and** replay of
  mutating captures (§6, §7); default false. `agent.read:` default
  true locally, false on remote proxies.
- `mode: live | record | replay | mock | block` — per plugin, per
  profile; `block` is the kill switch. Every port refuses a live request
  in mode `block` with `station_blocked`, before the hosts policy and
  before any credential is resolved, and the proxy does the same at its
  data plane. In solo mode `record`, `replay` and `mock` fail
  `station_no_proxy`, as `require` does (§2.1), since only the proxy can
  serve them. Solo mode reads the mode when the station is constructed,
  so flipping it takes a restart there; live policy change is attached
  mode's policy long-poll (§8.2).

## 17. Delivery phasing

Obeying §9.6's rule — an adapter never precedes its library. The solo
halves of the first two phases have landed ahead of the proxy —
sixteen library ports are written and all sixteen run the conformance
corpus in CI, and the declarative front door
([`station-declarative-config.md`](./station-declarative-config.md)
§12) is implemented in twelve of them — so the phases below carry their
state rather than pretending to be all future. That state was last
refreshed on 2026-12-10; the live per-item register is
[`docs/plan/`](../plan/README.md), which is the authority when the two
disagree:

- **Phase 1 — prove the loop (narrow and deep):** ts library over
  `@voxgig/sekreto` — **landed, solo mode**, and it now includes
  Stages 1–3b of the declarative plan: the grammar as data with struct
  validation at `open()`, instance identity (`name$tag` refs,
  instance-keyed registry, placeholder and events), the
  `sdk()`/`create()`/`instances()`/`check()`/`warm()` surface with the
  factory table and loader, and feature merge + constraint-and-band
  ordering + the descriptor-derived checker. Stage 4 is **partial**:
  the feature model declares `transport` and `instance`, and sdkgen
  generates adapter self-registration for ts, js, go, py, rb, php and
  perl, with ReadmeStation/AgentGuide copy that tells every other
  target what to call instead; `make fixtures-test` holds it for all
  seven, and no CI lane runs that until `fixtures-ci-lane.patch` is
  applied. The proxy core (register with proof-of-token, envelope
  forward, R2 with the Go sekreto proxy-side, proxy-side policy
  authority, capture, tap, status) and MCP
  (`station_status`/`integrations`/`describe`/`call`/`traffic`) are
  **written, in `proxy/`, and attached to**: the library half of §8 is
  in typescript (W5.5), javascript (W5.6), and go, python, ruby, java,
  perl, swift, dart, csharp, elixir and rust (W5.8). The daemon is outside CI until
  `proxy-ci-lane.patch` is applied. Phase 1's exit is **met for
  typescript** (W5.7): `make e2e-test` runs the §11 quickstarts and the
  §12 agent transcript against SDKs generated for solardemo and taskpad
  and the daemon built from `proxy/`, outside CI until
  `e2e-ci-lane.patch` is applied. Browser-safe entry points
  were listed here; they are struck — the browser is not a target
  (§2.2). Exit unchanged: the §11 quickstarts and the
  §12 agent transcript both real.
- **Phase 2 — breadth and depth:** the library breadth has largely
  landed — go, py, rb, php, perl, java, rust, c, cpp, swift, dart,
  csharp, elixir and lua beside ts/js, all sixteen carrying the
  declarative front door, green in CI: the thirteen that attach to the
  proxy run all nineteen corpus sections, and php, c and cpp the
  sixteen that need no wire client, the wire's three pending
  (`spec/README.md`; scala and clojure wait for Phase 3 behind their
  §9.1 adapter prerequisites). Each resolves over its language's
  sekreto port, elixir, lua and cpp over the one a generated SDK
  carries, and env-only in an SDK that carries none (§2.2). What
  remains is proxy-flavoured: the record, replay and mock modes and
  `mock`'s transcripts, as `station_replay` re-issues one capture under
  the §6 per-class semantics; OTLP export; grants hardening +
  revocation UX.
  ReadmeStation, AgentGuide and `docs/how-to/use-station.md` have
  shipped in sdkgen. The
  `station.json` schema item is **satisfied by the struct shape**
  (`spec/config-shape.json`), enforced at `open()` in-process rather
  than shipped as a JSON Schema; the conformance corpus is enforced in
  CI for every runnable library.
- **Phase 3 — long tail and remote:** tier B (rust, lua, haskell,
  ocaml — the latter two gated on §9.1's single-module work), the
  scala and clojure adapters after the zig/scala static-reference
  and single-module prerequisites, tier C scope decisions
  (c/cpp/zig/lean solo-only or vendored-core); remote proxy mode
  against the §8.4 tenancy answer; policy long-poll; `station_call`
  write-scopes in anger.

Each language library is a bounded, independent deliverable (modem
principle + tier budgets + corpus), so the long tail parallelizes
and never blocks the core.

## 18. Open questions

- **Remote multi-tenancy.** Visibility partitioning (who sees whose
  captures), per-principal authz on call/replay/secrets, grant
  scoping per app identity — must be answered before any shared
  deployment; until then remote v1 is single-team by policy (§8.4).
- **Streaming uploads through the envelope** (downloads pass through
  chunked; uploads are buffered with a size cap in v1). Matters for
  the `streaming` feature's upload half.
- **`$action`/multi-point ops via `station_call`** — the descriptor
  keeps the points array (§4); v1 calls the canonical point only.
  Expose action routes generically or require per-op annotation?
- **Multi-credential plugins.** Blocked on the model growing
  multi-scheme auth; the `Binding` reserves a keyed name map, and
  sekreto's `all(names)` already fetches a set at once when it lands.
- **sekreto ports for the gap languages** (haskell, ocaml,
  and tier C). Contributed to sekreto, not worked around in
  station — but who writes them, and in what order, is a sekreto
  roadmap question this design should not pre-empt. Until then the
  tier B ones are env-only in solo mode and fully covered attached;
  tier C, having no wire client either, is env-only outright wherever
  its library takes no sekreto port, which c and cpp now do (§2.2).
  elixir, lua and cpp resolve through the sekreto a generated SDK
  carries, and dart and swift through the copy of sekreto's port their
  packages carry (§2.2).
- **An OS-keychain provider**, wanted by the original draft and absent
  from sekreto today. It belongs in sekreto if it is wanted.
- **Whether the publish-time `aql` vault and sekreto's `boru`
  provider are one vault or two** (§1) — if one, a project could
  declare a credential once for CI and runtime alike.
- **Non-sdkgen outbound traffic.** A `station.fetch` for arbitrary
  HTTP would extend the control surface beyond SDKs; deliberately
  out of v1 to keep the descriptor story crisp.
- **A public `client.extend()` late-attach seam** in generated SDKs
  (§9), which would upgrade `adopt()` beyond construction-time
  sugar. Cross-language parity cost vs. value.
- **Graduation timing** of `@voxgig/sdkgen-station` into the bundled
  scaffold catalog — which also unblocks the four single-module
  targets (§9.1).
- **Proxy capture store encryption at rest** once SQLite persistence
  is on.

## 19. Non-goals

- Inbound traffic. Station is outbound-only, permanently.
- Replacing API gateways, service meshes, or egress firewalls.
- A general-purpose secret manager. Station brokers and isolates; it
  does not aspire to be Vault. (`Full secret manager` was explicitly
  considered and declined.)
- **Any secret-store client code in station at all.** sekreto owns
  resolution, its store mappings, and its conformance spec (§5, §13).
  A new store is a sekreto provider; a new mapping is a sekreto
  function; a resolution bug is a sekreto test. Station's secrets
  code is the placement, and nothing else.
- Generating the station libraries with sdkgen (D5 decided
  hand-written; the *adapter* is generated, the *library* is not).
- An OTel SDK dependency in every language library (proxy-only,
  §10).
- Replacing go-mcp / go-cli as standalone single-SDK tools (§9).
- Claiming R1 as an in-process security boundary (§5.3 — it is
  hygiene; R2 is the boundary, and only against value exposure, not
  a live local attacker holding the token file).
