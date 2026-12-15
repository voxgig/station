# RUN: make test
# RUN-SOME: mix test test/declarative_test.exs
#
# The declarative front door (station design 6.2, 6.4, 8.7): the cases
# that need a constructor to call. The pure halves are the corpus's.

defmodule Voxgig.Station.DeclarativeTest do
  use ExUnit.Case, async: false
  @compile {:no_warn_undefined, Voxgig.Struct}

  alias Voxgig.Station
  alias Voxgig.Station.Adapter
  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Error
  alias Voxgig.Station.Feature
  alias Voxgig.Station.Json
  alias Voxgig.Struct, as: S

  @secret "STATIONTEST_ONE_APIKEY"

  defmodule PadSDK do
    def new(options) do
      send(self(), {:pad, options})
      :pad
    end
  end

  # Each case starts and ends with no ambient station and no factories.
  setup do
    Station.reset()
    Station.reset_factories()

    on_exit(fn ->
      Station.reset()
      Station.reset_factories()
      System.delete_env(@secret)
    end)

    :ok
  end

  # A station over one profile, the env provider first: `extra` is the rest
  # of the profile, as JSON text.
  defp profile_station(extra, provider \\ ~S({ "kind": "env" })) do
    config_station(
      ~S({ "station": 1, "profiles": { "default": { "secrets": { "providers": [ ) <>
        provider <> " ] }" <> extra <> " } } }"
    )
  end

  defp config_station(text), do: Station.new(%{"config" => Json.parse(text), "proxy" => "off"})

  defp sdk_config(name, slug) do
    %{
      "main" => %{"name" => name, "slug" => slug, "version" => "0.0.1", "target" => "elixir"},
      "feature" => %{"test" => %{}},
      "options" => %{
        "base" => "http://localhost:8000",
        "auth" => %{"prefix" => ""},
        "entity" => %{"todo" => %{}}
      }
    }
  end

  defp entries(list) do
    if S.islist(list) and S.size(list) > 0,
      do: Enum.map(0..(S.size(list) - 1), &S.getelem(list, &1)),
      else: []
  end

  # A generated package's constructor, standing in: the client keeps the
  # options it was built with, and its features in the order
  # options.feature lists them. It binds with the station entry station
  # placed, where the instance name rides (design 7.5), as the generated
  # feature does.
  defp fake_construct(config) do
    fn options ->
      listed = entries(S.getprop(options, "feature"))
      client = S.jm(["mode", "live"])
      S.setprop(client, "features", Enum.map(listed, &S.jm(["name", S.getprop(&1, "name")])))
      ok = fn _fctx, _url, _def -> {S.jm(["status", 200, "headers", S.jm([])]), nil} end
      utility = S.jm(["fetcher", ok])

      ctx =
        S.jm([
          "client",
          client,
          "utility",
          utility,
          "options",
          options,
          "config",
          Adapter.to_node(config)
        ])

      case Enum.find(listed, &("station" == S.getprop(&1, "name"))) do
        nil -> Error.fail("station_no_plugin", "the options carry no station")
        entry -> Adapter.feature_binding(ctx, entry)
      end

      %{
        names: Enum.map(listed, &S.getprop(&1, "name")),
        feature: Map.new(listed, &{S.getprop(&1, "name"), Adapter.plain(&1)}),
        options: options,
        utility: utility
      }
    end
  end

  defp provide(config \\ sdk_config("Taskpad", "taskpad")),
    do: Station.provide(config["main"]["slug"], config, fake_construct(config))

  defp names(rows, key \\ "name"), do: Enum.map(rows, & &1[key])

  defp failure(body) do
    body.()
    {"", ""}
  rescue
    err in Error -> {err.code, Exception.message(err)}
  end

  defp warnings(events) do
    for %{"meta" => %{"warn" => warn}} <- events, is_binary(warn), do: warn
  end

  # One request through the instance's transport; the inner fetcher reports
  # what reached the wire.
  defp through(st, name, url, headers \\ []) do
    me = self()

    inner = fn _fctx, _url, fetchdef ->
      send(me, {:sent, Adapter.plain(fetchdef)})
      {S.jm(["status", 200, "headers", S.jm([])]), nil}
    end

    fctx = S.jm(["client", S.jm(["mode", "live"])])

    Adapter.transport(
      st,
      name,
      inner,
      fctx,
      url,
      S.jm(["method", "GET", "headers", S.jm(headers)])
    )
  end

  test "provide is idempotent and conflicts loudly" do
    construct = fake_construct(sdk_config("Taskpad", "taskpad"))
    first = Station.provide("taskpad", sdk_config("Taskpad", "taskpad"), construct)
    again = Station.provide("taskpad", sdk_config("Taskpad", "taskpad"), construct)
    assert first == again
    assert ["taskpad"] == Station.provided()

    # Normalized at provide time, so check() reads the feature schema with
    # nothing constructed.
    assert "taskpad" == first.descriptor["slug"]

    assert {"station_factory_conflict", _} =
             failure(fn ->
               Station.provide("taskpad", sdk_config("Taskpad", "taskpad"), &Function.identity/1)
             end)

    # One constructor with another config is another build of the SDK.
    assert {"station_factory_conflict", _} =
             failure(fn ->
               Station.provide("taskpad", sdk_config("Other", "taskpad"), construct)
             end)

    # A generated module is a constructor too, by its new/1.
    Station.provide("pad", sdk_config("Pad", "pad"), PadSDK)
    st = profile_station(~S(, "sdk": { "pad$eu": {} }))
    assert :pad == Station.sdk(st, "pad$eu")
    assert_received {:pad, options}
    station = Enum.find(Adapter.plain(options)["feature"], &("station" == &1["name"]))
    assert "pad$eu" == station["instance"], "in sdkgen's list form, init order"

    assert_raise ArgumentError, fn -> Station.provide("bad", sdk_config("Bad", "bad"), "nope") end
  end

  test "of many processes providing one api at once, one wins and the rest conflict" do
    me = self()

    racers =
      for n <- 1..12 do
        config = sdk_config("Pad#{n}", "taskpad")

        Task.async(fn ->
          send(me, {:ready, self()})
          receive do: (:go -> nil)
          failure(fn -> Station.provide("taskpad", config, fake_construct(config)) end)
        end)
      end

    for _ <- racers, do: assert_receive({:ready, _})
    for racer <- racers, do: send(racer.pid, :go)
    outcomes = Task.await_many(racers)

    assert 1 == Enum.count(outcomes, &(&1 == {"", ""})), inspect(outcomes)
    assert 11 == Enum.count(outcomes, &match?({"station_factory_conflict", _}, &1))
  end

  test "order: an entry that is not a map is active unless it is false" do
    ordered = Feature.resolve_order(%{"a" => nil, "b" => true, "c" => false})
    assert ["a", "b"] == Enum.map(ordered, & &1.name)
  end

  test "order: equal bands go by name, as a map keeps no declared order" do
    ordered =
      Feature.resolve_order(%{
        "zeta" => %{},
        "alpha" => %{},
        "mid" => %{"order" => %{"band" => -1}}
      })

    assert ["mid", "alpha", "zeta"] == Enum.map(ordered, & &1.name)
  end

  test "the declared order reaches the constructor as init order" do
    provide(
      Map.put(sdk_config("Taskpad", "taskpad"), "feature", %{
        "ratelimit" => %{},
        "retry" => %{},
        "test" => %{}
      })
    )

    st =
      profile_station(
        ~S(, "sdk": { "taskpad": { "feature": { "retry": { "retries": 2 }, "ratelimit": { "order": { "before": "retry" } } } } })
      )

    # ratelimit outside retry, so retry initialises first.
    assert ["station", "retry", "ratelimit"] == Station.sdk(st, "taskpad").names

    tuned =
      Station.create(
        st,
        "taskpad",
        Json.parse(~S({ "feature": { "retry": { "retries": 5 }, "test": {} } }))
      )

    assert ["test", "station", "retry", "ratelimit"] == tuned.names,
           "a per-call feature joins the order"

    assert 5 == tuned.feature["retry"]["retries"], "the per-call option wins"
    assert true == tuned.feature["retry"]["active"], "merged entries stay active"

    listed =
      Station.create(
        st,
        "taskpad",
        Json.parse(~S({ "feature": [{ "name": "retry", "retries": 7 }] }))
      )

    assert 7 == listed.feature["retry"]["retries"], "the list form is read too"
  end

  test "close warns of what no instance used" do
    provide()

    st =
      profile_station(
        ~S(, "api": { "taskpad": { "base": "http://s" }, "tsakpad": { "base": "http://t" }, "pets": {}, "billing": {} },) <>
          ~S( "sdk": { "taskpad$eu": {}, "taskpad$us": {}, "taskpad$ca": {}, "pets$off": { "active": false } })
      )

    Station.sdk(st, "taskpad$eu")
    Station.create(st, "taskpad$ca")

    billing = S.jm(["client", S.jm(["features", [S.jm(["name", "station"])]])])
    S.setprop(billing, "config", Adapter.to_node(sdk_config("Billing", "billing")))
    S.setprop(billing, "options", S.jm([]))
    S.setprop(billing, "utility", S.jm([]))
    Adapter.feature_binding(billing, S.jm(["station", fn -> st end, "calleropts", S.jm([])]))

    before = length(Station.events(st))
    Station.close(st)

    assert [
             "declared instance \"taskpad$us\" was never built",
             "api block \"tsakpad\" is referenced by no instance"
           ] == warnings(Enum.drop(Station.events(st), before))
  end

  test "sdk caches, create autotags, and the alias carries the block" do
    provide()

    st =
      profile_station(
        ~S(, "sdk": { "taskpad": { "base": "http://declared", "secret": "declared.name", "policy": { "hosts": ["api.test"] } } })
      )

    one = Station.sdk(st, "taskpad")
    assert one === Station.sdk(st, "taskpad"), "sdk() caches by name"

    # The registry is keyed by the INSTANCE.
    assert ["taskpad"] == names(Station.plugins(st))
    assert "declared.name" == hd(Station.plugins(st))["secretname"]

    # create() is UNCACHED and takes the lowest free integer tag.
    extra = Station.create(st, "taskpad")
    assert one.utility != extra.utility, "create() is uncached"
    assert ["taskpad", "taskpad$1"] == Enum.sort(names(Station.plugins(st)))

    # The alias carries the block, not just the secret: its hosts govern
    # the tagged instance's transport.
    tagged = Enum.find(Station.plugins(st), &("taskpad$1" == &1["name"]))
    assert "declared.name" == tagged["secretname"], "the derived name follows the DECLARED ref"

    assert {nil, %Error{code: "station_host_allow"}} =
             through(st, "taskpad$1", "http://elsewhere.test/x")

    # A tag a profile declares is never assigned to another client.
    reserved = profile_station(~S(, "sdk": { "taskpad": {}, "taskpad$1": {} }))
    Station.create(reserved, "taskpad")
    assert ["taskpad$2"] == names(Station.plugins(reserved))
    assert Descriptor.secretname_default("taskpad") == hd(Station.plugins(reserved))["secretname"]
  end

  test "build refuses unknown, inactive and factoryless instances" do
    st = profile_station(~S(, "sdk": { "taskpad": {}, "off": { "active": false } }))

    {code, message} = failure(fn -> Station.sdk(st, "nope") end)
    assert "station_no_instance" == code
    assert message =~ "declared: [off, taskpad]"

    assert {"station_instance_inactive", _} = failure(fn -> Station.sdk(st, "off") end)

    # The message names the remedy this port offers, and says plainly that
    # `package` is not honoured here.
    {code, message} = failure(fn -> Station.sdk(st, "taskpad") end)
    assert "station_no_factory" == code
    assert message =~ "Station.provide"
    assert message =~ "`package` is not honoured"

    Station.close(st)
    assert {"station_no_plugin", _} = failure(fn -> Station.sdk(st, "taskpad") end)
  end

  test "a configured package warns once at open" do
    st =
      profile_station(
        ~S(, "api": { "taskpad": { "package": "@acme/taskpad-sdk" } }, "sdk": { "taskpad": {}, "taskpad$eu": {} })
      )

    warns =
      Enum.filter(
        Station.events(st),
        &(warnings([&1]) |> Enum.any?(fn w -> w =~ "`package` is not honoured" end))
      )

    assert 1 == length(warns), "one event per api, at open, once"
    assert "taskpad" == hd(warns)["api"]
  end

  test "features_of merges levels and records provenance" do
    st =
      config_station(
        ~S({ "station": 1, "profiles": { "default": { "feature": { "retry": { "max": 1, "wait": 100 } },) <>
          ~S( "api": { "taskpad": { "feature": { "retry": { "max": 2 } } } },) <>
          ~S( "sdk": { "taskpad$test": { "feature": { "retry": { "max": 3 } } } } } } })
      )

    set = Station.features_of(st, "taskpad$test")
    assert 3 == set["merged"]["retry"]["max"]
    assert 100 == set["merged"]["retry"]["wait"]
    assert "default.sdk" == set["from"]["retry"]["max"], "last writer wins"
    assert "default.feature" == set["from"]["retry"]["wait"]

    # The implicit `station` row is for ordering only.
    assert ["retry", "station"] == set["ordered"]
    assert not Map.has_key?(set["merged"], "station")
  end

  test "features_of takes the named profile over the default" do
    config =
      Json.parse(
        ~S({ "station": 1, "profiles": { "default": { "feature": { "retry": { "max": 1, "wait": 100 } } },) <>
          ~S( "eu": { "sdk": { "taskpad": { "feature": { "retry": { "max": 4 } } } } } } })
      )

    st = Station.new(%{"config" => config, "profile" => "eu", "proxy" => "off"})
    set = Station.features_of(st, "taskpad")
    assert 4 == set["merged"]["retry"]["max"], "the overlay wins"
    assert 100 == set["merged"]["retry"]["wait"], "the base survives"
    assert "eu.sdk" == set["from"]["retry"]["max"]
    assert "default.feature" == set["from"]["retry"]["wait"]
  end

  test "features_of composes the policy budget into ratelimit" do
    st =
      config_station(
        ~S({ "station": 1, "profiles": { "default": { "sdk": { "taskpad": {) <>
          ~S( "feature": { "ratelimit": { "spread": true } }, "policy": { "budget": { "rps": 5, "concurrency": 2 } } } } } } })
      )

    set = Station.features_of(st, "taskpad")

    assert %{"active" => true, "rate" => 5, "burst" => 2, "spread" => true} ==
             set["merged"]["ratelimit"]

    assert "policy.budget" == set["from"]["ratelimit"]["rate"]
    assert "policy.budget" == set["from"]["ratelimit"]["burst"]
    assert "policy.budget" == set["from"]["ratelimit"]["active"]
  end

  test "the feature check catches unknown features and options" do
    {descriptor, _} =
      Descriptor.normalize(
        Json.parse(
          ~S({ "main": { "name": "Pad", "slug": "pad" }, "feature": { "retry": { "options": { "max": 1, "spread": true }, "strict": true } } })
        ),
        nil
      )

    assert Map.has_key?(hd(descriptor["features"]), "options")

    faults =
      Feature.check(
        Json.parse(~S({ "retry": { "active": true, "retires": 5, "max": "three" }, "nope": {} })),
        descriptor
      )

    assert ["station_feature_unknown", "station_feature_option", "station_feature_option"] ==
             Enum.map(faults, & &1.code),
           "sorted by feature, then by option key"

    assert Enum.at(faults, 0).message =~ "it declares [retry]"
    assert Enum.at(faults, 1).message =~ "expects number, but found string"
    assert Enum.at(faults, 2).message =~ "declares no option \"retires\""
    assert not Enum.any?(faults, &("active" == &1.key)), "reserved keys are never options"
  end

  test "the feature check reads optspec and strict" do
    {descriptor, _} =
      Descriptor.normalize(
        Json.parse(
          ~S({ "main": { "name": "Joplin", "slug": "joplin" }, "feature": {) <>
            ~S( "test": { "options": { "active": false }, "optspec": { "entity": "`$MAP`", "net": "`$MAP`" },) <>
            ~S( "strict": false, "transport": "base" }, "retry": { "options": { "retries": 2 } } } })
        ),
        nil
      )

    accepted =
      Json.parse(
        ~S({ "test": { "active": true, "entity": { "note": {} }, "net": { "offline": true } }, "retry": { "retires": 5 } })
      )

    assert [] == Feature.check(accepted, descriptor)
    assert [fault] = Feature.check(Json.parse(~S({ "test": { "net": "offline" } })), descriptor)
    assert fault.message =~ "expects map, but found string"
  end

  test "build runs the feature check" do
    provide()

    st =
      profile_station(~S(, "sdk": { "taskpad": { "feature": { "nosuch": { "active": true } } } }))

    {code, message} = failure(fn -> Station.sdk(st, "taskpad") end)
    assert "station_feature_unknown" == code
    assert message =~ "no feature \"nosuch\""
    assert [] == Station.plugins(st), "nothing was constructed"
  end

  test "create holds the call's own order against station's pin" do
    config =
      Map.put(sdk_config("Taskpad", "taskpad"), "feature", %{"ratelimit" => %{}, "retry" => %{}})

    fake = fake_construct(config)
    me = self()

    Station.provide("taskpad", config, fn options ->
      send(me, :built)
      fake.(options)
    end)

    st = profile_station(~S(, "sdk": { "taskpad": {} }))

    for feature <- [
          ~S({ "retry": { "order": { "after": "station" } } }),
          ~S([{ "name": "ratelimit", "order": { "band": 150 } }])
        ] do
      {code, _} =
        failure(fn ->
          Station.create(st, "taskpad", Json.parse(~S({ "feature": ) <> feature <> " }"))
        end)

      assert "station_feature_order" == code, feature
    end

    refute_received :built

    kept =
      Station.create(
        st,
        "taskpad",
        Json.parse(
          ~S({ "feature": [{ "name": "retry", "active": true }, { "name": "ratelimit", "order": { "before": "station" } }] })
        )
      )

    assert ["station", "retry", "ratelimit"] == kept.names
  end

  test "create checks the call's own features before constructing" do
    config =
      Map.put(
        sdk_config("Taskpad", "taskpad"),
        "feature",
        Json.parse(
          ~S({ "retry": { "options": { "max": 3, "wait": 100 }, "strict": true }, "test": {} })
        )
      )

    fake = fake_construct(config)
    me = self()

    Station.provide("taskpad", config, fn options ->
      send(me, :built)
      fake.(options)
    end)

    st = profile_station(~S(, "sdk": { "taskpad": {}, "taskpad$t": {} }))

    {code, message} =
      failure(fn ->
        Station.create(
          st,
          "taskpad",
          Json.parse(~S({ "feature": { "ratelimt": { "active": true } } }))
        )
      end)

    assert "station_feature_unknown" == code
    assert message =~ "no feature \"ratelimt\""

    {code, message} =
      failure(fn ->
        Station.create(
          st,
          "taskpad$t",
          Json.parse(~S({ "feature": [{ "name": "retry", "retires": 5 }] }))
        )
      end)

    assert "station_feature_option" == code
    assert message =~ "no option \"retires\""
    refute_received :built

    # Station's own entry is station's to place, so an SDK that declares
    # no station feature still takes one per call, and the caller's keys
    # ride on it.
    made =
      Station.create(
        st,
        "taskpad",
        Json.parse(
          ~S({ "feature": { "station": { "active": true, "secret": "per.call" }, "retry": { "max": 5 } } })
        )
      )

    assert_received :built
    assert 5 == made.feature["retry"]["max"], "the per-call option reaches the SDK"
    assert [%{"name" => "taskpad$1", "secretname" => "per.call"}] = Station.plugins(st)
  end

  test "features_of answers an auto-tagged client from its declaration" do
    provide(
      Map.put(sdk_config("Taskpad", "taskpad"), "feature", %{"retry" => %{}, "test" => %{}})
    )

    st =
      profile_station(
        ~S(, "api": { "taskpad": { "feature": { "retry": { "active": true, "max": 1 } } } },) <>
          ~S( "sdk": { "taskpad$eu": { "feature": { "retry": { "max": 4 } } } })
      )

    made = Station.create(st, "taskpad$eu")
    assert "taskpad$1" == made.feature["station"]["instance"], "the tag"
    assert 4 == made.feature["retry"]["max"], "built from its declaration"

    set = Station.features_of(st, "taskpad$1")
    assert 4 == set["merged"]["retry"]["max"], "the tag answers from the block it was built from"
    assert "default.sdk" == set["from"]["retry"]["max"]
    assert "default.api" == set["from"]["retry"]["active"]
  end

  test "instances reports the declared, and check constructs the active" do
    provide()
    st = profile_station(~S(, "sdk": { "taskpad": {}, "taskpad$off": { "active": false } }))

    rows = Station.instances(st)
    assert ["taskpad", "taskpad$off"] == names(rows), "one row per DECLARED instance"
    assert [true, false] == Enum.map(rows, & &1["active"])
    assert false == hd(rows)["live"], "declared, not yet live"

    assert %{"ok" => ["taskpad"], "failed" => []} == Station.check(st)
    assert %{"live" => true, "rung" => "R1"} = hd(Station.instances(st)), "check() constructed it"
  end

  test "check turns a deferred failure into one report" do
    st = profile_station(~S(, "sdk": { "taskpad": {} }))

    assert %{"ok" => [], "failed" => [%{"name" => "taskpad", "code" => "station_no_factory"}]} =
             Station.check(st)
  end

  test "check reports a feature fault without constructing" do
    provide()

    st =
      profile_station(~S(, "sdk": { "taskpad": { "feature": { "nosuch": { "active": true } } } }))

    assert %{"failed" => [%{"code" => "station_feature_unknown"}]} = Station.check(st)
    assert [] == Station.plugins(st), "nothing was constructed"
  end

  # The provider's prefix stands for a store that holds nothing beside the
  # plain env provider.
  test "warm resolves declared names and misses the rest" do
    System.put_env(@secret, "v-one")

    blocks =
      ~S(, "api": { "taskpad": { "secret": "stationtest_one.apikey" } },) <>
        ~S( "sdk": { "taskpad": {}, "taskpad$eu": {}, "taskpad$off": { "active": false } })

    cold = profile_station(blocks, ~S({ "kind": "env", "prefix": "NOSUCHSTORE_" }))
    assert %{"warmed" => [], "missed" => ["taskpad", "taskpad$eu"]} == Station.warm(cold)

    st = profile_station(blocks)
    assert "[v-one]" == Station.redact(st, "[v-one]"), "nothing held before warm"
    assert %{"warmed" => ["taskpad", "taskpad$eu"], "missed" => []} == Station.warm(st)
    assert "[v-one]" != Station.redact(st, "[v-one]"), "warm resolved into the broker"

    # An explicit name is an explicit request, inactive included.
    assert %{"warmed" => ["taskpad$off"]} = Station.warm(st, ["taskpad$off"])

    # A name nobody declared is a miss, not a lookup.
    assert %{"warmed" => [], "missed" => ["taskpad$prodd"]} == Station.warm(st, ["taskpad$prodd"])
  end

  # A hoisted credential answers for its own instance alone, so the
  # instance sharing its secret name warms only off the store.
  test "warm answers a hoisted credential for its own instance alone" do
    System.put_env(@secret, "v-one")

    blocks =
      ~S(, "api": { "taskpad": { "secret": "stationtest_one.apikey" } }, "sdk": { "taskpad$a": {}, "taskpad$b": {} })

    warm = fn names, provider ->
      st = profile_station(blocks, provider)
      Station.hoist(st, "taskpad$a", "sk-resident-a")
      Station.warm(st, names)
    end

    empty = ~S({ "kind": "env", "prefix": "NOSUCHSTORE_" })

    for names <- [["taskpad$a", "taskpad$b"], ["taskpad$b", "taskpad$a"]] do
      assert %{"warmed" => ["taskpad$a"], "missed" => ["taskpad$b"]} == warm.(names, empty)
    end

    assert %{"warmed" => ["taskpad$a", "taskpad$b"]} =
             warm.(["taskpad$a", "taskpad$b"], ~S({ "kind": "env" }))
  end

  test "every instance sharing a secret reads the one value" do
    System.put_env(@secret, "v-one")
    provide()

    st =
      profile_station(
        ~S(, "api": { "taskpad": { "secret": "stationtest_one.apikey" } }, "sdk": { "taskpad": {}, "taskpad$eu": {} })
      )

    assert %{"warmed" => ["taskpad", "taskpad$eu"]} = Station.warm(st)

    # The variable that bootstrapped the cache is gone: each instance reads
    # the value cached under the secret's name.
    System.delete_env(@secret)

    for name <- ["taskpad", "taskpad$eu"] do
      Station.sdk(st, name)

      assert {_res, nil} =
               through(st, name, "http://localhost:8000/api/todo", [
                 "authorization",
                 Voxgig.Station.Secrets.placeholder_for(name)
               ])

      assert_received {:sent, %{"headers" => %{"authorization" => "v-one"}}}, name
    end
  end

  test "the shared descriptor does not carry per-instance feature state" do
    provide(
      Map.put(sdk_config("Stripe", "stripe"), "feature", %{
        "retry" => %{"options" => %{"retries" => 1}}
      })
    )

    st =
      profile_station(
        ~S(, "sdk": { "stripe$on": { "feature": { "retry": { "active": true } } },) <>
          ~S( "stripe$off": { "feature": { "retry": { "active": false } } } })
      )

    Station.sdk(st, "stripe$on")
    Station.sdk(st, "stripe$off")

    shared = Station.descriptor_of(st, "stripe$on")
    assert shared == Station.descriptor_of(st, "stripe$off")

    assert [%{"name" => "retry", "active" => false}] = shared["features"],
           "no per-instance activation"

    assert true == Station.features_of(st, "stripe$on")["merged"]["retry"]["active"]
    assert false == Station.features_of(st, "stripe$off")["merged"]["retry"]["active"]
  end

  test "the features view narrows rows to the named feature" do
    st =
      config_station(
        ~S({ "station": 1, "profiles": { "default": { "sdk": {) <>
          ~S( "pad": { "feature": { "debug": { "level": 2 }, "retry": {} } },) <>
          ~S( "pad$eu": { "feature": { "retry": {} } }, "other": { "feature": { "debug": { "level": 9 } } } } } } })
      )

    assert 3 == length(Station.features(st)), "one row per declared instance"

    # The string shorthand is loose: this instance or this api.
    assert ["pad", "pad$eu"] == names(Station.features(st, "pad"), "instance")

    rows = Station.features(st, %{"feature" => "debug"})
    assert ["other", "pad"] == names(rows, "instance")
    assert ["debug"] == Enum.at(rows, 1)["ordered"]

    assert not Map.has_key?(Enum.at(rows, 1)["merged"], "retry"),
           "the row is narrowed to the feature"

    assert "default.sdk" == Enum.at(rows, 1)["from"]["debug"]["level"]

    assert ["pad", "pad$eu"] == names(Station.features(st, %{"api" => "pad"}), "instance")
    assert ["pad$eu"] == names(Station.features(st, instance: "pad$eu"), "instance")
  end

  test "the block prefers the declared instance over the api" do
    st =
      config_station(
        ~S({ "station": 1, "profiles": { "default": {) <>
          ~S( "api": { "pad": { "base": "http://api", "policy": { "hosts": ["wide.test"] } } },) <>
          ~S( "sdk": { "pad$eu": { "policy": { "hosts": ["eu.test"] } } } } } })
      )

    assert "http://api" == Adapter.plain(Station.options(st, "pad$eu"))["base"]
    assert {nil, %Error{code: "station_host_allow"}} = through(st, "pad$eu", "http://wide.test/x")

    # Never declared: an imperative instance still gets the api block.
    assert "http://api" == Adapter.plain(Station.options(st, "pad$adhoc"))["base"]
    assert {_res, nil} = through(st, "pad$adhoc", "http://wide.test/x")
  end

  test "one name binds one client" do
    st =
      config_station(~S({ "station": 1, "profiles": { "default": { "sdk": { "pad$eu": {} } } } }))

    bind = fn ->
      ctx =
        S.jm([
          "client",
          S.jm(["features", [S.jm(["name", "station"])]]),
          "config",
          Adapter.to_node(sdk_config("Pad", "pad")),
          "options",
          S.jm([]),
          "utility",
          S.jm([])
        ])

      Adapter.feature_binding(ctx, S.jm(["station", fn -> st end, "instance", "pad$eu"]))
    end

    assert %{slug: "pad$eu"} = bind.()
    {code, message} = failure(bind)
    assert "station_bound_twice" == code
    assert message =~ "instance \"pad$eu\" is already registered"
  end

  test "an instance's events name its api" do
    st =
      config_station(
        ~S({ "station": 1, "profiles": { "default": { "sdk": { "pad$eu": { "policy": { "hosts": ["eu.test"] } } } } } })
      )

    assert {_res, nil} = through(st, "pad$eu", "http://eu.test/x")
    assert {nil, %Error{}} = through(st, "pad$eu", "http://wide.test/x")

    binding = %{station: st, slug: "pad$eu"}
    ctx = S.jm(["op", S.jm(["entity", "note", "name", "load"]), "result", S.jm(["ok", true])])
    Enum.each(["PrePoint", "PreDone"], &Adapter.hook(binding, &1, ctx))

    rows =
      for ev <- Station.events(st),
          ev["kind"] in ["http", "error", "op"],
          do: {ev["kind"], ev["plugin"], ev["api"]}

    assert [{"http", "pad$eu", "pad"}, {"error", "pad$eu", "pad"}, {"op", "pad$eu", "pad"}] ==
             rows
  end

  test "options names the instance on its station entry, and keeps it out of the SDK's" do
    st =
      config_station(
        ~S({ "station": 1, "profiles": { "default": { "sdk": { "pad$eu": { "options": { "n": 1 } } } } } })
      )

    seen = Adapter.plain(Station.options(st, "pad$eu", %{"m" => 2}))
    assert %{"n" => 1, "m" => 2} = seen
    assert "pad$eu" == seen["feature"]["station"]["instance"]
    assert not Map.has_key?(seen, "instance")

    # A name the grammar refuses fails before anything is built.
    assert {"station_instance_api", _} = failure(fn -> Station.options(st, "pad$e u") end)
  end

  test "validation runs at open, and a failed open leaves no ambient" do
    bad =
      Json.parse(
        ~S({ "station": 1, "profiles": { "default": { "sdk": { "pad": { "secrets": "x" } } } } })
      )

    assert {"station_config_invalid", _} =
             failure(fn -> Station.new(%{"config" => bad, "proxy" => "off"}) end)

    assert {"station_config_invalid", _} =
             failure(fn -> Station.open(%{"config" => bad, "proxy" => "off"}) end)

    assert nil == Station.current(), "no ambient after a failed open"
  end
end
