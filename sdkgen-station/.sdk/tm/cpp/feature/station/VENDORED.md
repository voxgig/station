# Vendored libraries

This directory is the C++ station adapter's VENDORED payload, copied
into a generated SDK's `feature/station/` by the sdkgen-station feature
fan-out. The C++ SDK target is registry-less (no package manifest
exists to declare a dependency in - Package_cpp is a deliberate no-op),
so the library rides here, the precedent being the SDK's own vendored
struct at `utility/voxgigstruct/`. The library is one header: every
generated test TU includes the whole SDK, and the generated
`core/config.hpp` includes `feature/station.hpp`, which includes this
file. What it calls of voxgig/plugin is sources, which the SDK's
Makefile compiles (below).

| file | canonical source | copy discipline |
|---|---|---|
| `voxgig_station.hpp` | voxgig/station `cpp/src/voxgig_station.hpp` | byte-identical apart from the five rewritten includes below |
| `plugin/` | voxgig/plugin `cpp/src/`: `value`, `types`, `ref`, `order` and `config`, each an `.hpp` and a `.cpp` | byte-identical under a three-line stamp, from the checkout `make vendor-check` reads |
| `kinds.mk` | written here | not a copy |

Refresh with `make vendor-refresh` from the voxgig/station root (edit
the canonical port first, never here); `make vendor-check` fails on any
difference and runs in CI. In a generated project, never edit these
files at all - `add` is overwrite, and the next resync would silently
revert the edit.

## The transforms

The canonical header names struct as `#include "voxgig_struct.hpp"` and
`#include "value_io.hpp"`, which resolve because the canonical build
passes `-isystem <struct>/cpp/src`. A generated C++ SDK passes **no**
include flags at all - every include in it is relative - so
`tools/vendor.py` rewrites both to
`../../utility/voxgigstruct/`, which is where the SDK's own vendored
struct lives, two levels up from `feature/station/`. Without the
rewrite the payload does not compile in a generated SDK; with it, the
header compiles with no `-I` whatsoever. struct's own `value.hpp`,
included by `voxgig_struct.hpp`, resolves relative to the including
file and needs no help.

The canonical header names plugin's `config.hpp`, `order.hpp` and
`ref.hpp` the same way, by bare names its own build resolves with
`-isystem <plugin>/cpp/src`. `vendor.py` rewrites those three to
`plugin/`, the copy beside this file. The three under
`VXSTN_SDK_SEKRETO`, which name the SDK's own copy as
`../secrets/plugin/`, are relative already and stay as they are.

Neither rewrite is best-effort: if `voxgig_station.hpp` ever stops
naming one of those five headers, or names one twice, `vendor.py` fails
loudly rather than writing a payload that looks refreshed and does not
build.

That strictness applies to `voxgig_station.hpp` alone. Should `cpp/src`
gain a helper header later, it is carried as-is (with any struct include
it happens to name rewritten the same way) - holding every globbed
`.hpp` to the five-include rule would make a newly added file abort the
tool outright, defeating the new-file guard the glob exists to provide.
A header here whose canonical source was deleted is an orphan, reported
by `vendor-check` and removed by `vendor-refresh`.

## voxgig/plugin, and which copy

Station's ref grammar, feature order and option ladder are
voxgig/plugin's (station design 3.3, 6.1, 8.4). Its C++ port is `.cpp`
sources, so they are compiled, and a program links them.

A generated SDK compiles plugin's C++ port, under sekreto's, only while
its own `secrets` feature is active. There the header includes
`../secrets/plugin/`, and calls the copy already in `libsdkfeature.a`.
In any other SDK it includes `plugin/` beside this file, and `kinds.mk`
adds those five sources to the SDK's `FEATURE_SRCS`, which the SDK's
Makefile builds into `libsdkfeature.a` and links into each test. They
are the five station calls into, and they include only each other.

The header and `kinds.mk` ask one question, of the same two files:
`feature/secrets/kinds.mk` and `feature/secrets/sekreto/Sekreto.hpp`.
They must agree. Two copies of plugin in one archive do not link, and a
header from one copy over sources from the other is a mismatch no
compiler reports.

**An application links `libsdkfeature.a`.** With `secrets` on it
already did, for sekreto. An SDK with station and without `secrets`
was headers alone before this library took plugin, and is not now:
build the archive with the SDK's `make build`, and name it on the link
line. A program that includes the SDK and links nothing fails with
undefined references to `plugin::`.

The rule needs the `-include $(wildcard feature/*/kinds.mk)` an SDK's
Makefile has had since sdkgen 4.11.0.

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
`make -C cpp payload-check` lays this directory out as an SDK does, in
four layouts, with the SDK's own Makefile rules. It fails unless the
switch follows the `secrets` build, the build holds one plugin, the
SDK's where it compiles one, and a program that makes station's three
calls into plugin builds, links and runs.

Apart from stdlib it depends on the vendored `voxgig/struct` above, on
voxgig/plugin, and, in an SDK with `secrets`, on the sekreto that
feature compiles: the exactly three dependencies a station library may
take (design station.md 10). struct is header-only, and sekreto is in
the archive the SDK's `secrets` build already links.
