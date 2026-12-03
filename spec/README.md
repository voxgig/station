# station conformance corpus

`station.json` is the shared, language-neutral test spec (design §13),
run by every station port through [voxgig/omni](https://github.com/voxgig/omni)
- the discipline sekreto already uses (`spec/sekreto.json`).

Sections here are the pure-contract half: `secretname`, `placeholder`,
`substitute`, `descriptor`, `descriptorwarnings`, `canonical`, `config`,
`feature`, `instance`, `instanceref`, `errors`. Three more, `degrade`,
`envelope` and `redact`, are the wire's: what a library decides when it
attaches to the proxy (§8, and `docs/design/station-attach.md`).

**Coverage is not uniform, and this is the honest count.** `typescript`
runs all fourteen sections. Ten more run the eleven that need no wire
client, and pin the wire's three as pending, each with its reason:
`javascript` until W5.6 gives it a wire client; `python`, `go`, `java`,
`ruby`, `php`, `perl` and `rust` until W5.8 does; and `c` and `cpp` for
all of v1, since tier C has no wire client (§8). All eleven carry a
COMPLETENESS GUARD - a test asserting that the sections it runs, plus any
it explicitly pins as pending, are exactly the sections this file
carries, so a section added here cannot silently go untested. In
`typescript`, the canonical port, the section tests are registered from
a table of drivers, and `sections-covered` compares the table with this
file. Verified by mutation: a bogus section added to `station.json` fails
the typescript suite and the ten others.

One gap follows from that, and it is real: `dart`, `elixir` and `lua`
run EIGHT sections, and `csharp` and `swift` NINE, with no guard. They
crossed the `plugin` -> `sdk` rename and took `substitute`, but not the
later tranche, so `config` and `feature` are not opted in there yet, nor
`instanceref` outside `csharp` and `swift`, which took it with their
named instances. Nor do they pin the wire's three, and with no guard
nothing says so.

`substitute` is §5.3's placement, the pure half of `inject`: the
placeholder becomes the value in header values and in the URL query,
where an SDK percent-encodes it (either hex case) and the value is written
strictly encoded (every byte outside RFC 3986 unreserved, as upper-case
`%XX`). The path and the fragment are never touched, and a `?` inside
the fragment starts no query. Copy-on-inject, and
the scrub of a transport error that quotes the placed URL, stay in each
port's integration suite.

`feature` is §10.1's promised section: the
three-level merge with its depth boundary (a map-valued option replaces
wholesale) and the defaults-after-merge guard one level down, plus the
§8.4 order resolution - constraints, bands, vacuous absence, the cycle
rejection, and the pinned `station` wrap - the set station holds itself
to under C4, and the §8.5 option checker. One driver, three entry
shapes: `check` selects the checker, run against the descriptor feature
rows in `features` and answered as the faults' `code`, `feature` and
`key`; `merged` selects the resolver; anything else the merge.

`instance` is the §3.3 merge. An entry with a `ref` asks instead for the
options that instance is constructed with: its block's `options` and
`base` under the entry's `opts`, one top-level key at a time, which is
what `sdk(name)`, `create`, and a named `connect`, `adopt` or
`options(name, extra)` all hand the SDK.

`config` is the §4.2 pipeline, normalize then validate. An entry whose
`in` is a string is a `station.json` text rather than a parsed config:
the port reads it with the same function that reads the file, which is
where an unpaired surrogate escape is refused before decoding, and a
text that is not JSON is refused at all, however much of it a lenient
decoder could read. One of
those entries spells its expected value with a raw UTF-8 character
rather than an escape, on purpose: omni's rust, c and cpp runners, at
the commit CI pins, decode each `\u` escape on its own, so an escaped
pair in an `out` would reach them as two broken halves. A text that is
not UTF-8 cannot be written here at all, since this file is JSON, so
each port's own suite pins that refusal, and a byte order mark's.

`degrade` is the library's half of attaching (`station-attach.md` §1,
§5 and §6), as pure decisions. One driver reads one entry shape per
decision, each named by its key:

- `open`: how `proxy` and `VOXGIG_STATION_URL` choose the address, and
  whether to probe at all;
- `probe`: the health request, which carries no token;
- `handshake`: the proof-of-token check, and the cause a failure names;
- `route`: whether an operation goes through the proxy, goes directly,
  waits for the probe, or fails `station_no_proxy`;
- `aside`: what an operation the proxy cannot carry does instead;
- `after`: what each answer from the proxy leads to;
- `reprobe`: whether a lost proxy is probed again;
- `backoff`: the waits between probes.

`envelope` is §8's `/v1/forward` (`station-attach.md` §4). For a
`request`, it is the headers the library sends and the envelope it
serializes, or `{gap: 'body'}` for a body it cannot carry; a body of
bytes is spelled in hex. A request's `carries` is what the proxy's
binding says it carries, and its `credential` the value a URL
credential sends in `Station-Credential`. For an `answer`, given the proxy's response as
raw header pairs and a body, it is what the SDK gets back: the upstream
status and headers, a refusal by its code and the message the caller
reads, or a lost proxy.

`redact` is the library's half of §15's R1-attached case: where the
value goes in the envelope, and which headers `Station-Redact` names,
in lower case, each once, sorted. Under R2 nothing is placed and nothing
is named. A credential the URL would carry goes as `credential`, for
`Station-Credential`, to a proxy whose binding `carries` `url`, and is
otherwise `{gap: 'url'}`, which the library keeps away from the proxy
(`station-attach.md` §7). The proxy's
half, scrubbing what those headers carried from the exchange it
captures, a credential echoed in the response body included, is pinned
by the proxy's own tests (`proxy/internal/daemon/capture_test.go`),
since this file runs libraries. The redaction a library does on its
own, in events and errors, is not here: it goes in a section of its
own (W4.6), which every tier runs.

The sections that need live SDK machinery - `inject` (copy-on-inject,
placeholder-safe `ctrl.explain`), `order` (wrap position, retry
attempts, cache hits), `event` correlation - are exercised by each
port's integration suite against real generated SDKs
(`typescript/test/quickstart.test.ts`, `typescript/test/pets.test.ts`),
because a JSON corpus cannot construct an SDK. So is the part of
attaching that takes a socket or a clock, such as `open()` never
blocking: `typescript/test/attach.test.ts` runs it against a fake
proxy, and `typescript/test/attach-daemon.test.ts` against the real
one. As ports arrive, any
behavior that CAN be expressed as data moves into this file - the
corpus is the contract, the integration suites are the proof it holds
against real generated code.

The boundary from the design holds here: this spec does not re-test
secret RESOLUTION (chain order, providers, envkey grammar) - that is
sekreto's spec. Station's sections test only the station half: the
right name asked for, the value placed correctly.
