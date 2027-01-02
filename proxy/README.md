# voxgig-station — the station companion proxy

The optional companion daemon of [voxgig/station](../README.md) (design
D2): the consolidated control surface for every attached station
library — registration, events, live tap — and the
credential-injecting, policy-enforcing, capturing forward hop for their
traffic. The authoritative design is
[`docs/design/station.md`](../docs/design/station.md) — principally §8
(wire protocol and proxy), §5.3 (isolation rungs / R2), §6 (events),
§14 (failure modes and error codes), §15 (security posture), §16
(policy) — plus
[`docs/design/decisions.md`](../docs/design/decisions.md)
(per-instance grants; single-team v1).

## Scope: v1 core

- **Single-team, fully mutually trusting** (§8.4, D-2026-08-24-2): the
  proof-of-token gate is the entire authn story; no per-principal
  state anywhere. A shared cross-team deployment is unsupported until
  the v2 authorization design exists.
- **In-memory stores**: sessions, the event ring, grants, and the
  capture store live in process memory. The only persisted state is
  the approval file — blessed base/hosts/name **triples, never secret
  values**, so a base without its `user:password@` — beside the token
  file, and, when `--capture-file` names one, a SQLite file that keeps
  the scrubbed captures as well (below).
  Secret values live in memory only (§8.5); sekreto providers are readers and the proxy writes no copy
  of a credential anywhere on disk.
- **Local only**: loopback TCP, default `127.0.0.1:8299`, and a unix
  socket beside the token file, default
  `~/.voxgig/station/station.sock` (below).

## The security model, one screen

- **Local auth is a token file** (`~/.voxgig/station/token`, 0600 in a
  0700 directory, created by the daemon on first run). Every request
  except `GET /v1/health` requires it as a bearer token, compared in
  constant time; it is never logged.
- **The client authenticates the daemon first** (§8.1): a fixed
  loopback port can be squatted, so before anything sensitive is sent,
  a nonce on the exempt health endpoint must come back with
  `Station-Proof: hex(HMAC-SHA256(token, nonce))`. A process that
  cannot produce the proof does not hold the token file; the failure
  reads as absence (§14). Every CLI verb does this handshake too.
- **The unix socket** (`station.sock` beside the token file) is 0600
  in the token's 0700 directory, so only its owner reaches it, and no
  other user can take its place as one can squat a loopback port.
  Every request on it still needs the bearer token. It answers to
  `Host: localhost` as well as to the names TCP answers to, since no
  browser reaches a unix socket. `--socket <path>` moves it and
  `--socket off` drops it. On Windows, where a file's mode does not
  limit who connects, it is off unless `--socket` names a path. A
  socket left by a daemon that died is replaced. A live one, or a file
  of another kind, is not: at the default path the daemon warns and
  listens on TCP alone, and at a path `--socket` names it refuses to
  start.
- **DNS-rebinding hardening**: `Host` is validated against the bound
  address's local names and any unexpected `Origin` is rejected, on
  every request including health.
- **Everything a client registers is untrusted input** (§8.3). The
  proxy loads its *own* `station.json` and derives hosts allowlists,
  §16's `allow` lists and instance→secret-name mappings from it
  alone. A profile's `secret` names an instance's first credential,
  or, as a list, its first and second; a name it does not give is
  derived by position, `<envtoken>.apikey` and `<envtoken>.secret`
  (§5.1). No first-seen shortcut: instances park in `pending` —
  capture and library-resolved traffic working — until an explicit
  `voxgig-station approve <ref>` blesses the base/hosts/name triple.
  The approval also records the credential's kind, as the
  registration live at that moment declares it, and `approve` prints
  it; no later registration changes it. A changed triple re-enters
  pending. A descriptor can only *narrow* approved policy, never
  widen it, and never selects a secret: one that switches auth off or
  names `hmac` has the proxy place nothing. An operation or method
  the instance's `allow` lists do not admit is `station_op_allow` or
  `station_method_allow`, checked first, approved or not.
  Off-allowlist egress is `station_host_allow`, and egress for an
  instance in policy mode `block`, the kill switch, is
  `station_blocked`, whatever its hosts allowlist says.
