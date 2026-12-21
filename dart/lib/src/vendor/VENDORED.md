# Vendored: voxgig/sekreto and voxgig/plugin, Dart

sekreto's Dart port, which the station Dart library resolves secrets
through (design station.md §5, §10), and the voxgig/plugin library that
port is built on, which holds station's ref grammar, feature order and
option ladder too (§3.3, §6.1, §8.4). pub can fetch neither: sekreto's Dart port keeps its
code in `src/` and `plugins/`, with no `lib/` for a `package:` URI to
name, and plugin's Dart port has no pubspec (`sekreto-13` and `plugin-14`
in `docs/plan/upstream.md`). So the source is carried here, inside the
package an application already takes by git, and the application
declares nothing more.

| path | source | why it is here |
|---|---|---|
| `sekreto/src/` | sekreto's `dart/src/`, all of it | the core: the chain, the cache, redaction, and the four built-in kinds `env`, `memory`, `dotenv` and `file` |
| `sekreto/plugins/` | sekreto's `dart/plugins/`, all of it | the ten plugin kinds, which the broker hands sekreto as `allplugins`, as the typescript, go and python brokers hand theirs |
| `plugin/` | plugin's `dart/lib/`, all of it | the plugin host sekreto's core is built on, and station's ref grammar, feature order and option ladder |

Every file opens with a three-line stamp. Below it, a sekreto file is
sekreto's at `SEKRETO_DART_COMMIT` in `tools/vendor.py`, the commit CI's
sekreto checkout holds, and a plugin file is plugin's as the checkout
`make vendor-check` reads, which CI takes unpinned, as it does for the
perl payload's copy. One transform: sekreto's
`import 'package:voxgig_plugin/plugin.dart'` becomes
`import '../../plugin/plugin.dart'`, which reaches the copy of plugin
here, and `tools/vendor.py` fails on any other `package:` import, which
the station package could not resolve.

`make vendor-check` fails on a changed, missing or orphaned file and runs
in CI, and `make vendor-refresh` rewrites the copies. Both read a sekreto
checkout that holds the commit (`SEKRETO_HOME`) and a plugin checkout
(`PLUGIN_HOME`). Never edit here: move the pin, or the plugin checkout,
and refresh.

`lib/src/secrets.dart` imports sekreto from here, and
`lib/src/ref.dart`, `lib/src/feature.dart` and `lib/src/profile.dart`
import plugin, the copy sekreto's imports, so a build holds one plugin.
The package exports none of it: an application reaches sekreto and
plugin only through the station.
sekreto's Dart port has no mini vault (`sekreto-4`), so a chain naming
`minivault` is refused at `open()`, in sekreto's words.
