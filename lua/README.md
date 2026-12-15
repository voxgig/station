# station - Lua

Lua 5.3+/5.4 port of the station library core (solo mode). A port of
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

`open()` validates `station.json` with [voxgig/struct](https://github.com/voxgig/struct)
(design station.md §4), and takes no dependency for it: a generated Lua
SDK carries struct's Lua port as `utility.struct.struct`, which station
requires when a config arrives, else `voxgig.struct`. With a config and
neither on `package.path`, `open()` raises, saying so. A station with no
config needs no struct.

## Env-only secrets, and it says so

There is no sekreto Lua port (design station.md §2.2), so this library
resolves secrets from **the process environment only**, read directly
under the envkey of the secret name -
`voxgig_solardemo.apikey` → `VOXGIG_SOLARDEMO_APIKEY`, the same mapping
sekreto's `envkey()` defines and the env var generated SDKs already
document. A profile whose provider chain names any other store gets a
warning event at `open()` (and `status().secrets == 'env-only'`), not a
silent partial implementation. The permanent fix is a sekreto Lua port,
contributed to sekreto.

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

## Test

```sh
make test           # unit suite, front door, conformance corpus
lua5.4 test/station.lua
lua5.4 test/declarative.lua
lua5.4 test/conform.lua       # needs a sibling omni checkout or OMNI_HOME
```

Every suite needs a voxgig/struct checkout (`STRUCT_HOME`, or a
sibling), which stands in for the generated SDK's copy. The conformance
suite runs eleven sections from a table of drivers and pins the wire's
three (`degrade`, `envelope`, `redact`) as pending until lua has a wire
client; its `sections-covered` guard holds both against the corpus.
