# station - Ruby

Ruby port of the canonical TypeScript implementation. It attaches to the
local proxy as the canonical library does
([`station-attach.md`](../docs/design/station-attach.md)): with the
daemon running, a live operation goes through it, and without one
`auto` stays solo with one warning event and `require` fails operations
closed with `station_no_proxy`. The link speaks HTTP over the standard
library's sockets, and keeps its heartbeats, event batches and reprobes
on threads of its own, so attaching adds no dependency.

```sh
make test
make install-check   # install from the committed tree with Bundler, use it with no checkout
```

## Install

Not on RubyGems yet. Bundler takes the port from this repository, at a
commit, by its gemspec:

```ruby
source 'https://rubygems.org'

gem 'voxgig_station', git: 'https://github.com/voxgig/station',
                      ref: '<commit>', glob: 'ruby/voxgig_station.gemspec'
gem 'voxgig_struct', git: 'https://github.com/voxgig/struct',
                     ref: '358af9d51c90b589a295a70b2165dbe4629eaf8e',
                     glob: 'ruby/voxgig_struct.gemspec'
gem 'voxgig_sekreto', '0.0.0', path: '/path/to/sekreto/ruby'
gem 'voxgig_plugin', '0.2.0', path: '/path/to/plugin/ruby'
```

The gemspec declares its three dependencies,
[voxgig/sekreto](https://github.com/voxgig/sekreto),
[voxgig/struct](https://github.com/voxgig/struct) and
[voxgig/plugin](https://github.com/voxgig/plugin), whose ref grammar,
feature order and option ladder station uses; the Gemfile says where
each comes from. struct comes by git, at the checkpoint the generated
SDKs vendor: RubyGems' `voxgig_struct` predates the `$NOF` the config
shape is written in, so it cannot stand in. sekreto and plugin have no
gemspec yet, so each comes from a checkout by path, sekreto at the
commit station's CI checks out. sekreto takes plugin too, and both use
the one copy. Any exact version serves there: Bundler needs one to
write a gemspec for a path that has none. Ruby 3.1 or later.

`make install-check` installs `ruby/` as the commit `HEAD` names it (or
`REV`) twice: as the gem `gem build` makes, which holds only the files
the gemspec lists, and from git with the `glob:` above. Each time it
uses the port from a directory with no checkout in reach: the config
shape loads, a misspelled key is refused, and an environment secret
resolves. It fails if station or struct loads from anywhere but what
Bundler installed. It needs the network, and so is not part of
`make test`.

## Use

```ruby
require 'voxgig_station'

station = VoxgigStation::Station.open        # profile/env all defaulted
pad = station.connect(TaskpadSDK)            # was: TaskpadSDK.new({ "apikey" => ... })

pad.Todo.list
station.events                               # correlated op + http events
```

Inverted binding uses the constructor the SDK already generates:

```ruby
pad = TaskpadSDK.new(station.options)
```

The secret comes from sekreto's default `env` chain: for an instance
named `taskpad`, the name `taskpad.apikey` resolves from the
`TASKPAD_APIKEY` environment variable - exactly the variable the
generated SDK's README already documents. The SDK's options never hold
the value: construction takes any credential out of them, and an
instance named before construction is built with the `[station:taskpad]`
placeholder in its place, so its options and `prepare` output carry only
that. The middleware places the placeholder where the SDK put none, and
swaps in the real value at send time (design station.md 3.6, 5).

## The declarative front door

`station.json` names the instances, and `sdk(name)` is how you get one -
constructed on first ask and cached, so "get it where you need it" is a
real instruction:

```ruby
station = VoxgigStation::Station.open
pad = station.sdk('taskpad')                 # cached: same name, same client
eu  = station.sdk('taskpad$eu')              # a second instance of one api
one = station.create('taskpad')              # UNCACHED, auto-tagged taskpad$1
```

An instance ref is `<name>$<tag>`, and `as:` is a TAG rather than a free
name (design station.md 6.1): `connect(SDK, 'as' => 'test')` on api
`taskpad` is the instance `taskpad$test`.

Station needs to know how to construct an api before it constructs one,
so a **factory** is a constructor PLUS the SDK's static config (6.2).
Three paths fill the process-global table, in order of preference:

1. **Self-registration.** A generated package calls
   `VoxgigStation.provide` at `require` time, so linking it is enough.
2. **`VoxgigStation::Station.provide(api, factory)`** - one line per api:

   ```ruby
   VoxgigStation::Station.provide('taskpad',
     'construct' => ->(o) { TaskpadSDK.new(o) }, 'config' => Taskpad::CONFIG)
   ```
3. **The loader.** `api.<slug>.package` names a module for station to
   `require`. Ruby resolves modules by name at runtime, so this port has
   a loader; the value must be a bare module name (never a path, a URL
   or anything with a `..` segment), and it is honoured only from
   repo-scoped config - a `package` arriving from
   `~/.voxgig/station.json` is ignored with a warning event, because it
   names code to load and sits outside the repo's review boundary (6.3).

The rest of the surface: `instances()` lists every declared instance
(live or not), `plugins()` lists every live one, `features(filter)` is
the fleet feature view with per-value provenance, `check()` turns
deferred availability errors into one CI failure, and `warm(names)`
batch-resolves credentials.

## Resolution

Run from a checkout rather than installed, the require path is the
resolution story:

```sh
ruby -I /path/to/station/ruby/lib -I /path/to/sekreto/ruby/lib \
     -I /path/to/plugin/ruby/lib app.rb
```

`voxgig_struct` backs `validate_config` and is a RUNTIME dependency - it
runs at `open()`, not only under test. Installed, it is the gem the
Gemfile names. From a checkout it is found the way the suites find omni:
`$STRUCT_HOME`, then a sibling checkout beside the station checkout,
then two fixed fallbacks (`lib/voxgig_station/structhome.rb`).

The config grammar itself is DATA. An installed gem has no `spec/` above
it, so the port carries `spec/config-shape.json` beside `shape.rb`, as
`lib/voxgig_station/config-shape.json`, and reads it there. `make
sync-shape` writes the copy, and `test/station_test.rb` fails when it
drifts.

## Layout

| File | Contents |
|---|---|
| `lib/voxgig_station/station.rb` | Station core: registry, transport middleware, the declarative front door, events, close, each operation's route, directly or through the proxy, and the bytes an `http` event counts |
| `lib/voxgig_station/attach.rb` | the wire's pure decisions, which the corpus runs: discovery, the proof, the degrade causes, the envelope's headers and body, and the `app` a registration names |
| `lib/voxgig_station/proxylink.rb` | the link to the proxy: the probe, a session per instance, heartbeats, grants, event batches and `/v1/forward`, and the body read as it goes |
| `lib/voxgig_station/adapter.rb` | feature_binding + the carried adapter (adopt/connect retrofit) |
| `lib/voxgig_station/construct.rb` | what construction hands an SDK's constructor: the credentials taken out, the placeholder put in, and where the transport places it (design station.md 3.6) |
| `lib/voxgig_station/allow.rb` | the allowlist station enforces at `PrePoint` and in its transport (design station.md 16) |
| `lib/voxgig_station/descriptor.rb` | envtoken, a credential's secret name by its position, normalizer, canonical serializer |
| `lib/voxgig_station/shape.rb` | normalize_config, validate_config, the defaults tables |
| `lib/voxgig_station/config-shape.json` | `spec/config-shape.json`, carried as data; `make sync-shape` writes it |
| `lib/voxgig_station/feature.rb` | the feature merge, the order resolver, the descriptor-derived checker |
| `lib/voxgig_station/factory.rb` | the process-global factory table and `provide` |
| `lib/voxgig_station/loader.rb` | `package` checking and the require-by-name loader |
| `lib/voxgig_station/structhome.rb` | voxgig/struct: the installed gem, else a sibling checkout |
| `lib/voxgig_station/secrets.rb` | placeholder, its fill, + SecretBroker over voxgig_sekreto |
| `lib/voxgig_station/profile.rb` | station.json lookup, config scope, profile resolution |
| `lib/voxgig_station/events.rb` | bounded ring buffer + tap |
| `lib/voxgig_station/error.rb` | the error-code catalog (design station.md 14) |
| `voxgig_station.gemspec` | the gem: its files, and the two dependencies it declares |
| `test/conform_test.rb` | the shared spec/station.json corpus, all twenty-two sections, via voxgig/omni |
| `test/construct_test.rb` | construction against an SDK that reads its options once, as sdkgen 4.67.0 and later build it |
| `test/station_test.rb` | binding/middleware/event and declarative-surface unit tests |
| `test/attach_test.rb` | attaching, against a fake proxy that speaks the wire (`test/attachkit.rb`) |
| `test/attach_daemon_test.rb` | attaching, against the real daemon from `proxy/`, the testkit among its modes; it skips, naming why, when the daemon is not built |
| `test/bytes_test.rb` | the bytes an `http` event counts |
| `test/isolate.rb` | a home of each suite's own, so no proxy, token file or user-level `station.json` on the machine takes part |

## Conformance

The suite runs the corpus's twenty-two sections. Which ones is not a
matter of what happens to be written out by hand:
`test/conform_test.rb` declares a `DRIVERS` table (section name ->
subject) and a `PENDING` table (section name -> the reason it is not
run),
REGISTERS the per-section tests from `DRIVERS`, and the
`sections_covered` guard asserts that `DRIVERS` plus `PENDING` exactly
equals the sections `spec/station.json` carries - read as raw JSON, not
through the runner, so a section the runner never resolved cannot hide.
A section added to the corpus and not picked up here fails loudly
instead of silently not running, and a section dropped from `DRIVERS` to
make a red test go away must be moved to `PENDING` with a written
reason.

All twenty-two sections run, the wire's three, `degrade`, `envelope` and
`redact`, among them, since this port attaches to the proxy, so
`PENDING` is empty.

Every suite requires `test/isolate.rb` first, which gives the process a
`HOME` of its own and clears `VOXGIG_STATION_URL`. A Station opened with
the default `proxy: "auto"` reads the token file under `HOME`, so
without it a suite would attach to a daemon the developer runs.

`test/attach_test.rb` holds attaching against a fake proxy that speaks
protocol 1 and records what it receives. `test/attach_daemon_test.rb`
runs the daemon `make -C ../proxy build` builds, or the binary
`STATION_PROXY_BIN` names, with `HOME` in a folder of its own, so the
token it reads is the one that daemon wrote. It skips, naming why,
without the binary.

## Notes

- Standard library only, plus `voxgig_sekreto` and `voxgig_struct` - the
  two dependencies the modem principle allows (design station.md 10, 9).
- SDK-facing seams follow the generated Ruby SDKs: the transport is a
  lambda returning a `[response, err]` tuple, and a request that got no
  answer comes back as `[nil, err]`. A transport that instead answers
  with a status-0 response and no error gets the same status-0 http
  event plus error event, which the ts library emits when its transport
  throws.
- **An `http` event's bytes.** An rb SDK's transport reads a body whole
  into text. So `http.bytes` is a declared `Content-Length`, else a text
  body's length in bytes, else, for a body a transport hands on unread,
  a count of what the SDK reads, through any of `read`, `readpartial`,
  `gets`, `each_line`, `getbyte`, `read_body` and their kin, settled at
  its end, an error, its close, the operation's next request or end, or
  `close()` (design §6). Through the proxy, a `raw` answer, which the
  SDK reads with `read` as it decides from the operation's point,
  reaches it as such a body. The `test` feature's mock answers with a
  list no response carries, and counts none.
- **The type Net::HTTP infers.** An rb SDK sends through Net::HTTP,
  which gives a body sent without a `Content-Type`
  `application/x-www-form-urlencoded`, and gives a POST, PUT or PATCH
  that has no body an empty one. So the envelope adds that type in
  those cases, and never overrides a type the request already has.
- **A cancellation cuts a forward short.** The SDK's `signal` is a
  callable that answers `true` once cancelled. Its own transport never
  reads it and runs to its end; the pipeline reads it afterwards and
  fails the operation `request_aborted`. A forward reads it until the
  answer's headers and ends the call once it is set. The operation
  fails as it would directly, and the link stays attached rather than
  reading the call as a lost proxy.
- **A connection per call.** Each call to the proxy opens a connection,
  asks it to close, and closes it once its answer is read, a relayed
  `raw` answer once the SDK reads it to its end or closes it. The
  deadline holds that one socket from the moment it connects, and
  shutting it down ends a read already waiting on it. A proxy that
  stops refuses the next call, which goes directly under `auto` and R1.
- **The `app` a registration names** is the literal `name` of the
  nearest `*.gemspec` up from the application root, the folder `open()`
  searches for `station.json`, without leaving its repository; else the
  main script's file name. A gemspec is Ruby, so it is read for a
  `<spec>.name = "..."` line and never evaluated: an interpolated name
  is skipped.
- Data is string-keyed (the generated SDKs' convention); construction
  options accept string or symbol keys, and `repo_scoped` is also
  accepted as `repoScoped`.
- **One module system, so one loader.** ts/js need
  `await station.load()` because an ESM-only package cannot be required
  from a synchronous `sdk()`; Ruby has no such split, so there is no
  async loader and `Station#load` is a SYNCHRONOUS preload of the
  declared packages that nothing needs before `sdk()`. It is kept
  because loading the fleet at startup - where a require error is one
  failure at a moment somebody is watching - is worth having.
- `require` returns true, not a module object, so the "module" a
  retrofit factory is read off is a NAMESPACE (`Object` for a package
  whose generated class is top-level) and `export` names a CONSTANT in
  it. `config` is looked for as a method first and then as a `CONFIG`
  constant, on the namespace and then on the constructor class - which
  in Ruby is itself a namespace - and then as `shared_config` on the
  `<Name>Config` module a generated SDK keeps beside its `<Name>SDK`
  class. `Object` is looked at last, since a top-level `CONFIG` there is
  as often the application's own as the SDK's.
- `warm` resolves one credential per DISTINCT SECRET NAME and resolves
  them together, on threads: the broker's resolution cache is keyed by
  secret name, so several instances sharing one api-level `secret` cost
  one round-trip, and awaiting inside the loop would make `warm` cost the
  sum of every provider round-trip.