- **An approval holds no password** (§8.3): the `user:password@` of a
  base URL is in neither the approval file nor a policy view, and a new
  one re-enters nothing. An agent's call still sends it: the profile's,
  or else the one in the app's live registration of that same base. A
  file in which an older daemon kept one is rewritten without it as the
  daemon starts. A key in a base's path is kept and shown.
- **R2 grants are per instance** (D-2026-08-24-1): issued at
  registration for approved `resolve: proxy` instances, session-bound,
  15m TTL, renewed only by re-registration, revoked per instance. The
  proxy resolves through its own sekreto and injects on the outbound
  hop; the application process never holds the value. It places the
  first credential, or, for an instance approved as `basic`, the
  Base64 of the first, a colon and the second, which reads as empty
  where no store has it; a store that cannot answer fails the request
  (§5.3). An instance approved as `hmac` is the SDK's, which signs
  each request itself: its rung is `none`, and the proxy swaps and
  places nothing for it. An approval that records no kind, given
  before any registration or by an older daemon, places the first
  credential alone; approving again while the instance is registered
  records it. A grant goes once the session it was issued to ends or
  expires, and is refused, `station_grant_expired`, once its
  instance's policy has changed since it was issued, by an approval
  or a revocation: the library registers again, as when a grant
  expires, under the policy in force.
- **The upstream client never follows redirects** (§8.2): a 3xx rides
  back as metadata, so a `Location` off the allowlist cannot pull an
  automatic credentialed follow-up. No MITM, ever — the envelope keeps
  the proxy a first-party recipient, not an interceptor.
- **Redaction at capture time, never retroactively** (§15): the seeded
  header redact-list, each exchange's `Station-Redact` values and
  `Station-Credential` value (held transiently, discarded unwritten),
  and every broker-resolved value —
  exact match, no length floor — are scrubbed before an entry is
  stored. A value is found as it is and percent-encoded, whichever of
  its characters the encoder left alone, a space as `+` too, and either
  way with JSON's escapes, since an upstream's body may echo `a/b` as
  `a\/b`.
- **A credential nothing names is looked for** (§15): an SDK that keeps
  its own key places it itself, and no `Station-Redact` says where. The
  proxy finds one in a header on the redact-list, but for
  `Idempotency-Key`, which holds none; in the header, query parameter or
  cookie where the descriptor's `auth` puts it; in any other cookie of
  16 characters or more that is not words alone; before a URL's host, as
  `user:password@`; and, at depths `headers` and `full`, in a body field
  with a credential's name, such as `client_secret` or `token`. Each is
  taken out of its own place whatever it is.
- **From the rest of the capture it is scrubbed where it reads as a
  key** (§15): from the URL, the headers and the `reason`, as above. That
  is any of 16 characters or more, and one of eight or more that is not
  words alone, as `undefined` and `api_token` are. A shorter one could be
  any common text there, so it stays, and so does a password of letters
  alone under 16 characters, such as `correcthorse`. The pair before a
  URL's host is scrubbed whole at any length.
- **Of a value in parts, the part that is the key is scrubbed too**
  (§15), marked or not, by the same rule: the key in `ApiKey user:…`, one
  among a header's parameters under a credential's name, as in
  `Token token="…", email="…"`, and the password of a Basic pair. Where
  that is a dummy the user name is the key, unless it is words alone or
  an e-mail address: one of eight characters or more beside a password of
  three or fewer, such as `x`, and one of 16 or more beside words, such
  as `api_token`. An account id beside its key is no secret, and a URL
  often holds one.
