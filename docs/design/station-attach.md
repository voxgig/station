# Attaching to the proxy: the library's half

**Status:** W5.5, typescript first, and W5.10 closes two of its gaps
against a proxy that says it carries them. W5.6 ports it to javascript,
W5.12 repairs five defects its review found in both, and W5.8 ports it
to go, python, ruby, java, perl, swift, dart and csharp. W2.19 repairs
the close in each of them, and gives each port's empty answer the
shape its SDK's fetcher gives. W5.8 then ports it to elixir, rust and
lua, with both from the start. W2.20 has the daemon cut short an
answer whose body it fails to read, and W2.21 bounds a lookup of the
proxy's name by the call's deadline in python, java, swift and perl.
W2.23 has a registration that settles while the link closes post what
waited for its instance before it ends that session, in all thirteen.
W2.24 has each link try the addresses of the proxy's name in turn.
W7.2 has a session follow its instance's policy through the proxy's
long-poll, in typescript and javascript first, then in go, python,
ruby and java, then in swift, dart, csharp, elixir and rust, then in
perl and lua (§2).
The wire is [`station.md`](./station.md) §8, and the
daemon that serves it is [`proxy/`](../../proxy/README.md).
This note records what the design leaves to each library: the
timeouts, the session bookkeeping, how errors and responses map, and
the gaps the wire leaves open.

## 1. Which proxy, and whether to wait for it

`proxy` takes the values §2.1 names:

| value | discovery | when it is not attached |
|---|---|---|
| `off` | none | solo, and no warning |
| `auto`, the default | `VOXGIG_STATION_URL`, else `http://127.0.0.1:8299` | solo, with one `station` warning naming the cause |
| a URL | that URL | as `auto` |
| `require` | as `auto` | every operation fails `station_no_proxy` |

The token is `~/.voxgig/station/token`. A missing token file means no
proxy has ever run for this user, so the library goes solo at once,
without probing, and the warning names `not found`. That keeps an
unproxied machine exactly as fast as it was, with its warning at
construction, as before. Under `require` the library still probes again
as §6 says, reading the file anew each time, so a proxy started later
is found.

With a token, the probe runs in the background (§2.1: `open()` never
blocks). It is one `GET /v1/health?nonce=<32 random bytes, hex>`,
bounded at 1 second to the end of its answer, and it carries no token, since the proxy has not
proved itself yet. The answer must carry
`Station-Proof: hex(HMAC-SHA256(token, nonce))`: 64 lowercase hex
digits, then compared in constant time. Every failure reads as absence,
and the warning names it:

| cause | meaning |
|---|---|
| `not found` | no token file, or nothing answered at the address |
| `auth failed` | the proxy refused the token |
| `proof-of-token failed` | no proof, or the wrong one: something holds the port that does not hold the token |
| `protocol <n> not accepted` | the proxy speaks another wire version |

While the probe is in flight, `auto` sends each operation directly, as
solo does, unless the operation needs the proxy. Two kinds do:
- every operation under `require`;
- every operation of a `resolve: proxy` instance.

Those wait for the probe, and for their instance's registration, at
most 3 seconds in all, then fail `station_no_proxy` with the cause.
A probe that has already failed fails them at once.

perl has no thread to probe on. Its probe, like every exchange its link
has with the proxy, is a socket that never blocks, moved on whenever
the application calls the station, so it stays in flight until a call
finds its answer. A name in the proxy's URL is looked up by a child
process, whose answer the link reads as it reads a socket (§4). perl's
core reads no TLS, so its
link speaks http only, and an `https` URL reads as `not found: perl
attaches over http only`.

swift's link reads and writes HTTP/1.1 itself, over a socket, and
carries no TLS, so an `https` URL reads as `not found: swift attaches
over http only`.

csharp's link speaks HTTP through the BCL's `HttpClient`, on threads
of its own, with a connection per call that ends with the call. Two
.NET defaults are turned off for that: its pool keeps a connection for
reuse even when the call asked to close it, and disposing an answer
first reads up to 2 seconds more of it, which would carry a stalled
answer past its deadline. `HttpClient` speaks TLS, so the link takes an
`https` proxy URL.

