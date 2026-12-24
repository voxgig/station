# station - Lua

Lua 5.3+/5.4 port of the station library. A port of
the canonical TypeScript implementation (`typescript/src/`); behaviour
must match, case for case, through the shared conformance corpus
(`spec/station.json`, run via [voxgig/omni](https://github.com/voxgig/omni)).

One module, one file: `src/voxgig_station.lua`. That is deliberate -
generated Lua SDKs receive this library **vendored** (there is no
`voxgig-station` rock yet, and a rockspec dependency on a nonexistent
package would break every consumer install). The sdkgen-station package
carries the vendored copy at
`sdkgen-station/.sdk/tm/lua/feature/station/voxgig_station.lua`; the
copy here is canonical. Edit here first, then run `make vendor-refresh`
from the repo root; `make vendor-check` fails on drift and runs in CI.
Alone among the four vendored payloads this one needs no transform at
all: it carries its own JSON handling, so the copy is byte-identical and
loads from a bare `require` with nothing else on the path.

It carries voxgig/plugin's ref grammar, feature order and option ladder
inside it too: four modules of plugin's lua port, `types`, `ref`,
`order` and `config`, between `-- BEGIN voxgig/plugin` and
`-- END voxgig/plugin`. A generated SDK's rockspec installs the payload
as one module, and an SDK without `secrets` carries no plugin. `make
vendor-refresh` writes the region from the plugin checkout
(`PLUGIN_HOME`, or a sibling), and `make vendor-check` fails when it
drifts. Edit those modules in plugin, never here.

`open()` validates `station.json` with [voxgig/struct](https://github.com/voxgig/struct)
(design station.md §4), and takes no dependency for it: a generated Lua
SDK carries struct's Lua port as `utility.struct.struct`, which station
requires when a config arrives, else `voxgig.struct`. With a config and
neither on `package.path`, `open()` raises, saying so. A station with no
config needs no struct.

## Secrets

The profile's `secrets.providers` chain goes to sekreto, as in every
other sekreto port, and `[{ "kind": "env" }]` is its default. The port
declares no sekreto: a generated SDK carries sekreto's lua port as
`feature.secrets.sekreto`, and voxgig/plugin's under it, for its own
`secrets` feature, and station resolves through that copy wherever it
is on `package.path`, else through `sekreto` from a checkout. The four
built-in kinds - `env`, `memory`, `dotenv` and `file` - need nothing
more. A plugin kind resolves only when the application hands its
definition to `open`, which is sekreto's own rule, and the SDK's
`config_plugins` lists the ones its model turned on:

```lua
local st = station.open({ plugins = require('config_plugins')('secrets') })
```

A chain naming a kind that was not handed in fails `open()` with
`station_secret_error` and sekreto's refusal, which names the kind and
the `plugins` option. A store that cannot answer - a wrong passphrase,
a missing vault file - fails the lookup with `station_secret_error`,
and never falls through to the store behind it. The mini vault's
crypto is the SDK's `feature/secrets/native/sekretovault.so`, which its
Makefile builds with the lua5.4 headers and libcrypto.

Without sekreto, in an SDK whose `secrets` feature is off, the broker
reads the process environment under the sekreto env key of the secret
name (`voxgig_solardemo.apikey` → `VOXGIG_SOLARDEMO_APIKEY`), and says
so: `status().secrets` is `'env-only'`, a chain naming any other store
warns at `open()`, and a lookup that reaches one fails rather than
falling through. A vault reaches that application through the proxy,
with `resolve: proxy`: the proxy's sekreto runs the chain, and the
value never enters the process.

## Use

```lua
local station = require('voxgig_station')

local st = station.open()                     -- profile/env defaulted; solo
local sdk = st:connect(TaskpadSDK)            -- was: TaskpadSDK.new({ apikey = ... })
-- or, inverted binding:
local sdk2 = TaskpadSDK.new(st:options({ base = 'http://localhost:8901' }))

local untap = st:tap(print)                   -- live events
print(st:canonical_descriptor('taskpad'))     -- byte-stable descriptor v1
```

The SDK's options never hold the value: construction takes any
credential out of them, and an instance named before construction is
built with the `[station:taskpad]` placeholder in its place. The
middleware places the placeholder where the SDK put none, and swaps in
the real value at send time (design station.md §3.6, §5).

The SDK-facing seams follow the generated Lua SDKs' conventions: the
transport middleware returns the `(res, err)` multi-return pair, client
mode is `client.mode`, per-op correlation rides the `station$` slot on
the SDK's own ctx, and the adapter is a duck-typed feature table whose
hook methods are found by literal name.

Because Lua tables cannot hold nil and cannot tell an empty list from an
empty map, the module carries `station.NULL` plus `station.map{}` /
`station.list{}` taggers (the dkjson `__jsontype` metatable convention),
and the canonical serializer sorts keys itself - `pairs()` order is
never trusted (design station.md §4).

## The declarative front door

A `station.json` declares instances, and station builds them (design
station-declarative-config.md §6):

```lua
local station = require('voxgig_station')

-- Once per api: the constructor, and the config its descriptor is read
-- from before anything is built.
station.provide('taskpad', { construct = require('taskpad_sdk'),
  config = require('config_shared')() })

local st = station.open()
local eu = st:sdk('taskpad$eu')               -- built once, then cached
local scratch = st:create('taskpad$eu')       -- uncached, as taskpad$1
local opts = st:options('taskpad$eu', { base = 'http://localhost:8901' })

st:instances()          -- every declared instance, live or not
st:features('taskpad')  -- merged features, with the level that set each
st:check()              -- build every active instance: { ok, failed }
st:warm()               -- resolve their secrets: { warmed, missed }
```

`construct` is a function of the options, or a class with
`new(options)`, which is what a generated main module returns. The
registry is keyed by instance, so `plugins()`, `status()` and every
event name the instance and its api.

The loader honours `api.<slug>.package`, as Lua loads a module by name:
station `require`s it and reads the factory off it. A generated Lua SDK
registers no factory of its own, so the constructor is the module's
`export`, else its `SDK`, else `<Name>SDK`, else the module itself; the
config is its `config`, else the generated `config_shared`. `package`
must be a module name, never a path, and comes from repo-scoped config
alone: a user-level `~/.voxgig/station.json` naming one is ignored with
a warning, and `open({ load = false })` turns the loader off. `require`
is synchronous, so `st:load()` is only a preload.

Two limits are the language's. A generated Lua SDK's modules are
top-level names (`config_shared`, `features`, `core.*`), so one Lua
state holds one generated SDK, and the loader refuses a `config_shared`
that belongs to another api. And a Lua table keeps no declared order,
so features in the same band are ordered by name, as in go, rust, swift
and elixir.

The ref grammar, the feature order and the option ladder are plugin's
(design station-plugin-adoption.md). plugin's lua port knows a map
only by its own tag, so each map in a block, a table with no metatable
or with `__jsontype = 'object'`, crosses into one of plugin's and back
into a `station.map`, with its string keys: a key that is no string,
which no JSON can write, is dropped. Anything else crosses as itself,
so a list, a function or an object, a table with a metatable of its
own, reaches the SDK as the config held it. A block that is no map, an
object among them, adds nothing.

## Attaching to the proxy

A station attaches to the local proxy (`station-attach.md`) as every
port with a wire client does: `proxy` is `'auto'`, `'require'`,
`'off'` or the proxy's URL, and `status().mode` says `attached` or
`solo`.

- **luasocket is the one dependency**, and the lua SDK's own fetcher
  already takes it. Without it a station runs solo, and the warning
  names `not found: lua attaches with luasocket, which is not
  installed`.
- **The link has no thread.** Every exchange with the proxy is a
  luasocket connection that never blocks, moved on whenever the
  application calls the station: an operation, `status()`, `warm()` or
  `close()`. So the probe is in flight until a call finds its answer,
  and a heartbeat or an events batch goes at the first call after it
  falls due. A process that stops calling lets its sessions lapse, and
  the next call registers again. An operation that needs the proxy
  waits for it, as the canonical does. Only resolving the proxy's host
  name blocks, which a numeric address such as the default `127.0.0.1`
  never needs.
- **HTTP only.** luasocket reads no TLS, so an `https` proxy URL reads
  as absence, and the warning names `not found: lua attaches over http
  only`. The proxy listens on loopback, over http, by default.
- **Reading HTTP/1.1 itself, the link refuses what Node's parser
  refuses**, as perl's does: a repeated `Content-Length`, a
  `Content-Length` beside a `Transfer-Encoding`, a malformed one, and a
  chunk size that is not hex or runs past fifteen digits. A 1xx answer
  is passed over.
- **A forwarded answer is shaped as the SDK's fetcher shapes the one it
  reads.** It is read whole and decoded by its `Content-Encoding`:
  gzip, x-gzip, or deflate with or without zlib's wrapper. Header names
  are in lower case, `statusText` is `OK` or `Error`, and `json()` reads
  the body with dkjson where the SDK has it. A body that does not
  decode fails as the fetcher's does, `response body is not valid
  <coding> data: ...`. A call that reads a stream gets an ltn12 source
  over the bytes as sent, and `cancel`.
- **A signal is honoured only while a stream is awaited**, as the
  fetcher checks it only there: a read that streams ends at its signal
  with `request aborted`, and leaves the link as it was, and a whole
  read waits out its signal.
- **A forwarded body gets no type the SDK's send would not give it.**
  luasocket adds none to a body sent without one, so the envelope adds
  none either.
- **An `http` event's `bytes`** is a declared `Content-Length`, read as
  `parseInt` reads it, else the octets of a body the fetcher read
  whole. A body that streams counts none unless it declares a length.
- **The `app` a registration names** is the file name of the main
  script, as a rockspec is named by its version and there is no folder
  to read one from.
- **The token file** is read under `HOME` at each call, as valid UTF-8
  only, and trimmed of white space and NUL, as perl's is.
- **A locale the application sets** changes no answer. Where its letter
  case is not C's, as in Turkish, `string.lower` and `string.upper` are
  station's own while struct validates the config, since struct finds a
  type by them.

## Test

```sh
make test           # unit suite, front door, conformance corpus, attach
lua5.4 test/station.lua
lua5.4 test/construct.lua     # an SDK that reads its options once
lua5.4 test/declarative.lua
lua5.4 test/plugin.lua
STATION_SEKRETO=off lua5.4 test/declarative.lua  # env-only
lua5.4 test/conform.lua       # needs a sibling omni checkout or OMNI_HOME
lua5.4 test/attach.lua        # needs luasocket
lua5.4 test/attach_daemon.lua # needs luasocket and the daemon
```

Every suite needs a voxgig/struct checkout (`STRUCT_HOME`, or a
sibling), which stands in for the generated SDK's copy, and voxgig/sekreto
and voxgig/plugin checkouts (`SEKRETO_HOME` and `PLUGIN_HOME`, or
siblings), which stand in for its sekreto. `make test` runs the unit,
construct, declarative and plugin suites once more with
`STATION_SEKRETO=off`, which leaves sekreto off the path, and then
every suite again in Turkish, by [`tools/turkish.sh`](../tools/turkish.sh),
since `string.lower`, `<` and a number's text follow the locale an
application sets. The plugin suite holds station's
side of each call into the module's copy of plugin, and runs the
module in a process with nothing else on the path. The mini vault
cases build sekreto's
`native/sekretovault.c` where the lua5.4 headers and libcrypto are, and
skip, saying so, where they are not. The conformance
suite runs all twenty-two sections from a table of drivers; its
`sections-covered` guard holds them against the corpus. The attach
suite runs the link against a fake proxy, a child process of its own,
and skips, saying so, without luasocket. The daemon suite runs it
against `voxgig-station testkit`, from `STATION_PROXY_BIN` or the one
`make -C ../proxy build` leaves, and skips without it.