- **A credential that the API's answer hands out is hidden too** (§15),
  at depths `headers` and `full`, and the rest of the answer stays. It
  is the value of a header, a JSON field or a `name=value` parameter
  whose name ends as a credential's does, such as `access_token`,
  `clientSecret`, `password` or `X-Api-Key`, whatever it is. A
  parameter's value is hidden to its closing quote, to the next `&` of
  a form or a URL, or, in other text, to the next parameter or space. Of
  a list or an object so named it is what reads as a key: an item, or a
  field such as `value` or `refresh`. What reads as a key is scrubbed
  from the rest of the capture too, the request's URL included, and such
  a request is not replayed. A place in a list, as `next_page_token`
  holds, stays.
- **What the proxy does not find is kept as sent**: a key in another
  header or query parameter, such as the second of an API that takes
  two, or in the URL's path; at `full`, one in a body field of another
  name, or in a body of another form, such as XML or multipart; and in
  an answer, a token under another name, such as `sessionId`, in a
  signed link, in a URL that is percent-encoded in another, or in
  another form, such as XML. A capture file that an older daemon wrote
  keeps what it held.
- **A body that may hold a credential unseen is not stored** (§15): a
  `full`-depth exchange with an unnamed one in its URL, in a header or
  within the capture body bound of its body, text or bytes, degrades
  to `headers` and says so in status.

## Run, approve, tap

```
$ voxgig-station run                  # daemon on 127.0.0.1:8299 and station.sock (alias: serve)
$ voxgig-station status               # plugins with mode and rung, secrets, sessions, bounds
$ voxgig-station approve solardemo    # bless a pending instance's triple
$ voxgig-station revoke solardemo     # end an instance's grants; it registers again
$ voxgig-station tap [plugin]         # live NDJSON event stream (ctrl-c stops)
$ voxgig-station traffic solardemo --grep 401   # recent redacted captures
$ voxgig-station integrations         # instances, entities and ops
$ voxgig-station describe solardemo planet      # entities, ops, params
$ voxgig-station call solardemo planet load --query planet_id=p1
$ voxgig-station replay 12            # re-issue a captured request
$ voxgig-station secrets [ref]        # where each secret resolves, never a value
$ voxgig-station policy [ref]         # the effective policy
$ voxgig-station mcp                  # MCP server on stdio (for `claude mcp add`)
$ voxgig-station testkit --transcript t.json  # the daemon in deterministic mode, for tests
```

Every verb but `run` and `testkit` discovers the daemon per §8.1 — `--url` flag,
else `VOXGIG_STATION_URL`, else the unix socket beside the token file
while a daemon answers on it, else `http://127.0.0.1:8299` — and reads the
bearer token from `--token`, else the token file. A flag may follow the
instance it names. `approve` talks only
to the running daemon: the daemon owns approval state, and when it is
down the verb says how to start it rather than forking the state. It
prints what it blessed: the hosts, the secret's name, the kind, and
for `basic` the second credential's name.
`revoke` ends every grant an instance holds, through the same daemon.
Its approval stays, so each library that held one registers again and
is granted again: revoking rotates the grants, and ends any that has
leaked. Policy mode `block` in the daemon's `station.json` is what
stops an instance's egress (§16).

Each tool below has a verb of the same name, less the `station_`
prefix (§6): `status` reads `GET /v1/status`, and the others send one
`tools/call` to `POST /v1/mcp` and print what the tool returns, so they
meet the agent's gates. `call` takes path parameters and query values
as repeated `--query name=value`, and a body as `--data '<json>'`; a
mutating `call`, or `replay --mutate`, needs `--agent-write` on the
daemon and the instance's `agent.write` policy. `traffic` prints one
line per capture, newest first; when more match, a last line names the
flag that pages on, `--before <id>` for older captures, or
`--cursor <id>` after a read forward from `--cursor`. `--json` prints
the tool's answer as it is. A tool's refusal is the verb's error,
candidates included.
`replay` takes its changes as repeated `--set query.<name>=value`,
`params.<name>=value` or `body.<path>=value`; a value that parses as
JSON is that JSON, and any other is a string.