elixir's link keeps the probe, the sessions and the event batches in a
process of its own, and sends a forward from the operation's own
process. It reads and writes HTTP/1.1 itself, over `:gen_tcp`, with a
connection per call that ends with the call, and carries no TLS, so an
`https` URL reads as `not found: elixir attaches over http only`.

rust's link keeps the probe, the sessions and the event batches on
threads of its own, behind one lock, and sends a forward from the
operation's own thread. The station stays on the thread that opened
it, so a cause the link falls solo for is warned of at the station's
next call: an operation, `events()`, `status()` or `close()`. The link
reads and writes HTTP/1.1 itself, over `std::net::TcpStream`, with a
connection per call that ends with the call, and carries no TLS, so an
`https` URL reads as `not found: rust attaches over http only`.

lua's link has no thread either. As perl's does, it moves every
exchange with the proxy on whenever the application calls the station,
each a luasocket connection that never blocks. Only a lookup of a name
in the proxy's URL blocks, and it has no bound (§4). luasocket reads
no TLS, so an `https` URL
reads as `not found: lua attaches over http only`. luasocket is the one
dependency attaching takes, and the lua SDK's own fetcher takes it, so
a station without it runs solo, naming `not found: lua attaches with
luasocket, which is not installed`.

## 2. Sessions

The proxy keys a session by instance, so the library registers each
bound instance once it is attached:

```
POST /v1/register
{ "descriptor": <the instance's descriptor>,
  "process": { "pid": <pid>, "lang": "<port>", "app": "<name>" },
  "instance": "<ref>" }
→ { "session": "<id>", "binding": { "state", "capture", "resolve",
    "ttlSeconds", "version"?, "carries"?, "hosts"?, "secret"?,
    "grant"?, "grantTtlSeconds"? } }
```

`carries` lists what a forward may hold beyond a text body and header
credentials: `url`, a credential in the URL query (§4), and `body`, a
body of bytes. A binding without it carries neither, as a proxy from
before W5.10 does. It is in the binding rather than in health because
a renewal can bring another proxy's answer, so the library reads it
again at each attempt of an operation.

`app` names the application for `status`: the `name` in the nearest
`package.json` up from the application root, the folder `open()`
searches for `station.json`, without leaving its repository; else the
file name of the main script.

An instance bound before the probe finishes registers when it does.
`instance` is the declared instance, which the proxy's own config names.
A `create()` clone runs under its own ref, such as `acme$1`, but
registers as the instance it was made from, such as `acme$prod`. A
session lives while traffic or events touch it, 5 minutes by default.
The library sends a heartbeat, an empty events batch, for each session
every third of the shortest `ttlSeconds` it holds, and at least once a
minute. perl and lua send a heartbeat, and an events batch (§3), at the
first call to the station after it falls due, so a process that stops
calling lets its sessions lapse, and its next call registers again. dart keeps
the heartbeat's clock in an isolate of its own, whose port leaves the
application's isolate free to end, as Node's unreferenced timer does.
elixir's link times the heartbeat with a message to its own process,
and no process holds the VM open: the `elixir` command halts once its
script has run. rust's link times the heartbeat and the batches on a
thread of its own, which ends once the station lets go of the link,
and holds no program open.

A grant renews only by re-registering (§3.4). The library re-registers
before an R2 operation once two thirds of `grantTtlSeconds` have
passed, and once more when the proxy answers `station_grant_expired`.
Re-registering ends the old session with `DELETE /v1/session`.

