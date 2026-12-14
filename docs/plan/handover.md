# Handover

Written on 2026-12-14, at `main` `679665a`, by a session whose
container was replaced in the middle of an item. Read it beside
[`status.md`](status.md), which is dated 2026-12-10. This file says
what has moved since that snapshot, and carries the one item that was
under way when its work was lost. Delete it once W2.19 has merged and
`status.md` has been refreshed (rule 5 in the [README](README.md)).


## Where things stand

- **Nothing is open.** Every pull request of the last session is
  merged. The branch `claude/bold-newton-4of9bo` stands at `a5ab22a`,
  which `main` merged as `679665a` (voxgig/station#165, W2.18).
- **W2.19 was under way, and its work is lost.** The change was
  written in typescript, javascript, go, python, ruby and java, with
  each port's suite passing, and begun in swift, when the container
  was replaced. None of it was committed, so none of it reached
  GitHub, and its row in `progress.md` is rightly `NOT STARTED`. The
  W2.19 section below records it closely enough to write again.
- **Two upstream facts moved after the snapshot.** Both are in the
  next section. `upstream.md` now records the plugin release, and
  `status.md`, which is older than both, points here.


## What moved since 2026-12-10

| what | evidence | what it changes here |
|---|---|---|
| plugin released 0.3.0, on 2026-12-12 | The owner merged voxgig/plugin#46 (`99e6711`). voxgig/plugin#47 applied its swift patch and removed its `patch/` (`cb3510c`), and voxgig/plugin#48 released (`2202a61`). npm has `@voxgig/plugin` and `@voxgig/plugin-js` at 0.3.0, and the tags `typescript/v0.3.0` and `go/v0.3.0` are pushed. | `plugin-8` is released, so **W8.7 can start**: typescript moves from `^0.2.0` to `^0.3.0` and takes its option ladder from `resolveoptions`. The plugin#46 row under "Blocked on a human" is done. go still pins `v0.2.0`. |
| sdkgen 4.62.0 carries voxgig/sdkgen#605 and voxgig/sdkgen#614 | voxgig/sdkgen#605 merged as `125259c` and was first released in v4.61.0. voxgig/sdkgen#614 merged as `e86dd92` and was first released in v4.62.0. npm's latest is 4.73.0. | W3.2 takes effect in SDKs generated on 4.62.0 or later. The sentence in `status.md` that says sdkgen's latest, 4.60.0, carries neither is stale. |
| Two P2 threads on voxgig/station#164 are still open | They sit on `csharp/src/ProxyLink.cs`, at line 789 (the flush) and line 429 (the timers). Each has a reply saying that a following pull request carries the fix. | Resolve both once W2.19 merges. |


## W2.19: the link's flush, its close, and an empty raw success

The review of W5.8's csharp part (voxgig/station#164) found it. Its
row in `progress.md` states the three gaps and reads each port's
fetcher. This section is how the lost change answered them, against
the same `main`, so the line numbers here still hold.

### The canonical

Five changes, all in `typescript/src/attach.ts`:

1. A field: `private closing = false`.
2. `close()` sets `this.closing = true` before `this.stopTimers()`.
   Its work becomes the following, still raced against `CLOSE_WAIT`:

   ```ts
   await this.flush()
   // A registration still in flight ends its own session.
   await Promise.all([
     ...Array.from(this.sessions.values()).map((s) => this.end(s.id)),
     ...Array.from(this.registering.values()),
   ])
   ```

3. `register()` ends the session the proxy has just made when the
   link is no longer attached or is closing, where it now only
   returns `null`:

   ```ts
   if ('attached' !== this.state || this.closing) {
     await this.end(s.id)
     return null
   }
   ```

4. `scheduleFlush()` returns early on `this.closing` too, so an event
   queued after the close's last flush is not sent.
5. `flush()` waits out a batch in flight, then sends what remains:

   ```ts
   private async flush(): Promise<void> {
     // What was queued behind a batch in flight goes once that batch settles.
     while (null != this.flushing) { await this.flushing }
     this.flushing = this.sendQueued().finally(() => { this.flushing = null })
     return this.flushing
   }
   ```

`startBeat()` needs no check of its own, since every path to it
passes one of the checks above. The threaded ports add a sixth
change: `probeOnce` returns false once the link is closing. No test
can schedule that window, so its mutation survives in every threaded
port. That is expected, and the pull request says so.

### The ports

The same changes, each in the port's own locking. A threaded port
cannot end the orphaned session under its lock, so it ends it after
unlocking. Java's `register` and `flush` are the pattern:

```java
Session s = null;
lock.lock();
try {
  if (200 != reply.status || !(id instanceof String)) { /* as before */ return null; }
  if ("attached".equals(state) && !closing) {
    s = new Session(/* as before */);
    sessions.put(ref, s);
    startBeatLocked();
    scheduleFlushLocked();
  }
} finally {
  unlock();
}
if (null == s) {
  end((String) id);
}
return s;
```

```java
// What was queued behind a batch in flight goes once that batch settles.
private void flush() {
  CompletableFuture<Void> mine = new CompletableFuture<>();
  CompletableFuture<Void> current;
  do {
    lock.lock();
    try {
      current = flushing;
      if (null == current) {
        flushing = mine;
      }
    } finally {
      unlock();
    }
    if (null != current) {
      settled(current);
    }
  } while (null != current);
  // as before
}
```

| port | file | how it takes the change | state when lost |
|---|---|---|---|
| javascript | `javascript/src/attach.js` | The canonical's mirror. | written, suite passing |
| go | `go/station/proxylink.go` | A `closing` field. `register` keeps the orphan's id under the lock and ends it in a deferred function after unlocking. `close` copies `link.registering` after the flush and waits on each one. The flush loops `for nil != link.flushing`, waiting and relocking. | written; `make test` and the race detector pass |
| python | `python/voxgig_station/proxylink.py` | `_closing`. `close`'s `finish()` copies `self._registering.values()` under the lock after `_flush()`, ends each session, and waits on each copy. `_register` decides `orphan` under the lock and calls `self._end(sid)` outside it. `_flush` loops until it finds no batch in flight. | written; attach 44 OK, full 211 OK |
| ruby | `ruby/lib/voxgig_station/proxylink.rb` | `@closing`. `register`'s `locked` block answers `nil` when `'attached' != @state \|\| @closing`, and `end_session(sid)` follows outside it. `close` copies `@registering.values` and waits on each one. `flush` loops on `Pending#wait`. | written; attach 48 runs, `make test` 0 failures |
| java | `java/src/com/voxgig/station/ProxyLink.java` | As above. `close` copies `registering.values()` under the lock, ends each session, then calls `settled` on each copy. | written; attach 68 passed, `make test` passed |
| swift | `swift/Sources/VoxgigStation/ProxyLink.swift` | `closing`. `register`'s `locked` returns `(Session?, String?)`, so the orphan's id is ended outside the lock. `close` copies `registering.values` and waits on each one. The flush is `while let current = locked({ ... }) { _ = current.wait() }`. | link edited, never built; kit and tests not begun |
| dart | `dart/lib/src/proxylink.dart` | `_flush` is at line 448. dart's link runs on the event loop, as the canonical's does, so it takes the canonical's five changes and no probe check. | not begun |
| csharp | `csharp/src/ProxyLink.cs` | `Flush` is at line 785. Its link runs on background threads, so it takes the probe check too. | not begun |
| perl | `perl/lib/Voxgig/Station/ProxyLink.pm` | perl's link has no thread, so neither the flush gap nor the close gap can arise. Only its empty answer changes (below). | not begun |

### The empty raw success

Each link should answer a raw success with no body (a 204 or a 205,
and a 304 where the port streams one) in the shape that its own SDK's
fetcher gives:

| port | its SDK's fetcher | the link |
|---|---|---|
| typescript, javascript | `fetch`'s `Response`, with a null body | already right: `new Response(null, ...)` |
| go | leaves a raw success unread: an `io.Reader`, which is `http.NoBody` when empty, with no `json` | `unread(status, headers, http.NoBody)` when the operation streams, from a new `unread` helper beside `fetched` |
| python | streams every raw success under 400, an empty one included, with no `json` key | `_unread(status, headers, io.BytesIO(b''))`. A raw success that has a body goes through `_unread(..., _RelayedBody(exchange))` too. |
| ruby | reads every body whole, raw included. Net::HTTP reads no body for a 204, a 205 or a 304. | `fetched(status, headers, nil)`, so the body is `nil` and `json` answers `nil`. The lost change kept streaming a raw success that has a body, as the raw codec reads an IO and counts the bytes as it reads them. The row notes that this stream has no counterpart in the fetcher, so the pull request should say which way it goes. |
| java | `Fetcher.java` gives a raw success under 300 as an `InputStream`, with no `json`, and reads a 304 whole | `asStream = streams && status < 300`. An empty answer is `unread(..., InputStream.nullInputStream())` when `asStream` holds, and `fetched(..., new byte[0])` otherwise. |
| swift | gives a raw success as bytes | already right: the link hands the bytes to the adapter's response builder |
| dart | reads every answer whole | already right, as the W2.19 row reads it |
| csharp | gives an empty stream for every raw success | already right, since W2.18 |
| perl | `HTTP::Tiny` gives `undef` for a 204 and `''` for a 205 | gives `''` for both, so a 204 should give `undef` |

### The tests every wire port gains

Each port's fake proxy gains a `delay` hook. It is given a request's
path, its body, and its count on that path from 1, and it answers the
milliseconds to wait before answering. The wait gives way when the
fake stops, so it never holds a stop. A `postedPaths` helper lists, in
order, the paths of the `http` events posted to `/v1/events`.
typescript's fake proxy sits in `typescript/test/attach.test.ts`
itself, beside its `stall` and `hold` options.

Three tests pin the close, named as java's suite named them:

1. **close sends the events queued behind a batch in flight.** Delay
   the `/v1/events` post whose body holds `/one` by 400 ms. Send
   `/one`, wait until that post is seen, send `/two`, then close. The
   posted paths are `/one` and then `/two`.
2. **a session that registers while the link closes is ended.** Delay
   the second `/v1/register` by 200 ms. Bind the first instance and
   wait for its session. Bind a second instance, `beta`, wait until its
   registration is seen, then close. The `DELETE /v1/session` calls name
   `s1` and `s2`.
3. **an event queued while the link closes starts no flush.** Delay
   `/v1/session` by 600 ms. Close in the background. Once a
   `/v1/session` call is seen, send `/late`, then wait for the close.
   No events post carries `/late`.

The empty answer gets three changes:

- The existing test "a status with no body gets an empty one" asserts
  the port's whole-read shape: `''` and a `json` key in java and
  python, and a `nil` body and a `nil` json in ruby.
- Where the port streams, the raw-answer test asserts that there is
  no `json` key.
- A new test sends a 204, a 205 and a 304 through a raw operation. It
  asserts the shape the table above gives, an empty body text, one
  `http` event of 0 bytes, and no direct send.

In go, python and ruby, the new tests were repeated ten times before
they were trusted. Do the same in each port.

### The mutation check

Break each change on purpose, and see the attach suite fail. This is
the set java used, which each port mirrors:

| id | the break |
|---|---|
| 1 | `flush` returns once the batch in flight settles, as before |
| 2 | `register` ignores `closing` |
| 3 | `register` leaves the orphan's session |
| 4 | `close` waits on no registration in flight |
| 5 | `scheduleFlush` ignores `closing` |
| 6 | `close` never sets `closing` |
| 7 | `probeOnce` ignores `closing`: survives in every threaded port, as above |
| E1 | an empty raw success is read whole |
| E2 | every empty answer is a stream |
| E3 | a raw success that has a body is read whole |
| E4 | the stream boundary moves (java: from 300 to 400) |

What the lost runs found:

- typescript caught 6 of 6, as it has no probe check.
- go, python and ruby caught every break but 7.
- java's run was cut off by the container's replacement, and was
  never read.

A compile failure counts as caught, so read each failure's tail.

### The documents that change with it

- `progress.md`: the W2.19 row moves to `DONE`, names the pull
  request, and carries each port's suite and mutation counts.
- `status.md`: its first paragraph and "Pick this up first".
- `plan.md`: the W2.19 bullet under W2.
- `station-attach.md` §2, the paragraph on `close()` at line 120:
  state the whole contract. `close()` sends what was queued behind a
  batch in flight, and ends every session, one that registers while
  it closes included. No timer starts once it has begun, so an event
  queued after its last flush is not sent.
- `station-attach.md` §4, the paragraph at line 229:
  - The sentence saying that python, ruby, java and csharp "stream only
    a `raw` answer, the one body their SDKs hand on unread" is wrong
    for ruby, whose SDK reads every body whole. java's boundary is a
    raw success under 300, not every raw answer.
  - Replace "W2.19 reads each other port's against its own fetcher"
    with each port's shape, from the table above.

### Not run, even before the loss

- swift, dart and csharp were never built with the change.
- The comment gate (`make comments comments-test`) was not run.
- Nor were `make version-check`, `make omni-isolation` or
  `make vendor-check`.


## After W2.19

In `status.md`'s order, with the plugin release added:

1. **W8.7**, which waited only on plugin's release.
2. **W4.2** and then **W5.8** for elixir. Each port takes its part of
   W4.2 before it attaches, as `status.md` explains.
3. Tier B: rust's attach, which needs no part of W4.2, then lua's
   part of W4.2 and its attach.
4. The rows still `NOT STARTED` in `progress.md`: W3.12, W4.6, W5.9,
   W6.1 to W6.4, W7.2, W7.4, W8.4 and W8.5.

Each lands in its own pull request, under D-2026-12-04-1.


## Waiting on the owner

These are as `status.md`'s "Blocked on a human" table has them, less
the plugin#46 row:

- the fifteen workflow patches in [`patch/`](patch/README.md);
- where station's Swift manifest lives (W3.8);
- how php attaches between requests (W5.8);
- trusted publishing for `@voxgig/sdkgen-station` (W3.11);
- the CI patches in voxgig/station-view and voxgig/station-mcp
  (W10.2), and CI for voxgig/sdkgen-validpack;
- seneca-station again, DEC-7 (C.3);
- the three SDKs that W9.7 regenerated (W3.13, `sdk-1`);
- deleting the eleven merged branches.

The other `BLOCKED` rows wait on work, not on the owner: W4.4 on
W4.2, W7.1 on W5 and on the multi-tenancy design that `station.md`
§18 asks for, and W7.3 on `sdkgen-10` and `sdkgen-11`. Every release
is the owner's: the next one is 0.6.0, the attach release
(D-2026-12-04-1). `make release-plan` shows nothing to do until
`make version-set` moves `VERSION`.

`upstream.md` holds asks that are not filed yet, among them
`struct-16`, `struct-17`, `sdkgen-32` and `sdkgen-33`. Filing one is
outward-facing, so ask the owner first.


## How a session lands an item here

`AGENTS.md` carries the repository's rules. These are the working
habits that sit beside them:

- **One item per pull request**, from `claude/bold-newton-4of9bo` to
  `main`. Its `progress.md` row moves in the same commit.
- **D-2026-12-04-1 lets a session merge its own pull request**, once
  CI is green and no P1 finding is open. Anything that needs the owner
  is recorded and passed over.
- **Codex reviews each new pull request on its own.** After a push
  that answers a finding, comment `@codex review` to ask again.
  - Check a finding before acting on it.
  - Fix a P1 before merging.
  - Reply to a P2 once. Its fix rides in the next push rather than
    forcing one.
  - Resolve only the threads a push has answered.
- **GitHub's GraphQL refuses a session's token**, so `gh pr` and the
  other porcelain commands fail. Use `gh api` with REST: merge with
  `PUT repos/voxgig/station/pulls/<n>/merge`, giving
  `merge_method=merge` and the head's full 40-character `sha`. The
  checks are under `commits/<sha>/check-runs`.
- **Run one heavy job at a time.** The attach suites carry timing
  tests, which can fail when another build shares the machine.
- **The comment gate reads only `.ts`, `.go`, `.rs`, `.aon` and
  `.aontu`** (`SOURCE_EXTS` in `tools/comment-gate.cjs`). In every
  other port, follow `COMMENT-POLICY.md` by hand.
- **A fresh container needs its sibling checkouts** before the suites
  run: omni, sekreto, plugin and struct, beside this one or named by
  `OMNI_HOME`, `SEKRETO_HOME`, `PLUGIN_HOME` and `STRUCT_HOME`
  ("Checks worth knowing" in `AGENTS.md`). Check each toolchain with
  `command -v`, rather than trusting what an earlier container had.
- **Commit and push before a long run.** A container can be replaced
  without warning, and work that exists only on its disk goes with it.
  That is how W2.19's first attempt was lost.
