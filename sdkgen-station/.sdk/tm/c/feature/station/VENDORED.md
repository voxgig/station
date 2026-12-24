# Vendored libraries

This directory is the C station adapter's VENDORED payload, copied into
a generated SDK's `feature/station/` by the sdkgen-station feature
fan-out. C has no package registry to declare a station-library
dependency in (`Package_c` is a deliberate no-op; publishing IS the git
tag), so the library rides here and the SDK Makefile's `feature/*/*.c`
wildcard compiles it - the same vendoring precedent as
`utility/struct/` (voxgig_struct.h etc.).

| file | canonical source | copy discipline |
|---|---|---|
| `voxgig_station.h` | voxgig/station `c/src/voxgig_station.h` | byte-identical |
| `voxgig_station_int.h` | voxgig/station `c/src/voxgig_station_int.h` | byte-identical, apart from the switch written after its include guard: `VXSTN_ENV_ONLY` unless `VXSTN_SDK_SEKRETO` is defined |
| `config_shape.h` | voxgig/station `c/src/config_shape.h` | byte-identical |
| `voxgig_station.c` | voxgig/station `c/src/voxgig_station.c` | byte-identical |
| `voxgig_station_factory.c` | voxgig/station `c/src/voxgig_station_factory.c` | byte-identical |
| `voxgig_station_feature.c` | voxgig/station `c/src/voxgig_station_feature.c` | byte-identical |
| `voxgig_station_shape.c` | voxgig/station `c/src/voxgig_station_shape.c` | byte-identical |
| `voxgig_station_secrets.c` | voxgig/station `c/src/voxgig_station_secrets.c` | byte-identical |
| `voxgig_station_construct.c` | voxgig/station `c/src/voxgig_station_construct.c` | byte-identical |
| `voxgig_station_allow.c` | voxgig/station `c/src/voxgig_station_allow.c` | byte-identical |
| `plugin/value.{c,h}`, `plugin/types.{c,h}`, `plugin/ref.{c,h}`, `plugin/order.{c,h}`, `plugin/config.{c,h}` | voxgig/plugin `c/src/`, in the checkout `vendor-check` reads | byte-identical, under a three-line stamp |
| `kinds.mk` | none: the build wiring the SDK's Makefile reads | written here, by hand |

The list is not maintained by hand, but for `kinds.mk` and this file,
the two `tools/vendor.py` leaves alone. It globs `c/src` and
copies every `.c` and `.h` it finds, so a file added to the canonical
port and not carried here is drift like any other. The five files of
plugin are the ones it names (`PLUGIN_C_FILES`). It reconciles the
other way too: a file here whose canonical source was deleted or renamed
is an ORPHAN, reported by `vendor-check` and removed by
`vendor-refresh`. That matters most in this payload - the SDK Makefile's
`feature/*/*.c` wildcard would keep compiling an orphaned translation
unit, and a rename would leave the same symbols defined twice. Refresh with
`make vendor-refresh` from the voxgig/station root (edit the canonical
port first, never here); `make vendor-check` fails on any difference and
runs in CI. `config_shape.h` is generated - run `make -C c sync-shape`
before refreshing if `spec/config-shape.json` changed. In a generated
project, never edit these files at all - `add` is overwrite, and the
next resync would silently revert the edit.

The library is C99 + POSIX and TIER C by design (station design
2.2/10.1): solo mode only, and no station.json file lookup -
configuration arrives in code. It resolves secrets through sekreto's C
port wherever the SDK compiles one. A generated C SDK compiles sekreto
and the voxgig/plugin host only while its own `secrets` feature is
active: that feature's generated `feature/secrets/kinds.mk` names them.
The SDK's Makefile reads every `feature/*/kinds.mk`, this directory's
too, and this one defines `VXSTN_SDK_SEKRETO` when the SDK carries
`feature/secrets/kinds.mk` and sekreto's header beside it. Station then
compiles against the SDK's copy of sekreto, at the commit the SDK's
sdkgen vendors, and the archive holds one sekreto, as it holds one
struct. A chain may name the four built-in kinds, and any plugin kind
the SDK's model turned on once the application hands station the
SDK's definitions: `feature_plugins("secrets", &n)` as
`vxstn_open_opts.plugins`.

Without `secrets` the switch stays off: `voxgig_station_int.h` defines
`VXSTN_ENV_ONLY`, and the broker asks the chain's `env` stores itself. It
says so in `status()`, and with a warning event at open when a profile's
chain names any other store, and a lookup that reaches one fails.
`tools/vendor.py` writes the switch, as the one difference from the
canonical file. Drop it once a generated SDK compiles sekreto and the
plugin host whenever station is active, as it compiles struct. In
voxgig/station, `make -C c payload-check` lays this directory out as an
SDK does, with and without the `secrets` build, and fails unless the
switch follows it.

Station's ref grammar, feature order and option ladder are
voxgig/plugin's, in five files of its C host: `value`, `types`, `ref`,
`order` and `config`, which call nothing else of it. An SDK whose
`secrets` feature is active compiles the whole host, so the five are in
its archive already, and station includes their headers from
`feature/secrets/plugin/`. Any other SDK compiles none, so `kinds.mk`
adds the five to `FEATURE_SRCS`. It takes them from
`feature/secrets/plugin/` while the SDK's tree carries that copy with
`secrets` switched off: that copy's headers come first on the include
path, and a source must meet its own header. Otherwise it takes them
from `plugin/` here. Either way the archive holds one plugin, under the
SDK's prefix like every other symbol.

That rule needs the `kinds.mk` include and the payload directories on
the include path, which sdkgen's C Makefile has had since 4.11.0. That
is older than the sdkgen whose struct this library's config shape needs
(4.48.0), so it asks nothing new of an SDK. Station calls only what
each plugin copy sdkgen has vendored since 4.11.0 offers: its unit
suite passes against those of 4.11.0, 4.16.0, 4.30.0, 4.44.0 and
4.75.0. In voxgig/station, `make -C c payload-check` builds the payload
in each of the four layouts, and `make vendor-check` holds the five
files to the plugin checkout.

Plugin's C host allocates from one arena for the process and frees it
only whole. `c/README.md` in voxgig/station states what that costs, and
how station keeps it off every path a request takes.

It takes TWO build dependencies of its own. The SDK already carries the
first: `voxgig_station_shape.c` includes `voxgig_struct.h` for config
validation, which resolves through the SDK Makefile's existing
`-I utility/struct`, and the same wildcard that compiles this directory
compiles `utility/struct/*.c` into `libsdk.a`. That is voxgig/struct, a
dependency design station.md 10 allows a station library, reached by
the established vendoring path rather than a new one. The second is
plugin, as above: the SDK's own where it compiles one, else the five
files here. With the switch on, `voxgig_station_secrets.c` takes
sekreto as it takes struct, from the SDK's own copy. Nothing here adds a
*runtime* dependency: the result is still a self-contained static
archive.