**Following the policy.** `version` is the instance's policy version
when the binding was made. An approval moves it, and so does a
revocation (`proxy/README.md`). While a session lives, the library
holds `GET /v1/policy/<instance>?version=<version>` open for it, the
instance percent-encoded. The proxy answers once the version moves,
after holding the poll 25 seconds with the version unchanged, or at
once as it begins to stop.
- **An answer at another version** registers the instance again,
  which ends the old session and brings the binding the policy now
  gives, with a grant where one is due. The new session polls from
  its own version. So an approval reaches a running application before
  its next operation, and `status()` shows the state the proxy holds.
  A registration is settled once it publishes its session, so an
  answer that comes before it has returned registers afresh rather
  than joining it.
- **An answer at the same version** polls again.
- **A poll that fails**, refused, cut short or unanswered after 35
  seconds, is started again by the next heartbeat. A proxy that has
  gone is not polled in a loop, and a proxy that holds a poll longer
  than 35 seconds is followed at the heartbeat's pace.

A binding without `version`, from a proxy before W7.2, starts no poll,
and R2's renewal at an operation that finds no grant still brings an
approval then. A poll holds no program open, as the heartbeat does
not. `close()` and losing the proxy end every poll, and none starts
once `close()` has begun. A poll does not keep its link: in swift and
rust, whose links can be let go without `close()`, one let go ends its
polls. perl and lua read a poll's answer as they send their heartbeat,
at the first call to the station after it comes, so an answer read as
an operation begins registers the instance before the operation goes.

`close()` flushes the events still queued, those queued behind a
batch in flight included, and ends every session, one that registers
while it closes included, at most 1 second in all. A registration that
settles while it closes posts the events that waited for its instance
under the session it made, then ends that session. No timer starts
once it has begun, so an event queued after its last flush is not
sent. It returns a promise for that work. The solo part of close still
happens at once, so a caller that does not await it sees what it saw
before.

## 3. Events

Every event the ring takes is also queued for the proxy, and a batch
goes within 250 milliseconds as NDJSON to `POST /v1/events`. An event
naming an instance goes under that instance's session, and a
station-wide one under any live session. With no session yet, events
wait in a queue of 1,000 that drops the oldest and counts the drops
in `status()`. A failed batch is dropped and counted too: events never
fail or delay an operation (§14). The canonical's batch timer is
unreferenced, so a program that ends without `close()` drops what is
still queued. csharp's timer and threads are background ones, so such
a program drops it too, and so does elixir's, whose link ends when the
VM halts, or when the process that owns station's state table ends,
and rust's, whose threads end with the program.
dart's is an ordinary timer, as a Dart timer
cannot be unreferenced, so such a program sends its last batch before
it ends.

## 4. The envelope

An operation sends through the proxy when four things hold:
- the SDK is live, since mock and test transports never leave the
  process;
- the proxy is attached;
- the instance is registered;
- nothing in §6 keeps it direct.

```
POST /v1/forward
Station-Session: <id>         Station-Plugin: <ref>
Station-Corr: <corr>          Station-Grant: <grant>      (R2 only)
Station-Redact: <names>       (R1 only)
Station-Credential: <value>   (R1, a credential in the URL query)
{ "url", "method", "headers", "body" }
```

The envelope's `method` is the request's in upper case, and `GET`
where the request names none or an empty one. A header's value that is
not text travels as JavaScript's `String(value)` gives it, a list as a
list of such texts, and a header with no value stays behind
(`envelope#request-headers-as-text`).

**R1, `resolve: library`.** The library resolves the secret and places
it in the envelope's headers, as it does before sending directly.
`Station-Redact` names each header the value went into, so the proxy
can scrub the exchange it captures (§15). The names are in lower case,
each once, sorted, and joined by `, `. The proxy reads them in any
case, so this is not for the proxy: one spelling keeps the ports
alike.

A credential the API takes in the URL query is not placed there. The
envelope's URL keeps the placeholder, and `Station-Credential` carries
the value, written as `substitute` writes a query value: every byte
outside RFC 3986's unreserved set as upper-case `%XX`. The proxy
places it in the query as it sends, so the URL it captures never held
the value, and holds it transiently to scrub an echo, as it holds the
headers `Station-Redact` names. It refuses `station_forward_invalid`
when the header is not in that form, appears twice, comes with
`Station-Grant`, or the URL's query holds no placeholder. Only a proxy
whose binding carries `url` gets the header.

