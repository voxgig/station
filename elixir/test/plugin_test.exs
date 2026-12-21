# RUN: make test
# RUN-SOME: mix test test/plugin_test.exs
#
# W8.4: the ref grammar, the feature order and the option ladder are
# voxgig/plugin's, from the copy of its elixir port the library carries.
# These hold station's side of each call.

defmodule Voxgig.Station.PluginTest do
  use ExUnit.Case, async: false
  @moduletag :eitherbroker

  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Error
  alias Voxgig.Station.Feature
  alias Voxgig.Station.Json
  alias Voxgig.Station.Profile
  alias Voxgig.Station.Ref
  alias Voxgig.Station.Shape

  defp order_of(text),
    do: text |> Json.parse() |> Feature.resolve_order() |> Enum.map_join(",", & &1.name)

  defp banded(band), do: %{"order" => %{"band" => band}}

  defp canon(value), do: Descriptor.canonical_serialize(value)

  # A shape node that takes a map: `$MAP`, a map of its own, or a `$NOF`
  # with such an alternative.
  defp mapish("`$MAP`"), do: true
  defp mapish(node) when is_map(node), do: true
  defp mapish(["`$NOF`", _ | alts]), do: Enum.any?(alts, &mapish/1)
  defp mapish(_), do: false

  # The map-valued keys of a block under `api` or `sdk`, in the grammar.
  defp map_keys(level) do
    block = Shape.config_shape()["profiles"]["`$CHILD`"][level]["`$CHILD`"]
    for {key, node} <- block, mapish(node), do: key
  end

  test "plugin: a name outside the ref grammar orders like any other" do
    assert "Cache!,retry,two words" ==
             order_of(
               ~S({ "two words": { "order": { "after": "Cache!" } }, "Cache!": {},) <>
                 ~S( "retry": { "order": { "before": "two words" } } })
             )

    # A constraint names a feature, and plugin would match a ref's name
    # part too.
    assert "cache$eu,log,cache" ==
             order_of(
               ~S({ "cache$eu": {}, "log": { "order": { "before": "cache" } }, "cache": {} })
             )

    # `f1` is no feature here, and is the ref the second one goes under.
    assert "first,second" ==
             order_of(
               ~S({ "first": { "order": { "after": "f1" } }, "second": {}, "f1": { "active": false } })
             )

    err =
      assert_raise Error, fn ->
        order_of(
          ~S({ "z!": { "order": { "after": "x y" } }, "x y": { "order": { "after": "z!" } }, "free": {} })
        )
      end

    assert "station_feature_order" == err.code

    assert "station_feature_order: feature ordering constraints form a cycle among [x y, z!]" ==
             Exception.message(err)
  end

  test "plugin: a band orders by its value and keeps it" do
    rows =
      Feature.resolve_order(%{
        "far" => banded(1.0e12),
        "test" => %{},
        "station" => %{},
        "whole" => banded(7),
        "retry" => banded(0.5),
        "late" => banded(0.1 + 0.2),
        "soon" => banded(0.3),
        "cache" => banded(-3),
        "log" => %{},
        "flat" => banded(0.0),
        "minus" => banded(-0.0),
        "trace" => %{}
      })

    assert "cache:-3 flat:0.0 log:0 minus:-0.0 trace:0 soon:0.3 late:0.30000000000000004 " <>
             "retry:0.5 whole:7 station:100 test:200 far:1000000000000.0" ==
             Enum.map_join(rows, " ", &(&1.name <> ":" <> inspect(&1.band)))
  end

  # plugin turns a whole band into an integer, exactly. A rank is small
  # whatever the band.
  test "plugin: a band of any size orders and keeps it" do
    rows =
      Feature.resolve_order(%{
        "huge" => banded(1.0e300),
        "edge" => banded(1.0e19),
        "over" => banded(10 ** 30),
        "mid" => %{},
        "tiny" => banded(-1.0e300)
      })

    assert "tiny,mid,edge,over,huge" == Enum.map_join(rows, ",", & &1.name)
    assert [-1.0e300, 0, 1.0e19, 10 ** 30, 1.0e300] === Enum.map(rows, & &1.band)
  end

  test "plugin: a feature freed late takes its place" do
    # `alpha` waits for `zed`, then goes ahead of `beta`, which was ready
    # first.
    assert "zed,alpha,beta" ==
             order_of(
               ~S({ "alpha": { "order": { "after": "zed" } }, "beta": {},) <>
                 ~S( "zed": { "order": { "band": -1 } } })
             )

    # Past nine features a position is two digits long.
    names = for i <- 0..11, do: "n" <> Integer.to_string(i)

    assert Enum.join(Enum.sort(names), ",") ==
             names
             |> Map.new(&{&1, %{}})
             |> Feature.resolve_order()
             |> Enum.map_join(",", & &1.name)
  end

  test "plugin: a code-supplied block hands the SDK its values as given" do
    greet = fn name -> "hi " <> name end
    nested = %{"m" => %{"z" => true, "a" => false}, "third" => 0.1 + 0.2}
    features = %{"zz" => %{}, "aa" => %{"retries" => 2}}

    given = %{
      "zeta" => 1.0e300,
      "big" => 9_007_199_254_740_993,
      "nested" => nested,
      "hosts" => ["b", "a"],
      "greet" => greet,
      "none" => nil,
      "minus" => -0.0,
      "day" => ~D[2026-12-17]
    }

    config = %{
      "station" => 1,
      "profiles" => %{
        "default" => %{
          "api" => %{
            "pad" => %{"base" => "http://base", "options" => %{"kept" => "base", "zeta" => 1}}
          }
        },
        "live" => %{"sdk" => %{"pad" => %{"options" => given, "feature" => features}}}
      }
    }

    profile = Profile.resolve(config, "live")
    block = profile["sdk"]["pad"]

    # The overlay's options take the place of the base's, whole.
    assert given === block["options"]
    assert features === block["feature"]
    assert 9_007_199_254_740_993 === block["options"]["big"]
    assert -0.0 === block["options"]["minus"]
    assert Map.has_key?(block["options"], "none")
    assert "hi pad" == block["options"]["greet"].("pad")
    assert "http://base" == block["base"]

    # The api level is a report of its own, and holds no instance's block.
    assert ~S({"base":"http://base","options":{"kept":"base","zeta":1}}) ==
             canon(profile["api"]["pad"])
  end

  test "plugin: a profile resolved without validation refuses a key no ref can be" do
    for {level, key} <- [{"sdk", "bad key"}, {"api", "a b"}] do
      config = %{"station" => 1, "profiles" => %{"default" => %{level => %{key => %{}}}}}
      err = assert_raise Error, fn -> Profile.resolve(config, "default") end
      assert "station_instance_api" == err.code
      want = ~s(station_instance_api: profile "default" #{level} "#{key}")
      assert String.starts_with?(Exception.message(err), want), Exception.message(err)
    end

    # Both faults, in one refusal.
    both =
      assert_raise Error, fn ->
        Profile.resolve(
          Json.parse(
            ~S({ "station": 1, "profiles": { "default": { "sdk": { "bad key": {} } },) <>
              ~S( "live": { "api": { "a b": {} } } } })
          ),
          "default"
        )
      end

    assert String.contains?(Exception.message(both), ~S(sdk "bad key")), Exception.message(both)

    assert String.contains?(Exception.message(both), ~S(; profile "live" api "a b")),
           Exception.message(both)
  end

  test "plugin: a ladder refusal is station's own" do
    err =
      assert_raise Error, fn ->
        Profile.ladder("bad ref", "", Profile.ladder_doc("", %{}, %{}, %{}, %{}))
      end

    assert "station_instance_api" == err.code

    assert String.starts_with?(
             Exception.message(err),
             "station_instance_api: plugin/plugin_bad_name: "
           ),
           Exception.message(err)
  end

  test "plugin: every map-valued block key replaces, and only those" do
    # plugin merges a map deeply unless the shape says otherwise, so a
    # map-valued key missing here would widen an overlay silently.
    shape = Profile.block_shape()

    for level <- ["api", "sdk"] do
      keys = Enum.sort(map_keys(level))
      assert [] != keys, level
      assert keys == Enum.sort(Map.keys(shape)), level
    end

    assert Enum.all?(Map.values(shape), &(%{"$MERGE" => "replace"} == &1))

    for key <- map_keys("sdk") do
      profile =
        Profile.resolve(
          Json.parse(
            ~s({ "station": 1, "profiles": { "default": { "api": { "pad": { "#{key}":) <>
              ~S( { "a": 1, "b": { "c": 2 } } } }, "sdk": { "pad": {} } },) <>
              ~s( "live": { "api": { "pad": { "#{key}": { "b": { "d": 3 } } } } } } })
          ),
          "live"
        )

      assert ~S({"b":{"d":3}}) == canon(profile["sdk"]["pad"][key]), "sdk " <> key
      assert ~S({"b":{"d":3}}) == canon(profile["api"]["pad"][key]), "api " <> key
    end
  end

  test "plugin: a block that is no map is skipped" do
    config =
      Json.parse(
        ~S({ "station": 1, "profiles": {) <>
          ~S( "default": { "api": { "pad": 5, "pod": { "base": "http://pod" } },) <>
          ~S( "sdk": { "pad": "text", "pod": [1] } },) <>
          ~S( "live": { "api": { "pod": true }, "sdk": { "pod": null } } } })
      )

    # A struct is no block either, though only code can supply one.
    config = put_in(config, ["profiles", "live", "sdk", "pud"], ~D[2026-12-17])
    profile = Profile.resolve(config, "live")

    assert ~S({"pad":{},"pod":{"base":"http://pod"}}) == canon(profile["api"])

    assert ~S({"pad":{"active":true,"feature":{}},) <>
             ~S("pod":{"active":true,"base":"http://pod","feature":{}},) <>
             ~S("pud":{"active":true,"feature":{}}}) ==
             canon(profile["sdk"])
  end

  test "plugin: the selected profile overlays the base and no other does" do
    config =
      Json.parse(
        ~S({ "station": 1, "profiles": {) <>
          ~S( "default": { "api": { "pad": { "base": "http://api", "secret": "pad.base" } },) <>
          ~S( "sdk": { "pad$eu": { "base": "http://eu" } } },) <>
          ~S( "live": { "api": { "pad": { "base": "http://live" } },) <>
          ~S( "sdk": { "pad$eu": { "secret": "pad.live" } } },) <>
          ~S( "other": { "api": { "pad": { "base": "http://other" } },) <>
          ~S( "sdk": { "pad$eu": { "base": "http://other-eu" } } } } })
      )

    # base.api + base.sdk + overlay.api + overlay.sdk, lowest first: the
    # overlay's api block outranks the base's sdk block.
    live = Profile.resolve(config, "live")

    assert ~S({"active":true,"base":"http://live","feature":{},"secret":"pad.live"}) ==
             canon(live["sdk"]["pad$eu"])

    assert ~S({"base":"http://live","secret":"pad.base"}) == canon(live["api"]["pad"])

    base = Profile.resolve(config, "default")

    assert ~S({"active":true,"base":"http://eu","feature":{},"secret":"pad.base"}) ==
             canon(base["sdk"]["pad$eu"])

    assert ~S({"base":"http://api","secret":"pad.base"}) == canon(base["api"]["pad"])
  end

  test "plugin: a name reaches the grammar whole" do
    refute Ref.check_name("a\0b")
    refute Ref.check_tag("1\0")
    refute Ref.check_name(nil)
    refute Ref.check_tag(nil)
    refute Ref.check_name(7)
    refute Ref.check_tag(7)
    refute Ref.check_name("")
    assert Ref.check_tag("")
    assert Ref.check_name(String.duplicate("a", 1024))
    refute Ref.check_name(String.duplicate("a", 1025))
    assert Ref.check_tag(String.duplicate("0", 1024))
    refute Ref.check_tag(String.duplicate("0", 1025))

    # A letter is an ASCII letter.
    for name <- ["caf\u00e9", "cafe\u0301", "\u212a", "\uff41"] do
      refute Ref.check_name(name), name
      refute Ref.check_tag(name), name
    end

    # A binary that is not UTF-8 is no name, and no reason to raise.
    for name <- [<<0xFF>>, "caf" <> <<0xE9>>, "a" <> <<0xC0, 0x80>>] do
      refute Ref.check_name(name), inspect(name)
      refute Ref.check_tag(name), inspect(name)
      err = assert_raise Error, fn -> Ref.instance_ref(name) end
      assert "station_instance_api" == err.code
    end
  end

  # An SDK generated with `secrets` carries plugin's elixir port under
  # plugin's own names, and a release refuses two applications that define
  # one module.
  test "plugin: the copy station carries is under station's names" do
    {:ok, modules} = :application.get_key(:voxgig_station, :modules)
    names = Enum.map(modules, &Atom.to_string/1)

    assert [] == Enum.filter(names, &String.starts_with?(&1, "Elixir.Voxgig.Plugin"))

    for part <- ~w(Types Error Ref Order Config) do
      assert ("Elixir.Voxgig.Station.Plugin." <> part) in names, part
    end
  end
end
