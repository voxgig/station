# With STATION_SEKRETO=off the suites leave sekreto out, as an SDK without
# its own `secrets` feature does, and run only the tests tagged envonly or
# eitherbroker; a run with sekreto leaves the envonly tests out.
envonly = "off" == System.get_env("STATION_SEKRETO")

if envonly,
  do: ExUnit.start(include: [:envonly, :eitherbroker], exclude: [:test]),
  else: ExUnit.start(exclude: [:envonly])

# A developer's own proxy token must not attach the suites to their proxy.
home = Path.join(System.tmp_dir!(), "station-home-#{System.os_time()}")
File.mkdir_p!(home)
System.put_env("HOME", home)
System.at_exit(fn _ -> File.rm_rf(home) end)

# A sibling checkout of voxgig/<name>, found as every port finds one.
defmodule Voxgig.Station.TestHome do
  def find(var, name, marker) do
    here = __DIR__

    candidates = [
      System.get_env(var),
      Path.expand("../../../" <> name, here),
      Path.expand("../../../../" <> name, here),
      "/workspace/" <> name,
      "/home/user/" <> name
    ]

    case Enum.find(candidates, fn c -> is_binary(c) and File.exists?(Path.join(c, marker)) end) do
      nil -> raise "station: voxgig/#{name} not found - set #{var}"
      found -> Path.expand(found)
    end
  end
end

# A station, and its link to a proxy, would outlive the test that made it.
# Each test of these suites has a state table of its own, whose end ends both.
defmodule Voxgig.Station.TestCase do
  use ExUnit.CaseTemplate

  setup do
    on_exit(&end_table/0)
  end

  def end_table do
    holder = :ets.info(:voxgig_station_state, :owner)

    if is_pid(holder) do
      ref = Process.monitor(holder)
      Process.exit(holder, :kill)
      receive do: ({:DOWN, ^ref, :process, ^holder, _} -> :ok)
    end
  end
end

# The carried adapter is built of Voxgig.Struct nodes, which a generated SDK
# supplies. A suite that drives it compiles the struct port from its sibling
# checkout, the way conform_test.exs compiles omni.
defmodule Voxgig.Station.TestStruct do
  @marker "elixir/lib/voxgig_struct.ex"

  def load do
    unless Code.ensure_loaded?(Voxgig.Struct) do
      Code.require_file(Path.join(Voxgig.Station.TestHome.find("STRUCT_HOME", "struct", @marker), @marker))
    end

    :ok
  end
end

# The broker resolves through the Sekreto a generated SDK carries for its
# own `secrets` feature. The suites compile sekreto's elixir core and its
# mini vault, and voxgig/plugin's port under them, from their checkouts.
defmodule Voxgig.Station.TestSekreto do
  alias Voxgig.Station.TestHome

  def load do
    unless Code.ensure_loaded?(Sekreto) do
      plugin = TestHome.find("PLUGIN_HOME", "plugin", "elixir/lib/voxgig_plugin.ex")
      sekreto = TestHome.find("SEKRETO_HOME", "sekreto", "elixir/src/sekreto.ex")

      files =
        Path.wildcard(Path.join(plugin, "elixir/lib/**/*.ex")) ++
          Path.wildcard(Path.join(sekreto, "elixir/src/*.ex")) ++
          [Path.join(sekreto, "elixir/plugins/minivault.ex")]

      {:ok, _modules, _warnings} = Kernel.ParallelCompiler.compile(files)
    end

    :ok
  end
end

# open() validates a config with struct, which a generated SDK supplies.
Voxgig.Station.TestStruct.load()

if not envonly, do: Voxgig.Station.TestSekreto.load()
