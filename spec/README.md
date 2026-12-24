# station conformance corpus

`station.json` is the shared, language-neutral test spec (design §13),
run by every station port through [voxgig/omni](https://github.com/voxgig/omni)
- the discipline sekreto already uses (`spec/sekreto.json`).

Sections here are the pure-contract half: `secretname`, `placeholder`,
`substitute`, `descriptor`, `descriptorwarnings`, `canonical`, `config`,
`feature`, `instance`, `instanceref`, `errors`, `event`, what one
instance's traffic and operations emit, `inject`, how its credential
reaches a request, `order`, where its station wrap must sit among the
SDK's features, `scrub`, how a held value is kept out of its events
and out of the errors it passes back, and `solo`, what a station with
no proxy refuses before a request goes out. Three more, `degrade`,
`envelope` and `redact`, are the wire's: what a library decides when it
attaches to the proxy (§8, and `docs/design/station-attach.md`).

**Coverage is not uniform, and this is the honest count.**
`typescript`, `javascript`, `go`, `python`, `ruby`, `java`, `perl`,
`swift`, `dart`, `csharp`, `elixir`, `rust` and `lua` run all nineteen
sections. Three more run the sixteen that need no wire client, and pin
the wire's three as pending, each with its reason: `php` until W5.8
gives it a wire client; and `c` and `cpp` for all of v1, since tier C
has no wire client (§8). All sixteen carry a COMPLETENESS GUARD - a test asserting that the sections
it runs, plus any it explicitly pins as pending, are exactly the
sections this file carries, so a section added here cannot silently go
untested. In `typescript`, the canonical port, the section tests are
registered from a table of drivers, and `sections-covered` compares the
table with this file. Verified by mutation: a bogus section added to
`station.json` fails the typescript suite and the fifteen others.

`substitute` is §5.3's placement, the pure half of `inject`: the
placeholder becomes the value in header values and in the URL query,
where an SDK percent-encodes it (either hex case) and the value is written
strictly encoded (every byte outside RFC 3986 unreserved, as upper-case
`%XX`). The path and the fragment are never touched, and a `?` inside
the fragment starts no query. Copy-on-inject is `inject`'s; the scrub
of a transport error that quotes the placed URL stays in each port's own
suite.

`feature` is §10.1's promised section: the
three-level merge with its depth boundary (a map-valued option replaces
wholesale) and the defaults-after-merge guard one level down, plus the
§8.4 order resolution - constraints, bands, vacuous absence, the cycle
rejection, and the pinned `station` wrap - the set station holds itself
to under C4, and the §8.5 option checker. One driver, three entry
shapes: `check` selects the checker, run against the descriptor feature
rows in `features` and answered as the faults' `code`, `feature` and
`key`, and their `message` too where the entry sets `message`; `merged`
selects the resolver; anything else the merge.

`instance` is the §3.3 merge. An entry with a `ref` asks instead for the
options that instance is constructed with: its block's `options` and
`base` under the entry's `opts`, one top-level key at a time, which is
what `sdk(name)`, `create`, and a named `connect`, `adopt` or
`options(name, extra)` all hand the SDK.
Two entries hold what the resolved provider chain is: a memory store's
`values` as text, each null still one, and a `values` that is no map as
it was (`docs/design/station.md` §5.2). What a store then answers is
sekreto's, so the suite of each port that takes sekreto asks one.

`config` is the §4.2 pipeline, normalize then validate. An entry whose
`in` is a string is a `station.json` text rather than a parsed config:
the port reads it with the same function that reads the file, which is
where an unpaired surrogate escape is refused before decoding, and a
text that is not JSON is refused at all, however much of it a lenient
decoder could read. Thirteen entries hold one fault each that some
language's own reader lets through, `01`, a comment and a raw newline
in a string among them, and two are JSON that is no config, a list and
a number. Two entries are ordinary JSON: one has
Windows line endings, and one a string that begins with a combining
accent, spelled as an escape because omni's swift runner, at the
commit CI pins, cannot read one raw after a quote. Another spells its
expected value with a raw UTF-8 character rather than an escape, on
purpose: at that commit omni's rust, c and cpp runners decode each
`\u` escape on its own, so an escaped pair in an `out` would reach
them as two broken halves, and its swift runner refuses one. A text
that is not UTF-8 cannot be written here at all, since this file is
JSON, so each port's own suite pins that refusal, and a byte order
mark's.

`canonical` is §4's canonical form. Its numbers hold a port to
D-2026-12-23-1, that it writes a number as JavaScript's
`JSON.stringify` does. They are an integer no double holds, the two
ends of the 64-bit range, the text on each side of 1e21 and of 1e-6,
where the layout changes, the largest double, one that needs seventeen
digits, negative zero, and a whole number written with a point. Two
of omni's runners, at the commit CI pins, limit what an entry can hold.
cpp's refuses a number past a double's normal range, such as `1e400` or
`5e-324`, so each port's own suite pins how it writes infinity and the
least double. perl's reads an integer of more than twenty digits as a
string, so 1e20 is written with its exponent here.

Four entries hold a port to one answer in every language: a key
`APIKEY` in `config`, a legacy name with an `i` and numbers among the
text fields in `descriptor`, and keys of mixed case in `canonical`. A
port that changes case, sorts or writes a number by the process's
locale fails them only where that is not C's, so `java`, `lua`, `c` and
`cpp` run this file a second time in Turkish, whose capital of `i` is
not `I`. Four more in `config` hold a port that spells out its own
letters and digits to all of them: a credential key with a mark inside
it, `secret` with a capital, and a URL's scheme, which may have a digit
but starts with a letter.

Six entries in `descriptor`, two in `descriptorwarnings` and one in
`envelope` hold a port to the text of a value that is not text, which is
JavaScript's `String(value)`: a boolean, null, a number, a list and a
map, in each text field a config gives and in a request's headers.
omni's perl runner compares two texts that look like numbers as numbers,
so perl's own suite pins its digits.

`event` is §6's StationEvent as one instance emits it, solo. A fake SDK
is bound to a station as the instance `plugin` names, and either sends
one request through its transport (`http`, which the fake answers 200)
or runs one operation's hook stages in order (`op`: `PrePoint`,
`PreDone:<outcome>` or `PreUnexpected`). The answer is the events of
that kind, each as `kind`, `plugin`, `api` and the `http` or `op`
fields a test can fix: the clock, `durationMs`, `bytes` and `corr` are
left out. The `http` entries hold §6's path and host rules: an
absolute URL's path with its escapes kept and its query left out, a
relative reference whole, and the host as `URL.host` reads it, in lower
case, with no userinfo, no default or empty port, the port read as a
number, and an IPv6 address in brackets. The `op` entries hold the
operation rule: `PrePoint` opens an operation, its first terminal
stage alone emits, and a stage of an operation never opened emits
nothing. A URL that does not parse is outside §6's rules, and so is
userinfo holding a second `@`, which some ports' URL parsers refuse:
each port pins what it reports for those in its own suite. Where an
SDK's hook bridge is generated code rather than the library's
(`java`, `csharp`, `swift`, `rust`, `c`, `cpp`), the driver calls the
library as that bridge does.

