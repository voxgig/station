# station conformance corpus

`station.json` is the shared, language-neutral test spec (design §13),
run by every station port through [voxgig/omni](https://github.com/voxgig/omni)
- the discipline sekreto already uses (`spec/sekreto.json`).

Sections here are the pure-contract half: `secretname`, `placeholder`,
`substitute`, `descriptor`, `descriptorwarnings`, `canonical`, `config`,
`feature`, `instance`, `instanceref`, `errors`, `construct`, what
station hands an SDK's constructor, `fill`, where it puts the
placeholder when the SDK put none, `allow`, what its allowlist admits,
`event`, what one instance's traffic and operations emit, `inject`,
how its credential reaches a request, `order`, where its station wrap
must sit among the SDK's features, `scrub`, how a held value is kept
out of its events and out of the errors it passes back, and `solo`,
what a station with no proxy refuses before a request goes out. Three
more, `degrade`, `envelope` and `redact`, are the wire's: what a library decides when it
attaches to the proxy (§8, and `docs/design/station-attach.md`).

**Coverage is not uniform, and this is the honest count.** There are
twenty-two sections. W11 added three, `construct`, `fill` and `allow`,
and reshaped `inject`, for SDKs that read their options once, at
construction (design §3.1 and §5.3). Thirteen ports run all twenty-two
since their part of W11.2 to W11.4: `typescript`, the canonical port,
`javascript`, `go`, `python`, `ruby`, `java`, `perl`, `swift`, `dart`,
`csharp`, `elixir`, `rust` and `lua`. `php` runs nineteen, the three new
ones among them, and pins the wire's three as pending until W5.8 gives
it a wire client. `c` and `cpp` run nineteen too, the three new ones
among them, and pin the wire's three as pending for all of v1, since
tier C has no wire client (§8). All sixteen carry a COMPLETENESS
GUARD - a test asserting that the sections it runs, plus any it explicitly pins as pending, are exactly the
sections this file carries, so a section added here cannot silently go
untested. In `typescript`, the canonical port, the section tests are
registered from a table of drivers, and `sections-covered` compares the
table with this file. Verified by mutation: a bogus section added to
`station.json` fails the typescript suite and the fifteen others.

`secretname` is §5.1's name. An entry with `index` asks for the name
of that credential of the instance: `0`, or none, is the first,
`<envtoken>.apikey`, and `1` the second, `<envtoken>.secret`, which a
Basic credential's password takes. An entry's `secret` is the block's:
a string names the first, a list names each position it reaches, and a
position it does not reach keeps the derived name. Its `option` is the
station feature's own `secret` option, which replaces the block's whole
wherever it is set, and is unset when null or empty. A set option is
checked as an `instance` entry's profile `secret` is, whatever `index`
asks for, and refused with the same code and words after
`instance "<slug>" feature "station" option "secret": `.

`descriptor` is §4's normalizer. Beside the fields it always had, `auth`
carries `kind` and `credential`. `kind`, present while auth is active,
is how the credential is placed: the primary scheme's kind where it is
`apikey`, `bearer`, `basic` or `hmac`, the primary scheme being the one
whose `needs` equals the config's `needs`, else the first; otherwise
`basic` where `options.auth.basic` is `true`, as sdkgen before 5.0.0
writes it; otherwise `bearer` where the prefix is `Bearer`, in any case,
and the credential goes in a header; otherwise `apikey`. `credential`
lists the SDK options that hold the credential, in order: the first
two of the config's `needs` where it is a non-empty list, else
`apikey` and `secret` for `basic`, else `apikey` alone; it is empty
while auth is inactive. Each carries its secret name, the api's
default as `auth.secretname` is: the first's `<envtoken>.apikey` and
the second's `<envtoken>.secret`, in lower case. An instance resolves
its own names for its ref, as `secretname` says. Auth is inactive where the config has no
`options.auth`, or its `active` is `false`. `auth.in` is
`options.auth.in`, else the primary scheme's own `auth.in`, which is
where sdkgen 5.0.0 writes it. `server` reads `options.server.variable`
where that is a map, as sdkgen 5.0.0 writes it, else `options.server`.

`construct` is §3.1's construction step: what station hands an SDK's
constructor, given the instance's `auth` as its descriptor reads it,
whether the instance is `known` when the options are built, the
options `opts` the caller and the profile give, the instance's ref
`plugin`, whose placeholder it plants, and its block's `resolve`. The answer is the `options` the
SDK is constructed with, the `calleropts` its station feature carries,
the values `hoisted` into the broker by option, the options `dropped`
and `kept`, each a sorted list of names, the `place` of the
credential, `false` where station places none, and the `rung`.
Station takes every credential out of `opts`: the five names any
sdkgen SDK has used for one, `apikey`, `token`, `username`,
`password` and `secret`, and, once the instance is known, the options
its `credential` lists, except that a known `hmac` instance keeps
those, since station cannot sign. A name with a dot is a
path, and a map left empty by taking a key out is taken out too. A
value taken out is held where it is a non-empty string other than the
instance's own placeholder: `hoisted` where the instance's `credential`
lists it and the rung is not `none`, `dropped` otherwise. Where the
instance is known, its auth active and not switched off, and its kind
`apikey` or `bearer`, the placeholder goes at each option its
`credential` lists, so the SDK places it itself. `kept` names the
options of the `credential` list whose value in `options` is a
non-empty string other than the placeholder: the SDK places those
itself, and station holds them only to scrub them. Auth is switched off
where `opts.auth` is `null` or its `active` is `false`. The rung is
`none` while auth is inactive, for `hmac`, and while auth is switched
off, else `R2` where `resolve` is `proxy`, else `R1`. `place` is where
`fill` puts the placeholder: `in` is `query` or `cookie` where the
instance's `auth.in` says so, in any case, else `header`; `name` is
`opts.auth.name` where it is a non-empty string, else the instance's
`auth.name`, else `Authorization`, in lower case for a header; and
`prefix` is `opts.auth.prefix` where it is a string, else the
instance's `prefix`. `calleropts` is `opts` without the five names,
`key`, and, once the instance is known, its `credential` options.

`fill` is §5.3's placement for an SDK that placed no credential: given
the request's `url`, the fetchdef's own `url` as `defurl` where there
is one, its `headers`, the `place` `construct` gave, and the
instance's `placeholder`, the answer is the three as they go on. With
no `place`, nothing changes. Nothing changes either where the
placeholder is already in the request, where `substitute` would find
it: a header value, or the query of either URL. Otherwise, for a
header, a header of that name in any case that holds a non-empty value
keeps it; else the header is set, under the name in lower case, to the
prefix, a space and the placeholder, or to the placeholder alone where
the prefix is empty, and an empty header of that name in any other case
is removed. For a query, each URL is filled on its own: one with a
parameter whose name is the name, as a form decoder reads it (each
percent escape decoded, `+` a space), keeps it, and any other gets
`name=placeholder`, each strictly encoded, in front of its fragment:
after a `?` where the URL has none before the fragment, with no
separator where that `?` is the last character before it, and after a
`&` otherwise. For a cookie, a `cookie` header in any case that holds a
pair of that name, case counting, keeps it; else `name=placeholder` is
appended to that header after `; `, or is its value where it is empty,
or is set as a new `cookie` header where there is none. A query or a
cookie takes no prefix. These are the rules the proxy uses when it
places a credential (`proxy/internal/daemon/tools.go`,
`fillCredential`).

`allow` is §16's allowlist, which station enforces itself: given an
instance's `allow` policy, an operation `op`, and a request `method`,
the answer is `ok`, or the code of the refusal. The operation is
checked first: `allow.op`, where it is a list, admits an operation
named `direct` or `graphql` with no entity, raw access, only by that
name, and any other operation by one of its keys: `entity.name:action`
where it has an entity and an action, `entity.name` where it has an
entity, its name, and `*`. Then `allow.method`, where it is a list,
admits the method it names. An entry matches with its space trimmed,
in any case. A policy that is not a map, or a list that is absent,
admits everything; an empty list admits nothing. These are the keys a
generated SDK checks against its own `allow.op` and `allow.method`.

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

`instance` is the §3.3 merge, with the checks profile resolution makes:
each written secret name, by position, and the collision rule over
every resolved name, first and second (§5.1). An entry with a `ref`
asks instead for the options that instance is constructed with: its block's `options` and
`base` under the entry's `opts`, one top-level key at a time, which is
what `sdk(name)`, `create`, and a named `connect`, `adopt` or
`options(name, extra)` all hand the SDK.
Four entries hold what the resolved provider chain is: an empty list
stays one, over a base's chain too, a memory store's `values` are text,
each null still one, and a `values` that is no map is as it was
(`docs/design/station.md` §5.2, §11). What a chain then answers is
sekreto's, so each port's suite asks an empty chain and a memory store.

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
the instance `plugin` names, with `config` as its config's `options`,
`needs` and `schemes`, and `options` as the options it was constructed
with. Each value in `held` is hoisted first, as the instance's
credential at that position, and the SDK sends one request, the `url`
and `fetchdef` given, in `mode` `live` or `test`. The answer is what
was `sent`, the URL, the fetchdef's own `url` as `defurl`, and the
headers, and what the SDK `kept`: the fetchdef's `url` and headers once
the request is made, and its `options` as the binding left them.
Binding writes nothing into the SDK's options, so `kept.options` is
`options` as given. The request is filled first, as `fill` says, with
the place `construct` gives a known instance, in either mode; then a
live request sends the value in place of the placeholder, in header
values and in both URLs' queries, strictly encoded. Both happen only
in the copy it sends: the fetchdef the SDK holds, which `ctrl.explain`
stores, keeps what the SDK put there. The value is the first held
credential, or for a `basic` instance the Base64 of the first, a
colon, and the second, which is empty where there is none. Nothing is
substituted in `test` mode, since a mock transport never gets a
credential. Nothing is filled or substituted at the rung `none`: while
auth is inactive, for `hmac`, and where the SDK's options switch auth
off. A sibling instance's placeholder is not this one's. Where
generated code makes the copy (`swift`, `rust`, `c`, `cpp`), the driver
calls the library as that code does, and reads the plan it gets back.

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
a fake SDK, live, with `config` as its config's `options`, `needs` and
`schemes`, as `inject` has it, else auth with the prefix `Bearer`, and
`options` as the options it was constructed with, else none, and send
one GET through its transport: `fetchdef` is the SDK's own request and
`url` the one the transport is handed. The wire either fails, quoting
both URLs as an HTTP client quotes what it was given, `failed: GET
<url> (<fetchdef url>)`, and then, where `answer.quote` names a header,
` <name>: <value>` as the transport was handed it, as a wrapper that
logs its request may; or it answers `status` and `body`. The answer is
`err`, the message of the error the SDK gets back, only when there is
one; the `http` and `error` events, each by its status or message; and
`clean`, whether the events hold no form of a held value anywhere. The
error event's message is always scrubbed, and reads as the error's own,
a code it carries going beside it rather than in front. The error the
SDK gets back is scrubbed only once a value was placed in a query, of
the URL or of the fetchdef's `url`: an HTTP client quotes no header. A
value the API echoes in a body reaches no event, since a solo event
carries no body. Where an entry has `apikey`, that is the bound
instance's credential, hoisted before it binds, as the instance's
first: binding hoists nothing, so a port whose broker a test cannot
reach hands the value through its construction step, which hoists it.
Without one, the SDK was constructed without station, and what
`construct` would call `kept` is held to scrub. Where a `basic`
instance's first credential is kept, the one value the SDK sends is
held as well, the Base64 of the first, a colon and the second, which
is empty where the second is not kept.

`solo` is the half of `degrade` a library decides with no proxy
attached (§2.1, §14 and §16). Each entry binds one instance of a fake
SDK, `plugin`, under the station option `proxy`, with `block` as its
profile block and a credential when `auth` is set, and sends one GET
to `url` in the SDK's `mode`. The answer is `sent`, the requests that
reached the wire; `err`, the message of the error the SDK gets back,
only when there is one; and the `http` and `error` events, each by its
status, or by its code and message. Where `op` is given, the request
is that operation's, as its context names it. The refusals come in one
order. First the block's allowlist, in any mode, as `allow` says: the
operation of a request that names one (`station_op_allow`, naming the
operation by its most specific key), then the method
(`station_method_allow`, naming the method). Then `proxy: require`
refuses every request, in any mode. Then a live request meets a policy
`mode` other than `live` (`block`, the kill switch, is
`station_blocked`; `record`, `replay` and `mock`, which need a proxy,
are `station_no_proxy`), the hosts allowlist (`station_host_allow`,
naming the URL's hostname), and an instance whose block says
`resolve: proxy` (`station_no_proxy`), which never resolves its secret
in process. A request in test mode meets none of those three. An
entity operation is also refused before any request, at `PrePoint`,
which a JSON corpus cannot drive: each port's integration suite pins
it. An error event carries the message as the SDK's error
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
