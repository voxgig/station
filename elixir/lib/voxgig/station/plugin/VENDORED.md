# Vendored: voxgig/plugin, Elixir

Five modules of voxgig/plugin's elixir port, which hold station's ref
grammar, feature order and option ladder (design §3.3, §6.1, §8.4). Hex
has no package for plugin's elixir port, which has no `mix.exs`, so the
library carries them, and an application declares nothing more.

| file | source | why it is here |
|---|---|---|
| `types.ex` | plugin's `elixir/lib/voxgig_plugin/types.ex` | the value helpers the other four read data through |
| `error.ex` | `error.ex` there | the error the other four raise, which station turns into its own |
| `ref.ex` | `ref.ex` there | the ref grammar |
| `order.ex` | `order.ex` there | the feature order |
| `config.ex` | `config.ex` there | the option ladder |

Every file opens with a three-line stamp. Below it, a file is plugin's
as the checkout `make vendor-check` reads, which CI takes unpinned, as
it does for the perl payload's and the dart port's copies. One
transform: every `Voxgig.Plugin` becomes `Voxgig.Station.Plugin`. An
SDK generated with `secrets` carries plugin's whole elixir port under
plugin's own module names, and two applications that define one module
do not build as a release: Mix refuses them, and outside a release one
copy takes the other's place, with only a warning as it compiles.
`tools/vendor.py` also refuses a module whose code calls a part of
plugin these five leave out, as that call would compile, with a
warning, and fail only when it ran. A doc may name any module.

`make vendor-check` fails on a changed, missing or orphaned file and
runs in CI, and `make vendor-refresh` rewrites the copies. Both read a
plugin checkout (`PLUGIN_HOME`). Never edit here: move the checkout,
and refresh.

`ref.ex`, `feature.ex` and `profile.ex` call them. They are not
station's API: Elixir has no private modules, and an application
reaches plugin only through the station.