Daemon flags (`run`): `--listen`, `--socket` (above), `--token-file`, `--config` (own
station.json; default cwd-up lookup then `~/.voxgig/station.json`),
`--profile`, `--state-file`, `--capture-file` (below), and one flag
per bound — `--session-ttl` `--grant-ttl` `--ring` `--capture-entries`
`--capture-bytes` `--capture-age` `--capture-body` `--forward-body`
`--events-body` `--register-body` `--event-line` `--tap-buffer`
`--poll-timeout` `--upstream-timeout`. Every bound is visible in
`GET /v1/status` (§8.5). Defaults: ring 10k events; capture store 10k
entries / 256MB, with no age bound; capture bodies truncated at 64KB;
forward bodies capped at 32MB. `--capture-age` takes a duration, `72h`
say: no read sees a capture older than that, and a sweep, a minute
apart at most, evicts it from an idle store.

`--capture-file <path>` keeps the captures in a SQLite file as well as
in memory, so that they, their ids and their replay outlive a restart
(§8.5). Each capture is written to the file as it is stored, and each
eviction removes it there too. At start the daemon reads the file back,
newest first, and holds only what the bounds it runs with keep: a
smaller bound evicts at once, and the age bound drops what expired
while it was down. The file holds what
the capture store holds, scrubbed, so never a secret value, and it is
not encrypted (§18). It is created 0600, in a directory created 0700,
and its write-ahead log takes its mode. One daemon holds a file at a
time: a second is refused, and so is a file that is not SQLite, holds
a capture that does not decode, or was written by a later daemon. A
write the file refuses, on a full disk say, leaves the capture in
memory and the exchange as it was, and status counts it
(`fileFailures`, `lastFileFailure`). Status names the store, `sqlite`
or `memory`, its file, and the captures it `restored`. Opening the
file compiles SQLite, about a second at the daemon's start.

`testkit` is the same daemon in deterministic mode
([`station-testkit.md`](../docs/design/station-testkit.md)): a clock
that moves only when a test advances it, and every upstream request
answered from a transcript rather than the network. It takes every
`run` flag but `--socket`, plus `--transcript` and `--clock` (the
start, RFC 3339, default `2026-01-01T00:00:00Z`). It listens on
`127.0.0.1:0` unless `--listen` or `VOXGIG_STATION_URL` names an
address, and on no unix socket, keeps approvals in
memory unless `--state-file` names a file, and prints one JSON line on
stdout, `{"url", "tokenFile"}`, once it listens.

## Wire surface (protocol 1)

All endpoints except `/v1/health` require `Station-Protocol: 1`
(§8.6: the proxy accepts versions N and N−1; v1's accepted set is
`{1}`) and the bearer token.

| endpoint | does |
|---|---|
| `GET /v1/health[?nonce=N]` | probe + proof-of-token; the single unauthenticated endpoint, returns nothing sensitive |
| `POST /v1/register` | `{descriptor, process, instance?, identity?}` → `{session, binding}`; binding carries state/capture/resolve/ttl, `carries: ["body", "url"]`, the instance's policy `version`, and, when approved, hosts (narrowed), the secret *name*, and for `resolve: proxy` the grant |
| `DELETE /v1/session` | clean shutdown, idempotent (§3.4); `Station-Session` header |
| `POST /v1/events` | NDJSON batch into the bounded ring; carries session liveness; never fails an operation (§6) |
| `GET /v1/tap[?plugin=ref]` | live NDJSON stream, quiet when idle; slow consumers drop, never stall ingest; the daemon's stop ends it |
| `POST /v1/forward` | the §8.2 data plane: JSON envelope `{url, method, headers, body}` in, the body a string or `{"base64": …}`; raw upstream body out (chunked, binary-safe; cut short if it fails upstream) with `Station-Status` and per-header `Station-Up-<name>` (repeats preserved); honors `Station-Session`/`Station-Plugin`/`Station-Corr`/`Station-Grant`/`Station-Redact`/`Station-Credential`, placing a grant's value or `Station-Credential`'s at each of the instance's placeholders in the URL query, and in headers, as below. A grant's value, where the request holds none of them, goes where the descriptor's `auth` says, by the `fill` section's rules: a header under its name, with its prefix, unless a value is there; a query parameter, strictly encoded, before the fragment, unless the query has one of that name; a cookie, unless one of that name is there; nothing where `auth` is off. The envelope names no operation, so of §16's `allow` lists only `method` holds a forward |
| `POST /v1/approve/{ref}` | bless the triple, recording both secret names and the kind the live registration declares (the HTTP surface under the CLI verb) |
| `DELETE /v1/grants/{ref}` | revoke one instance's grants (`voxgig-station revoke`), answering `{revoked}`, their count; a revoked grant is `station_grant_expired` |
| `GET /v1/policy/{ref}[?version=N]` | effective policy view; with `version` a long-poll, answered on a change, after 25s, or at once as the daemon stops. An approval or a revocation moves the instance's version, and an attached library holds the poll from its binding's `version` |
| `GET /v1/status` | sessions, and plugins with live state, mode and isolation rung; per-instance secret resolution (`secretResolution`, by placement probe, never a read); ring fill, capture fill, grants, policy coverage, every bound, uptime, the TCP address and the unix socket it listens on; under `testkit`, the testkit's state |
| `GET /v1/testkit` | testkit mode only: `{clock, exchanges: [{name, used}], unmatched}` |
| `POST /v1/testkit/clock` | testkit mode only: `{"advance": "<duration>"}` moves the clock forward |
| `PUT /v1/testkit/transcript` | testkit mode only: replace the transcript; every exchange unused again, the clock unmoved |

