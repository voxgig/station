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

Every file opens with a three-line stamp. Below it, a file is sekreto's
at `SEKRETO_SWIFT_COMMIT` in `tools/vendor.py`, the commit CI's sekreto
checkout holds, but for its module names: `VoxgigPlugin` becomes
`VoxgigStationPlugin`, and `import Sekreto` becomes `import
VoxgigStationSekreto`. `tools/vendor.py` fails on any other import that
is not Foundation's or Dispatch's, which this package could not resolve.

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