`inject` is §5.3 on one request. A fake SDK is bound to a station as
the instance `plugin` names, with `apikey` resident in its options and
`auth` saying whether its config declares auth, and sends one request,
the `url` and `fetchdef` given, in `mode` `live` or `test`. The answer
is what was `sent`, the URL, the fetchdef's own `url` as `defurl`, and
the headers, and what the SDK `kept`: its options' `apikey`, and the
fetchdef's `url` and headers once the request is made. A live request
at R1 sends the value in place of the placeholder, in header values and
in both URLs' queries, strictly encoded, and only in the copy it sends:
the fetchdef the SDK holds, which `ctrl.explain` stores, keeps the
placeholder. At bind, a resident credential is planted: hoisted into
the broker, with the placeholder in its place. Nothing is placed in
`test` mode, since a mock transport never gets a credential, nor while
auth is inactive, when nothing is planted either, and a sibling
instance's placeholder is not this one's. Where generated code makes
the copy (`swift`, `rust`, `c`, `cpp`), the driver calls the library as
that code does, and reads the plan it gets back.

`order` is §3.3 on a fake SDK whose `features` init in the order
given, each wrapping the transport the one before it left, so the
first is innermost. `test` replaces the transport with a mock that
answers 200 and puts the client in test mode; `station` binds, and its
position guard reads the names in init order; `retry` sends again
while the answer is 503, at most twice more; `cache` answers a URL it
has answered before. The wire answers `statuses` in turn, then 200.
Each of `requests` operations sends one GET. The answer is how many
requests reached the wire, `sent`, and the `http` and `op` events,
each by its status or outcome. Station must init right after the base
transport: first, or right after `test`. From there it sees each retry
attempt as an `http` event and a cache hit as none, and any other
place is refused, `station_wrap_order`, with the order named. The
carried adapter's anchor, which puts an adopted SDK's station in that
place, is pinned by the suites of the ports that carry one. A feature
named `base`, the inert one some generated SDKs make of a name they do
not know, is outside this section: the guards of `ruby`, `perl`,
`swift`, `csharp`, `elixir`, `lua`, `c` and `cpp` skip it, and the
other eight count it.

