# RUN: make test
# RUN-SOME: mix test test/station_test.exs
#
# Focused unit tests for the contracts the JSON corpus cannot express
# (design station.md 13): the ambient instance, the event ring + tap,
# the env-only broker's hit/miss/refusal semantics, and the profile
# lookup walk. A test that drives the carried adapter loads
# Voxgig.Struct from its sibling checkout first (test_helper.exs).

defmodule Voxgig.StationTest do
  use Voxgig.Station.TestCase, async: false
  @compile {:no_warn_undefined, Voxgig.Struct}

  import Voxgig.Station.TestCase, only: [end_table: 0]

  alias Voxgig.Station
  alias Voxgig.Station.Adapter
  alias Voxgig.Station.Attach
  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Error
  alias Voxgig.Station.Events
  alias Voxgig.Station.Profile
  alias Voxgig.Station.Secrets

  setup do
    Station.reset()
    :ok
  end

  # Beside the corpus's text cases: the parser's decoded values, and the
  # file's path in the message, which no corpus text carries.
  # JSON.parse's answers, each text it takes beside JSON.stringify's text of
  # what it read.
  test "config: a text is JSON if JSON.parse takes it" do
    for {text, out} <- [
          {"0", "0"},
          {"-0", "0"},
          {"-1.50", "-1.5"},
          {"1E5", "100000"},
          {"1e+05", "100000"},
          {"0.5e-0", "0.5"},
          {"0e0", "0"},
          {"1e400", "null"},
          {"-1.5e-400", "0"},
          {"9007199254740993.0", "9007199254740992"},
          {"0.1", "0.1"},
          {"1234.5678e-2", "12.345678"},
          {"1.5e99999999999999999999", "null"},
          {"1.25e-99999999999999999999", "0"},
          {"0.0e99999999999999999999", "0"},
          {"\t\r\n null \n", "null"},
          {"[ ]", "[]"},
          {"{\r\n}", "{}"},
          {~S("/* 1 // 2"), ~S("/* 1 // 2")},
          {~S("\"\\\/\b\f\n\r\t\u00E9"), ~S("\"\\/\b\f\n\r\té")},
          {"\"\x7f\u2028\uffff\"", "\"\x7f\u2028\uffff\""},
          {~S("a\u0000b"), ~S("a\u0000b")},
          {~S({"a":1,"b":2,"a":3}), ~S({"a":3,"b":2})}
        ] do
      assert out == Descriptor.canonical_serialize(Profile.parse_config(text)), text
    end

    words = ~W(
        +1 01 -01 00 1. .5 -.5 1.e5 1e 1e+ 1e+-5 1e5.5 - --1 1-2 1.2.3 0x10 1_000 1,5 NaN
        Infinity -Infinity nul nulls True "\v" "\x41" "\'" "\0" "\u12" "\u12G4" "\u+123" "a
        "\" 'a' [1,] [,1] [1 [1} {"a":1,} {,} {"a":} {"a"} {a:1} {1:2}
      )

    for text <-
          words ++
            [
              "\"a\tb\"",
              "\"a\nb\"",
              "\"a\r\nb\"",
              "\"\0\"",
              "\"\x1f\"",
              ~S("\u 123"),
              "[1 2]",
              ~S({"a" 1}),
              "1 // c",
              "/* c */1",
              "1 1",
              "\u00a01",
              "\x0b1",
              "\ufeff1",
              "1\0",
              "",
              " "
            ] do
      err = assert_raise Error, fn -> Profile.parse_config(text) end
      assert err.msg =~ "is not valid JSON", inspect(text)
    end
  end

  test "config: an unpaired surrogate escape is refused" do
    for literal <- [
          ~S("joplin$a\ud800"),
          ~S("x\uDC00y"),
          ~S("\ud83d\ud83d"),
          ~S("\ude00\ud83d")
        ] do
      err =
        assert_raise Error, fn ->
          Profile.parse_config(~S({"station": 1, "profiles": {) <> literal <> ": {}}}")
        end

      assert "station_config_invalid" == err.code

      assert "station_config_invalid: station.json has an unpaired surrogate escape in " <>
               literal == Exception.message(err)
    end

    config = Profile.parse_config(~S({"pair": "\ud83d\ude00", "text": "\\ud800"}))
    assert "\u{1F600}" == config["pair"]
    assert ~S(\ud800) == config["text"]

    dir = Path.join(System.tmp_dir!(), "station-surrogate-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, ".git"))
    file = Path.join(dir, "station.json")
    File.write!(file, ~S({"station": 1, "profiles": {"x\ud800": {}}}))

    try do
      err = assert_raise Error, fn -> Profile.load_config(dir) end

      assert "station_config_invalid: station.json at " <>
               file <> ~S( has an unpaired surrogate escape in "x\ud800") ==
               Exception.message(err)
    after
      File.rm_rf!(dir)
    end
  end

  # The corpus is JSON text, so it cannot carry these bytes.
  test "config: station.json is read as UTF-8, and refused when it is not" do
    dir = Path.join(System.tmp_dir!(), "station-utf8-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, ".git"))
    file = Path.join(dir, "station.json")

    doc = fn note ->
      ~S({"station": 1, "profiles": {"default": {"sdk": {"joplin": {"options": {"note": ") <>
        note <> ~S("}}}}}})
    end

    try do
      File.write!(file, doc.("\u00e9\u{1F600}"))
      config = Profile.load_config(dir)
      note = config["profiles"]["default"]["sdk"]["joplin"]["options"]["note"]
      assert ["\u00e9", "\u{1F600}"] == String.codepoints(note)

      for {shape, bytes} <- [
            stray: <<0xE9>>,
            overlong: <<0xC0, 0xAF>>,
            surrogate: <<0xED, 0xA0, 0x80>>,
            outofrange: <<0xF4, 0x90, 0x80, 0x80>>,
            truncated: <<0xF0, 0x9F, 0x98>>
          ] do
        File.write!(file, doc.(bytes))
        err = assert_raise Error, fn -> Profile.load_config(dir) end
        assert "station_config_invalid" == err.code, Atom.to_string(shape)

        assert "station_config_invalid: station.json at " <> file <> " is not UTF-8" ==
                 Exception.message(err)
      end

      File.write!(file, <<0xEF, 0xBB, 0xBF>> <> doc.("ok"))
      err = assert_raise Error, fn -> Profile.load_config(dir) end
      assert "station_config_invalid" == err.code
      assert String.contains?(Exception.message(err), " is not valid JSON: ")
    after
      File.rm_rf!(dir)
    end
  end

  # --- ambient instance (design station.md 10.2) ---

  test "canonical: a number is written as the canonical writes it" do
    past = Integer.pow(2, 1024)
    least = past - Integer.pow(2, 970)

    for {n, json, text} <- [
          {:math.pow(2, 63), "9223372036854776000", nil},
          {9_223_372_036_854_775_807, "9223372036854776000", nil},
          {18_446_744_073_709_551_615, "18446744073709552000", nil},
          {9_007_199_254_740_993, "9007199254740992", nil},
          {30_272_411_405_892_761_599, "30272411405892760000", nil},
          {:math.pow(2, 62), "4611686018427388000", nil},
          {1.0e21, "1e+21", nil},
          {1.0e20, "100000000000000000000", nil},
          {1.0e-7, "1e-7", nil},
          {0.000001, "0.000001", nil},
          {-0.0, "0", nil},
          {5.0e-324, "5e-324", nil},
          {1.7976931348623157e308, "1.7976931348623157e+308", nil},
          {0.1 + 0.2, "0.30000000000000004", nil},
          {100.0, "100", nil},
          {-1_234_567.5, "-1234567.5", nil},
          {:math.pow(2, -25), "2.9802322387695312e-8", nil},
          {82_575_135_323_620.125, "82575135323620.12", nil},
          {:math.pow(2, -44), "5.684341886080802e-14", nil},
          {-42, "-42", nil},
          {least - 1, "1.7976931348623157e+308", nil},
          {least, "null", "Infinity"},
          {past, "null", "Infinity"},
          {-past, "null", "-Infinity"}
        ] do
      assert json == Descriptor.canonical_serialize(n), inspect(n)
      assert (text || json) == Attach.js_string(n), inspect(n)
    end

    config =
      Profile.parse_config(
        ~S({"tiny":5e-324,"limit":9223372036854775807,"over":1e400,"under":-1E+400,) <>
          ~S("u64":18446744073709551615,"big":99999999999999999999999,"negzero":-0})
      )

    assert ~S({"big":1e+23,"limit":9223372036854776000,"negzero":0,"over":null,) <>
             ~S("tiny":5e-324,"u64":18446744073709552000,"under":null}) ==
             Descriptor.canonical_serialize(config)

    assert {"Infinity", "-Infinity"} ==
             {Attach.js_string(config["over"]), Attach.js_string(config["under"])}

    err = assert_raise Error, fn -> Profile.parse_config(~S({"n": -.5})) end
    assert err.msg =~ "[-.5"

    {descriptor, _} =
      Descriptor.normalize(%{
        "main" => %{"name" => "acme", "slug" => "acme", "version" => 100.0, "target" => 1.0e21},
        "options" => %{
          "server" => %{
            "port" => 9_223_372_036_854_775_807,
            "scale" => :math.pow(2, 62),
            "zero" => -0.0
          }
        },
        "feature" => %{"test" => %{"transport" => 1.0e-7}}
      })

    assert {"100", "1e+21"} == {descriptor["version"], descriptor["target"]}

    assert [
             %{"name" => "port", "value" => "9223372036854776000"},
             %{"name" => "scale", "value" => "4611686018427388000"},
             %{"name" => "zero", "value" => "0"}
           ] == descriptor["server"]

    assert [%{"name" => "test", "transport" => "1e-7"}] =
             Enum.map(descriptor["features"], &Map.take(&1, ["name", "transport"]))
  end

  test "open is idempotent; conflicting options are an error" do
    assert nil == Station.current()

    st = Station.open(%{"config" => nil})
    assert st == Station.open(%{"config" => nil})
    assert st == Station.current()

    err =
      assert_raise Error, fn ->
        Station.open(%{"config" => nil, "profile" => "prod"})
      end

    assert "station_open_conflict" == err.code

    Station.reset()
    assert nil == Station.current()
  end

  test "new stays isolated from the ambient instance" do
    ambient = Station.open(%{"config" => nil})
    isolated = Station.new(%{"config" => nil})
    assert ambient != isolated
    assert ambient == Station.current()
  end

  test "close is idempotent and drops the ambient slot" do
    st = Station.open(%{"config" => nil})
    assert false == Station.closed?(st)
    Station.close(st)
    assert true == Station.closed?(st)
    Station.close(st)
    assert nil == Station.current()
  end

  # --- a station's life ---

  @off %{"config" => nil, "proxy" => "off"}

  test "every station outlives the process that made the first one" do
    test = self()

    {maker, ref} =
      spawn_monitor(fn ->
        send(test, {:made, Station.open(@off)})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:made, first}
    second = Station.new(@off)
    send(maker, :stop)
    assert_receive {:DOWN, ^ref, :process, ^maker, :normal}
    assert [false, false] == Enum.map([first, second], &Station.closed?/1)
    assert first == Station.current()
  end

  test "stations made at once by many processes all live" do
    for _ <- 1..20 do
      end_table()
      makers = for _ <- 1..40, do: Task.async(fn -> receive do: (:go -> Station.new(@off)) end)
      Enum.each(makers, &send(&1.pid, :go))
      assert Enum.all?(Task.await_many(makers), &Station.alive?/1)
    end
  end

  # --- construction events ---

  test "auto proxy degrades to solo with one warning event" do
    st = Station.new(%{"config" => nil})
    [first | _] = Station.events(st)
    assert "station" == first["kind"]
    assert first["meta"]["warn"] =~ "running solo"
  end

  test "proxy off emits no degradation warning" do
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    assert [] == Station.events(st)
  end

  @tag :envonly
  test "env-only honesty: unsupported provider kinds are said at construction" do
    config = %{
      "station" => 1,
      "profiles" => %{
        "default" => %{
          "secrets" => %{"providers" => [%{"kind" => "env"}, %{"kind" => "hashicorp"}]}
        }
      }
    }

    st = Station.new(%{"config" => config, "proxy" => "off"})
    [ev] = Station.events(st)
    assert ev["meta"]["warn"] =~ "sekreto is not loaded"
    assert ev["meta"]["warn"] =~ "hashicorp"
  end

  test "close warns of a declared instance never built" do
    config = %{
      "station" => 1,
      "profiles" => %{"default" => %{"sdk" => %{"typod" => %{"base" => "http://x"}}}}
    }

    st = Station.new(%{"config" => config, "proxy" => "off"})
    Station.close(st)
    [ev] = Station.events(st)
    assert ~s(declared instance "typod" was never built) == ev["meta"]["warn"]
  end

  test "close warns of what no instance used" do
    config = %{
      "station" => 1,
      "profiles" => %{
        "default" => %{
          "api" => %{"pad" => %{}, "dap" => %{}, "pets" => %{}, "billing" => %{}},
          "sdk" => %{"pad" => %{}, "pad$us" => %{}, "pets$off" => %{"active" => false}}
        }
      }
    }

    sdk = fn slug ->
      %{
        "main" => %{"name" => slug, "slug" => slug, "version" => "1.0.0", "target" => "elixir"},
        "options" => %{"base" => "http://localhost:8901"},
        "entity" => %{},
        "feature" => %{}
      }
    end

    st = Station.new(%{"config" => config, "proxy" => "off"})
    Station.register(st, make_ref(), sdk.("pad"), nil)
    Station.register(st, make_ref(), sdk.("billing"), nil)
    before = length(Station.events(st))
    Station.close(st)

    warns =
      for %{"kind" => "station", "meta" => %{"warn" => warn}} <-
            Enum.drop(Station.events(st), before),
          do: warn

    assert [
             ~s(declared instance "pad$us" was never built),
             ~s(api block "dap" is referenced by no instance)
           ] == warns
  end

  # --- the event ring (design station.md 6) ---

  test "ring is bounded, drops oldest, and counts drops in status" do
    buf = Events.buffer(3)

    {buf, _} = Events.emit(buf, %{"n" => 1})
    {buf, _} = Events.emit(buf, %{"n" => 2})
    {buf, _} = Events.emit(buf, %{"n" => 3})
    {buf, _} = Events.emit(buf, %{"n" => 4})
    {buf, _} = Events.emit(buf, %{"n" => 5})

    assert [%{"n" => 3}, %{"n" => 4}, %{"n" => 5}] == Events.events(buf)
    assert %{"buffered" => 3, "dropped" => 2} == Events.status(buf)
  end

  test "tap sees events, unsubscribes cleanly, and a raising tap never fails emit" do
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    me = self()

    untap_raise = Station.tap(st, fn _ev -> raise "tap boom" end)
    untap = Station.tap(st, fn ev -> send(me, {:ev, ev}) end)

    Station.emit(st, %{"t" => 1, "kind" => "station", "meta" => %{"warn" => "w1"}})
    assert_received {:ev, %{"meta" => %{"warn" => "w1"}}}

    untap.()
    untap_raise.()
    Station.emit(st, %{"t" => 2, "kind" => "station", "meta" => %{"warn" => "w2"}})
    refute_received {:ev, %{"meta" => %{"warn" => "w2"}}}

    assert 2 == Station.status(st)["events"]["buffered"]
  end

  test "the http event userinfo runs to the last @" do
    cases = [
      {"https://u:p@ss@h/x", "h", "/x"}
    ]

    st = Station.new(%{"config" => nil, "proxy" => "off"})

    for {url, _host, _path} <- cases do
      Station.emit_http(st, "vault", nil, url, "GET", 200, Station.now_ms(), 0)
    end

    got =
      for %{"kind" => "http", "http" => http} <- Station.events(st),
          do: {http["host"], http["path"]}

    assert Enum.map(cases, fn {_url, host, path} -> {host, path} end) == got
  end

  test "an http event keeps no userinfo of a URL reported whole" do
    st = Station.new(%{"config" => nil, "proxy" => "off"})

    for url <- ["https://u:s3cret@h x/y", "https://u:p@h:99999/x"] do
      Station.emit_http(st, "vault", nil, url, "GET", 200, Station.now_ms(), 0)
    end

    for %{"kind" => "http", "http" => http} <- Station.events(st) do
      shown = http["host"] <> " " <> http["path"]
      refute shown =~ "s3cret"
      refute shown =~ "u:p@"
    end
  end

  test "status shape" do
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    status = Station.status(st)
    assert "solo" == status["mode"]
    assert "default" == status["profile"]
    assert [] == status["plugins"]
    assert %{"buffered" => 0, "dropped" => 0} == status["events"]
  end

  # --- the broker (design station.md 2.2, 5.2) ---

  @tag :eitherbroker
  test "env provider resolves the sekreto env key, and caches per plugin" do
    System.put_env("STATIONTEST_ONE_APIKEY", "v-one")

    broker = Secrets.broker([%{"kind" => "env"}])

    {:ok, "v-one", broker} = Secrets.value(broker, "stationtest-one", "stationtest_one.apikey")

    # Cached: a changed environment is not re-read until refresh.
    System.put_env("STATIONTEST_ONE_APIKEY", "v-two")

    {:ok, "v-one", broker} = Secrets.value(broker, "stationtest-one", "stationtest_one.apikey")

    broker = Secrets.refresh(broker)

    {:ok, "v-two", _broker} = Secrets.value(broker, "stationtest-one", "stationtest_one.apikey")

    System.delete_env("STATIONTEST_ONE_APIKEY")
  end

  # Two lookups from one broker, joined to it in turn, as two callers'
  # are; a refresh before the join keeps the value out of the cache.
  @tag :eitherbroker
  test "lookups joined to the broker each keep what they read" do
    System.put_env("STATIONTEST_ONE_APIKEY", "v-one")
    System.put_env("STATIONTEST_TWO_APIKEY", "v-two")

    before = Secrets.broker([%{"kind" => "env"}])
    {:ok, "v-one", one} = Secrets.value(before, "p", "stationtest_one.apikey")
    {:ok, "v-two", two} = Secrets.value(before, "q", "stationtest_two.apikey")
    both = before |> Secrets.join(before, one) |> Secrets.join(before, two)

    System.put_env("STATIONTEST_ONE_APIKEY", "v-changed")
    assert {:ok, "v-one", _} = Secrets.value(both, "p", "stationtest_one.apikey")
    assert {:ok, "v-two", _} = Secrets.value(both, "q", "stationtest_two.apikey")
    assert "[redacted] [redacted]" == Secrets.scrub(both, "v-one v-two")

    overtaken = Secrets.join(Secrets.refresh(before), before, one)
    assert {:ok, "v-changed", _} = Secrets.value(overtaken, "p", "stationtest_one.apikey")
    assert "[redacted]" == Secrets.scrub(overtaken, "v-one")
  after
    System.delete_env("STATIONTEST_ONE_APIKEY")
    System.delete_env("STATIONTEST_TWO_APIKEY")
  end

  @tag :eitherbroker
  test "a miss is not an error: station_secret_no_value when every store missed" do
    System.delete_env("STATIONTEST_MISSING_APIKEY")

    {:error, err} =
      Secrets.value(Secrets.broker([%{"kind" => "env"}]), "p", "stationtest_missing.apikey")

    assert "station_secret_no_value" == err.code
    assert Exception.message(err) =~ "stationtest_missing.apikey"
  end

  @tag :eitherbroker
  test "an empty chain asks no store" do
    System.put_env("STATIONTEST_ONE_APIKEY", "from-env")
    {:error, err} = Secrets.value(Secrets.broker([]), "p", "stationtest_one.apikey")
    assert "station_secret_no_value" == err.code
  after
    System.delete_env("STATIONTEST_ONE_APIKEY")
  end

  @tag :envonly
  test "a store this port cannot answer from is an error, never a fall-through" do
    # env misses first, then the chain reaches dotenv - which must stop
    # the chain (station.md 5.2), not silently skip to nothing.
    System.delete_env("STATIONTEST_CHAIN_APIKEY")

    broker = Secrets.broker([%{"kind" => "env"}, %{"kind" => "dotenv", "file" => ".env"}])
    {:error, err} = Secrets.value(broker, "p", "stationtest_chain.apikey")

    assert "station_secret_error" == err.code
    assert Exception.message(err) =~ "env-only"
  end

  @tag :envonly
  test "an env provider earlier in the chain answering never reaches the refusal" do
    System.put_env("STATIONTEST_FIRST_APIKEY", "hit")

    broker = Secrets.broker([%{"kind" => "env"}, %{"kind" => "hashicorp"}])
    {:ok, "hit", _} = Secrets.value(broker, "p", "stationtest_first.apikey")

    System.delete_env("STATIONTEST_FIRST_APIKEY")
  end

  @tag :eitherbroker
  test "an invalid secret name is a station_secret_error" do
    {:error, err} = Secrets.value(Secrets.broker([%{"kind" => "env"}]), "p", "Not A Name")
    assert "station_secret_error" == err.code
  end

  @tag :eitherbroker
  test "hoisted values win over the chain" do
    broker = Secrets.hoist(Secrets.broker([%{"kind" => "env"}]), "solardemo", "resident-key")
    {:ok, "resident-key", _} = Secrets.value(broker, "solardemo", "x.apikey")
  end

  @tag :envonly
  test "status says env-only without sekreto" do
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    assert "env-only" == Station.status(st)["secrets"]
  end

  test "status carries no secrets field with sekreto" do
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    refute Map.has_key?(Station.status(st), "secrets")
  end

  @tag :eitherbroker
  test "inspecting a broker shows its chain's kinds, and no value it holds" do
    System.put_env("STATIONTEST_ONE_APIKEY", "v-inspected")

    broker = Secrets.broker([%{"kind" => "env"}])
    {:ok, "v-inspected", broker} = Secrets.value(broker, "p", "stationtest_one.apikey")
    text = inspect(Secrets.hoist(broker, "q", "v-hoisted"))

    assert text =~ "env"
    refute text =~ "v-inspected"
    refute text =~ "v-hoisted"

    System.delete_env("STATIONTEST_ONE_APIKEY")
  end

  # sekreto's processes are linked to the process that built the broker.
  test "a chain whose opener has exited is an error, not a miss, and still inspects" do
    parent = self()

    opener =
      spawn(fn ->
        send(parent, {:broker, Secrets.broker([%{"kind" => "env"}])})
        receive do: (:never -> :ok)
      end)

    assert_receive {:broker, broker}
    {:links, links} = Process.info(opener, :links)
    assert [] != links
    refs = Enum.map(links, &Process.monitor/1)
    Process.exit(opener, :kill)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 1000)

    System.put_env("STATIONTEST_GONE_APIKEY", "v-gone")

    {:error, err} = Secrets.value(Secrets.refresh(broker), "p", "stationtest_gone.apikey")
    assert "station_secret_error" == err.code
    assert Exception.message(err) =~ "sekreto's chain has stopped"
    assert inspect(broker) =~ "env"

    System.delete_env("STATIONTEST_GONE_APIKEY")
  end

  test "scrub is exact-value with no length floor" do
    broker = Secrets.broker()
    broker = Secrets.hoist(broker, "a", "k")
    broker = Secrets.hoist(broker, "b", "long-secret-value")

    out = Secrets.scrub(broker, "got k and long-secret-value back")
    refute out =~ "long-secret-value"
    assert out =~ "[redacted]"
    refute String.contains?(out, " k ")
  end

  # An IPv6 host keeps its brackets, and neither a port nor the userinfo, a
  # raw `@` in its password among it, reaches the host.
  test "the hosts policy compares the hostname URL.hostname reads" do
    Voxgig.Station.TestStruct.load()

    cases = [
      {"[::1]", "http://[::1]:8080/x", true},
      {"[::1]", "http://[::2]:8080/x", false},
      {"api.test", "https://api.test:443/x", true},
      {"api.test", "https://evil.test:443/x", false},
      {"api.test", "https://u:p@ss@api.test/x", true},
      {"api.test", "https://api.test:x@evil.test/x", false},
      {"api.test", "https://API.TEST/x", true},
      {"api.test", "https://EVIL.TEST/x", false}
    ]

    for {host, url, allowed} <- cases do
      st =
        Station.new(%{
          "config" => %{
            "station" => 1,
            "profiles" => %{
              "default" => %{"sdk" => %{"pad" => %{"policy" => %{"hosts" => [host]}}}}
            }
          }
        })

      fctx = Voxgig.Struct.jm(["client", Voxgig.Struct.jm(["mode", "live"])])
      inner = fn _fctx, _url, _def -> {Voxgig.Struct.jm(["status", 200]), nil} end
      {_res, err} = Adapter.transport(st, "pad", inner, fctx, url, Voxgig.Struct.jm([]))
      code = if is_nil(err), do: nil, else: err.code
      assert (if allowed, do: nil, else: "station_host_allow") == code, host <> " against " <> url
    end
  end

  defp mode_request(policy, mode) do
    Voxgig.Station.TestStruct.load()

    st =
      Station.new(%{
        "config" => %{
          "station" => 1,
          "profiles" => %{"default" => %{"sdk" => %{"pad" => %{"policy" => policy}}}}
        }
      })

    me = self()
    fctx = Voxgig.Struct.jm(["client", Voxgig.Struct.jm(["mode", mode])])

    inner = fn _fctx, _url, _def ->
      send(me, :transport_called)
      {Voxgig.Struct.jm(["status", 200]), nil}
    end

    {_res, err} =
      Adapter.transport(st, "pad", inner, fctx, "http://localhost:8903/x", Voxgig.Struct.jm([]))

    called =
      receive do
        :transport_called -> true
      after
        0 -> false
      end

    {st, err, called}
  end

  test "policy mode block refuses with its own code" do
    for policy <- [%{"mode" => "block"}, %{"mode" => "block", "hosts" => ["localhost"]}] do
      {st, err, called} = mode_request(policy, "live")
      refute called
      assert "station_blocked" == (err && err.code)
      assert String.contains?(Exception.message(err), ~s(mode "block"))

      codes =
        for ev <- Station.events(st), "error" == ev["kind"], do: ev["err"]["code"]

      assert ["station_blocked"] == codes
    end
  end

  test "an api block's policy reaches an instance with no sdk block" do
    Voxgig.Station.TestStruct.load()

    for {policy, url, code} <- [
          {%{"mode" => "block"}, "http://localhost:8903/x", "station_blocked"},
          {%{"hosts" => ["api.good.example"]}, "http://evil.example/x", "station_host_allow"}
        ] do
      st =
        Station.new(%{
          "config" => %{
            "station" => 1,
            "profiles" => %{"default" => %{"api" => %{"pad" => %{"policy" => policy}}}}
          }
        })

      fctx = Voxgig.Struct.jm(["client", Voxgig.Struct.jm(["mode", "live"])])
      inner = fn _fctx, _url, _def -> {Voxgig.Struct.jm(["status", 200]), nil} end
      {_res, err} = Adapter.transport(st, "pad", inner, fctx, url, Voxgig.Struct.jm([]))
      assert code == (err && err.code)
    end
  end

  test "policy modes that need a proxy fail station_no_proxy" do
    for mode <- ["record", "replay", "mock"] do
      {_st, err, called} = mode_request(%{"mode" => mode}, "live")
      refute called, mode
      assert "station_no_proxy" == (err && err.code), mode
    end
  end

  test "policy mode live or absent passes, and only live is gated" do
    for {policy, mode} <- [
          {%{"mode" => "live"}, "live"},
          {%{"hosts" => ["localhost"]}, "live"},
          {%{"mode" => "block"}, "test"}
        ] do
      {_st, err, called} = mode_request(policy, mode)
      assert nil == err
      assert called
    end
  end

  defmodule CaptureSDK do
    def new(options) do
      send(self(), {:captured, options})
      :client
    end
  end

  test "connect and adopt keep as and instance out of the SDK options" do
    Voxgig.Station.TestStruct.load()
    st = Station.new(%{"config" => nil, "proxy" => "off"})

    Station.connect(st, CaptureSDK, %{"as" => "spare", "base" => "http://x"})
    assert_received {:captured, options}
    seen = Adapter.plain(options)
    assert ["base", "extend", "feature"] == Enum.sort(Map.keys(seen))
    assert "spare" == seen["feature"]["station"]["as"]

    Station.adopt(st, CaptureSDK, %{"instance" => "solar$spare"})
    assert_received {:captured, options}
    seen = Adapter.plain(options)
    assert ["extend", "feature"] == Enum.sort(Map.keys(seen))
    assert "solar$spare" == seen["feature"]["station"]["instance"]
  end

  defmodule UrlError do
    defexception [:url, message: "refused"]
  end

  defmodule FetchError do
    defexception [:reason, message: "fetch failed"]
  end

  # Its message is built from a field no scrub rewrites.
  defmodule OpaqueError do
    defexception [:parts]

    @impl true
    def message(%{parts: [url]}), do: "GET " <> url
  end

  test "a transport error's held exceptions are scrubbed" do
    st = Station.new(%{"config" => nil})
    Station.hoist(st, "joplin", "tok!en 1")
    url = "http://localhost:41184/notes?token=tok%21en%201"

    err = Adapter.scrubbed(st, %FetchError{reason: %UrlError{url: url}}, true)
    assert %FetchError{reason: %UrlError{}} = err
    assert err.reason.url =~ "[redacted]"
    refute inspect(err) =~ "tok%21en%201"

    err = Adapter.scrubbed(st, %FetchError{reason: %OpaqueError{parts: [url]}}, true)
    assert %FetchError{reason: %RuntimeError{}} = err
    refute inspect(err) =~ "tok%21en%201"

    err = Adapter.scrubbed(st, %OpaqueError{parts: [url]}, true)
    assert %RuntimeError{} = err
    refute inspect(err) =~ "tok%21en%201"
  end

  test "scrub also removes a held value's strict query encoding" do
    broker = Secrets.hoist(Secrets.broker(), "joplin", "tok!en 1")
    out = Secrets.scrub(broker, "GET /notes?token=tok%21en%201 failed for tok!en 1")
    assert "GET /notes?token=[redacted] failed for [redacted]" == out
  end

  test "scrub matches every form of every held value against the original text" do
    for held <- [["%", "secret!"], ["secret!", "%"]] do
      broker = Enum.reduce(held, Secrets.broker(), &Secrets.hoist(&2, &1, &1))
      assert "token=[redacted]" == Secrets.scrub(broker, "token=secret%21"), inspect(held)
    end

    broker = Secrets.hoist(Secrets.hoist(Secrets.broker(), "a", "ab!"), "b", "!c")
    assert "x=[redacted]&y=[redacted]" == Secrets.scrub(broker, "x=ab%21c&y=!c")
  end

  test "redact runs the broker scrub through the station" do
    st = Station.new(%{"config" => nil, "proxy" => "off"})
    Station.hoist(st, "solardemo", "sekrit")
    Station.hold(st, "held-only")
    assert "a [redacted] b [redacted]" == Station.redact(st, "a sekrit b held-only")
  end

  # --- profile lookup (design station.md 3.5) ---

  test "find_config_file walks cwd upward" do
    base = Path.join(System.tmp_dir!(), "station-test-#{System.unique_integer([:positive])}")
    nested = Path.join([base, "a", "b"])
    File.mkdir_p!(nested)
    File.write!(Path.join(base, "station.json"), ~s({ "station": 1 }))

    assert Path.join(base, "station.json") == Profile.find_config_file(nested)

    config = Profile.load_config(nested)
    assert %{"station" => 1} == config

    File.rm_rf!(base)
  end

  test "profile selection: option beats VOXGIG_STATION_PROFILE beats default" do
    System.delete_env("VOXGIG_STATION_PROFILE")
    assert "default" == Profile.select(nil)

    System.put_env("VOXGIG_STATION_PROFILE", "stage")
    assert "stage" == Profile.select(nil)
    assert "prod" == Profile.select("prod")
    System.delete_env("VOXGIG_STATION_PROFILE")
  end

  # --- canonical serializer edges beyond the corpus ---

  test "canonical serializer escapes control characters JSON-style" do
    assert "\"a\\u0001b\\nc\"" == Descriptor.canonical_serialize("a" <> <<1>> <> "b\nc")
  end

  # JavaScript holds no such byte: it reads one as U+FFFD.
  test "canonical: a byte of no character is written as U+FFFD" do
    held = "a" <> <<0xFF>> <> "b\u2028"

    assert "{\"a\uFFFDb\u2028\":\"a\uFFFDb\u2028\"}" ==
             Descriptor.canonical_serialize(%{held => held})
  end

  test "an answer's escaped surrogate with no partner reads as U+FFFD" do
    for {escaped, text} <- [
          {~S(\ud83d), "\uFFFD"},
          {~S(\uDE00x\ud83d\ud83d), "\uFFFDx\uFFFD\uFFFD"},
          {~S(\ud83d\ude00), "\u{1F600}"},
          {~S(\\ud83d), ~S(\ud83d)}
        ] do
      body = ~S({"error":{"code":"c","message":") <> escaped <> ~S("}})
      assert %{"code" => "c", "message" => text} == Attach.wire_error(body), escaped
    end
  end

  test "envtoken trims and collapses non-alphanumerics" do
    assert "GNARLY_PETS" == Descriptor.envtoken("gnarly-pets")
    assert "WEIRD_NAME_2" == Descriptor.envtoken("Weird--Name..2")
    assert "" == Descriptor.envtoken(nil)
  end

  test "normalize: auth-inactive config plans no credential but keeps the view" do
    {descriptor, warnings} =
      Descriptor.normalize(%{
        "main" => %{"name" => "Solardemo", "slug" => "solardemo", "version" => "1.2.3",
          "target" => "elixir"},
        "options" => %{"base" => "http://localhost:8901"},
        "entity" => %{},
        "feature" => %{}
      })

    assert [] == warnings
    assert false == descriptor["auth"]["active"]
    assert "solardemo.apikey" == descriptor["auth"]["secretname"]
    assert "elixir" == descriptor["target"]
  end
end