A placeholder takes the instance's value when its ref is the
instance's own, the one its session registered, or a `create()`
clone's: the same API, a tag of digits alone, and no instance of that
ref declared in the proxy-side profile or holding an approval. A clone
registers as the instance it was made from, and runs as `<api>$<n>`, a
ref no instance the library declares has. Every other placeholder goes
upstream byte for byte as sent: a sibling instance's, a tag that is
not all digits, another API's. One case is read as a clone when it is
not: an instance the library declares with a tag of digits alone,
which the proxy-side profile does not declare and no approval names.
A request through another instance of the same API that carries that
instance's placeholder gets the value of the instance it goes through,
where the library would have left the placeholder.

Captures record `replayable`: false when the request body was
truncated, was bytes (recorded by size alone, `reqBinary`), or
redaction replaced part of the URL, of the body or of a header
(§8.5). A header redacted for its name, which the redact-list,
`Station-Redact` or the descriptor's `auth` gives, does not count:
replay restores the credential's own, mints an `Idempotency-Key`
afresh, and refuses a capture with any other. A capture's `reason` also
names an upstream body that failed, `upstream body failed: <error>`, as
the answer to the client was cut short; replay re-issues the request, so
`replayable` stays as it was. A capture records `injected` when the
proxy placed the instance's credential, which the captured request
holds only as a placeholder or redacted, so that a replay places it
again. A capture at depth `meta`, which keeps no request headers,
names in `credentialHeaders` the ones that carried a credential or the
instance's placeholder, and any other on the redact-list, but for
`Idempotency-Key`.

Two agent-era additions: `GET /v1/traffic` (cursor/limit, plugin/corr
filters, oldest first — the query skin over the capture store) and `POST /v1/mcp`
(below).

## The agent surface (MCP, §7)

The daemon is an MCP server, two transports over one implementation:

```
$ claude mcp add station -- voxgig-station mcp     # stdio
# or point a streamable-HTTP MCP client at POST /v1/mcp
#   with Authorization: Bearer <token>
```

`voxgig-station mcp` bridges newline-delimited JSON-RPC on stdio to
`POST /v1/mcp` after the §8.1 proof-of-token handshake; the HTTP form
sits behind the same bearer auth and Host/Origin hardening (the
`Station-Protocol` header is not required there — MCP carries its own
version inside `initialize`). The protocol layer is a minimal stdlib
implementation of `initialize`, `tools/list` and `tools/call` (JSON-RPC
2.0): the official Go SDK was evaluated and declined for v1 — it
requires go ≥ 1.25 against this module's 1.22 floor and brings a
third-party tree into the hardening-focus binary (§15).

