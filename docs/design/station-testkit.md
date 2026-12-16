# The testkit: the proxy in deterministic mode

**Status:** W5.3. `voxgig-station testkit` serves the daemon in
[`proxy/`](../../proxy/README.md) with a clock that moves only when a
test moves it, and upstreams answered from a transcript. typescript's,
javascript's, go's, python's and ruby's daemon suites run against it,
the last three since W5.8. The design is [`station.md`](./station.md) §13,
which makes the testkit the way every library tests attachment,
forward, grants and degradation without a real network.

## 1. What it is

The testkit is the daemon `run` starts. The §8 wire, the policy
authority, sessions, grants, captures, tap and the MCP tools all behave
as they do there. Three things differ:

- **The clock.** It starts at a fixed time and moves only when a test
  advances it. Session and grant lifetimes read it, and so do capture
  times, durations, approval times, `uptime` and `station_traffic`'s
  `since`.
- **The upstream.** Every request the daemon would send to an API, from
  `/v1/forward`, `station_call` or `station_replay`, is answered from a
  transcript. Nothing leaves the machine.
- **The control routes.** `/v1/testkit` reads the clock and the
  transcript's state, advances the clock and replaces the transcript.
  No other mode serves them.

Approvals live in memory unless `--state-file` names a file, so each run
starts with none.

## 2. Starting it

```
$ voxgig-station testkit --config station.json --transcript transcript.json --session-ttl 1h
{"url":"http://127.0.0.1:41733","tokenFile":"/home/me/.voxgig/station/token"}
```

- It listens on `127.0.0.1:0` unless `--listen` or `VOXGIG_STATION_URL`
  names an address, so the kernel chooses a port and suites can run side
  by side.
- The first line on stdout is JSON: the URL to attach to and the token
  file. Logs go to stderr.
- It takes every flag `run` takes, and two of its own: `--transcript`, a
  file, and `--clock`, the start time in RFC 3339, by default
  `2026-01-01T00:00:00Z`. Without a transcript it starts with no
  exchanges, and `PUT /v1/testkit/transcript` loads one.
- It takes flags only.
- The token file is the one `run` uses, `~/.voxgig/station/token`,
  unless `--token-file` names another. A suite sets `HOME` to a scratch
  directory, which keeps both the token and the library's discovery
  away from a developer's own daemon.

## 3. The transcript

```json
{
  "transcript": 1,
  "exchanges": [
    {
      "name": "load",
      "request": {
        "method": "GET",
        "url": "https://api.acme.test/planet/p1",
        "headers": { "authorization": "Bearer test-key", "x-debug": null }
      },
      "response": {
        "status": 200,
        "headers": { "content-type": "application/json", "set-cookie": ["a=1", "b=2"] },
        "body": "{\"id\":\"p1\"}"
      }
    },
    {
      "name": "down",
      "request": { "method": "GET", "url": "https://api.acme.test/planet/p2" },
      "response": { "error": "connection refused" }
    }
  ]
}
```

It is read strictly. An unknown field, data after the object, and a
`transcript` other than `1` are each refused, at startup by the verb and
over the wire as `station_testkit_invalid`.

A request names what it must match:

| field | matches |
|---|---|
| `method` | required; compared without regard to case |
| `url` | required, an absolute `http` or `https` URL; compared exactly, in the form Go's URL parser writes it back |
| `headers` | optional; each named header must carry the value given, and `null` means it must be absent. Headers the transcript does not name are not compared. Names are compared without regard to case, and naming one twice in two spellings is refused. A header sent more than once matches its values joined with `", "`. `host` matches the request's host |
| `body` or `body64` | optional; byte for byte when given, `body64` in base64 |

The request is the one the upstream would see: the credential the daemon
placed is in it, so a header or query value a grant fills carries the
value the station's providers hold. A testkit's providers hold test
values (see §6).

A response is one of two things:

