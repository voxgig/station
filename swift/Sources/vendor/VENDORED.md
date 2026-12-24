# Vendored: voxgig/sekreto, Swift

sekreto's Swift port, which the station Swift library resolves secrets
through (design station.md §5, §10). It is sources with no
`Package.swift` (`sekreto-4` in `docs/plan/upstream.md`), whose modules
its own Makefile names `Sekreto` and `SekretoPlugins`, and which imports
voxgig/plugin's as `VoxgigPlugin`. A generated SDK with the
`secrets` feature builds targets of those three names from the copies it
vendors, and names station's package as a dependency. SwiftPM takes one
target of a name in a build, so station builds sekreto under names of
its own. Swift source names the modules it imports, so that takes a copy.

| path | source | target | why it is here |
|---|---|---|---|
| `sekreto/src/` | sekreto's `swift/src/`, all of it | `VoxgigStationSekreto` | the core: the chain, redaction, and the four built-in kinds `env`, `memory`, `dotenv` and `file` |
| `sekreto/plugins/` | sekreto's `swift/plugins/`, all of it | `VoxgigStationSekretoPlugins` | the ten plugin kinds, which the broker hands sekreto as `allplugins`, as the typescript, go and python brokers hand theirs |

Every file opens with a stamp. Below it, a file is sekreto's at
`SEKRETO_SWIFT_COMMIT` in `tools/vendor.py`, the commit CI's sekreto
checkout holds, but for its module names and four repairs.

`VoxgigPlugin` becomes `VoxgigStationPlugin`, and `import Sekreto`
becomes `import VoxgigStationSekreto`. `tools/vendor.py` fails on any
other import that is not Foundation's or Dispatch's, which this package
could not resolve.

The repairs are faults of sekreto's Swift port that station does not wait
for, each with its row in `docs/plan/upstream.md`. `SWIFT_REPAIRS` in
`tools/vendor.py` holds them, and a repaired file's stamp names its rows:

| file | what it does here | row |
|---|---|---|
| `src/Json.swift` | reads a vault's answer by Unicode scalar, as Swift takes `\r\n` for one `Character`, and a quote and the accent after it too | `sekreto-21` |
| `src/Json.swift` | joins a character past U+FFFF that is written as two escapes, as sekreto's `main` does | `sekreto-18` |
| `src/Providers.swift` | takes the line end from a secret file that ends in `\r\n`, and not the letter before it | `sekreto-21` |
| `src/Providers.swift` | fails a lookup whose store lies beneath a folder the process may not enter, where sekreto passes it over | `sekreto-22` |

The text a repair replaces has to be there once, or `tools/vendor.py`
stops. So a newer pin says which repairs it no longer needs, and those
leave `SWIFT_REPAIRS`.

plugin is not here. Its Swift port imports no module of its own, so
`Package.swift` builds it from a checkout, as `VoxgigStationPlugin`, and
sekreto and station run on that one copy.

`make vendor-check` fails on a changed, missing or orphaned file and runs
in CI, and `make vendor-refresh` rewrites the copies. Both read a sekreto
checkout that holds the commit (`SEKRETO_HOME`). Never edit here: move
the pin and refresh.

`Sources/VoxgigStation/Secrets.swift` imports both. The plugin kinds are
built on macOS and Linux only, as two of them run a command, which iOS
lets no app do; elsewhere a chain has the built-in kinds. sekreto's Swift
port has no mini vault (`sekreto-4`), so a chain naming `minivault` is
refused at `open()`, in sekreto's words.