**R2, `resolve: proxy`.** The library never runs the chain for the
instance. The placeholder rides in the envelope, `Station-Grant`
carries the grant, and the proxy swaps the credential in on the
outbound hop, in headers and, where its binding carries `url`, in the
URL query. It writes a query value encoded as above. Only when it
placed the value nowhere else does it place it where the descriptor's
`auth` says, as the SDK would and only where that place is empty: a
header under its name, `Authorization` by default, with the prefix; or
the raw value in a query parameter or a cookie, after any the request
already carries. Without an attached proxy the operation fails
`station_no_proxy` and never falls back to the chain (§14). It fails
the same way when the proxy issued no grant, because the instance is
pending approval or the proxy's own config does not resolve it. Grants
come only with a registration, so the library first registers once
more: an approval given since then takes effect at that operation.
`warm()` runs no chain for an R2 instance either; it counts one warm
when the proxy holds a grant for it.

**The body.** A string, `URLSearchParams`, and bytes that are UTF-8
travel as a JSON string, a leading byte order mark kept. Other bytes
travel as `{ "base64": "<standard, padded>" }` to a proxy whose
binding carries `body`, and the proxy refuses any other shape, or
base64 that is not in canonical form, as `station_forward_invalid`. A
`Blob` is read into bytes before the first attempt. The proxy's
32 MB limit is the envelope's, so a body carried as base64 holds about
24 MB. A stream is not carried: reading it would consume what a direct
send needs.

Fetch infers a `Content-Type` from some bodies, and an envelope
carries only headers. So the library adds the type fetch would:
`text/plain;charset=UTF-8` for a string,
`application/x-www-form-urlencoded;charset=UTF-8` for `URLSearchParams`,
and a `Blob`'s own type where it has one.
It never overrides a type the request already has. Go's `net/http`,
the `http.client` a py SDK sends through, and the `HttpClient` a java
SDK sends through infer no type, so go, python and java add none. The `Net::HTTP` an rb SDK sends through gives a body
sent without a type `application/x-www-form-urlencoded`, and a POST,
PUT or PATCH with no body an empty one, so ruby adds that type to
both. The `HTTP::Tiny` a perl SDK sends through gives a body that is
not empty `application/octet-stream`, so perl adds that type to such a
body. A swift SDK's fetcher sends a body of text as `application/json`,
and the `URLSession` it sends through gives the bytes of a POST sent
without a type `application/x-www-form-urlencoded`, so swift adds those.
That is `URLSession` on Linux; Darwin's is not tested. A dart SDK's
fetcher gives every body `application/json`, so dart adds that type to
a body sent without one. A csharp SDK's fetcher sends text as
`StringContent`, typed `application/json; charset=utf-8`, and bytes
with no type, so csharp adds that type to text sent without one. An
elixir SDK's fetcher types every body `application/json`, and sends one
only with a POST, PUT, PATCH or DELETE, so elixir adds that type to a
body sent without one, and drops the body of any other method. A rust
SDK's fetcher, `ureq`, adds no type to a body sent without one, so
rust adds none, and nor does lua, as a lua SDK sends through luasocket,
which adds none either.