- **An answer:** `status`, by default `200`, between `100` and `599`;
  `headers`, each a string or a list of strings; and `body` or
  `body64`.
- **A failure:** `error`, standing alone. The daemon reports it as it
  reports an unreachable host: `502 station_upstream`, the message
  carrying `testkit: ` and the text.

## 4. Matching

A request is answered by the first exchange, in transcript order, that
is unused and matches. Each exchange answers once, so a test that sends
the same request twice writes it twice, and the two may answer
differently. Matching runs under one lock, so concurrent requests each
take their own exchange.

A request no exchange matches fails as an unreachable host does, with
the message `testkit: no unused exchange in the transcript matches the
request`, and counts in `unmatched`. A test ends by reading the state:
every exchange `used`, and `unmatched` zero.

## 5. The control routes

Each needs the bearer token and `Station-Protocol: 1`, like every
endpoint but `/v1/health`. Outside testkit mode each answers
`404 station_no_route`.

| route | does |
|---|---|
| `GET /v1/testkit` | `{clock, exchanges: [{name, used}], unmatched}` |
| `POST /v1/testkit/clock` | `{"advance": "16m"}` moves the clock forward by a duration in Go's syntax, and answers `{clock}`; a negative duration is refused |
| `PUT /v1/testkit/transcript` | the body is a transcript; it replaces the one loaded, every exchange starts unused and `unmatched` at zero, and the clock keeps its time. Answers the state as `GET` does |

`GET /v1/status` carries the same state under `testkit`. The clock is
written in RFC 3339 in UTC, with fractions of a second when it has any.

A malformed body or transcript is `400 station_testkit_invalid`, and a
transcript over 32MB is `413 station_body_limit`. `station_testkit_invalid`
is a candidate code like the proxy's other eight: it never reaches a
library's `err.code`.

## 6. What the testkit leaves real

- **Waits.** The policy long-poll waits up to `--poll-timeout` in real
  time, so a test that reaches it sets it short. `--upstream-timeout`
  stays a real-time bound too, which a transcript, answering at once,
  never reaches.
- **Identifiers.** Session ids and grant tokens stay random. A test
  reads them from the answers that carry them.
- **The token file.** It is written where it would be, and read by the
  library from there.
- **sekreto's stores.** The testkit answers the daemon's requests to
  APIs, not a provider's requests to a vault. A testkit's
  `station.json` resolves secrets from `memory` or `env` providers.

## 7. How a library's suite uses it

typescript's daemon suite, and javascript's port of it, do this:

1. Write a `station.json` for the daemon, with a `memory` provider and a
   policy naming the API's host, and a transcript of two exchanges that
   answer `first` and `second`.
2. Start `voxgig-station testkit --config … --transcript … --session-ttl 1h`
   with `HOME` set to a scratch directory, and read the stdout line.
3. Approve the instance: `POST /v1/approve/acme`.
4. Attach a `Station` with `resolve: proxy` to the URL the line names,
   and send. The answer is `first`.
5. Advance the clock by 16 minutes, past the grant's 15. The next send
   meets `station_grant_expired`, the library renews by registering
   again, and the retry answers `second`.
6. Read the state: both exchanges used, nothing unmatched, a new
   session, and two captures, neither holding the secret.

## 8. What the tests hold

- `proxy/internal/daemon/testkit_test.go`: the transcript's strict
  reading; matching, field by field, and the first unused match; a
  forward, a `station_call` and a `station_replay` answered from the
  transcript, a miss counted, and a failure reported as
  `station_upstream`; a grant expired by the clock; the control routes
  and their refusals; and every duration read from the daemon's clock.
- `proxy/cmd/voxgig-station/testkit_test.go`: the verb's stdout line, a
  port the kernel chose, `--clock`, and approvals kept in memory.
- `typescript/test/attach-daemon.test.ts` and
  `javascript/test/attach-daemon.test.js`: the renewal in §7, against
  the built binary; each skips, naming the reason, when it is absent.
