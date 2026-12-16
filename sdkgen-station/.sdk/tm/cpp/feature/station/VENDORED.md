# Vendored libraries

This directory is the C++ station adapter's VENDORED payload, copied
into a generated SDK's `feature/station/` by the sdkgen-station feature
fan-out. The C++ SDK target is header-only and registry-less (no
package manifest exists to declare a dependency in - Package_cpp is a
deliberate no-op), so the library rides here, the precedent being the
SDK's own vendored struct at `utility/voxgigstruct/`. Being
header-only, it needs no Makefile change: every generated test TU
includes the whole SDK, and the generated `core/config.hpp` includes
`feature/station.hpp`, which includes this file.

| file | canonical source | copy discipline |
|---|---|---|
| `voxgig_station.hpp` | voxgig/station `cpp/src/voxgig_station.hpp` | byte-identical apart from the two rewritten struct includes below |

Refresh with `make vendor-refresh` from the voxgig/station root (edit
the canonical port first, never here); `make vendor-check` fails on any
difference and runs in CI. In a generated project, never edit this file
at all - `add` is overwrite, and the next resync would silently revert
the edit.

## The one transform

The canonical header names struct as `#include "voxgig_struct.hpp"` and
`#include "value_io.hpp"`, which resolve because the canonical build
passes `-isystem <struct>/cpp/src`. A generated C++ SDK passes **no**
include flags at all - it is header-only and every include in it is
relative - so `tools/vendor.py` rewrites both to
`../../utility/voxgigstruct/`, which is where the SDK's own vendored
struct lives, two levels up from `feature/station/`. Without the
rewrite the payload does not compile in a generated SDK; with it, the
header compiles with no `-I` whatsoever. struct's own `value.hpp`,
included by `voxgig_struct.hpp`, resolves relative to the including
file and needs no help.

The rewrite is not best-effort: if `voxgig_station.hpp` ever stops
naming one of those two headers, `vendor.py` fails loudly rather than
writing a payload that looks refreshed and does not build.

That strictness applies to `voxgig_station.hpp` alone. Should `cpp/src`
gain a helper header later, it is carried as-is (with any struct include
it happens to name rewritten the same way) - holding every globbed
`.hpp` to the two-include rule would make a newly added file abort the
tool outright, defeating the new-file guard the glob exists to provide.
A header here whose canonical source was deleted is an orphan, reported
by `vendor-check` and removed by `vendor-refresh`.

The library is TIER C by design (station design 2.2/10.1): solo mode
only. It resolves secrets through sekreto's C++ port wherever the SDK
compiles one. A generated C++ SDK compiles sekreto, and voxgig/plugin's
C++ port under it, only while its own `secrets` feature is active: that
feature's generated `feature/secrets/kinds.mk` names them, and the
SDK's Makefile builds them into `libsdkfeature.a`. The header includes
`../secrets/sekreto/Sekreto.hpp` when `__has_include` finds it and
`../secrets/kinds.mk` beside this directory, so every translation unit
that includes the header agrees, whatever its flags: no `-I` or `-D` is
needed. Station then compiles against the SDK's copy of sekreto, at the
commit the SDK's sdkgen vendors, and links the archive's one copy. A
chain may name the four built-in kinds, and any plugin kind the SDK's
model turned on once the application hands station the SDK's
definitions: `sdk::featurePlugins("secrets")` as
`StationOptions::plugins`.

Without `secrets` the switch stays off, and the broker reads the
process environment under the envkey of the secret name instead. It
says so in `status()`, and with a warning event at open when a
profile's chain names any other store. In voxgig/station,
`make -C cpp payload-check` lays this directory out as an SDK does,
with and without the `secrets` build, and fails unless the switch
follows it.

Apart from stdlib it depends only on the vendored `voxgig/struct`
above, and, in an SDK with `secrets`, on the sekreto that feature
compiles: two of the exactly three dependencies a station library may
take (design station.md 10). struct is header-only, and sekreto is in
the archive the SDK's `secrets` build already links, so nothing here
adds a runtime dependency.