The answer's `Station-Status` becomes the response status, and each
`Station-Up-<name>` header becomes `<name>`, repeats kept. The body is
the proxy's body, streamed. go and python stream only a `raw` answer
under 400, as their SDKs' fetchers hand one on unread, and java and
csharp only a `raw` success under 300, as theirs do; each reads any
other whole, and csharp decodes a whole answer's text as the
`HttpContent` its SDK reads through does. ruby streams a `raw` answer
under 400 that has a body, though its SDK's fetcher reads every body
whole, as the raw codec reads an IO and counts the bytes as it reads
them. perl reads every answer whole, as `HTTP::Tiny` does,
and swift reads every forwarded answer whole, since a swift adapter
builds the SDK's response from a status, the headers and the bytes. dart
reads every forwarded answer whole too, and shapes it as a dart SDK's
fetcher shapes the answer it reads, which is always whole. elixir reads
every forwarded answer whole as well, and shapes it as an elixir SDK's
fetcher shapes an answer it reads whole: the body decoded by its
`Content-Encoding`, the header names in lower case, a repeated one
keeping its last value, and the text read as JSON by that fetcher's
own reader. That fetcher streams the body of a file it reads, which the
link reads whole. rust reads every forwarded answer whole too, and its
adapter shapes it as a rust SDK's fetcher shapes the answer it reads:
the body decoded by its `Content-Encoding`, gzip, x-gzip, or deflate
with or without zlib's wrapper, its text read as UTF-8 with malformed
bytes replaced, within `ureq`'s 10 MB bound on text, the header names
in lower case, a repeated one keeping its first value, and the text
read as JSON by that fetcher's own reader. A `raw` answer is decoded
from gzip, read to one byte past `maxBuffer` and not at all past a
declared length beyond it, unless it is a file, and handed on as text
where it is UTF-8 and as bytes where it is not; sdkgen 4.73's SDK reads
a file it would have streamed from those bytes. lua reads every
forwarded answer whole too, and shapes it as a lua SDK's fetcher shapes
the answer it reads: the body decoded by its `Content-Encoding`, gzip,
x-gzip, or deflate with or without zlib's wrapper, the header names in
lower case, a repeated one joined with a comma, as luasocket joins it,
and the text read as JSON by dkjson where the SDK has it. A call that
reads a stream gets the ltn12 source that fetcher gives, over the bytes
as relayed, undecoded, as the fetcher decodes no stream. The SDK sees
a response that looks as though it had come straight from the API. A
status that carries no body, such as 204 or 304, gets an empty one, in
the shape the SDK's own fetcher gives it. Where the port streams the
answer, it is the empty stream that fetcher gives: `fetch`'s `Response`
with a null body in typescript and javascript, `http.NoBody` in go, an
empty `BytesIO` in python, and an empty `InputStream` in java and
`Stream` in csharp. Read whole, it is empty text, but in ruby, whose
SDK's `Net::HTTP` reads no body for a 204, a 205 or a 304, it is a
`nil` body with a `json` that answers `nil`, and in perl it is `undef`
for a 204 or a 304, as `HTTP::Tiny` leaves each. A status that is not
digits alone, or is outside 200 to 599, cannot be carried, and the
operation fails as a direct send would when the API's
answer is lost. An answer with no `Station-Status` is the proxy's own:
its error body is mapped as §5 says, and an answer with neither is not
the proxy speaking, so the library detaches as for no answer.

A body the daemon fails to read from the API, one that ends before
its declared length or does not decode, cannot change a status
already sent, so the daemon cuts the answer short: it ends the
chunked body without its last chunk. A link reads that as any answer
cut short, so the operation fails as a direct read of that body
fails, and the link stays attached, as the proxy answered. The
daemon's capture of the exchange says why, in its `reason`.

A forward is bounded at 35 seconds until its headers arrive, since the
body it streams may run longer. Every answer the library reads whole is
bounded to its last byte: the proxy's own answer to a forward, the
probe, a registration, an events batch and the end of a session. A far
end that sends headers and then stalls cannot hold an operation, or the
process, past its bound.

Each bound covers the lookup of a name in the proxy's URL too. The
system resolver takes no deadline, so python's, java's, swift's and
rust's links look a name up on a thread of their own, and perl's in a
child process, and wait for it only as long as the bound has left. The
others hand the bound to the call that looks the name up, or end the
call at its bound without waiting for the lookup. lua's cannot:
luasocket's lookup blocks, and Lua has no thread or child process to
move it to, so a name in a lua station's proxy URL holds the process
for as long as the system's resolver takes. An address, as the default
`127.0.0.1` is, needs no lookup in any port.