`scrub` is the redaction a library does on its own (§5.3 and §7). An
entry with `text` holds each value in `held` and scrubs the text: every
form of every held value is found in the original text, the value
itself and its query-encoded form (its UTF-8 bytes, `A-Za-z0-9-._~`
kept, every other byte as uppercase `%XX`), and the union of what is
found is replaced by `[redacted]`. Forms that overlap make one span;
matches side by side stay two. There is no length floor, an empty value
holds nothing, and case counts. The other entries bind one instance of
a fake SDK, live, its credential resident in `apikey`, and send one GET
through its transport: `fetchdef` is the SDK's own request and `url`
the one the transport is handed. The wire either fails, quoting both
URLs as an HTTP client quotes what it was given, `failed: GET <url>
(<fetchdef url>)`, or answers `status` and `body`. The answer is `err`,
the message of the error the SDK gets back, only when there is one; the
`http` and `error` events, each by its status or message; and `clean`,
whether the events hold no form of a held value anywhere. The error
event's message is always scrubbed, and reads as the error's own, a
code it carries going beside it rather than in front. The error the
SDK gets back is scrubbed only once a value was placed in a query, of
the URL or of the fetchdef's `url`: a header never appears in an error
message. A value the API echoes in a body reaches no event, since a
solo event carries no body. `go`, `java`, `rust`, `csharp` and `swift`
cannot hoist from a test, so their drivers bind an instance for each
held value with that value resident, which hoists it.

`solo` is the half of `degrade` a library decides with no proxy
attached (§2.1, §14 and §16). Each entry binds one instance of a fake
SDK, `plugin`, under the station option `proxy`, with `block` as its
profile block and a credential when `auth` is set, and sends one GET
to `url` in the SDK's `mode`. The answer is `sent`, the requests that
reached the wire; `err`, the message of the error the SDK gets back,
only when there is one; and the `http` and `error` events, each by its
status, or by its code and message. The refusals come in one order:
`proxy: require` refuses every request, in any mode; then a live
request meets a policy `mode` other than `live` (`block`, the kill
switch, is `station_blocked`; `record`, `replay` and `mock`, which
need a proxy, are `station_no_proxy`), the hosts allowlist
(`station_host_allow`, naming the URL's hostname), and an instance
whose block says `resolve: proxy` (`station_no_proxy`), which never
resolves its secret in process. A request in test mode meets none of
the three. An error event carries the message as the SDK's error
does, its code in front. A port with a wire client adds why it is not
attached to a `require` refusal, and to a `resolve: proxy` one under
`proxy: auto`, so those entries match their messages as substrings.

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
own, in events and errors, is `scrub`'s, which every tier runs.

What needs live SDK machinery - a real SDK's own init order, the
`corr` that ties an operation's `op` and `http` events together, which
`event` leaves out, and injection on a real wire - is exercised by each port's integration suite against real
generated SDKs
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
