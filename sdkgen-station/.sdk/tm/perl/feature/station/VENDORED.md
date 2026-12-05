# Vendored libraries

This directory is the perl station adapter's VENDORED payload, copied
into a generated SDK's `feature/station/` by the sdkgen-station feature
fan-out. Generated Perl SDKs load everything by absolute file path (the
vendored `Voxgig::Struct` precedent) and no Voxgig distribution exists
on CPAN, so the station library, sekreto and the voxgig/plugin library
sekreto is built on ride here rather than in `Makefile.PL`'s
`PREREQ_PM`.

| tree | canonical source | copy discipline |
|---|---|---|
| `lib/Voxgig/Station.pm`, `lib/Voxgig/Station/*` | voxgig/station `perl/lib/Voxgig/` | byte-identical, apart from the swapped NOTE ON COPIES paragraph at the top of `Station.pm` |
| `lib/Voxgig/Sekreto.pm`, `lib/Voxgig/Sekreto/*` | voxgig/sekreto `perl/lib/Voxgig/` | byte-identical |
| `plugins/Voxgig/Sekreto/Plugins.pm`, `plugins/Voxgig/Sekreto/Plugins/*` | voxgig/sekreto `perl/plugins/Voxgig/` | byte-identical |
| `lib/Voxgig/Plugin.pm`, `lib/Voxgig/Plugin/*` | voxgig/plugin `perl/lib/Voxgig/` | byte-identical |
| `spec/config-shape.json` | voxgig/station `spec/config-shape.json` | byte-identical |

The station tree is `Station.pm` plus `Adapter`, `Descriptor`, `Error`,
`Events`, `Factory`, `Feature`, `Loader`, `Profile`, `Ref`, `Secrets`,
`Shape` and `Struct`; sekreto's is `Sekreto.pm` plus `Addr` and
`Providers`; plugin's is `Plugin.pm` plus `Capability`, `Catalog`,
`Config`, `Depend`, `Env`, `Export`, `Graph`, `Host`, `Order`, `Point`,
`Ref`, `Resolve`, `Types` and `Version`.
`spec/config-shape.json` is not code but the port reads it like code:
`Shape.pm` walks up from its own directory looking for
`spec/config-shape.json` and dies if eight levels turn up nothing, so a
payload without it is a generated SDK that throws on the first `open()`.
`feature/station/spec/` is four levels up from
`lib/Voxgig/Station/Shape.pm`, inside that walk. No other payload needs
it - c compiles `config_shape.h` in, cpp embeds the bytes in a generated
function, and lua does not validate against the shape at all.

sekreto's plugins ride in `plugins/`, beside `lib/` rather than inside
it, because that is sekreto's own layout: the plugins are a second `@INC`
root, so the core cannot reach one by accident. All of them ride, because
`SecretBroker` passes sekreto's full plugin set - a profile's chain may
name any kind - and `Station.pm`'s bootstrap finds the root beside the
`lib/` that `Voxgig::Sekreto` loaded from, or else beside its own. A
payload without `plugins/` dies when it loads.

voxgig/plugin rides in `lib/`, beside sekreto, because sekreto's first
`use` line names it: without it the payload loads only where a plugin
checkout is on `@INC`. `Station.pm` loads it before sekreto, so where no
copy of plugin loads, the message names plugin rather than sekreto. Its
`Types.pm` uses `builtin::is_bool`, so an SDK with station needs perl
5.36 or later.

That list is not maintained by hand - `tools/vendor.py` walks the three
`lib/Voxgig` trees and sekreto's `plugins/Voxgig` tree and copies every
`.pm` it finds, so a module added canonically and not carried here is
drift like any other.
A module here whose canonical source was deleted or renamed is an
orphan, reported by `vendor-check` and removed by `vendor-refresh`. And
the tool refuses to run at all without a voxgig/sekreto checkout and a
voxgig/plugin checkout, because a check that could not see their copies
would pass by looking at less. It copies from the checkouts' working
trees, so CI holds the payload to the sekreto and plugin `build.yml`
checks out, and a change to either one's perl port there fails
`vendor-check` until a refresh carries it here.

Refresh with `make vendor-refresh` from the voxgig/station root (edit
the canonical ports first, never here); `make vendor-check` fails on
any difference and runs in CI. In a generated project, never edit these
files at all - `add` is overwrite, and the next resync would silently
revert the edit.

## The one transform

`Station.pm`'s header paragraph points the reader the opposite way in
each copy: the canonical says "edit HERE, then refresh the vendored
copy", this copy says "edit THERE first". Same information, opposite
direction. `vendor.py` swaps it; nothing else in any file differs.

Nothing here adds a CPAN dependency: station, sekreto and plugin use
core Perl only. `Voxgig::Struct`, which station validates `station.json`
with (design station.md 10), is the one module it takes from the SDK
rather than from here. `Station/Struct.pm` is a shim that tries a plain
`require Voxgig::Struct` before any checkout lookup, so in a generated
SDK it resolves against the SDK's own vendored `lib/Voxgig/Struct.pm`
with no `STRUCT_HOME` and no sibling checkout in sight.