A link tries the addresses a name has in turn, in the order the
resolver gives them, until one connects or the bound passes. One that
refuses, or that the machine cannot reach, as `::1` is on a machine
without IPv6, is passed over, so `localhost` reaches a daemon
listening on `127.0.0.1` alone whichever address it resolves to
first. typescript's and javascript's links leave this to Node's
`autoSelectFamily`, on by default since Node 20, so an application
that turns it off for the process turns it off for the link. elixir's
tries a name's IPv4 addresses first, then its IPv6 ones.

The library keeps its own policy checks in front of the envelope.
`mode`, `hosts` and the redirect rule refuse before anything is sent,
so a proxy without the profile cannot widen what the library allows.

## 5. Errors from the proxy

The library's catalog is closed (§14), so every code the proxy answers
with maps onto it:

| the proxy answers | the library does |
|---|---|
| a catalog code: `station_host_allow`, `station_blocked`, `station_body_limit`, `station_secret_*`, `station_protocol` | raises it as a `StationError` with the proxy's message |
| `station_grant_expired` | re-registers and sends once more, then raises it |
| `station_no_session` | re-registers and sends once more |
| `station_upstream` | raises the transport error a direct send would have: the API did not answer |
| `station_forward_invalid`, `station_register_invalid` | raises `station_protocol`: the proxy refused a request this library built |
| `station_token_allow`, `station_origin_allow`, `station_no_route`, or no answer | detaches, as §6 says |

## 6. Losing the proxy

A proxy that stops answering detaches the library, with one warning.
The operation in hand then continues according to its instance.
- **R1 and keyless instances** send it directly, but only when it never
  reached the proxy, such as a refused connection. An operation the
  proxy may have sent upstream is not sent twice, so it fails as a
  direct send would.
- **R2 instances, and every instance under `require`,** fail
  `station_no_proxy`.

Any operation after the loss starts a probe in the background, with
backoff from 1 second up to 30. The operation itself does not wait for
the probe. A probe that fails doubles the wait before the next one, and
each probe reads the token file again, so a proxy that restarts with a
new token is found. Reattaching registers every instance anew (§3.4).

Cancelling is not losing. An operation whose caller aborts its signal
rejects with the caller's own reason, as a direct send would, and the
link and its sessions stay as they were. A csharp SDK cancels through
the `CancellationToken` it passes as `signal`. A dart SDK cannot cancel
a request, so dart has no such case. An elixir SDK's `signal` is a
function of no arguments, which the link asks every 50 milliseconds
while a forward waits; once it answers `true`, the link ends the call,
and the SDK fails the operation `request_aborted`, as it fails a direct
send its signal cancels. A rust SDK checks its signal itself, before
its transport runs and once it returns, and its own fetcher runs to
its end in between, so the link needs none: an operation through the
proxy cancels where a direct one does. A lua SDK's fetcher asks its
`signal`, a function, only while a stream it reads stalls, so lua's
link asks it only while a forward that reads a stream waits: once it
answers `true`, the link ends the call, and the operation fails
`request aborted`, as the fetcher fails it. A forward read whole waits
out its signal, as the fetcher's whole read does.

## 7. Gaps the wire does not close

Each is recorded, and each fails safe rather than leaking.

1. **A credential in the URL, past a proxy that does not carry `url`.**
   sdkgen's auth model puts the key in a query parameter for some APIs
   (§5.3), and §4 carries it to a proxy that says so. A proxy from
   before W5.10 says nothing: under R1, `Station-Redact` names only
   headers, and that proxy captures the URL as it sends it; under R2,
   it swaps the placeholder in headers only. So against such a proxy
   an R1 operation whose credential lands in the URL goes directly,
   with a warning, and fails `station_no_proxy` under `require`. An R2
   instance whose placeholder is in the URL fails `station_no_proxy`,
   naming the gap.
2. **A body that is neither text nor bytes, or bytes past a proxy that
   does not carry `body`.** A stream is the one an SDK sends, and §4
   says why it stays out. It goes directly, with a warning, and fails
   `station_no_proxy` under `require` or R2.
