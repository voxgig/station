# Vendored libraries

This directory is the lua station adapter's VENDORED payload, copied
into a generated SDK's `feature/station/` by the sdkgen-station feature
fan-out. No `voxgig-station` rock exists on LuaRocks, and a rockspec
dependency on a nonexistent package would break every consumer install,
so the library rides here and the generated rockspec lists it as a
`build.modules` entry instead of a dependency.

| file | canonical source | copy discipline |
|---|---|---|
| `voxgig_station.lua` | voxgig/station `lua/src/voxgig_station.lua` | byte-identical |

Refresh with `make vendor-refresh` from the voxgig/station root (edit
the canonical port first, never here); `make vendor-check` fails on any
difference and runs in CI, including on a file here whose canonical
source was deleted. In a generated project, never edit this file
at all - `add` is overwrite, and the next resync would silently revert
the edit.

The module needs nothing the generated SDK does not already carry.
voxgig/plugin's ref grammar, feature order and option ladder are inside
it: four modules of plugin's lua port,
`lua/src/plugin/{types,ref,order,config}.lua`, between
`-- BEGIN voxgig/plugin` and `-- END voxgig/plugin`, which `make
vendor-refresh` writes from the plugin checkout and `make vendor-check`
holds to it. The rockspec lists this payload as one module, and an SDK
without `secrets` carries no plugin, so no second file is needed.
`open()` validates `station.json` with voxgig/struct's lua port, as
`utility.struct.struct`. The link to the proxy speaks through
luasocket, which the SDK's fetcher takes. In an SDK with the `secrets`
feature the broker resolves through sekreto's lua port, as
`feature.secrets.sekreto`. Without luasocket the station runs solo, and
without sekreto it reads the environment alone, and in each case it
says so at runtime. Alone among the four vendored payloads it needs no
transform: it carries its own JSON handling, so the copy is
byte-identical and it loads from a bare `require` with nothing else on
the path.
