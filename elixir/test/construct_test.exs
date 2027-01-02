# RUN: make test
# RUN-SOME: mix test test/construct_test.exs
#
# A port of typescript/test/construct.test.ts and of the allowlist half of
# typescript/test/policy.test.ts, which are canonical: what construction
# hands an SDK, what the transport places, and what the allowlist refuses
# (design station.md 3.6, 5.3, 16). The fake SDKs are built of
# Voxgig.Struct nodes; test_helper.exs loads them.

defmodule Voxgig.Station.ConstructTest do
  use Voxgig.Station.TestCase, async: false
  @compile {:no_warn_undefined, Voxgig.Struct}
  @moduletag :eitherbroker

  alias Voxgig.Station
  alias Voxgig.Station.Adapter
  alias Voxgig.Station.Error
  alias Voxgig.Struct, as: S

  @value "sk-live 1"
  @encoded "sk-live%201"

  setup_all do
    Voxgig.Station.TestStruct.load()
  end

  setup do
    Station.reset()
    Station.reset_factories()

    on_exit(fn ->
      Station.reset()
      Station.reset_factories()
      System.delete_env("NOTES_APIKEY")
    end)

    :ok
  end

  # An SDK that reads its options once, when it is constructed (design
  # 3.6), so a feature that writes them later reaches nothing. Its auth
  # step places what it read, as the scenario's `auth` says. The scenario
  # rides the process dictionary, since connect takes a module.
  defmodule TableSDK do
    @compile {:no_warn_undefined, Voxgig.Struct}
    alias Voxgig.Station.Adapter
    alias Voxgig.Struct, as: S

    def new(options) do
      {config, auth, wire} = Process.get(__MODULE__)
      feature = S.getprop(options, "feature")
      table = options |> Adapter.plain() |> Map.drop(["feature", "extend"])
      client = S.jm(["mode", "live", "features", [S.jm(["name", "station"])]])

      fetcher = fn _fctx, url, fetchdef ->
        sent = %{"url" => url, "headers" => Adapter.plain(S.getprop(fetchdef, "headers"))}
        Agent.update(wire, &(&1 ++ [sent]))
        {S.jm(["status", 200, "headers", S.jm([])]), nil}
      end

      utility = S.jm(["fetcher", fetcher])
      kept = Adapter.to_node(Map.put(table, "feature", Adapter.plain(feature)))

      ctx =
        S.jm(["client", client, "config", Adapter.to_node(config), "options", kept, "utility", utility])

      own = Enum.find(entries(S.getprop(options, "extend")), &("station" == S.getprop(&1, "name")))
      if nil != own, do: S.getprop(own, "init").(ctx, station_entry(feature))

      S.setprop(client, "table", fn -> table end)
      S.setprop(client, "ctx", ctx)
      S.setprop(client, "station", own)

      S.setprop(client, "call", fn op ->
        placed = auth.(table)
        url = "https://api.example.com/v1/notes" <> if(placed["query"], do: "?" <> placed["query"], else: "")
        headers = Map.merge(%{"accept" => "application/json"}, placed["headers"] || %{})
        fctx = if nil == op, do: S.jm(["client", client]), else: S.jm(["client", client, "op", Adapter.to_node(op)])
        fetchdef = Adapter.to_node(%{"method" => "GET", "url" => url, "headers" => headers})
        S.getprop(utility, "fetcher").(fctx, url, fetchdef)
      end)

      client
    end

    defp station_entry(feature) do
      if S.islist(feature),
        do: Enum.find(entries(feature), &("station" == S.getprop(&1, "name"))),
        else: S.getprop(feature, "station")
    end

    defp entries(list) do
      if S.islist(list) and S.size(list) > 0,
        do: Enum.map(0..(S.size(list) - 1), &S.getelem(list, &1)),
        else: []
    end
  end

  defp scenario(slug, extra, auth) do
    config =
      Map.merge(
        %{
          "main" => %{"slug" => slug, "name" => slug, "version" => "1.0.0", "target" => "elixir"},
          "options" => %{"auth" => %{"prefix" => "Bearer"}, "server" => %{}},
          "entity" => %{}
        },
        extra
      )

    {:ok, wire} = Agent.start_link(fn -> [] end)
    Process.put(TableSDK, {config, auth, wire})
    {config, wire}
  end

  defp bearer(table),
    do: if(nil == table["apikey"], do: %{}, else: %{"headers" => %{"authorization" => "Bearer " <> table["apikey"]}})

  defp table(client), do: S.getprop(client, "table").()
  defp call(client, op \\ nil), do: S.getprop(client, "call").(op)
  defp wire(wire), do: Agent.get(wire, & &1)
  defp sdk_options(client), do: Adapter.plain(S.getprop(S.getprop(client, "ctx"), "options"))

  defp warns(st, plugin) do
    for %{"kind" => "station", "plugin" => ^plugin, "meta" => %{"warn" => warn}} <- Station.events(st),
        is_binary(warn),
        do: warn
  end

  test "a known instance gets the placeholder and its key is hoisted" do
    {config, wire} = scenario("notes", %{}, &bearer/1)
    Station.provide("notes", config, &TableSDK.new/1)
    st = Station.new(%{"config" => nil, "proxy" => "off"})

    client = Station.connect(st, TableSDK, %{"instance" => "notes", "apikey" => @value})
    assert "[station:notes]" == table(client)["apikey"]
    before = sdk_options(client)
    call(client)
    assert before == sdk_options(client), "nothing is written into the options"

    assert ["Bearer " <> @value] == Enum.map(wire(wire), & &1["headers"]["authorization"])
    assert Enum.any?(warns(st, "notes"), &(&1 =~ "[apikey]" and &1 =~ "hoisted"))
    refute inspect(Station.events(st)) =~ @value
  end

  test "an unnamed connect takes the key out and the transport places it" do
    {_config, wire} = scenario("notes", %{}, &bearer/1)
    st = Station.new(%{"config" => nil, "proxy" => "off"})

    client = Station.connect(st, TableSDK, %{"apikey" => @value})
    refute Map.has_key?(table(client), "apikey"), "the SDK never holds the key"
    call(client)
    assert ["Bearer " <> @value] == Enum.map(wire(wire), & &1["headers"]["authorization"])
  end

  test "sdk() and options() hand the constructor no credential of the caller's" do
    System.put_env("NOTES_APIKEY", @value)
    {config, wire} = scenario("notes", %{}, &bearer/1)
    Station.provide("notes", config, &TableSDK.new/1)

    st =
      Station.new(%{
        "proxy" => "off",
        "config" => %{
          "station" => 1,
          "profiles" => %{"default" => %{"sdk" => %{"notes" => %{"base" => "https://eu.example.com"}}}}
        }
      })

    built = Station.sdk(st, "notes")
    assert "[station:notes]" == table(built)["apikey"]
    assert "https://eu.example.com" == table(built)["base"], "the profile base reaches the constructor"
    call(built)

    options = Adapter.plain(Station.options(st, "notes$spare", %{"token" => "stray", "apikey" => "resident"}))
    assert "[station:notes$spare]" == options["apikey"]
    refute Map.has_key?(options, "token")
    refute Map.has_key?(options["feature"]["station"]["calleropts"], "apikey")

    assert ["Bearer " <> @value] == Enum.map(wire(wire), & &1["headers"]["authorization"])
  end

  test "sdkgen 5: a query scheme is filled where the SDK placed nothing" do
    {_config, wire} =
      scenario(
        "orbit",
        %{
          "needs" => ["apikey"],
          "options" => %{"auth" => %{"name" => "key", "prefix" => ""}, "server" => %{}},
          "schemes" => [
            %{
              "kind" => "apikey",
              "name" => "KeyQuery",
              "needs" => ["apikey"],
              "auth" => %{"in" => "query", "name" => "key", "prefix" => ""}
            }
          ]
        },
        fn _table -> %{} end
      )

    st = Station.new(%{"config" => nil, "proxy" => "off"})
    client = Station.connect(st, TableSDK, %{"apikey" => @value})
    call(client)
    [sent] = wire(wire)
    assert "https://api.example.com/v1/notes?key=" <> @encoded == sent["url"]
    refute Map.has_key?(sent["headers"], "authorization")
  end

  test "sdkgen 5: Basic hoists both values and places them as one composite" do
    basic = fn table ->
      if nil == table["username"],
        do: %{},
        else: %{"headers" => %{"authorization" => "Basic " <> Base.encode64(table["username"] <> ":" <> table["password"])}}
    end

    {config, wire} =
      scenario(
        "lob",
        %{
          "needs" => ["username", "password"],
          "options" => %{"auth" => %{"prefix" => "Basic"}, "server" => %{}},
          "schemes" => [
            %{
              "kind" => "basic",
              "name" => "BasicAuth",
              "needs" => ["username", "password"],
              "auth" => %{"prefix" => "Basic"}
            }
          ]
        },
        basic
      )

    Station.provide("lob", config, &TableSDK.new/1)
    st = Station.new(%{"config" => nil, "proxy" => "off"})

    client =
      Station.connect(st, TableSDK, %{"instance" => "lob", "username" => "alice", "password" => "open sesame"})

    assert [nil, nil] == [table(client)["username"], table(client)["password"]]
    call(client)
    [sent] = wire(wire)
    assert "Basic " <> Base.encode64("alice:open sesame") == sent["headers"]["authorization"]
    assert "lob.apikey" == hd(Station.plugins(st))["secretname"]
  end

  @basic %{
    "needs" => ["username", "password"],
    "options" => %{"auth" => %{"prefix" => "Basic"}, "server" => %{}},
    "schemes" => [
      %{"kind" => "basic", "name" => "BasicAuth", "needs" => ["username", "password"], "auth" => %{"prefix" => "Basic"}}
    ]
  }

  test "Basic: the profile names both credentials by position, and the feature option replaces them whole" do
    values = %{"LOB_USER" => "alice", "LOB_PASS" => "open sesame", "LOB_ADMIN" => "root", "LOB_SECRET" => "derived"}
    Enum.each(values, fn {k, v} -> System.put_env(k, v) end)
    on_exit(fn -> Enum.each(Map.keys(values), &System.delete_env/1) end)

    sent = fn secret, opts ->
      Station.reset_factories()
      {config, wire} = scenario("lob", @basic, fn _table -> %{} end)
      Station.provide("lob", config, &TableSDK.new/1)

      st =
        Station.new(%{
          "proxy" => "off",
          "config" => %{"station" => 1, "profiles" => %{"default" => %{"sdk" => %{"lob" => %{"secret" => secret}}}}}
        })

      client = if nil == opts, do: Station.sdk(st, "lob"), else: Station.connect(st, TableSDK, opts)
      call(client)
      first = hd(Station.plugins(st))["secretname"]
      Station.close(st)
      [%{"headers" => %{"authorization" => "Basic " <> composite}}] = wire(wire)
      [first, Base.decode64!(composite)]
    end

    station = fn secret -> %{"instance" => "lob", "feature" => %{"station" => %{"secret" => secret}}} end

    assert ["lob.user", "alice:open sesame"] == sent.(["lob.user", "lob.pass"], nil)
    assert ["lob.user", "alice:derived"] == sent.(["lob.user"], nil)
    assert ["lob.user", "alice:derived"] == sent.("lob.user", nil)
    assert ["lob.admin", "root:derived"] == sent.(["lob.user", "lob.pass"], station.("lob.admin"))
    assert ["lob.user", "alice:open sesame"] == sent.(["lob.user", "lob.pass"], station.(""))
    assert ["lob.admin", "root:open sesame"] == sent.("lob.user", station.(["lob.admin", "lob.pass"]))
  end

  test "a station secret option that is not a name or a list of names fails construction" do
    {config, _wire} = scenario("lob", @basic, fn _table -> %{} end)
    Station.provide("lob", config, &TableSDK.new/1)
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    where = ~s(instance "lob" feature "station" option "secret": )

    for {secret, message} <- [
          {3, "station_secret_name: " <> where <> "secret name rejected by sekreto: 3"},
          {["lob.user", 7], "station_secret_name: " <> where <> "second secret name rejected by sekreto: 7"},
          {["a.b", "c.d", "e.f"], "station_config_invalid: " <> where <> "secret lists 3 secret names"}
        ] do
      err =
        assert_raise Error, fn ->
          Station.connect(st, TableSDK, %{"instance" => "lob", "feature" => %{"station" => %{"secret" => secret}}})
        end

      assert String.starts_with?(Exception.message(err), message), Exception.message(err)
    end
  end

  test "hmac is the SDK's: its key stays and station places nothing" do
    {config, wire} =
      scenario(
        "vault",
        %{
          "needs" => ["key.id", "key.secret"],
          "options" => %{"auth" => %{"prefix" => ""}, "server" => %{}},
          "schemes" => [%{"kind" => "hmac", "name" => "Signed", "needs" => ["key.id", "key.secret"]}]
        },
        fn table -> %{"headers" => %{"x-signature" => "signed:" <> to_string((table["key"] || %{})["id"])}} end
      )

    Station.provide("vault", config, &TableSDK.new/1)
    st = Station.new(%{"config" => nil, "proxy" => "off"})

    client = Station.connect(st, TableSDK, %{"instance" => "vault", "key" => %{"id" => "kid", "secret" => "ks"}})
    assert %{"id" => "kid", "secret" => "ks"} == table(client)["key"]
    call(client)
    [sent] = wire(wire)
    assert %{"accept" => "application/json", "x-signature" => "signed:kid"} == sent["headers"]
    assert "none" == hd(Station.plugins(st))["rung"]
    assert Enum.any?(warns(st, "vault"), &(&1 =~ "[key.id, key.secret]" and &1 =~ "hmac"))
    assert "[redacted]:[redacted]" == Station.redact(st, "kid:ks"), "the scrub holds a kept key"
  end

  test "an unnamed connect keeps a name sdkgen derives, and says how to name the instance" do
    {_config, wire} =
      scenario(
        "partner",
        %{
          "needs" => ["partnerkey"],
          "options" => %{"auth" => %{"name" => "X-Partner-Key", "prefix" => ""}, "server" => %{}},
          "schemes" => [
            %{
              "kind" => "apikey",
              "name" => "Partner",
              "needs" => ["partnerkey"],
              "auth" => %{"name" => "X-Partner-Key", "prefix" => ""}
            }
          ]
        },
        fn table -> %{"headers" => %{"x-partner-key" => table["partnerkey"]}} end
      )

    st = Station.new(%{"config" => nil, "proxy" => "off"})
    client = Station.connect(st, TableSDK, %{"partnerkey" => @value, "username" => "u"})
    assert @value == table(client)["partnerkey"]
    call(client)
    [sent] = wire(wire)
    assert @value == sent["headers"]["x-partner-key"], "the SDK places what it holds"

    said = Enum.join(warns(st, "partner"), " | ")
    assert said =~ "[partnerkey]"
    assert said =~ "[username]"
    assert said =~ ~s(pass { instance: "partner" })
  end

  test "auth switched off places nothing" do
    {_config, wire} = scenario("notes", %{}, &bearer/1)
    st = Station.new(%{"config" => nil, "proxy" => "off"})

    client = Station.connect(st, TableSDK, %{"auth" => %{"active" => false}})
    call(client)
    [sent] = wire(wire)
    assert %{"accept" => "application/json"} == sent["headers"]
    assert "none" == hd(Station.plugins(st))["rung"]
  end

  test "registration writes nothing into the options, and names a credential it finds" do
    {config, _wire} = scenario("notes", %{}, &bearer/1)
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    client = S.jm(["mode", "live", "features", [S.jm(["name", "station"])]])
    utility = S.jm(["fetcher", fn _f, _u, _d -> {S.jm(["status", 200]), nil} end])
    options = S.jm(["apikey", "resident", "feature", S.jm([])])
    ctx = S.jm(["client", client, "utility", utility, "options", options, "config", Adapter.to_node(config)])

    Adapter.feature_binding(ctx, S.jm(["station", fn -> st end]))
    assert %{"apikey" => "resident", "feature" => %{}} == Adapter.plain(options)
    assert "notes" == hd(Station.plugins(st))["name"]
    assert Enum.any?(warns(st, "notes"), &(&1 =~ "[apikey]" and &1 =~ "through station"))
  end

  # --- the allowlist (design 16) ---

  defp policy_binding(allow, opts \\ []) do
    where = if opts[:api], do: "api", else: "sdk"

    st =
      Station.new(%{
        "proxy" => "off",
        "config" => %{
          "station" => 1,
          "profiles" => %{"default" => %{where => %{"gnarly-pets" => %{"policy" => %{"allow" => allow}}}}}
        }
      })

    {:ok, log} = Agent.start_link(fn -> [] end)
    client = S.jm(["mode", "live", "features", [S.jm(["name", "station"])]])

    utility =
      S.jm([
        "fetcher",
        fn _f, url, _d ->
          Agent.update(log, &(&1 ++ [url]))
          {S.jm(["status", 200, "headers", S.jm([])]), nil}
        end
      ])

    config =
      Adapter.to_node(%{
        "main" => %{"slug" => "gnarly-pets", "name" => "gnarly-pets", "version" => "1.0.0"},
        "options" => %{"auth" => %{"prefix" => "Bearer"}, "server" => %{}},
        "entity" => %{}
      })

    options = Adapter.to_node(Map.merge(%{"feature" => %{}}, opts[:options] || %{}))
    ctx = S.jm(["client", client, "utility", utility, "options", options, "config", config])
    fopts = S.jm(["active", true, "station", fn -> st end])
    if opts[:as], do: S.setprop(fopts, "as", opts[:as])
    {st, Adapter.feature_binding(ctx, fopts), client, utility, log, options}
  end

  defp opctx(entity, name, reqmatch \\ %{}) do
    S.jm([
      "op",
      S.jm(["entity", entity, "name", name, "input", "match"]),
      "reqmatch",
      Adapter.to_node(reqmatch),
      "reqdata",
      S.jm([]),
      "out",
      S.jm([])
    ])
  end

  test "the SDK's own options.allow are left as they were" do
    own = %{"op" => "create,load,list", "method" => "GET,POST"}

    {_st, _binding, _client, _utility, _log, options} =
      policy_binding(%{"op" => ["load", "list"], "method" => ["GET"]}, options: %{"allow" => own})

    assert own == Adapter.plain(S.getprop(options, "allow"))
  end

  test "an entity operation the policy does not admit is refused at PrePoint" do
    {st, binding, _client, _utility, _log, _options} = policy_binding(%{"op" => ["load", "pet.list"]})

    refused = Adapter.hook(binding, "PrePoint", opctx("pet", "create"))
    assert %Error{code: "station_op_allow"} = refused

    assert ~s(station_op_allow: operation "pet.create" denied by the allow.op policy of plugin "gnarly-pets") ==
             Exception.message(refused)

    for {entity, name} <- [{"pet", "load"}, {"pet", "list"}] do
      assert nil == Adapter.hook(binding, "PrePoint", opctx(entity, name)), entity <> "." <> name
    end

    acted = Adapter.hook(binding, "PrePoint", opctx("pet", "create", %{"$action" => "adopt"}))

    assert ~s(station_op_allow: operation "pet.create:adopt" denied by the allow.op policy of plugin "gnarly-pets") ==
             Exception.message(acted)

    assert ["station_op_allow", "station_op_allow"] ==
             for(%{"kind" => "error"} = ev <- Station.events(st), do: ev["err"]["code"])
  end

  test "the carried adapter puts the refusal where the SDK's PrePoint short-circuit reads it" do
    {config, wire} = scenario("notes", %{}, &bearer/1)
    Station.provide("notes", config, &TableSDK.new/1)

    st =
      Station.new(%{
        "proxy" => "off",
        "config" => %{
          "station" => 1,
          "profiles" => %{"default" => %{"sdk" => %{"notes" => %{"policy" => %{"allow" => %{"op" => ["load"]}}}}}}
        }
      })

    client = Station.connect(st, TableSDK, %{"instance" => "notes"})
    refused = opctx("note", "create")
    S.getprop(S.getprop(client, "station"), "PrePoint").(refused)
    assert %Error{code: "station_op_allow"} = S.getprop(S.getprop(refused, "out"), "point")

    admitted = opctx("note", "load")
    S.getprop(S.getprop(client, "station"), "PrePoint").(admitted)
    assert nil == S.getprop(S.getprop(admitted, "out"), "point")

    {nil, err} = call(client, %{"entity" => "note", "name" => "create"})
    assert "station_op_allow" == err.code
    assert [] == wire(wire), "the transport refuses what PrePoint would"
  end

  test "each request meets the policy in the transport, in test mode too" do
    {_st, _binding, client, utility, log, _options} =
      policy_binding(%{"op" => ["pet.load", "direct"], "method" => ["get"]})

    S.setprop(client, "mode", "test")

    send = fn op, method ->
      fctx = if nil == op, do: S.jm(["client", client]), else: S.jm(["client", client, "op", Adapter.to_node(op)])
      S.getprop(utility, "fetcher").(fctx, "https://api.x.com/v1", S.jm(["method", method, "headers", S.jm([])]))
    end

    assert {res, nil} = send.(%{"entity" => "pet", "name" => "load"}, "GET")
    assert 200 == S.getprop(res, "status")
    assert {res, nil} = send.(%{"entity" => "", "name" => "direct"}, "GET")
    assert 200 == S.getprop(res, "status")
    assert {nil, %Error{code: "station_op_allow"}} = send.(%{"entity" => "pet", "name" => "remove"}, "GET")
    assert {nil, %Error{code: "station_method_allow"}} = send.(%{"entity" => "_", "name" => "direct"}, "POST")
    assert {nil, %Error{code: "station_method_allow"}} = send.(nil, "DELETE")
    assert 2 == length(Agent.get(log, & &1))
  end

  test "an api-level allow reaches a tagged instance" do
    {_st, _binding, client, utility, _log, _options} = policy_binding(%{"method" => ["GET"]}, api: true, as: "eu")

    {nil, err} =
      S.getprop(utility, "fetcher").(S.jm(["client", client]), "https://api.x.com/v1", S.jm(["method", "POST", "headers", S.jm([])]))

    assert ~s(station_method_allow: method "POST" denied by the allow.method policy of plugin "gnarly-pets$eu") ==
             Exception.message(err)
  end
end