3. **The unix socket.** §8.1 makes it optional. typescript,
   javascript, go, python, ruby, java, perl, swift, dart, csharp,
   elixir, rust and lua probe TCP only. The daemon listens on it, and
   its CLI tries it first.
4. **An adapter that cannot hand its request over.** A swift library
   builds no SDK response of its own: the generated adapter hands it a
   function that does, beside the body it sends. An adapter generated
   before W5.8 hands over neither, so its operations go directly, with
   a warning, and fail `station_no_proxy` under `require` or R2.
   A rust adapter generated before W5.8 asks the library only for the
   plan of a direct send, so the same holds for it. Generating the SDK
   again closes it.

## 8. What the tests hold

- **A fake proxy.** typescript's `attach` suite, and javascript's,
  go's, python's, ruby's, java's, perl's, swift's, dart's, csharp's,
  elixir's, rust's and lua's ports of it, start an in-process proxy that speaks protocol 1 and
  records what it receives, but for lua's, which runs as a child
  process, as Lua has no thread to serve one on. The suites pin:
  - the handshake and every degrade cause;
  - `require`'s wait;
  - registration, the heartbeat and the event batches;
  - the envelope for R1 and R2, with `Station-Redact`,
    `Station-Credential` and `Station-Grant`;
  - a body of bytes, a `Blob`, and a stream;
  - a renewal whose binding carries less than the one before;
  - the response mapping;
  - the error mapping;
  - losing and reattaching the proxy;
  - the policy poll: its version, an answer that moves it, one that does
    not, one refused or cut short, the heartbeat that starts it again,
    and that it ends with `close()`, a renewal and a lost proxy, and, in
    perl and lua, with a session the proxy has forgotten, and holds no
    program open, which go's goroutines, ruby's, swift's and rust's
    threads and elixir's processes cannot; in python and ruby, whose
    suites can hold a registering worker, an answer at another version
    that comes before the registration has returned. go's fake cuts a
    poll short after its headers, as Go's transport sends a request
    again when a reused connection closes before any answer, and
    csharp's resets the connection, as .NET's sends a request with no
    body again when one closes cleanly before any answer. dart holds
    each poll in an isolate of its own, which a stop asks to close its
    socket, as a killed isolate keeps its sockets open. A station's
    `close()` in rust lets its link go, which ends its polls too, so
    rust's suite also closes a link it keeps, and lets one go, and
    swift's lets a station go while its poll is held;
  - a stalled answer, a caller's cancellation (not in dart, whose SDKs
    cannot cancel a request, nor in rust, whose SDKs cancel around the
    transport), an IPv6 address, the
    backoff after a failed reprobe, and a token file written after
    construction;
  - `close()`.
- **The real daemon.** A second suite, in all thirteen ports, runs against the daemon in
  `proxy/` when it is built. It forwards to a local API and reads the
  captured exchange back from `/v1/traffic`: once with a credential in
  a header, and once with one in the URL query and a body of bytes. It
  skips, naming the reason, when the binary is absent.
- **The testkit.** The same suite starts the daemon as
  `voxgig-station testkit` ([`station-testkit.md`](./station-testkit.md)),
  whose upstream is a transcript and whose clock moves only when the
  test moves it. An R2 operation goes; the clock passes the grant's
  lifetime; the next send meets `station_grant_expired`, the library
  registers again, and the operation goes once more. Both exchanges
  are used, nothing goes unmatched, and no capture holds the secret.
  An R2 instance registers while pending, and the approval reaches the
  running station through its poll: it registers again before any
  operation, and the operation goes with the grant that registration
  brought. A revocation then registers it again under the approval
  that stays.
- **The corpus.** The `degrade`, `envelope` and `redact` sections pin
  the decisions above as data, so every port that attaches runs the
  same cases (`spec/README.md`). A port that does not attach yet pins
  the three as pending, with its reason.