Eight generic, descriptor-driven tools (§7 — no per-entity tool
explosion): `station_status`, `station_integrations`,
`station_describe`, `station_call`, `station_traffic`,
`station_replay`, `station_secrets`, `station_policy`. Entity/op
matching is case-insensitive with the canonical form echoed back;
unknown plugin/entity/op errors carry the valid candidates in the
payload. `station_call` synthesizes the HTTP request from the
registered descriptor (canonical point) and sends it through the same
policy, injection, and capture path as library traffic — no language
runtime involved. A path parameter or query value is a string, a number
or a boolean, written as the SDK writes it, so `1234567` stays
`1234567`; a null is left out. A path parameter of `.` or `..` is
refused, as the SDK refuses it, since a server reads such a path as
another route. `data` goes out as it was given. The canonical point is
the op's first point that is not an action route (`select.$action`),
else its first. §16's `allow` lists hold it as a library holds an
entity operation: the operation, admitted by `entity.op:action` (the
canonical point's `$action`), `entity.op`, `op` or `*`, then the
method, ahead of the kill switch and the write gates. Under
`resolve: proxy` the credential goes where the descriptor's `auth`
says, as the SDK places it: raw in the query parameter or cookie that
`auth.in` and `auth.name` name, or in the header `auth.name` names
(`Authorization` when it names none) as `auth.prefix`, a space and the
value, or the value alone when the prefix is empty; for an instance
approved as `basic` the value is the composite above, and for `hmac`
there is none. The result's `credential` says whether one went, and if
not, why: an R1 instance's key is the application's, so the proxy
holds none for it and an upstream 401 says nothing about the key, an
instance not yet approved gets none, and an `hmac` instance signs its
own. `station_traffic` returns the newest captures
first, and pages back with `before`; given `cursor`, it reads forward
instead, oldest first, to follow new traffic. Its `grep` finds text as it
was sent, `?a=1&b=2` or `{"name":"Mars"}`.

Safety posture (§7, §12): `station_call` allows `load`/`list` by
default; a mutating op (and replay of a mutating capture) needs **both**
the daemon's `--agent-write` flag **and** the instance's
`agent: {write: true}` policy — writes are a policy grant, not a
default. The `agent.read` knob (`--agent-read`, default on locally)
gates the data-bearing tools; both gates are visible in status.
`station_secrets` reports names and placement only — which store
answered, via sekreto's `Sources`/`Stores`/`Has`, never `Get`. Every
tool result passes the same credential-aware scrub as captures (exact
resolved values, no length floor) before entering the agent's context,
and results carrying upstream-controlled content are labeled
`contentOrigin: upstream-external` — external data, never
instructions.

`station_replay` re-issues one capture through the same policy,
credential and capture path (§6): `allow.method` holds it, as a
capture names no operation, `block` refuses it, the hosts policy and
the envelope's `Host` rule hold, and a mutating capture needs
`mutate` and both write gates. Each class of header comes back its own
way. The credential is placed again by the proxy, at the descriptor's
place, wherever the captured request held it redacted or as a
placeholder that takes it, or where `injected` says the proxy put it.
`Idempotency-Key` is minted afresh, and the result's `dedup` says the
API sees a new request, not a retry. Anything else the capture lost
refuses the replay with `station_replay_lossy`: a redacted URL, any
other redacted header (`Cookie` among them, as it holds more than a
credential), or a credential the proxy cannot place, an R1 instance's,
an unapproved one's, an `hmac` one's, or one with no live registration
to say where it goes. A capture at depth `meta` keeps no request
headers, so its replay sends none but the credential, and its `notes`
say so; a header its `credentialHeaders` names is the credential's own
place, placed again as a redacted one is, or the replay is refused as
one would be. A body that fails is reported with what the proxy holds
and what the replay minted scrubbed from its error. `set` changes
`query.<name>`, `params.<name>`, the path segment that the descriptor's
point templates place it in, or `body.<path>`, a dotted path into a
JSON body whose keys keep their order. It never changes the method,
the host, the path's root or the credential's own query parameter, and
a path segment of `.` or `..` is refused, as `station_call` refuses it.
The replay is a new capture, corr `replay:<id>`, which the result names.

## Error shape and codes

Every error is `{"error":{"code","message"}}`, codes in §14's house
grammar. Where the shared catalog (`station/typescript/src/error.ts`,
pinned by the `errors` corpus section) covers the condition the
catalog string is used: `station_protocol`, `station_body_limit`,
`station_host_allow`, `station_op_allow`, `station_method_allow`,
`station_blocked`, `station_grant_expired`,
`station_secret_no_value`, `station_secret_error`,
`station_config_invalid`.

The agent tools raise the catalog's §7 set too: `station_no_plugin` /
`station_no_entity` / `station_no_op` (candidates listed in the
payload), `station_agent_allow` (read/write gate denial), and
`station_replay_lossy`.

**Candidate catalog codes — nine wire codes awaiting owner sign-off.**
These daemon-boundary conditions have no catalog code yet; the proxy
uses grammar-conformant strings, proposed as catalog additions. None
surfaces as a library `err.code` — per §14, auth and proof failures
read to a library exactly like proxy absence.

| candidate code | when |
|---|---|
| `station_token_allow` | bearer token missing or wrong (401) |
| `station_origin_allow` | Host/Origin validation failed (403) |
| `station_no_session` | unknown or expired session — re-register (404) |
| `station_register_invalid` | malformed `/v1/register` body (400) |
| `station_forward_invalid` | malformed `/v1/forward` envelope (400) |
| `station_upstream` | upstream unreachable / failed before a response (502); to `station_call`, also a body that failed as it was read |
| `station_no_route` | unknown path or method (404/405) |
| `station_no_capture` | `station_replay` id not in the store (evicted or never recorded) |
| `station_testkit_invalid` | malformed `/v1/testkit` body or transcript (400) |

## Deferred (later phases, seams left)

- encryption at rest for the capture file (§18)
- the `record`, `replay` and `mock` policy modes, and `mock --record`
  and `--replay` (§16: of the modes, the data plane enforces `block`
  alone)
- `allow.op` on `/v1/forward` and on replay, which needs the operation
  a request belongs to: neither the envelope nor a capture names it
- a configured list of one-time headers beside `Idempotency-Key`
- an exact placeholder match, once each library sends the ref it runs
  under beside `instance` at `/v1/register`: the proxy then swaps that
  ref's placeholder alone, a clone's included
- streaming uploads through the envelope (§18; v1 buffers at 32MB)
- OTLP export
- remote/TLS mode (§8.4, gated on the multi-tenancy answer)
- config reload (config loads at startup; the long-poll versioning is
  ready to broadcast a reload when it lands, and what a reload covers
  and what starts it wait on the owner)
- server-variable expansion in the §16 hosts default (base host only
  for now)

## Develop

```
make build        # go.work against the sibling checkouts, then build
make test         # go test -count=1 ./...
make vet
make build-clean  # go.mod and go.sum alone, with no workspace
make clean
```

The generated `go.work` points at the sibling `voxgig/sekreto` and
`voxgig/plugin` checkouts (`SEKRETO_HOME` and `PLUGIN_HOME` override
the search); sekreto's Go module imports plugin. The module requires
`github.com/voxgig/sekreto/go`, at the revision station's CI pins, and
`github.com/ncruces/go-sqlite3`, for the capture file, and nothing
else — the proxy holds secrets, so it is the hardening focus and keeps
a minimal dependency surface (§15). That driver runs SQLite built to
WebAssembly, in memory of its own, apart from the credentials; it
needs no C toolchain, builds wherever `go install` does, and brings
wazero, julianday and x/sys with it. Its write-ahead log, under the
exclusive lock that holds the file, needs wazero 1.9, which sets the
module's floor at go 1.22 (D-2026-12-16-1). The test suite
includes `TestContract`, a sequential walk of the whole §8 surface
against one spawned daemon — read it as the protocol narrative.
