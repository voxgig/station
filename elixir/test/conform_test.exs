# RUN: make test
# RUN-SOME: mix test test/conform_test.exs
#
# The station conformance suite: the pure-contract half of the design's
# (station.md 13) corpus, from spec/station.json, through voxgig/omni -
# the same file every port runs. Sections that need live SDK machinery
# (event correlation) live in the generated-SDK integration
# flow; the corpus carries what a port can prove with no SDK present, and
# what a fake SDK's binding records and sends.
#
# omni is a sibling checkout, not a published package (yet), so its
# Elixir sources are compiled at runtime from $OMNI_HOME or the usual
# workspace locations (the other ports' idiom).

defmodule Voxgig.Station.ConformTest do
  use Voxgig.Station.TestCase, async: false

  alias Voxgig.Station.Adapter
  alias Voxgig.Station.Allow
  alias Voxgig.Station.Attach
  alias Voxgig.Station.Construct
  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Error
  alias Voxgig.Station.Feature
  alias Voxgig.Station.Profile
  alias Voxgig.Station.Ref
  alias Voxgig.Station.Secrets
  alias Voxgig.Station.Shape

  defp omnihome do
    here = __DIR__

    candidates = [
      System.get_env("OMNI_HOME"),
      Path.expand("../../../omni", here),
      Path.expand("../../../../omni", here),
      "/workspace/omni",
      "/home/user/omni"
    ]

    case Enum.find(candidates, fn c ->
           is_binary(c) and File.exists?(Path.join(c, "spec/fib.json"))
         end) do
      nil -> raise "station: voxgig/omni not found - set OMNI_HOME"
      found -> Path.expand(found)
    end
  end

  defp specfile do
    Path.expand("../../spec/station.json", __DIR__)
  end

  setup_all do
    omni = omnihome()

    # Compile the omni runner from the sibling checkout, once. The
    # modules are plain (no mix project on the omni side); require_file
    # is idempotent per path within one VM run.
    Enum.each(["lib/util.ex", "lib/json.ex", "lib/runner.ex"], fn f ->
      Code.require_file(Path.join([omni, "elixir", f]))
    end)

    # The config section validates with struct, which a generated SDK
    # supplies in an application.
    Voxgig.Station.TestStruct.load()

    runner = Voxgig.Omni.Runner.make_runner(specfile(), %{})
    {:ok, pack: runner.("station", nil)}
  end

  # Spec nulls arrive as omni's NULLMARK sentinel; restore them so the
  # serializer sees what the spec means.
  defp denull(v) do
    nullmark = Voxgig.Omni.Util.nullmark()

    cond do
      v == nullmark -> nil
      is_list(v) -> Enum.map(v, &denull/1)
      is_map(v) -> Map.new(v, fn {k, x} -> {k, denull(x)} end)
      true -> v
    end
  end

  # One driver per section this port RUNS. `conform: sections covered`
  # holds the list, with the pending pins, to exactly the corpus's sections.
  @drivers [
    "secretname",
    "placeholder",
    "substitute",
    "construct",
    "fill",
    "allow",
    "descriptor",
    "descriptorwarnings",
    "canonical",
    "config",
    "instance",
    "feature",
    "instanceref",
    "errors",
    "event",
    "inject",
    "order",
    "scrub",
    "solo",
    "degrade",
    "envelope",
    "redact"
  ]

  # A section this port does not run, named with the reason.
  @pending %{}

  for section <- @drivers do
    test "conform: " <> section, %{pack: pack} do
      section = unquote(section)
      pack.runset.(pack.set.(section), &driver(section, &1))
    end
  end

  test "conform: sections covered" do
    spec = Voxgig.Station.Json.parse(File.read!(specfile()))
    present = spec["primary"]["station"] |> Map.keys() |> Enum.sort()
    covered = Enum.sort(@drivers ++ Map.keys(@pending))

    assert present == covered,
           "sections in spec/station.json #{inspect(present)} vs sections run or " <>
             "pinned pending #{inspect(covered)}"
  end

  # The shape is copied into the library by `make sync-shape`, since a
  # package carries no spec/.
  test "conform: shape copy" do
    assert File.read!(Path.expand("../../spec/config-shape.json", __DIR__)) == Shape.shape_text(),
           "lib/voxgig/station/config-shape.json differs from spec/config-shape.json: " <>
             "run `make sync-shape`"
  end

  # One instance of a fake SDK, solo: one request through its transport, or
  # one operation through its hooks. The events of that kind, less clock and
  # corr.
  defp events_of(vin) do
    st = Voxgig.Station.new(%{"config" => nil, "proxy" => "off"})
    slug = vin["plugin"]
    jm = &Voxgig.Struct.jm/1

    kind =
      case vin["http"] do
        nil ->
          op = vin["op"]
          ctx = jm.(["op", jm.(["entity", op["entity"], "name", op["name"]])])

          for stage <- op["stages"] do
            case String.split(stage, ":") do
              [hook, outcome] ->
                Voxgig.Struct.setprop(ctx, "result", jm.(["ok", "ok" == outcome]))
                Adapter.hook(%{station: st, slug: slug}, hook, ctx)

              [hook] ->
                Adapter.hook(%{station: st, slug: slug}, hook, ctx)
            end
          end

          "op"

        http ->
          fctx = jm.(["client", jm.(["mode", "test"])])
          inner = fn _fctx, _url, _def -> {jm.(["status", 200]), nil} end
          Adapter.transport(st, slug, inner, fctx, http["url"], jm.(["method", http["method"]]))
          "http"
      end

    keys = if "http" == kind, do: ~w(method host path status), else: ~w(entity op outcome)

    shown =
      for %{"kind" => ^kind} = ev <- Voxgig.Station.events(st) do
        %{
          "kind" => kind,
          "plugin" => ev["plugin"],
          "api" => ev["api"],
          kind => Map.take(ev[kind], keys)
        }
      end

    Voxgig.Station.close(st)
    shown
  end

  # One request through a fake SDK's transport, built with the case's
  # options and the broker holding each `held` value at its position: what
  # the inner transport is handed, and what the SDK's own fetchdef and
  # options hold after the request.
  defp inject_of(vin) do
    st = Voxgig.Station.new(%{"config" => nil, "proxy" => "off"})
    jm = &Voxgig.Struct.jm/1
    getprop = &Voxgig.Struct.getprop/2
    {:ok, seen} = Agent.start_link(fn -> nil end)

    inner = fn _fctx, url, fetchdef ->
      sent = %{
        "url" => url,
        "defurl" => getprop.(fetchdef, "url"),
        "headers" => Adapter.plain(getprop.(fetchdef, "headers"))
      }

      Agent.update(seen, fn _ -> sent end)
      {jm.(["status", 200, "headers", jm.([])]), nil}
    end

    slug = vin["plugin"]

    config =
      vin["config"]
      |> Map.merge(%{
        "main" => %{"slug" => slug, "name" => slug, "version" => "1.0.0"},
        "feature" => %{},
        "entity" => %{}
      })
      |> Adapter.to_node()

    vin["held"]
    |> Enum.with_index()
    |> Enum.each(fn {value, i} -> Voxgig.Station.hoist(st, slug, value, i) end)

    client = jm.(["mode", vin["mode"], "features", [jm.(["name", "station"])]])
    utility = jm.(["fetcher", inner])
    options = Adapter.to_node(vin["options"])
    ctx = jm.(["client", client, "utility", utility, "options", options, "config", config])
    Adapter.feature_binding(ctx, jm.(["active", true, "station", fn -> st end]))

    fetchdef = Adapter.to_node(vin["fetchdef"])
    getprop.(utility, "fetcher").(jm.(["client", client]), vin["url"], fetchdef)
    Voxgig.Station.close(st)
    sent = Agent.get(seen, & &1)
    Agent.stop(seen)

    %{
      "sent" => sent,
      "kept" => %{
        "headers" => Adapter.plain(getprop.(fetchdef, "headers")),
        "options" => Adapter.plain(options),
        "url" => getprop.(fetchdef, "url")
      }
    }
  end

  # Held values over a text, or one request through a fake SDK's transport
  # with its credential resident or kept in its own options, which fails
  # quoting a header where one is named: the failure as the SDK sees it, and
  # the http and error events station recorded.
  defp scrub_of(%{"text" => text} = vin) do
    st = Voxgig.Station.new(%{"config" => nil, "proxy" => "off"})

    vin["held"]
    |> Enum.with_index()
    |> Enum.each(fn {value, i} -> Voxgig.Station.hoist(st, "held#{i}", value) end)

    out = Voxgig.Station.redact(st, text)
    Voxgig.Station.close(st)
    out
  end

  defp scrub_of(vin) do
    st = Voxgig.Station.new(%{"config" => nil, "proxy" => "off"})
    jm = &Voxgig.Struct.jm/1
    getprop = &Voxgig.Struct.getprop/2
    answer = vin["answer"]

    inner = fn _fctx, url, fetchdef ->
      if answer["fail"] do
        quoted =
          case answer["quote"] do
            nil -> ""
            quote -> " #{quote}: #{getprop.(getprop.(fetchdef, "headers"), quote)}"
          end

        {nil, RuntimeError.exception("failed: GET #{url} (#{getprop.(fetchdef, "url")})" <> quoted)}
      else
        body = answer["body"]
        headers = jm.(["content-length", Integer.to_string(byte_size(body))])
        {jm.(["status", trunc(answer["status"]), "body", body, "headers", headers]), nil}
      end
    end

    slug = vin["plugin"]

    config =
      %{"options" => %{"server" => %{}, "auth" => %{"prefix" => "Bearer"}}}
      |> Map.merge(vin["config"] || %{})
      |> Map.merge(%{
        "main" => %{"slug" => slug, "name" => slug, "version" => "1.0.0"},
        "entity" => %{}
      })
      |> Adapter.to_node()

    client = jm.(["mode", "live", "features", [jm.(["name", "station"])]])
    utility = jm.(["fetcher", inner])

    options =
      if Map.has_key?(vin, "options"),
        do: Adapter.to_node(vin["options"]),
        else: jm.(["feature", jm.([])])

    ctx = jm.(["client", client, "utility", utility, "options", options, "config", config])
    if Map.has_key?(vin, "apikey"), do: Voxgig.Station.hoist(st, slug, vin["apikey"])
    Adapter.feature_binding(ctx, jm.(["station", fn -> st end, "calleropts", jm.([])]))

    fetchdef = Adapter.to_node(vin["fetchdef"])
    {_res, err} = getprop.(utility, "fetcher").(jm.(["client", client]), vin["url"], fetchdef)
    every = Voxgig.Station.events(st)
    all = Descriptor.canonical_serialize(every)

    events =
      for ev <- every, ev["kind"] in ["http", "error"] do
        if "http" == ev["kind"],
          do: %{"kind" => "http", "status" => ev["http"]["status"]},
          else: %{"kind" => "error", "message" => ev["err"]["message"]}
      end

    out = %{"events" => events, "clean" => all == Voxgig.Station.redact(st, all)}
    Voxgig.Station.close(st)
    if nil == err, do: out, else: Map.put(out, "err", Exception.message(err))
  end

  # One request through a fake SDK's transport with no proxy to reach, as
  # the operation `op` where the case names one: refused, with its error
  # event, or sent, with its http event.
  defp solo_of(vin) do
    slug = vin["plugin"]
    sdk = if Map.has_key?(vin, "block"), do: %{slug => vin["block"]}, else: %{}

    st =
      Voxgig.Station.new(%{
        "proxy" => vin["proxy"],
        "config" => %{"station" => 1, "profiles" => %{"default" => %{"sdk" => sdk}}}
      })

    {:ok, sent} = Agent.start_link(fn -> 0 end)

    try do
      solo_run(vin, st, sent)
    after
      Agent.stop(sent)
      Voxgig.Station.close(st)
    end
  end

  defp solo_run(vin, st, sent) do
    jm = &Voxgig.Struct.jm/1
    getprop = &Voxgig.Struct.getprop/2
    slug = vin["plugin"]

    inner = fn _fctx, _url, _fetchdef ->
      Agent.update(sent, &(&1 + 1))
      {jm.(["status", 200, "body", "", "headers", jm.(["content-length", "0"])]), nil}
    end

    options = if true == vin["auth"], do: %{"server" => %{}, "auth" => %{"prefix" => "Bearer"}}, else: %{"server" => %{}}

    config =
      Adapter.to_node(%{
        "main" => %{"slug" => slug, "name" => slug, "version" => "1.0.0"},
        "options" => options,
        "entity" => %{}
      })

    client = jm.(["mode", vin["mode"], "features", [jm.(["name", "station"])]])
    utility = jm.(["fetcher", inner])
    ctx = jm.(["client", client, "utility", utility, "options", jm.(["feature", jm.([])]), "config", config])
    Adapter.feature_binding(ctx, jm.(["station", fn -> st end, "calleropts", jm.([])]))

    fctx =
      case vin["op"] do
        nil -> jm.(["client", client])
        op -> jm.(["client", client, "op", Adapter.to_node(Map.take(op, ["entity", "name"]))])
      end

    fetchdef = jm.(["method", "GET", "headers", jm.([])])
    {_res, err} = getprop.(utility, "fetcher").(fctx, vin["url"], fetchdef)

    events =
      for ev <- Voxgig.Station.events(st), ev["kind"] in ["http", "error"] do
        if "http" == ev["kind"],
          do: %{"kind" => "http", "status" => ev["http"]["status"]},
          else: %{"kind" => "error", "code" => ev["err"]["code"], "message" => ev["err"]["message"]}
      end

    out = %{"sent" => Agent.get(sent, & &1), "events" => events}
    if nil == err, do: out, else: Map.put(out, "err", Exception.message(err))
  end

  # A fake SDK whose features init in the order given, each wrapping the
  # transport the one before it left, then each request as one operation:
  # what reached the wire, and the http and op events station saw.
  defp order_of(vin) do
    st = Voxgig.Station.new(%{"config" => nil, "proxy" => "off"})
    {:ok, state} = Agent.start_link(fn -> %{"sent" => 0} end)

    try do
      order_run(vin, st, state)
    after
      Agent.stop(state)
      Voxgig.Station.close(st)
    end
  end

  defp order_run(vin, st, state) do
    jm = &Voxgig.Struct.jm/1
    getprop = &Voxgig.Struct.getprop/2
    setprop = &Voxgig.Struct.setprop/3
    names = vin["features"]
    slug = vin["plugin"]
    answer = fn status -> {jm.(["status", status, "headers", jm.([])]), nil} end

    wire = fn _fctx, _url, _fetchdef ->
      at = Agent.get_and_update(state, &{&1["sent"], Map.update!(&1, "sent", fn n -> n + 1 end)})
      answer.(Enum.at(vin["statuses"], at) || 200)
    end

    config =
      Adapter.to_node(%{
        "main" => %{"slug" => slug, "name" => slug, "version" => "1.0.0"},
        "options" => %{"server" => %{}},
        "entity" => %{}
      })

    mode = if "test" in names, do: "test", else: "live"
    client = jm.(["mode", mode, "features", Enum.map(names, &jm.(["name", &1]))])
    utility = jm.(["fetcher", wire])
    options = jm.(["feature", jm.([])])
    ctx = jm.(["client", client, "utility", utility, "options", options, "config", config])

    binding =
      names
      |> Enum.with_index()
      |> Enum.reduce(nil, fn {name, at}, binding ->
        inner = getprop.(utility, "fetcher")

        case name do
          "station" ->
            Adapter.feature_binding(ctx, jm.(["station", fn -> st end, "calleropts", jm.([])]))

          "test" ->
            setprop.(utility, "fetcher", fn _fctx, _url, _fetchdef -> answer.(200) end)
            binding

          "retry" ->
            setprop.(utility, "fetcher", fn fctx, url, fetchdef ->
              Enum.reduce_while(1..2, inner.(fctx, url, fetchdef), fn _, {res, _} = out ->
                if 503 == getprop.(res, "status"),
                  do: {:cont, inner.(fctx, url, fetchdef)},
                  else: {:halt, out}
              end)
            end)

            binding

          "cache" ->
            setprop.(utility, "fetcher", fn fctx, url, fetchdef ->
              key = {at, url}

              case Agent.get(state, &Map.get(&1, key)) do
                nil ->
                  out = inner.(fctx, url, fetchdef)
                  Agent.update(state, &Map.put(&1, key, out))
                  out

                out ->
                  out
              end
            end)

            binding
        end
      end)

    for _ <- 1..trunc(vin["requests"])//1 do
      opctx = jm.(["client", client, "op", jm.(["entity", "note", "name", "list"])])
      Adapter.hook(binding, "PrePoint", opctx)
      fetcher = getprop.(utility, "fetcher")
      {res, _err} = fetcher.(opctx, "https://api.example.com/v1/notes", jm.(["method", "GET"]))
      setprop.(opctx, "result", jm.(["ok", getprop.(res, "status") < 400]))
      Adapter.hook(binding, "PreDone", opctx)
    end

    events =
      for ev <- Voxgig.Station.events(st), ev["kind"] in ["http", "op"] do
        if "http" == ev["kind"],
          do: %{"kind" => "http", "status" => ev["http"]["status"]},
          else: %{"kind" => "op", "outcome" => ev["op"]["outcome"]}
      end

    %{"sent" => Agent.get(state, & &1["sent"]), "events" => events}
  end

  # omni reads every number as a float, and a list takes an integer index.
  defp driver("secretname", [vin | _]) do
    index = if is_number(vin["index"]), do: trunc(vin["index"]), else: 0

    secretname =
      Descriptor.secretname_of(vin["slug"], index, denull(vin["secret"]), denull(vin["option"]))

    %{
      "envtoken" => Descriptor.envtoken(vin["slug"]),
      "secretname" => secretname,
      "envkey" => Secrets.envkey(secretname)
    }
  end

  defp driver("placeholder", [vin | _]), do: Secrets.placeholder_for(vin)

  defp driver("substitute", [vin | _]) do
    {url, headers} =
      Secrets.substitute(vin["url"], vin["headers"], vin["placeholder"], vin["value"])

    %{"url" => url, "headers" => headers}
  end

  defp driver("construct", [vin | _]) do
    spec = denull(vin)
    Construct.construct(spec, Secrets.placeholder_for(spec["plugin"]))
  end

  defp driver("fill", [vin | _]) do
    v = denull(vin)
    Secrets.fill(v["place"], v["placeholder"], v["url"], v["defurl"], v["headers"])
  end

  defp driver("allow", [vin | _]), do: Allow.allow_check(denull(vin["allow"]), denull(vin["op"]), vin["method"])

  defp driver("descriptor", [vin | _]) do
    {descriptor, _warnings} = Descriptor.normalize(denull(vin["config"]), vin["feature"])
    descriptor
  end

  defp driver("descriptorwarnings", [vin | _]) do
    {_descriptor, warnings} = Descriptor.normalize(denull(vin["config"]), vin["feature"])
    length(warnings)
  end

  defp driver("canonical", [vin | _]), do: Descriptor.canonical_serialize(denull(vin))

  # The 3.3 merge. A `ref` asks for the options that named instance is
  # constructed with.
  defp driver("instance", [vin | _]) do
    profile = Profile.resolve(denull(vin["config"]), vin["profile"])

    case vin["ref"] do
      ref when is_binary(ref) ->
        Profile.instance_options(Profile.block_of(profile, ref), denull(vin["opts"]))

      _ ->
        profile
    end
  end

  defp driver("config", [vin | _]) do
    raw = if is_binary(vin), do: Profile.parse_config(vin), else: denull(vin)
    Shape.validate_config(Shape.normalize_config(raw))
  end

  defp driver("feature", [vin | _]) do
    cond do
      nil != vin["check"] ->
        for f <- Feature.check(denull(vin["check"]), %{"features" => denull(vin["features"])}) do
          row = %{"code" => f.code, "feature" => f.feature}
          row = if nil == f.key, do: row, else: Map.put(row, "key", f.key)
          if vin["message"], do: Map.put(row, "message", f.message), else: row
        end

      nil != vin["merged"] ->
        ordered = Feature.resolve_order(denull(vin["merged"]))
        Feature.check_pin(ordered)
        Enum.map(ordered, & &1.name)

      true ->
        Feature.merge(
          Feature.sources(denull(vin["base"]), denull(vin["overlay"]), vin["api"], vin["ref"])
        )
    end
  end

  # The 6.1 `as` rule: pure over (api, opts), so it is corpus-shaped even
  # though it decides a registry key.
  defp driver("instanceref", [vin | _]), do: Ref.instance_ref(vin["api"], denull(vin["opts"]))

  defp driver("errors", [vin | _]), do: Error.known_code?(vin)

  defp driver("event", [vin | _]), do: events_of(denull(vin))

  defp driver("inject", [vin | _]), do: inject_of(denull(vin))
  defp driver("order", [vin | _]), do: order_of(denull(vin))
  defp driver("scrub", [vin | _]), do: scrub_of(denull(vin))
  defp driver("solo", [vin | _]), do: solo_of(denull(vin))

  # The wire's decisions (station-attach.md). One driver, one entry shape per
  # decision, each named by its key. omni reads every number as a float.
  defp driver("degrade", [vin | _]) do
    d = denull(vin)

    cond do
      Map.has_key?(d, "open") ->
        o = d["open"]
        Attach.opening(o["proxy"], o["env"], true == o["token"])

      Map.has_key?(d, "probe") ->
        Attach.probe_request(d["probe"]["token"], d["probe"]["nonce"])

      Map.has_key?(d, "handshake") ->
        h = d["handshake"]
        health = if is_map(h["health"]), do: Map.update(h["health"], "status", nil, &int/1)
        Attach.verdict(h["token"], h["nonce"], health)

      Map.has_key?(d, "route") ->
        r = d["route"]
        Attach.route(r["proxy"], r["link"], r["rung"], true == r["live"])

      Map.has_key?(d, "aside") ->
        Attach.aside(d["aside"]["proxy"], d["aside"]["rung"])

      Map.has_key?(d, "after") ->
        a = d["after"]
        Attach.after_forward(a["proxy"], a["rung"], int(a["attempt"]), a)

      Map.has_key?(d, "reprobe") ->
        Attach.reprobes?(d["reprobe"]["proxy"], true == d["reprobe"]["ever"])

      true ->
        Attach.backoff_min()
        |> Stream.iterate(&Attach.next_backoff/1)
        |> Enum.take(int(d["backoff"]))
    end
  end

  # A request as the SDK hands it over, or the proxy's answer as raw header
  # pairs. A body of bytes is spelled in hex.
  defp driver("envelope", [vin | _]) do
    d = denull(vin)

    case d do
      %{"answer" => a} ->
        Attach.answer_of(Enum.map(a["headers"], fn [k, v] -> {k, v} end), a["body"])

      %{"request" => r} ->
        body =
          case r["body"] do
            %{"hex" => hex} -> Base.decode16!(hex, case: :mixed)
            other -> other
          end

        case Attach.envelope_of(r["url"], r["method"], r["headers"], body, r["carries"]) do
          nil ->
            %{"gap" => "body"}

          envelope ->
            %{
              "headers" =>
                Attach.wire_headers(
                  r["token"],
                  "/v1/forward",
                  Attach.forward_headers(
                    r["session"],
                    r["instance"],
                    r["corr"],
                    r["grant"],
                    r["redact"],
                    r["credential"]
                  )
                ),
              "envelope" => envelope
            }
        end
    end
  end

  defp driver("redact", [vin | _]) do
    v = denull(vin)
    Attach.placed(v["rung"], v["url"], v["headers"], v["placeholder"], v["value"] || "", v["carries"])
  end

  defp int(n) when is_float(n), do: trunc(n)
  defp int(n), do: n
end
