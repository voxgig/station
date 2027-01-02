# RUN: make test
# RUN-SOME: mix test test/attach_test.exs

# The link against a fake proxy that speaks the wire and records what it is
# sent (station-attach.md 8), the bytes an http event counts, and the real
# daemon from proxy/, whose cases skip, naming why, when it is not built.
# Each case has its own HOME.

defmodule Voxgig.Station.AttachTest do
  use Voxgig.Station.TestCase, async: false
  @compile {:no_warn_undefined, Voxgig.Struct}

  alias Voxgig.Station
  alias Voxgig.Station.Adapter
  alias Voxgig.Station.Attach
  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Json
  alias Voxgig.Station.ProxyLink
  alias Voxgig.Struct, as: S

  @token "token-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  @value "sk_live_attach_1"
  @daemon_value "sk_live_daemon_7"

  @carries %{
    "state" => "approved",
    "resolve" => "library",
    "ttlSeconds" => 300,
    "carries" => ["body", "url"]
  }

  @grant %{
    "state" => "approved",
    "resolve" => "proxy",
    "ttlSeconds" => 300,
    "grant" => "g1",
    "grantTtlSeconds" => 900
  }

  @pending %{"state" => "pending", "resolve" => "library", "ttlSeconds" => 300}

  @bin System.get_env("STATION_PROXY_BIN") || Path.expand("../../proxy/voxgig-station", __DIR__)
  @no_daemon if File.exists?(@bin), do: nil, else: "no daemon at #{@bin} (make -C proxy build)"

  @no_ipv6 (case :gen_tcp.listen(0, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}]) do
              {:ok, sock} ->
                :gen_tcp.close(sock)
                nil

              {:error, reason} ->
                "::1 cannot bind (#{inspect(reason)})"
            end)

  # --- the fake: HTTP/1.1 by hand, so a header can repeat, carry a latin1
  # byte, or stall after the head ---

  defmodule Fake do
    @moduledoc false

    @reasons %{
      200 => "OK",
      400 => "Bad Request",
      401 => "Unauthorized",
      403 => "Forbidden",
      404 => "Not Found",
      500 => "Internal Server Error",
      502 => "Bad Gateway"
    }

    # `respond` answers a request and its count on its path from 1 with
    # {status, headers, body}, :hold to hold it until the client goes, or
    # :cut to close it unanswered. `delay` gives the milliseconds to wait first.
    # A request on a path in `hangup` has its connection closed unanswered.
    def start(respond, opts \\ []) do
      family = Keyword.get(opts, :family, :inet)

      ip =
        if :inet6 == family,
          do: [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}],
          else: [ip: {127, 0, 0, 1}]

      sockopts = [:binary, active: false, reuseaddr: true] ++ ip

      with {:ok, listen} <- :gen_tcp.listen(Keyword.get(opts, :port, 0), sockopts) do
        {:ok, port} = :inet.port(listen)
        {:ok, rec} = Agent.start(fn -> %{seen: [], counts: %{}, cut: []} end)

        fake = %{
          listen: listen,
          port: port,
          family: family,
          rec: rec,
          respond: respond,
          stall: Keyword.get(opts, :stall, []),
          cut_short: Keyword.get(opts, :cut_short, []),
          chunked: Keyword.get(opts, :chunked, []),
          slow: Keyword.get(opts, :slow, []),
          silent: Keyword.get(opts, :silent, []),
          hangup: Keyword.get(opts, :hangup, []),
          delay: Keyword.get(opts, :delay)
        }

        {:ok, Map.put(fake, :acceptor, spawn(fn -> accept(fake, []) end))}
      end
    end

    def url(%{family: :inet6, port: port}), do: "http://[::1]:#{port}"
    def url(%{port: port}), do: "http://127.0.0.1:#{port}"

    def seen(fake), do: Agent.get(fake.rec, &Enum.reverse(&1.seen))
    def calls(fake, path), do: Enum.filter(seen(fake), &(path == &1.path))
    def cut(fake), do: Agent.get(fake.rec, & &1.cut)

    # Every connection it holds ends with it.
    def stop(fake) do
      ref = Process.monitor(fake.acceptor)
      :gen_tcp.close(fake.listen)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        2000 -> :ok
      end
    end

    defp accept(fake, handlers) do
      case :gen_tcp.accept(fake.listen) do
        {:ok, sock} ->
          handler =
            spawn(fn ->
              receive do
                :go -> serve(fake, sock)
              end
            end)

          :gen_tcp.controlling_process(sock, handler)
          send(handler, :go)
          accept(fake, [handler | handlers])

        _ ->
          Enum.each(handlers, &Process.exit(&1, :kill))
      end
    end

    defp serve(fake, sock) do
      case read_request(sock, "") do
        nil ->
          :gen_tcp.close(sock)

        req ->
          n = record(fake, req)

          if req.path not in fake.silent and req.path not in fake.hangup do
            ms = if fake.delay, do: fake.delay.(req.path, req.body, n), else: 0
            if 0 < ms, do: Process.sleep(ms)
            case fake.respond.(req, n) do
              :hold ->
                hold(sock)
                note_cut(fake, req.path)

              :cut ->
                :gen_tcp.close(sock)

              {status, headers, body} ->
                write(fake, sock, req.path, status, headers, body)
            end
          end

          if req.path in fake.stall or req.path in fake.silent do
            hold(sock)
            note_cut(fake, req.path)
          end

          if req.path in fake.hangup, do: :gen_tcp.close(sock)
      end
    catch
      :exit, _ -> :ok
    end

    defp record(fake, req) do
      Agent.get_and_update(fake.rec, fn r ->
        n = Map.get(r.counts, req.path, 0) + 1
        {n, %{r | seen: [req | r.seen], counts: Map.put(r.counts, req.path, n)}}
      end)
    end

    defp note_cut(fake, path), do: Agent.update(fake.rec, &%{&1 | cut: [path | &1.cut]})

    defp hold(sock) do
      case :gen_tcp.recv(sock, 0) do
        {:ok, _} -> hold(sock)
        _ -> :ok
      end
    end

    # A stalled answer sends its head and the start of its body, and holds
    # the connection; a slow one sends the rest after a pause; one cut short
    # declares more than it sends, and closes. A chunked one sends its body
    # in small chunks, as the daemon sends one too long to buffer.
    defp write(fake, sock, path, status, headers, body) do
      stall = path in fake.stall
      chunked = path in fake.chunked
      size = if path in fake.cut_short, do: byte_size(body) + 64, else: byte_size(body)

      head = [
        "HTTP/1.1 ",
        Integer.to_string(status),
        " ",
        Map.get(@reasons, status, "Status"),
        "\r\n",
        Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end),
        if(chunked,
          do: "Transfer-Encoding: chunked\r\n",
          else: ["Content-Length: ", Integer.to_string(size), "\r\n"]
        ),
        if(stall, do: "", else: "Connection: close\r\n"),
        "\r\n"
      ]

      start = min(4, byte_size(body))
      :gen_tcp.send(sock, head)

      cond do
        stall ->
          :gen_tcp.send(sock, binary_part(body, 0, start))

        path in fake.slow ->
          :gen_tcp.send(sock, binary_part(body, 0, start))
          Process.sleep(1200)
          :gen_tcp.send(sock, binary_part(body, start, byte_size(body) - start))

        chunked ->
          :gen_tcp.send(sock, chunks(body))

        true ->
          :gen_tcp.send(sock, body)
      end

      if not stall, do: :gen_tcp.close(sock)
    end

    defp chunks(<<piece::binary-size(5), rest::binary>>),
      do: ["5;x=y\r\n", piece, "\r\n" | chunks(rest)]

    defp chunks(""), do: ["0\r\n\r\n"]
    defp chunks(last), do: [Integer.to_string(byte_size(last), 16), "\r\n", last, "\r\n0\r\n\r\n"]

    defp read_request(sock, got) do
      case :binary.match(got, "\r\n\r\n") do
        :nomatch ->
          case :gen_tcp.recv(sock, 0) do
            {:ok, more} -> read_request(sock, got <> more)
            _ -> nil
          end

        {at, 4} ->
          [first | lines] = String.split(binary_part(got, 0, at), "\r\n")
          [method, target | _] = String.split(first, " ")
          headers = Enum.reduce(lines, %{}, &header/2)
          rest = binary_part(got, at + 4, byte_size(got) - at - 4)

          body =
            cond do
              nil != headers["content-length"] ->
                fill(sock, rest, String.to_integer(headers["content-length"]))

              "chunked" == String.downcase(headers["transfer-encoding"] || "") ->
                dechunk(sock, rest, "")

              true ->
                ""
            end

          uri = URI.parse("http://fake" <> target)

          %{
            method: method,
            target: target,
            path: uri.path,
            query: URI.decode_query(uri.query || ""),
            headers: headers,
            body: body
          }
      end
    end

    defp header(line, acc) do
      case :binary.split(line, ":") do
        [name, value] ->
          name = name |> String.trim() |> String.downcase()
          value = String.trim(value)
          Map.update(acc, name, value, &(&1 <> ", " <> value))

        _ ->
          acc
      end
    end

    defp fill(_sock, got, n) when byte_size(got) >= n, do: binary_part(got, 0, n)

    defp fill(sock, got, n) do
      case :gen_tcp.recv(sock, 0) do
        {:ok, more} -> fill(sock, got <> more, n)
        _ -> got
      end
    end

    defp dechunk(sock, got, out) do
      case :binary.match(got, "\r\n") do
        :nomatch ->
          case :gen_tcp.recv(sock, 0) do
            {:ok, more} -> dechunk(sock, got <> more, out)
            _ -> out
          end

        {at, 2} ->
          [size | _] = String.split(binary_part(got, 0, at), ";")
          size = String.to_integer(String.trim(size), 16)
          rest = fill(sock, binary_part(got, at + 2, byte_size(got) - at - 2), size + 2)

          if 0 == size,
            do: out,
            else: dechunk(sock, binary_part(rest, size + 2, byte_size(rest) - size - 2), out <> binary_part(rest, 0, size))
      end
    end
  end

  # --- the proxy the fake plays ---

  defp proxy(opts) do
    proof = Keyword.get(opts, :proof, "good")
    binding = Keyword.get(opts, :binding)
    forward = Keyword.get(opts, :forward)
    events = Keyword.get(opts, :events)
    register = Keyword.get(opts, :register)
    # A long-poll's answer, given its instance, the version it holds from
    # and its count from 1: nothing holds it until it is cut.
    policy = Keyword.get(opts, :policy)

    fn req, n ->
      cond do
        "/v1/health" == req.path ->
          nonce = req.query["nonce"] || ""

          extra =
            case proof do
              "none" -> []
              "latin1" -> [{"Station-Proof", String.duplicate(<<0xE9>>, 64)}]
              "good" -> [{"Station-Proof", Attach.proof(@token, nonce)}]
              _ -> [{"Station-Proof", Attach.proof("not-the-token", nonce)}]
            end

          json(200, %{"ok" => true, "protocol" => 1}, extra)

        "Bearer " <> @token != req.headers["authorization"] or
            "1" != req.headers["station-protocol"] ->
          refusal(401, "station_token_allow", "no")

        "/v1/register" == req.path ->
          case register && register.(n) do
            nil ->
              given = if is_function(binding, 1), do: binding.(n), else: binding

              json(200, %{
                "session" => "s#{n}",
                "binding" =>
                  given || %{"state" => "approved", "resolve" => "library", "ttlSeconds" => 300}
              })

            answer ->
              answer
          end

        "/v1/events" == req.path ->
          case if(events, do: events.(n), else: 200) do
            200 -> json(200, %{"accepted" => length(String.split(req.body, "\n", trim: true))})
            status -> refusal(status, "station_no_session", "gone")
          end

        "/v1/session" == req.path ->
          json(200, %{"ok" => true, "removed" => true})

        String.starts_with?(req.path, "/v1/policy/") ->
          instance = URI.decode(String.replace_prefix(req.path, "/v1/policy/", ""))

          case policy && policy.(instance, Json.parse(req.query["version"] || "null"), n) do
            nil -> :hold
            %{"cut" => true} -> :cut
            %{"status" => status} -> refusal(status, "station_no_route", "no")
            %{"version" => version} -> json(200, %{"ref" => instance, "version" => version, "state" => "approved"})
          end

        "/v1/forward" == req.path ->
          env = Json.parse(req.body)

          if forward do
            forward.(env, req.headers, n)
          else
            {200,
             [
               {"Station-Status", "201"},
               {"Station-Up-Content-Type", "application/json"},
               {"Station-Up-X-Rep", "a"},
               {"Station-Up-X-Rep", "b"}
             ], Descriptor.canonical_serialize(%{"echo" => env["url"]})}
          end

        true ->
          refusal(404, "station_no_route", req.path)
      end
    end
  end

  defp json(status, body, extra \\ []),
    do: {status, [{"Content-Type", "application/json"} | extra], Descriptor.canonical_serialize(body)}

  defp refusal(status, code, message),
    do: json(status, %{"error" => %{"code" => code, "message" => message}})

  defp relay(status, body, extra \\ []), do: {200, [{"Station-Status", status} | extra], body}

  # --- what a case opens, closed at its end ---

  @scope __MODULE__.Scope

  setup do
    saved = Map.new(["HOME", "USERPROFILE", "VOXGIG_STATION_URL", "RELEASE_NAME"], &{&1, System.get_env(&1)})
    Station.reset()
    Station.reset_factories()
    {:ok, _} = Agent.start(fn -> %{stations: [], fakes: [], dirs: []} end, name: @scope)

    on_exit(fn ->
      %{stations: stations, fakes: fakes, dirs: dirs} = Agent.get(@scope, & &1)
      Agent.stop(@scope)
      Enum.each(stations, &close_quietly/1)
      Enum.each(fakes, &Fake.stop/1)
      Enum.each(dirs, &File.rm_rf/1)

      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      Station.reset()
      Station.reset_factories()
    end)

    :ok
  end

  # A case that failed may leave a station whose table went with its process.
  defp close_quietly(st) do
    Station.close(st)
  rescue
    _ -> :ok
  end

  defp keep(kind, what), do: Agent.update(@scope, &Map.update!(&1, kind, fn list -> [what | list] end))

  defp temp(prefix) do
    dir = Path.join(System.tmp_dir!(), prefix <> Integer.to_string(System.unique_integer([:positive])))
    File.mkdir_p!(dir)
    keep(:dirs, dir)
    dir
  end

  defp with_token(token) do
    home = temp("station-attach-")
    System.put_env("HOME", home)
    System.delete_env("USERPROFILE")
    System.delete_env("VOXGIG_STATION_URL")
    if nil != token, do: put_token(home, token <> "\n")
    home
  end

  defp put_token(home, bytes) do
    File.mkdir_p!(Path.join(home, ".voxgig/station"))
    File.write!(Path.join(home, ".voxgig/station/token"), bytes)
  end

  defp use_url(url), do: System.put_env("VOXGIG_STATION_URL", url)

  defp station(opts) do
    st = Station.new(opts)
    keep(:stations, st)
    st
  end

  defp fake(opts \\ []) do
    {:ok, fake} = Fake.start(beneath(proxy(opts), opts[:base]), opts)
    keep(:fakes, fake)
    fake
  end

  # A proxy served under a path answers nothing outside it.
  defp beneath(respond, nil), do: respond

  defp beneath(respond, base) do
    fn req, n ->
      case String.split_at(req.path, String.length(base)) do
        {^base, path} -> respond.(%{req | path: path}, n)
        _ -> {404, [], ""}
      end
    end
  end

  # --- a bound client, as the generated SDK binds one ---

  defp acme_config(slug \\ "acme") do
    %{
      "main" => %{"slug" => slug, "name" => slug, "version" => "1.0.0"},
      "options" => %{"auth" => %{"prefix" => "Bearer "}, "server" => %{}},
      "entity" => %{}
    }
  end

  defp via_proxy(sdk \\ %{"acme" => %{"resolve" => "proxy"}}),
    do: %{"station" => 1, "profiles" => %{"default" => %{"sdk" => sdk}}}

  defp answered(body, status \\ 200, headers \\ []),
    do: S.jm(["status", status, "statusText", "OK", "headers", S.jm(headers), "body", body, "json", fn -> nil end])

  defp bound(st, opts \\ []) do
    {:ok, direct} = Agent.start_link(fn -> [] end)

    inner =
      Keyword.get(opts, :inner) ||
        fn _fctx, url, fetchdef ->
          sent = %{
            "url" => url,
            "headers" => Adapter.plain(S.getprop(fetchdef, "headers")),
            "body" => S.getprop(fetchdef, "body")
          }

          Agent.update(direct, &(&1 ++ [sent]))
          {answered("direct"), nil}
        end

    # The placeholder in the options and the key in the broker, as station's
    # construction leaves an SDK it names.
    slug = Keyword.get(opts, :slug, "acme")
    key = Keyword.get(opts, :key, @value)
    if "" != key, do: Station.hoist(st, slug, key)

    client = S.jm(["mode", "live", "features", [S.jm(["name", "station"])]])
    utility = S.jm(["fetcher", inner])
    options = S.jm(["apikey", Voxgig.Station.Secrets.placeholder_for(slug), "feature", S.jm([])])
    config = Adapter.to_node(acme_config(slug))
    ctx = S.jm(["client", client, "utility", utility, "options", options, "config", config])
    Adapter.feature_binding(ctx, S.jm(["station", fn -> st end, "calleropts", S.jm([])]))
    %{client: client, utility: utility, options: options, direct: direct, corr: Keyword.get(opts, :corr, "c1")}
  end

  defp apikey(b), do: S.getprop(b.options, "apikey")

  defp directs(b), do: Agent.get(b.direct, & &1)

  defp send_op(b, url, given \\ %{}) do
    fctx = S.jm(["client", b.client, "station$", S.jm(["corr", b.corr])])
    headers = S.jm(["authorization", "Bearer " <> to_string(apikey(b))])
    Enum.each(Map.get(given, "headers", %{}), fn {k, v} -> S.setprop(headers, k, v) end)
    fetchdef = S.jm(["method", "GET"])
    Enum.each(Map.delete(given, "headers"), fn {k, v} -> S.setprop(fetchdef, k, v) end)
    S.setprop(fetchdef, "headers", headers)
    S.getprop(b.utility, "fetcher").(fctx, url, fetchdef)
  end

  defp nothing_direct(_fctx, _url, _fetchdef), do: raise("nothing may go direct")

  # Stands in for a generated SDK's fetcher, whose reader the link uses.
  defmodule SdkFetcher do
    @compile {:no_warn_undefined, Voxgig.Struct}
    def fetcher_impl(_fctx, _url, _fetchdef), do: raise("nothing may go direct")
    def safe_json("{" <> _ = text), do: {:ok, Voxgig.Struct.jm(["read", text])}
    def safe_json(_text), do: :error
  end

  defp encoded(text), do: URI.encode(text, &URI.char_unreserved?/1)

  # --- reading what happened ---

  defp warns(st) do
    for %{"kind" => "station", "meta" => %{"warn" => warn}} <- Station.events(st),
        is_binary(warn),
        not String.starts_with?(warn, "a resident credential"),
        do: warn
  end

  defp warns_with(st, text), do: Enum.count(warns(st), &String.contains?(&1, text))

  defp sizes(st),
    do: for(%{"kind" => "http", "http" => h} <- Station.events(st), do: [h["status"], h["bytes"]])

  defp proxy_of(st), do: Station.status(st)["proxy"]

  defp attached?(st), do: "attached" == Station.status(st)["mode"]

  defp has_sessions?(st), do: [] != proxy_of(st)["sessions"]

  defp states(st), do: Enum.map(proxy_of(st)["sessions"], & &1["state"])

  defp ended?(fake, id),
    do: Enum.any?(Fake.seen(fake), &("DELETE" == &1.method and id == &1.headers["station-session"]))

  defp polls(fake), do: Enum.filter(Fake.seen(fake), &String.starts_with?(&1.path, "/v1/policy/"))

  # What a fake's handler records, for the case to read.
  defp recorder do
    {:ok, rec} = Agent.start_link(fn -> [] end)
    {fn item -> Agent.update(rec, &(&1 ++ [item])) end, fn -> Agent.get(rec, & &1) end}
  end

  defp env_of(call), do: Json.parse(call.body)

  defp sessions_seen(calls), do: Enum.map(calls, & &1.headers["station-session"])

  # The paths of the http events posted to /v1/events, in the order posted.
  defp posted_paths(fake) do
    for call <- Fake.calls(fake, "/v1/events"),
        line <- String.split(call.body, "\n", trim: true),
        ev = Json.parse(line),
        "http" == ev["kind"],
        do: ev["http"]["path"]
  end

  defp until(check, ms \\ 3000), do: until(check, System.monotonic_time(:millisecond) + ms, ms)

  defp until(check, deadline, ms) do
    cond do
      check.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met in #{ms}ms")

      true ->
        Process.sleep(10)
        until(check, deadline, ms)
    end
  end

  # --- the cases ---

  test "a proxy that proves the token carries the operation as an envelope" do
    home = with_token(@token)
    app = Path.join(home, "app")
    File.mkdir_p!(app)
    File.write!(Path.join(app, "mix.exs"), "defmodule App.MixProject do\n  def project, do: [app: :attach_app]\nend\n")
    fake = fake()
    st = station(%{"config" => nil, "proxy" => Fake.url(fake), "folder" => app})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/notes?q=1")

    assert 201 == S.getprop(res, "status")
    assert "OK" == S.getprop(res, "statusText")
    headers = S.getprop(res, "headers")
    assert "b" == S.getprop(headers, "x-rep"), "a repeated header: the last, as the fetcher keeps it"
    assert "application/json" == S.getprop(headers, "content-type")
    assert %{"echo" => "http://api.test/notes?q=1"} == Adapter.plain(S.getprop(res, "json").())
    assert ~s({"echo":"http://api.test/notes?q=1"}) == S.getprop(res, "body")
    assert S.getprop(res, "body") == S.getprop(res, "bytes").()
    assert false == S.getprop(res, "unreadable")
    assert [] == directs(b)

    reg = env_of(hd(Fake.calls(fake, "/v1/register")))
    assert "acme" == reg["instance"]
    assert "elixir" == reg["process"]["lang"]
    assert "attach_app" == reg["process"]["app"]
    assert is_integer(reg["process"]["pid"])
    assert "acme" == reg["descriptor"]["slug"]

    probe = hd(Fake.calls(fake, "/v1/health"))
    assert probe.query["nonce"] =~ ~r/\A[0-9a-f]{64}\z/, "the probe carries a nonce of 32 bytes"
    assert nil == probe.headers["authorization"], "and no token"

    fwd = hd(Fake.calls(fake, "/v1/forward"))
    assert "127.0.0.1:#{fake.port}" == fwd.headers["host"], "the port too, as it is not 80"
    assert "s1" == fwd.headers["station-session"]
    assert "acme" == fwd.headers["station-plugin"]
    assert "c1" == fwd.headers["station-corr"]
    assert "authorization" == fwd.headers["station-redact"]
    assert nil == fwd.headers["station-grant"]

    assert %{
             "url" => "http://api.test/notes?q=1",
             "method" => "GET",
             "headers" => %{"authorization" => "Bearer " <> @value},
             "body" => ""
           } == env_of(fwd)

    http = Enum.find(Station.events(st), &("http" == &1["kind"]))
    assert 201 == http["http"]["status"]
    refute inspect(Station.events(st)) =~ @value, "no event carries the value"

    Station.close(st)

    assert [{"DELETE", "s1"}] ==
             for(x <- Fake.calls(fake, "/v1/session"), do: {x.method, x.headers["station-session"]})

    lines =
      for x <- Fake.calls(fake, "/v1/events"),
          line <- String.split(x.body, "\n", trim: true),
          do: Json.parse(line)

    assert Enum.any?(lines, &("http" == &1["kind"] and "acme" == &1["plugin"])),
           "the events reached the proxy"

    assert [] == polls(fake), "a binding without a version starts no poll"

    refute Enum.any?(Fake.seen(fake), &(&1.body =~ @value and "/v1/forward" != &1.path)),
           "only the envelope carries the value, and Station-Redact names it"
  end

  test "without a token file the library is solo at once, warning at construction" do
    with_token(nil)
    st = station(%{"config" => nil})
    assert ["proxy absent (not found); running solo"] == warns(st)
    assert "solo" == Station.status(st)["mode"]
    assert "solo" == proxy_of(st)["state"]
    assert "not found" == proxy_of(st)["cause"]
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert "direct" == S.getprop(res, "body")

    assert %{"queued" => 0, "dropped" => 0} == proxy_of(st)["events"],
           "a link that never attached keeps no events for a proxy"
  end

  for mode <- ["wrong", "none"] do
    test "a proxy that cannot prove the token reads as absence (#{mode} proof)" do
      with_token(@token)
      fake = fake(proof: unquote(mode))
      st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
      until(fn -> "solo" == proxy_of(st)["state"] end)
      until(fn -> ["proxy absent (proof-of-token failed); running solo"] == warns(st) end)
      b = bound(st)
      {res, nil} = send_op(b, "http://api.test/x")
      assert "direct" == S.getprop(res, "body")
      assert [sent] = directs(b)
      assert "Bearer " <> @value == sent["headers"]["authorization"]
      refute Enum.any?(Fake.seen(fake), &("/v1/health" != &1.path)), "nothing but the probe reached it"
    end
  end

  test "an https proxy reads as absence, as elixir attaches over http only" do
    with_token(@token)
    st = station(%{"config" => nil, "proxy" => "https://127.0.0.1:9"})
    until(fn -> "solo" == proxy_of(st)["state"] end)

    until(fn ->
      ["proxy absent (not found: elixir attaches over http only); running solo"] == warns(st)
    end)
  end

  test "require fails each operation with station_no_proxy, naming the cause" do
    with_token(@token)
    fake = fake()
    url = Fake.url(fake)
    Fake.stop(fake)
    use_url(url)
    st = station(%{"config" => nil, "proxy" => "require"})
    b = bound(st)
    {nil, err} = send_op(b, "http://api.test/x")
    assert "station_no_proxy" == err.code

    assert ~s{station_no_proxy: proxy: "require" is set and no proxy is attached (not found)} ==
             Exception.message(err)

    assert [] == directs(b), "no request leaves the process unproxied"

    until(fn ->
      ["proxy not attached (not found); every operation fails station_no_proxy until it is"] ==
        warns(st)
    end)
  end

  test "require waits for the probe, then sends through the proxy" do
    with_token(@token)
    fake = fake()
    use_url(Fake.url(fake))
    st = station(%{"config" => nil, "proxy" => "require"})
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status")
    assert [] == directs(b)
  end

  test "R2 never resolves in process: the placeholder rides with the grant" do
    with_token(@token)
    fake = fake(binding: @grant)
    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    b = bound(st, key: "")
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status")
    fwd = hd(Fake.calls(fake, "/v1/forward"))
    assert "g1" == fwd.headers["station-grant"]
    assert nil == fwd.headers["station-redact"], "nothing to redact"
    assert "Bearer [station:acme]" == env_of(fwd)["headers"]["authorization"]
    assert "R2" == hd(Station.plugins(st))["rung"]
  end

  test "R2 without a proxy fails closed, and never falls back to the chain" do
    with_token(nil)
    st = station(%{"config" => via_proxy()})
    b = bound(st)
    {nil, err} = send_op(b, "http://api.test/x")
    assert "station_no_proxy" == err.code

    assert ~s{station_no_proxy: instance "acme" resolves its secret through the proxy (resolve: proxy), and no proxy is attached (not found)} ==
             Exception.message(err)

    assert [] == directs(b), "the hoisted value stays unused"
  end

  test "R2 pending approval at the proxy fails closed, naming the approval" do
    with_token(@token)
    fake = fake(binding: @pending)
    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    b = bound(st, key: "")
    {nil, err} = send_op(b, "http://api.test/x")
    assert "station_no_proxy" == err.code
    assert Exception.message(err) =~ "voxgig-station approve acme"
    assert [] == Fake.calls(fake, "/v1/forward")
  end

  test "a policy mode an attached proxy does not serve fails closed, naming it" do
    with_token(@token)
    fake = fake()
    config = via_proxy(%{"acme" => %{"policy" => %{"mode" => "record"}}})
    st = station(%{"config" => config, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    {nil, err} = send_op(b, "http://api.test/x")

    assert ~s{station_no_proxy: policy mode "record" for plugin "acme" needs a proxy that serves it, and the attached one does not} ==
             Exception.message(err)

    assert [] == Fake.calls(fake, "/v1/forward")
  end

  test "the proxy's refusals map onto the catalog" do
    with_token(@token)
    {:ok, next} = Agent.start_link(fn -> "host" end)

    answers = %{
      "host" => refusal(403, "station_host_allow", "egress denied"),
      "invalid" => refusal(400, "station_forward_invalid", "bad envelope"),
      "upstream" => refusal(502, "station_upstream", "upstream request failed: refused " <> @value)
    }

    fake = fake(forward: fn _env, _h, _n -> answers[Agent.get(next, & &1)] end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)

    {nil, host} = send_op(b, "http://api.test/x")
    assert "station_host_allow" == host.code
    assert "station_host_allow: egress denied" == Exception.message(host)

    Agent.update(next, fn _ -> "invalid" end)
    {nil, invalid} = send_op(b, "http://api.test/x")
    assert "station_protocol" == invalid.code, "a request the library built"

    assert "station_protocol: the proxy refused a request this library built: bad envelope" ==
             Exception.message(invalid)

    Agent.update(next, fn _ -> "upstream" end)
    {nil, upstream} = send_op(b, "http://api.test/x")
    assert is_binary(upstream), "a transport error, as the fetcher gives one"
    assert upstream =~ "upstream request failed: refused"
    refute upstream =~ @value, "the value is redacted"
    assert attached?(st), "a refusal is not a lost proxy"
  end

  test "an expired grant re-registers once, and the operation goes through" do
    with_token(@token)
    {poll, polled} = recorder()

    fake =
      fake(
        binding: @grant |> Map.put("grant", "g") |> Map.put("version", 1),
        policy: fn instance, _version, _n ->
          poll.(instance)
          nil
        end,
        forward: fn _env, _h, n ->
          if 1 == n,
            do: refusal(403, "station_grant_expired", "expired"),
            else: relay("200", "ok")
        end
      )

    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    b = bound(st, key: "")
    until(fn -> 1 == length(polled.()) end)
    {res, nil} = send_op(b, "http://api.test/x")
    assert "ok" == S.getprop(res, "body"), "sent once more"
    assert true == S.getprop(res, "unreadable"), "not JSON"
    assert nil == S.getprop(res, "json").()
    assert ["s1", "s2"] == sessions_seen(Fake.calls(fake, "/v1/forward"))
    until(fn -> ended?(fake, "s1") end)
    until(fn -> 2 == length(polled.()) and 1 == length(Fake.cut(fake)) end)
    assert ["/v1/policy/acme"] == Fake.cut(fake), "and its poll, while the new one holds"
  end

  test "an expired grant whose renewal is refused fails the operation with the expiry" do
    with_token(@token)

    fake =
      fake(
        binding: Map.put(@grant, "grant", "g"),
        register: fn n -> if n > 1, do: refusal(403, "station_token_allow", "no") end,
        forward: fn _env, _h, _n -> refusal(403, "station_grant_expired", "expired") end
      )

    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    b = bound(st, key: "")
    {nil, err} = send_op(b, "http://api.test/x")
    assert "station_grant_expired" == err.code
    assert 1 == length(Fake.calls(fake, "/v1/forward")), "not sent again"
  end

  test "a lost proxy degrades R1 to direct when the envelope never arrived" do
    with_token(@token)
    fake = fake()
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    Fake.stop(fake)

    {res, nil} = send_op(b, "http://api.test/x")
    assert "direct" == S.getprop(res, "body")
    assert 1 == length(directs(b))
    assert "solo" == Station.status(st)["mode"]
    assert [] == proxy_of(st)["sessions"], "its sessions went with it"
    assert ["proxy absent (lost: ECONNREFUSED); running solo"] == warns(st)
  end

  test "a credential in the URL goes directly, with one warning (gap 1)" do
    with_token(@token)
    fake = fake()
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    url = "http://api.test/x?key=" <> encoded(apikey(b))
    send_op(b, url)
    send_op(b, url)
    assert [first, _] = directs(b)
    assert "http://api.test/x?key=" <> @value == first["url"]
    assert [] == Fake.calls(fake, "/v1/forward"), "the proxy never saw it"

    assert [
             ~s{the credential of "acme" goes in the URL, where the proxy would capture it (station-attach.md §7); it goes directly instead}
           ] == warns(st)
  end

  test "an R2 placeholder in the URL fails closed, naming the gap" do
    with_token(@token)
    fake = fake(binding: @grant)
    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    b = bound(st, key: "")
    {nil, err} = send_op(b, "http://api.test/x?key=" <> encoded(apikey(b)))
    assert "station_no_proxy" == err.code

    assert ~s{station_no_proxy: the credential of "acme" goes in the URL, where the proxy cannot place it (station-attach.md §7)} ==
             Exception.message(err)

    assert [] == directs(b)
    assert [] == Fake.calls(fake, "/v1/forward")
  end

  test "a credential in the URL rides as Station-Credential to a proxy that carries url" do
    with_token(@token)
    value = "sk live/1&é"
    fake = fake(binding: @carries)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st, key: value)
    url = "http://api.test/x?key=" <> encoded(apikey(b)) <> "&q=1"
    {res, nil} = send_op(b, url)
    assert 201 == S.getprop(res, "status")
    assert [] == directs(b)

    fwd = hd(Fake.calls(fake, "/v1/forward"))
    assert "sk%20live%2F1%26%C3%A9" == fwd.headers["station-credential"], "the value, encoded"
    assert "authorization" == fwd.headers["station-redact"]
    env = env_of(fwd)
    assert url == env["url"], "the envelope keeps the placeholder"
    assert "Bearer " <> value == env["headers"]["authorization"]
    assert 0 == warns_with(st, "goes in the URL")
    refute inspect(Station.events(st)) =~ "sk%20live"
    refute inspect(Station.events(st)) =~ value
  end

  test "an R2 placeholder in the URL goes to a proxy that carries url, for it to place" do
    with_token(@token)
    fake = fake(binding: Map.merge(@carries, @grant))
    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    b = bound(st, key: "")
    url = "http://api.test/x?key=" <> encoded(apikey(b))
    {res, nil} = send_op(b, url)
    assert 201 == S.getprop(res, "status")
    assert [] == directs(b)
    fwd = hd(Fake.calls(fake, "/v1/forward"))
    assert "g1" == fwd.headers["station-grant"]
    assert nil == fwd.headers["station-credential"], "the library holds no value to send"
    assert url == env_of(fwd)["url"]
  end

  test "bytes go as base64 to a proxy that carries body, and UTF-8 stays text" do
    with_token(@token)
    fake = fake(binding: @carries)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)

    sent = fn given ->
      before = length(Fake.seen(fake))
      {res, nil} = send_op(b, "http://api.test/up", Map.put(given, "method", "PUT"))
      assert 201 == S.getprop(res, "status")
      env_of(Enum.find(Enum.drop(Fake.seen(fake), before), &("/v1/forward" == &1.path)))
    end

    bytes =
      sent.(%{
        "body" => <<0, 1, 0xFE, 0xFF>>,
        "headers" => %{"content-type" => "application/octet-stream"}
      })

    assert %{"base64" => "AAH+/w=="} == bytes["body"]
    assert "application/octet-stream" == bytes["headers"]["content-type"]
    assert ~s({"a":1}) == sent.(%{"body" => ~s({"a":1})})["body"]
    assert [] == directs(b)
  end

  test "bytes go directly, with one warning, past a proxy that does not carry body (gap 2)" do
    with_token(@token)
    fake = fake()
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    body = <<0xFF, 0xFE>>
    send_op(b, "http://api.test/up", %{"method" => "PUT", "body" => body})
    send_op(b, "http://api.test/up", %{"method" => "PUT", "body" => body})
    assert [first, _] = directs(b)
    assert body == first["body"], "the SDK's body goes as it was"
    assert [] == Fake.calls(fake, "/v1/forward")
    assert 1 == warns_with(st, "is not text")
  end

  test "a stream is carried by no proxy, and goes directly" do
    with_token(@token)
    fake = fake(binding: @carries)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    send_op(b, "http://api.test/up", %{"method" => "PUT", "body" => Stream.map([<<1>>], & &1)})
    assert 1 == length(directs(b))
    assert [] == Fake.calls(fake, "/v1/forward")
    assert 1 == warns_with(st, "neither text nor bytes")
  end

  test "what a forward carries follows the binding a renewal brings" do
    with_token(@token)

    fake =
      fake(
        binding: fn n -> if 1 == n, do: @carries end,
        forward: fn _env, _h, _n -> refusal(404, "station_no_session", "gone") end
      )

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    {res, nil} = send_op(b, "http://api.test/x?key=" <> encoded(apikey(b)))
    assert "direct" == S.getprop(res, "body")

    assert 1 == length(Fake.calls(fake, "/v1/forward")),
           "the renewed proxy does not carry url, so the second attempt never reaches it"

    assert [sent] = directs(b)
    assert "http://api.test/x?key=" <> @value == sent["url"]
    assert 1 == warns_with(st, "goes in the URL")
  end

  test "a status with no body gets an empty one, as the fetcher reads it" do
    with_token(@token)
    fake = fake(forward: fn _env, _h, n -> relay(Enum.at(["204", "205", "304"], n - 1), "x") end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)

    for status <- [204, 205, 304] do
      {res, nil} = send_op(b, "http://api.test/x", %{"method" => "DELETE"})
      assert status == S.getprop(res, "status")
      assert "" == S.getprop(res, "body")
      assert "" == S.getprop(res, "bytes").()
      assert nil == S.getprop(res, "json").()
      assert false == S.getprop(res, "unreadable")
    end

    assert [[204, 0], [205, 0], [304, 0]] == sizes(st)
  end

  test "warm() never resolves an R2 secret in process" do
    with_token(nil)

    st =
      station(%{
        "config" => via_proxy(%{"acme" => %{"resolve" => "proxy"}, "acme$later" => %{"resolve" => "proxy"}})
      })

    bound(st)

    assert %{"warmed" => [], "missed" => ["acme", "acme$later"]} ==
             Station.warm(st, ["acme", "acme$later"]),
           "the broker holds the hoisted value, so a local resolution would have warmed it"
  end

  test "warm() reports an R2 instance warm once the proxy holds a grant" do
    with_token(@token)
    fake = fake(binding: @grant)
    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    bound(st, key: "")
    assert %{"warmed" => ["acme"], "missed" => []} == Station.warm(st, ["acme"])
  end

  test "warm() reports an R2 instance missed while its approval is pending" do
    with_token(@token)
    fake = fake(binding: @pending)
    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    bound(st, key: "")
    assert %{"warmed" => [], "missed" => ["acme"]} == Station.warm(st, ["acme"])
  end

  test "an auto-mode station reattaches once the proxy is back" do
    with_token(@token)
    fake = fake()
    port = fake.port
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    Fake.stop(fake)
    send_op(b, "http://api.test/x")
    assert "solo" == Station.status(st)["mode"]

    fake = fake(port: port)
    Process.sleep(1100)
    send_op(b, "http://api.test/x")
    until(fn -> attached?(st) end)
    until(fn -> has_sessions?(st) end)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status")
    assert 2 == length(directs(b)), "only the operations before reattaching went direct"
    assert [] != Fake.calls(fake, "/v1/forward")
    assert 1 == length(Fake.calls(fake, "/v1/register")), "registered anew with the proxy that came back"
  end

  test "a failed reprobe waits out the next backoff before probing again" do
    with_token(@token)
    fake = fake()
    port = fake.port
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    Fake.stop(fake)
    send_op(b, "http://api.test/x")
    assert "solo" == Station.status(st)["mode"]

    fake = fake(proof: "wrong", port: port)
    probes = fn -> length(Fake.calls(fake, "/v1/health")) end
    Process.sleep(1100)
    send_op(b, "http://api.test/x")
    until(fn -> 1 == probes.() and "solo" == proxy_of(st)["state"] end)
    for _ <- 1..5, do: send_op(b, "http://api.test/x")
    Process.sleep(100)
    assert 1 == probes.(), "the next probe waits for the doubled backoff"
    Process.sleep(1000)
    send_op(b, "http://api.test/x")
    Process.sleep(100)
    assert 1 == probes.(), "two seconds, not the one before it"
  end

  test "attaching resets the reprobe backoff" do
    with_token(@token)
    fake = fake(proof: "wrong")
    port = fake.port
    use_url(Fake.url(fake))
    st = station(%{"config" => nil, "proxy" => "require"})
    b = bound(st)
    until(fn -> "solo" == proxy_of(st)["state"] end)
    Fake.stop(fake)

    fake = fake(port: port)
    Process.sleep(1100)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status"), "attached at the first reprobe"
    Fake.stop(fake)
    {nil, err} = send_op(b, "http://api.test/x")
    assert "station_no_proxy" == err.code

    fake(port: port)
    Process.sleep(1100)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status"), "a second after the loss, not the two it had grown to"
  end

  test "require reads the token file again before each reprobe" do
    home = with_token(nil)
    fake = fake()
    use_url(Fake.url(fake))
    st = station(%{"config" => nil, "proxy" => "require"})
    b = bound(st)
    {nil, err} = send_op(b, "http://api.test/x")
    assert "station_no_proxy" == err.code, "no token yet"

    put_token(home, @token <> "\n")
    Process.sleep(1100)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status")
    assert [] == directs(b)
  end

  test "heartbeats keep an idle session inside a short TTL" do
    with_token(@token)
    fake = fake(binding: %{"state" => "approved", "resolve" => "library", "ttlSeconds" => 0.3})
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    bound(st)
    until(fn -> has_sessions?(st) end)

    beats = fn ->
      Enum.count(Fake.calls(fake, "/v1/events"), &("" == &1.body and "s1" == &1.headers["station-session"]))
    end

    until(fn -> 2 <= beats.() end, 2000)
    # A third of the TTL apart: one a TTL would take 1.2s for four more.
    until(fn -> 6 <= beats.() end, 1000)
  end

  test "a program that attaches ends when its own work does" do
    home = with_token(@token)
    fake = fake()
    child = Path.join(temp("station-exit-"), "child.exs")

    File.write!(child, ~S'''
    [config, struct] = System.argv()
    Code.require_file(struct)
    alias Voxgig.Struct, as: S
    alias Voxgig.Station
    alias Voxgig.Station.Adapter
    st = Station.new(%{"config" => nil, "proxy" => "require"})
    client = S.jm(["mode", "live", "features", [S.jm(["name", "station"])]])
    direct = fn _f, _u, _d -> {S.jm(["status", 200, "body", "direct"]), nil} end
    utility = S.jm(["fetcher", direct])
    options = S.jm(["apikey", "sk_live_attach_1", "feature", S.jm([])])
    config = Adapter.to_node(Voxgig.Station.Json.parse(config))
    ctx = S.jm(["client", client, "utility", utility, "options", options, "config", config])
    Adapter.feature_binding(ctx, S.jm(["station", fn -> st end, "calleropts", S.jm([])]))
    fctx = S.jm(["client", client, "station$", S.jm(["corr", "c1"])])
    auth = S.jm(["authorization", "Bearer " <> S.getprop(options, "apikey")])
    fetchdef = S.jm(["method", "GET", "headers", auth])
    {res, err} = S.getprop(utility, "fetcher").(fctx, "https://api.example.com/x", fetchdef)
    IO.puts(if nil == err, do: S.getprop(res, "status"), else: inspect(err))
    ''')

    struct = List.to_string(Voxgig.Struct.module_info(:compile)[:source])

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [
          "-pa",
          Application.app_dir(:voxgig_station, "ebin"),
          child,
          Descriptor.canonical_serialize(acme_config()),
          struct
        ],
        cd: Path.dirname(child),
        env: [
          {~c"HOME", String.to_charlist(home)},
          {~c"VOXGIG_STATION_URL", String.to_charlist(Fake.url(fake))}
        ]
      ])

    {out, code} = collect(port, "", 60_000)
    assert 0 == code, "it ended cleanly: " <> out
    assert "201" == out |> String.split("\n", trim: true) |> List.last(), out
    [reg | _] = Fake.calls(fake, "/v1/register")
    assert "child.exs" == env_of(reg)["process"]["app"], "named by its script, with no mix.exs above it"
  end

  defp collect(port, out, ms) do
    receive do
      {^port, {:data, data}} ->
        collect(port, out <> data, ms)

      {^port, {:exit_status, code}} ->
        {out, code}
    after
      ms ->
        {:os_pid, pid} = Port.info(port, :os_pid)
        System.cmd("kill", ["-9", Integer.to_string(pid)])
        flunk("the child never ended: " <> out)
    end
  end

  test "the link ends with the process that owns station's state" do
    with_token(@token)
    fake = fake()
    owner = spawn(fn -> receive do: (:stop -> :ok) end)
    link = ProxyLink.start(Fake.url(fake), fn _ -> :ok end, "app", owner)
    until(fn -> ProxyLink.attached?(link) end)
    ref = Process.monitor(link)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^link, _}, 1000
  end

  test "a link that ends with its owner ends its held poll" do
    with_token(@token)

    fake =
      fake(
        binding: %{"state" => "approved", "resolve" => "library", "ttlSeconds" => 300, "version" => 1},
        policy: fn _instance, _version, _n -> nil end
      )

    owner = spawn(fn -> receive do: (:stop -> :ok) end)
    link = ProxyLink.start(Fake.url(fake), fn _ -> :ok end, "app", owner)
    ProxyLink.bind(link, "acme", %{}, "acme")
    until(fn -> [] != polls(fake) end)
    send(owner, :stop)
    until(fn -> ["/v1/policy/acme"] == Fake.cut(fake) end, 1000)
  end

  test "a session awaited while the probe fails is answered with none when it does" do
    with_token(@token)
    fake = fake(proof: "wrong", delay: fn path, _body, _n -> if "/v1/health" == path, do: 500, else: 0 end)
    owner = spawn(fn -> receive do: (:stop -> :ok) end)
    link = ProxyLink.start(Fake.url(fake), fn _ -> :ok end, "app", owner)
    ProxyLink.bind(link, "acme", %{}, %{})
    waiting = Task.async(fn -> ProxyLink.session(link, "acme") end)
    assert {:ok, nil} == (Task.yield(waiting, 2000) || Task.shutdown(waiting, :brutal_kill))
    send(owner, :stop)
  end

  test "a session polls its policy from the binding's version, and registers again once it moves" do
    with_token(@token)
    {poll, polled} = recorder()
    {:ok, gate} = Agent.start_link(fn -> false end)

    fake =
      fake(
        binding: fn n ->
          %{
            "state" => if(1 == n, do: "pending", else: "approved"),
            "resolve" => "library",
            "ttlSeconds" => 300,
            "version" => n
          }
        end,
        policy: fn instance, version, n ->
          poll.([instance, version])

          if 1 == n do
            until(fn -> Agent.get(gate, & &1) end, 5000)
            %{"version" => 2}
          end
        end
      )

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    bound(st)
    until(fn -> 1 == length(polled.()) end)
    assert ["pending"] == states(st)
    Agent.update(gate, fn _ -> true end)
    until(fn -> 2 == length(polled.()) end)
    assert [["acme", 1], ["acme", 2]] == polled.()
    assert ["approved"] == states(st)
    until(fn -> ended?(fake, "s1") end)
    assert [] == Fake.cut(fake), "nothing cut"
    started = System.monotonic_time(:millisecond)
    Station.close(st)
    took = System.monotonic_time(:millisecond) - started
    assert took < 1000, "close took #{took}ms"
    until(fn -> 1 == length(Fake.cut(fake)) end, 1000)
    assert ["/v1/policy/acme"] == Fake.cut(fake), "close ended the held poll"
  end

  for {how, failed} <- [{"refused", %{"status" => 500}}, {"cut short", %{"cut" => true}}] do
    @failed failed
    test "a poll answered at the same version is held again, and one #{how} waits for the heartbeat" do
      with_token(@token)
      {poll, polled} = recorder()
      failed = @failed

      fake =
        fake(
          binding: %{"state" => "approved", "resolve" => "library", "ttlSeconds" => 300, "version" => 4},
          policy: fn _instance, version, n ->
            poll.(version)

            cond do
              3 > n -> %{"version" => version}
              3 == n -> failed
              true -> nil
            end
          end
        )

      st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
      bound(st)
      until(fn -> 3 == length(polled.()) end)
      Process.sleep(400)
      assert [4, 4, 4] == polled.(), "nothing polls again before the heartbeat"
      assert 1 == length(Fake.calls(fake, "/v1/register")), "an unmoved version registers nothing"
      assert attached?(st), "a failed poll is not a lost proxy"
    end
  end

  test "the heartbeat starts a refused poll again" do
    with_token(@token)

    fake =
      fake(
        binding: %{"state" => "approved", "resolve" => "library", "ttlSeconds" => 0.6, "version" => 1},
        policy: fn _instance, _version, _n -> %{"status" => 500} end
      )

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    bound(st)
    until(fn -> 3 <= length(polls(fake)) end, 2000)
  end

  test "losing the proxy ends the held poll" do
    with_token(@token)

    fake =
      fake(
        binding: %{"state" => "approved", "resolve" => "library", "ttlSeconds" => 300, "version" => 1},
        policy: fn _instance, _version, _n -> nil end,
        forward: fn _env, _h, _n -> refusal(401, "station_token_allow", "no") end
      )

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    b = bound(st)
    until(fn -> [] != polls(fake) end)
    send_op(b, "http://api.test/x")
    assert "solo" == Station.status(st)["mode"]
    until(fn -> 1 == length(Fake.cut(fake)) end, 1000)
    assert ["/v1/policy/acme"] == Fake.cut(fake)
  end

  test "a create() clone registers as the instance the proxy declares" do
    with_token(@token)
    fake = fake(binding: @grant)
    config = acme_config()

    Station.provide("acme", config, fn options ->
      listed = S.getprop(options, "feature")
      entry = Enum.find(entries(listed), &("station" == S.getprop(&1, "name")))
      client = S.jm(["mode", "live", "features", [S.jm(["name", "station"])]])
      utility = S.jm(["fetcher", fn _f, _u, _d -> {answered("direct"), nil} end])
      opts = S.jm(["feature", S.jm([])])
      ctx = S.jm(["client", client, "utility", utility, "options", opts, "config", Adapter.to_node(config)])
      Adapter.feature_binding(ctx, entry)
      %{client: client, utility: utility, options: opts, corr: "c1"}
    end)

    st = station(%{"config" => via_proxy(%{"acme$prod" => %{"resolve" => "proxy"}}), "proxy" => Fake.url(fake)})
    sdk = Station.create(st, "acme$prod")
    {res, nil} = send_op(sdk, "http://api.test/x")
    assert 201 == S.getprop(res, "status")
    assert "acme$prod" == env_of(hd(Fake.calls(fake, "/v1/register")))["instance"]
    assert "acme$prod" == hd(Fake.calls(fake, "/v1/forward")).headers["station-plugin"]
    assert ["acme$1"] == Enum.map(Station.plugins(st), & &1["name"])
  end

  defp entries(list) do
    if S.islist(list) and S.size(list) > 0,
      do: Enum.map(0..(S.size(list) - 1), &S.getelem(list, &1)),
      else: []
  end

  test "a malformed proof reads as absence and never throws" do
    with_token(@token)
    fake = fake(proof: "latin1")
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> "solo" == proxy_of(st)["state"] end)
    until(fn -> ["proxy absent (proof-of-token failed); running solo"] == warns(st) end)
  end

  test "a probe whose answer stalls after its headers fails at its deadline" do
    with_token(@token)
    fake = fake(stall: ["/v1/health"])
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> "solo" == proxy_of(st)["state"] end, 3000)
    until(fn -> ["proxy absent (not found: timed out); running solo"] == warns(st) end)
    until(fn -> "/v1/health" in Fake.cut(fake) end)
  end

  test "a registration whose answer stalls detaches at its deadline" do
    with_token(@token)
    fake = fake(stall: ["/v1/register"])
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert "direct" == S.getprop(res, "body"), "an operation waits for its session no longer"

    assert ~s{instance "acme" is not registered with the proxy; it goes directly instead} ==
             hd(warns(st))

    until(fn -> "solo" == proxy_of(st)["state"] end, 7000)
    until(fn -> "proxy absent (lost: timed out); running solo" in warns(st) end)
    until(fn -> "/v1/register" in Fake.cut(fake) end)
  end

  # Erlang reads its own host table only with `file` among its lookups.
  defp names(entries) do
    lookup = :inet_db.res_option(:lookup)
    :inet_db.set_lookup([:file | lookup -- [:file]])
    for {ip, name} <- entries, do: :inet_db.add_host(ip, [name])

    on_exit(fn ->
      for {ip, _} <- entries, do: :inet_db.del_host(ip)
      :inet_db.set_lookup(lookup)
    end)
  end

  test "a name's addresses are tried in turn until one answers" do
    with_token(@token)
    fake = fake()
    names([{{127, 0, 0, 2}, ~c"proxy.example"}, {{127, 0, 0, 1}, ~c"proxy.example"}])
    st = station(%{"config" => nil, "proxy" => "http://proxy.example:#{fake.port}"})
    until(fn -> attached?(st) end)
    {res, nil} = send_op(bound(st), "http://api.test/x")
    assert 201 == S.getprop(res, "status")
  end

  @tag skip: @no_ipv6
  test "a name's IPv6 addresses are tried once its IPv4 ones fail" do
    with_token(@token)
    fake = fake(family: :inet6)
    names([{{127, 0, 0, 2}, ~c"proxy.example"}, {{0, 0, 0, 0, 0, 0, 0, 1}, ~c"proxy.example"}])
    st = station(%{"config" => nil, "proxy" => "http://proxy.example:#{fake.port}"})
    until(fn -> attached?(st) end)
    {res, nil} = send_op(bound(st), "http://api.test/x")
    assert 201 == S.getprop(res, "status")
  end

  @tag skip: @no_ipv6
  test "an IPv6 literal reaches the proxy" do
    with_token(@token)
    fake = fake(family: :inet6)
    st = station(%{"config" => nil, "proxy" => "http://[::1]:#{fake.port}"})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status")
    assert "[::1]:#{fake.port}" == hd(Fake.calls(fake, "/v1/forward")).headers["host"]
  end

  test "a proxy URL's path goes before every request's" do
    with_token(@token)
    fake = fake(base: "/station")
    st = station(%{"config" => nil, "proxy" => Fake.url(fake) <> "/station/"})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status")
    assert Enum.all?(Fake.seen(fake), &String.starts_with?(&1.path, "/station/v1/"))
  end

  test "an approval given after registering takes effect at the next operation" do
    with_token(@token)
    fake = fake(binding: fn n -> if 1 == n, do: @pending, else: Map.put(@grant, "grant", "g2") end)
    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    b = bound(st, key: "")
    until(fn -> has_sessions?(st) end)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status")
    assert "g2" == hd(Fake.calls(fake, "/v1/forward")).headers["station-grant"]
  end

  test "events reach the proxy in a batch while the station is open" do
    with_token(@token)
    fake = fake()
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status")

    batches = fn ->
      for x <- Fake.calls(fake, "/v1/events"),
          Enum.any?(String.split(x.body, "\n", trim: true), &("acme" == Json.parse(&1)["plugin"])),
          do: x
    end

    until(fn -> [] != batches.() end)
    assert "s1" == hd(batches.()).headers["station-session"]
    assert attached?(st)
  end

  test "an instance's events go under its own session" do
    with_token(@token)
    fake = fake()
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    acme = bound(st)
    until(fn -> 1 == length(proxy_of(st)["sessions"]) end)
    beta = bound(st, slug: "beta")
    until(fn -> 2 == length(proxy_of(st)["sessions"]) end)
    send_op(acme, "http://api.test/a")
    send_op(beta, "http://api.test/b")

    sessions = fn plugin ->
      for x <- Fake.calls(fake, "/v1/events"),
          line <- String.split(x.body, "\n", trim: true),
          plugin == Json.parse(line)["plugin"],
          uniq: true,
          do: x.headers["station-session"]
    end

    until(fn -> [] != sessions.("acme") and [] != sessions.("beta") end)
    assert {["s1"], ["s2"]} == {sessions.("acme"), sessions.("beta")}
  end

  test "an instance's events wait for its own session while it registers" do
    with_token(@token)
    fake = fake(delay: fn path, _body, n -> if "/v1/register" == path and 2 == n, do: 1000, else: 0 end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    bound(st)
    until(fn -> 1 == length(proxy_of(st)["sessions"]) end)
    bound(st, slug: "beta")
    Station.emit(st, %{"t" => 1, "kind" => "station", "plugin" => "beta", "meta" => %{"note" => "held"}})

    sessions = fn ->
      for x <- Fake.calls(fake, "/v1/events"),
          line <- String.split(x.body, "\n", trim: true),
          "held" == (Json.parse(line)["meta"] || %{})["note"],
          do: x.headers["station-session"]
    end

    until(fn -> [] != sessions.() end)
    assert ["s2"] == sessions.()
  end

  test "a batch the proxy answers 404 registers its session again" do
    with_token(@token)
    fake = fake(events: fn n -> if 1 == n, do: 404, else: 200 end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status")
    until(fn -> 2 == length(Fake.calls(fake, "/v1/register")) end)
    until(fn -> has_sessions?(st) end)
    assert 0 < proxy_of(st)["events"]["dropped"], "its batch is dropped"
    {res, nil} = send_op(b, "http://api.test/x")
    assert 201 == S.getprop(res, "status"), "the next operation goes through"
    assert ["s1", "s2"] == sessions_seen(Fake.calls(fake, "/v1/forward"))
    assert [] == directs(b)
    assert attached?(st)
  end

  test "a grant two thirds through its life is renewed before the next forward" do
    with_token(@token)

    fake =
      fake(binding: fn n -> Map.merge(@grant, %{"grant" => "g#{n}", "grantTtlSeconds" => 1.5}) end)

    st = station(%{"config" => via_proxy(), "proxy" => Fake.url(fake)})
    b = bound(st, key: "")
    send_op(b, "http://api.test/x")
    Process.sleep(1100)
    send_op(b, "http://api.test/y")
    forwards = Fake.calls(fake, "/v1/forward")
    assert ["s1", "s2"] == sessions_seen(forwards), "the second forward goes under a new session"
    assert ["g1", "g2"] == Enum.map(forwards, & &1.headers["station-grant"])
    assert 2 == length(Fake.calls(fake, "/v1/register"))
  end

  test "an answer cut short fails as a direct read would" do
    with_token(@token)
    fake = fake(cut_short: ["/v1/forward"])
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    assert {nil, "answer cut short"} == send_op(b, "http://api.test/x")
    assert attached?(st), "the upstream answered"
    assert [] == directs(b)
    assert [[0, 0]] == sizes(st)
  end

  test "a signal raised during a forward aborts it as a direct send would" do
    with_token(@token)
    fake = fake(delay: fn path, _body, _n -> if "/v1/forward" == path, do: 2000, else: 0 end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    at = System.monotonic_time(:millisecond)
    signal = fn -> System.monotonic_time(:millisecond) - at > 200 end
    assert {nil, "request aborted by its signal"} == send_op(b, "http://api.test/x", %{"signal" => signal})
    assert System.monotonic_time(:millisecond) - at < 1500, "at the signal, not the answer"
    assert attached?(st), "the link stays as it is"
    assert [[0, 0]] == sizes(st)
  end

  test "a signal raised before a forward sends nothing to the proxy" do
    with_token(@token)
    fake = fake()
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    signal = fn -> true end
    assert {nil, "request aborted by its signal"} == send_op(b, "http://api.test/x", %{"signal" => signal})
    Process.sleep(200)
    assert [] == Fake.calls(fake, "/v1/forward")
    assert attached?(st)
  end

  test "a signal raised while a relayed body arrives aborts the operation" do
    with_token(@token)
    fake = fake(slow: ["/v1/forward"], forward: fn _env, _h, _n -> relay("200", "sent in two parts") end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    at = System.monotonic_time(:millisecond)
    signal = fn -> System.monotonic_time(:millisecond) - at > 300 end
    assert {nil, "request aborted by its signal"} == send_op(b, "http://api.test/x", %{"signal" => signal})
    assert System.monotonic_time(:millisecond) - at < 1000, "at the signal, not the body's end"
    assert attached?(st)
  end

  test "a body sent with no type gets the one the SDK's fetcher gives, with the methods it sends one" do
    with_token(@token)
    fake = fake(binding: @carries)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    sent = fn at -> env_of(Enum.at(Fake.calls(fake, "/v1/forward"), at)) end

    send_op(b, "http://api.test/form", %{"method" => "POST", "body" => "a=1"})
    assert "a=1" == sent.(0)["body"]
    assert "application/json" == sent.(0)["headers"]["content-type"], "typed as JSON"

    send_op(b, "http://api.test/up", %{"method" => "POST", "body" => <<0xFF, 1>>})
    assert "application/json" == sent.(1)["headers"]["content-type"], "bytes too"

    send_op(b, "http://api.test/form", %{
      "method" => "POST",
      "headers" => %{"Content-Type" => "text/plain"},
      "body" => "a=1"
    })

    assert %{"Content-Type" => "text/plain"} == Map.delete(sent.(2)["headers"], "authorization"),
           "the request's own type, as named"

    send_op(b, "http://api.test/x", %{"method" => "POST"})
    assert nil == sent.(3)["headers"]["content-type"], "no body, no type"

    send_op(b, "http://api.test/x", %{"method" => "GET", "body" => "a=1"})
    assert "" == sent.(4)["body"], "the fetcher sends no body with a GET"
    assert nil == sent.(4)["headers"]["content-type"]
    assert [] == directs(b)
  end

  test "status names the proxy and its sessions, and close() ends them" do
    with_token(@token)
    fake = fake(binding: %{"state" => "approved", "ttlSeconds" => 300})
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    bound(st)
    until(fn -> has_sessions?(st) end)
    proxy = proxy_of(st)
    assert Fake.url(fake) == proxy["url"]
    assert "attached" == proxy["state"]
    assert [%{"instance" => "acme", "state" => "approved", "resolve" => "library"}] == proxy["sessions"],
           "library where the binding names no resolve"

    Station.close(st)
    assert "closed" == proxy_of(st)["state"]
    assert 1 == length(Fake.calls(fake, "/v1/session"))
  end

  test "close sends the events queued behind a batch in flight" do
    with_token(@token)

    fake =
      fake(delay: fn path, body, _n -> if "/v1/events" == path and body =~ "/one", do: 400, else: 0 end)

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    send_op(b, "http://api.test/one")
    until(fn -> "/one" in posted_paths(fake) end)
    send_op(b, "http://api.test/two")
    Station.close(st)
    assert ["/one", "/two"] == posted_paths(fake)
  end

  test "a batch queued behind one in flight waits for it to settle" do
    with_token(@token)

    fake =
      fake(delay: fn path, body, _n -> if "/v1/events" == path and body =~ "/one", do: 1000, else: 0 end)

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    send_op(b, "http://api.test/one")
    until(fn -> "/one" in posted_paths(fake) end)
    send_op(b, "http://api.test/two")
    Process.sleep(500)
    assert ["/one"] == posted_paths(fake), "one batch in flight at a time"
    until(fn -> ["/one", "/two"] == posted_paths(fake) end)
  end

  test "a session that registers while the link closes is ended" do
    with_token(@token)
    fake = fake(delay: fn path, _body, n -> if "/v1/register" == path and 2 == n, do: 200, else: 0 end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    bound(st)
    until(fn -> has_sessions?(st) end)
    bound(st, slug: "beta")
    until(fn -> 2 == length(Fake.calls(fake, "/v1/register")) end)
    Station.close(st)

    assert ["DELETE s1", "DELETE s2"] ==
             Enum.sort(for c <- Fake.calls(fake, "/v1/session"), do: c.method <> " " <> c.headers["station-session"])
  end

  test "a registration that settles while the link closes posts its events, then ends" do
    with_token(@token)
    fake = fake(delay: fn path, _body, n -> if "/v1/register" == path and 2 == n, do: 300, else: 0 end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    bound(st)
    until(fn -> has_sessions?(st) end)
    bound(st, slug: "beta")
    until(fn -> 2 == length(Fake.calls(fake, "/v1/register")) end)
    started = System.monotonic_time(:millisecond)
    Station.close(st)
    assert System.monotonic_time(:millisecond) - started < 1000

    seen = Enum.with_index(Fake.seen(fake))
    under = for {c, i} <- seen, "s2" == c.headers["station-session"], do: {c, i}
    posted = Enum.find(under, fn {c, _} -> "/v1/events" == c.path end)
    ended = Enum.find(under, fn {c, _} -> "/v1/session" == c.path end)
    assert posted && ended && elem(posted, 1) < elem(ended, 1), inspect(for {c, _} <- seen, do: {c.method, c.path})

    queued = for %{"plugin" => "beta"} = ev <- Station.events(st), do: ev["kind"] <> " beta"
    assert "construct beta" in queued

    got =
      for line <- String.split(elem(posted, 0).body, "\n"), "" != line do
        ev = Json.parse(line)
        ev["kind"] <> " " <> ev["plugin"]
      end

    assert queued == got
  end

  test "a session that registers after close's bound is ended all the same" do
    with_token(@token)
    fake = fake(delay: fn path, _body, n -> if "/v1/register" == path and 2 == n, do: 1600, else: 0 end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    bound(st)
    until(fn -> has_sessions?(st) end)
    bound(st, slug: "beta")
    until(fn -> 2 == length(Fake.calls(fake, "/v1/register")) end)
    Station.close(st)
    ended = fn -> Enum.sort(for c <- Fake.calls(fake, "/v1/session"), do: c.headers["station-session"]) end
    assert ["s1"] == ended.(), "the late one still registering"
    until(fn -> ["s1", "s2"] == ended.() end)
  end

  test "an event queued while the link closes starts no flush" do
    with_token(@token)
    fake = fake(delay: fn path, _body, _n -> if "/v1/session" == path, do: 600, else: 0 end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    closing = Task.async(fn -> Station.close(st) end)
    until(fn -> [] != Fake.calls(fake, "/v1/session") end)
    send_op(b, "http://api.test/late")
    Task.await(closing)
    refute "/late" in posted_paths(fake)
  end

  test "an event queued while close's batch is in flight is not sent" do
    with_token(@token)

    fake =
      fake(delay: fn path, body, _n -> if "/v1/events" == path and body =~ "/one", do: 800, else: 0 end)

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    send_op(b, "http://api.test/one")
    closing = Task.async(fn -> Station.close(st) end)
    until(fn -> "/one" in posted_paths(fake) end)
    send_op(b, "http://api.test/late")
    Task.await(closing)
    assert ["/one"] == posted_paths(fake)
  end

  test "a proxy answer with no upstream status is a lost proxy" do
    with_token(@token)
    fake = fake(forward: fn _env, _h, _n -> {200, [], "no relay"} end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)

    assert {nil, "proxy lost during the operation: proxy answered 200 without an upstream status"} ==
             send_op(b, "http://api.test/x")

    assert [] == directs(b), "delivered, so never sent again"

    assert ["proxy absent (lost: proxy answered 200 without an upstream status); running solo"] ==
             warns(st)
  end

  test "a forward closed unanswered is lost to a reset, as node names it" do
    with_token(@token)
    fake = fake(hangup: ["/v1/forward"])
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    until(fn -> has_sessions?(st) end)
    assert {nil, "proxy lost during the operation: ECONNRESET"} == send_op(b, "http://api.test/x")
    assert [] == directs(b), "delivered, so never sent again"
    assert ["proxy absent (lost: ECONNRESET); running solo"] == warns(st)
  end

  test "under require, a proxy lost during the operation fails it" do
    with_token(@token)
    fake = fake(forward: fn _env, _h, _n -> {200, [], "no relay"} end)
    use_url(Fake.url(fake))
    st = station(%{"config" => nil, "proxy" => "require"})
    b = bound(st)
    {nil, err} = send_op(b, "http://api.test/x")
    assert "station_no_proxy" == err.code

    assert "station_no_proxy: the proxy was lost during the operation (proxy answered 200 without an upstream status)" ==
             Exception.message(err)

    assert [] == directs(b)
    assert "solo" == proxy_of(st)["state"]
  end

  test "a probe that gets no answer at all fails at its deadline" do
    with_token(@token)
    fake = fake(silent: ["/v1/health"])
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> "solo" == proxy_of(st)["state"] end, 3000)
    until(fn -> ["proxy absent (not found: timed out); running solo"] == warns(st) end)
    until(fn -> "/v1/health" in Fake.cut(fake) end)
  end

  test "a registration the proxy refuses detaches, naming why" do
    with_token(@token)

    for {answer, why} <- [
          {refusal(400, "station_register_invalid", "bad descriptor"), "station_register_invalid"},
          {{500, [], "down"}, "status 500"},
          {json(201, %{"session" => "s-201"}), "status 201"}
        ] do
      fake = fake(register: fn _n -> answer end)
      st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
      until(fn -> attached?(st) end)
      bound(st)
      until(fn -> "solo" == proxy_of(st)["state"] end)
      until(fn -> ["proxy absent (register refused: #{why}); running solo"] == warns(st) end)
    end
  end

  test "the event queue keeps the newest thousand, and counts what it drops" do
    with_token(@token)
    fake = fake()
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)

    for i <- 0..1099,
        do: Station.emit(st, %{"t" => i, "kind" => "station", "meta" => %{"note" => "n#{i}"}})

    assert %{"queued" => 1000, "dropped" => 100} == proxy_of(st)["events"], "held for a session"

    bound(st)

    notes = fn ->
      for x <- Fake.calls(fake, "/v1/events"),
          line <- String.split(x.body, "\n", trim: true),
          note = (Json.parse(line)["meta"] || %{})["note"],
          is_binary(note),
          do: note
    end

    until(fn -> "n1099" in notes.() end)
    refute "n0" in notes.(), "the oldest went first"
  end

  test "bytes: a declared Content-Length is the count, in any case and with spaces" do
    st = station(%{"config" => nil, "proxy" => "off"})
    refute Map.has_key?(Station.status(st), "proxy"), "off holds no link"

    answers = [
      answered(~s({"a":1}), 201, ["content-length", "7"]),
      answered("x", 200, ["Content-Length", " 7 "]),
      answered("x", 200, ["content-length", "abc"])
    ]

    {:ok, next} = Agent.start_link(fn -> answers end)
    inner = fn _f, _u, _d -> {Agent.get_and_update(next, fn [a | rest] -> {a, rest} end), nil} end
    b = bound(st, inner: inner)
    for _ <- answers, do: send_op(b, "http://h/x")
    assert [[201, 7], [200, 7], [200, 0]] == sizes(st), "declared, unread"
  end

  test "bytes: live text with no Content-Length counts in UTF-8, a mock none" do
    st = station(%{"config" => nil, "proxy" => "off"})
    b = bound(st, inner: fn _f, _u, _d -> {answered(~s({"a":"café"})), nil} end)
    send_op(b, "http://h/x")
    S.setprop(b.client, "mode", "test")
    send_op(b, "http://h/x")
    assert [[200, 13], [200, 0]] == sizes(st), "twelve characters, one of them two bytes; then a mock"

    none = station(%{"config" => nil, "proxy" => "off"})
    c = bound(none, inner: fn _f, _u, _d -> {"not a response", nil} end)
    send_op(c, "http://h/x")
    assert [[0, 0]] == sizes(none), "an answer that is no response"
  end

  test "bytes: through the proxy, what was read, unless the upstream declared it" do
    with_token(@token)

    fake =
      fake(
        forward: fn _env, _h, n ->
          case n do
            1 -> relay("200", ~s({"a":"café"}))
            2 -> relay("200", "short", [{"Station-Up-Content-Length", "99"}])
            _ -> relay("200", <<0xFF, 0xFE>>)
          end
        end
      )

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    for _ <- 1..2, do: send_op(b, "http://api.test/x")
    {res, nil} = send_op(b, "http://api.test/x")
    assert [[200, 13], [200, 99], [200, 2]] == sizes(st), "read, then declared, then bytes"
    assert "\uFFFD\uFFFD" == S.getprop(res, "body"), "bytes that are not UTF-8 read as the fetcher reads them"
    assert <<0xFF, 0xFE>> == S.getprop(res, "bytes").()
  end

  test "a relayed body is decoded as the fetcher decodes one" do
    with_token(@token)
    text = ~s({"a":"zipped"})

    fake =
      fake(
        forward: fn _env, _h, n ->
          case n do
            1 -> relay("200", :zlib.gzip(text), [{"Station-Up-Content-Encoding", "gzip"}])
            2 -> relay("200", :zlib.compress(text), [{"Station-Up-Content-Encoding", "deflate"}])
            3 -> relay("200", :zlib.zip(text), [{"Station-Up-Content-Encoding", "deflate"}])
            _ -> relay("200", "not gzip", [{"Station-Up-Content-Encoding", "gzip"}])
          end
        end
      )

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert text == S.getprop(res, "body")
    assert %{"a" => "zipped"} == Adapter.plain(S.getprop(res, "json").())

    for form <- ["deflate wrapped by zlib", "raw deflate"] do
      {res, nil} = send_op(b, "http://api.test/x")
      assert text == S.getprop(res, "body"), form
    end

    {nil, err} = send_op(b, "http://api.test/x")
    assert err =~ "response body is not valid gzip data"
    assert attached?(st)
  end

  test "a relayed header's bytes are read as latin1, as the fetcher reads them" do
    with_token(@token)
    fake = fake(forward: fn _env, _h, _n -> relay("200", "", [{"Station-Up-X-Name", "caf" <> <<0xE9>>}]) end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert "café" == S.getprop(S.getprop(res, "headers"), "x-name")
  end

  test "a relayed body sent in chunks arrives whole" do
    with_token(@token)
    text = ~s({"a":"chunked","b":[1,2,3]})
    fake = fake(chunked: ["/v1/forward"], forward: fn _env, _h, _n -> relay("200", text) end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert text == S.getprop(res, "body")
    assert [[200, byte_size(text)]] == sizes(st)
  end

  test "a relayed body that pauses arrives whole" do
    with_token(@token)
    text = "sent in two parts"
    fake = fake(slow: ["/v1/forward"], forward: fn _env, _h, _n -> relay("200", text) end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert text == S.getprop(res, "body")
  end

  test "an upstream's error answer reads as the fetcher reads one" do
    with_token(@token)
    fake = fake(forward: fn _env, _h, _n -> relay("404", ~s({"error":"no such note"})) end)
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st)
    {res, nil} = send_op(b, "http://api.test/x")
    assert 404 == S.getprop(res, "status")
    assert "Error" == S.getprop(res, "statusText")
    assert %{"error" => "no such note"} == Adapter.plain(S.getprop(res, "json").())
  end

  test "a relayed body is read by the generated fetcher's own JSON reader" do
    with_token(@token)

    fake =
      fake(
        forward: fn _env, _h, n ->
          case n do
            1 -> relay("200", ~s({"b":1,"a":2}))
            _ -> relay("200", "[1]")
          end
        end
      )

    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    b = bound(st, inner: &SdkFetcher.fetcher_impl/3)
    {res, nil} = send_op(b, "http://api.test/x")
    assert %{"read" => ~s({"b":1,"a":2})} == Adapter.plain(S.getprop(res, "json").())
    assert false == S.getprop(res, "unreadable")
    {res, nil} = send_op(b, "http://api.test/x")
    assert true == S.getprop(res, "unreadable"), "as that reader finds it"
    assert nil == S.getprop(res, "json").()
  end

  test "the proof is HMAC-SHA256 of the nonce, keyed by the token, in hex" do
    assert "54cca52dcfe7a3e5d997c6c5e7641d793e4899ecf732afcd991b7a1ce8767ea9" ==
             Attach.proof("tok-1", "0123456789abcdef")

    assert "d5f235e5b14c8291a022e0b480a8db119da5ff14a4c172c3d383513e1db72d0e" ==
             Attach.proof("té", "né"),
           "as UTF-8"

    assert "5903eedefe0bba3f15b658715e41d71f1848739bddf19e497e968df5723dcd56" ==
             Attach.proof(String.duplicate("k", 100), "long key"),
           "a key past the block"

    assert "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843" ==
             Attach.proof("Jefe", "what do ya want for nothing?")

    nonces = [Attach.new_nonce(), Attach.new_nonce()]
    assert Enum.all?(nonces, &(&1 =~ ~r/\A[0-9a-f]{64}\z/)), "a nonce is 32 bytes in hex"
    assert Enum.at(nonces, 0) != Enum.at(nonces, 1), "and fresh each time"
  end

  test "where the link starts, and what counts as a base" do
    assert %{"link" => "off"} == Attach.opening("off", "http://ignored", true)

    assert %{"link" => "solo", "url" => "http://127.0.0.1:8299", "cause" => "not found"} ==
             Attach.opening("auto", nil, false)

    assert %{"link" => "probing", "url" => "http://127.0.0.1:9"} ==
             Attach.opening("auto", "http://127.0.0.1:9", true)

    assert %{"link" => "probing", "url" => "http://127.0.0.1:8299"} == Attach.opening("require", "", true)
    assert %{"link" => "probing", "url" => "http://h:1"} == Attach.opening("http://h:1", "http://ignored", true)

    for good <- ["https://h", "http://[::1]:9/p/", "http://h:65535"] do
      assert %{"link" => "probing", "url" => good} == Attach.opening(good, nil, true), good
    end

    for bad <- ["http://", "http:foo", "ftp://h", "http://:8299", "http://user@:8299", "h:1"] do
      assert %{"link" => "solo", "url" => bad, "cause" => ~s{not found: "#{bad}" is not an http(s) URL}} ==
               Attach.opening(bad, nil, true),
             bad
    end

    assert 443 == Attach.http_base("https://h").port
    assert "::1" == Attach.http_base("http://[::1]:9/p/").host
  end

  test "the token file is read at each call, trimmed as javascript trims, malformed bytes replaced" do
    home = with_token(nil)
    assert nil == Attach.read_token()

    for {bytes, want, why} <- [
          {"  tok  ", "tok", "trimmed"},
          {" tok﻿", "tok", "trimmed as javascript trims"},
          {"tok\u0085", "tok\u0085", "javascript keeps U+0085"},
          {<<0xFF, 0x74>>, "�t", "each byte that does not decode replaced"},
          {" \n\t", nil, "blank"},
          {"a", "a", "read"},
          {"b", "b", "read again, not kept"}
        ] do
      put_token(home, bytes)
      assert want == Attach.read_token(), why
    end

    assert Path.join(home, ".voxgig/station/token") == Attach.token_path()
    System.delete_env("HOME")
    System.put_env("USERPROFILE", home)
    assert "b" == Attach.read_token(), "USERPROFILE where HOME is unset"
    System.delete_env("USERPROFILE")
    assert nil == Attach.read_token(), "no home at all"
  end

  test "the app name is the nearest mix.exs app within the repository, else the release, else the program" do
    top = temp("station-app-")

    put = fn rel, text ->
      file = Path.join(top, rel)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, text)
    end

    File.mkdir_p!(Path.join(top, "repo/.git"))
    put.("repo/mix.exs", "def project, do: [app: :outer, version: \"1.0.0\"]\n")
    put.("repo/a/mix.exs", "def project, do: [version: \"1.0.0\"]\n")
    put.("repo/a/b/mix.exs", <<0xFF, 0xFE, 0x00>>)
    File.mkdir_p!(Path.join(top, "repo/a/b/c"))
    put.("repo/inner/mix.exs", "def project do\n  [\n    app: :inner,\n  ]\nend\n")
    put.("repo/quoted/mix.exs", "def project, do: [app: :\"quoted_app\"]\n")
    put.("repo/deps/mix.exs", "defp deps, do: [{:thing, \"~> 1.0\", app: false}]\n")
    File.mkdir_p!(Path.join(top, "bare/.git"))
    File.mkdir_p!(Path.join(top, "bare/src"))
    put.("mix.exs", "def project, do: [app: :beyond_the_repository]\n")

    System.delete_env("RELEASE_NAME")

    for [dir, main, want] <- [
          ["repo/inner", "/srv/main.exs", "inner"],
          ["repo/a/b/c", "/srv/main.exs", "outer"],
          ["repo/quoted", "/srv/main.exs", "quoted_app"],
          ["repo/deps", "/srv/main.exs", "outer"],
          ["bare/src", "/srv/main.exs", "main.exs"],
          ["bare/src", "/srv/bin/app/", "app"],
          ["bare/src", "", ""]
        ] do
      assert want == Attach.app_name(Path.join(top, dir), main), dir <> " " <> main
    end

    System.put_env("RELEASE_NAME", "released")
    assert "released" == Attach.app_name(Path.join(top, "bare/src"), "/srv/main.exs")
    assert "inner" == Attach.app_name(Path.join(top, "repo/inner"), "/srv/main.exs")
  end

  test "a connection error is described as node describes it" do
    {:ok, closed} = :gen_tcp.listen(0, [ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(closed)
    :gen_tcp.close(closed)
    {:error, refused} = :gen_tcp.connect({127, 0, 0, 1}, port, [], 1000)
    assert "ECONNREFUSED" == ProxyLink.describe(refused)
    assert "timed out" == ProxyLink.describe(:timeout)
    assert "ENOTFOUND" == ProxyLink.describe(:nxdomain)
    assert "ECONNRESET" == ProxyLink.describe(:closed)
    assert "answer cut short" == ProxyLink.describe(:cut_short)
    assert "not an HTTP answer" == ProxyLink.describe(:bad_answer)
    assert "EHOSTUNREACH" == ProxyLink.describe(:ehostunreach)
    assert "{:tls_alert, :bad}" == ProxyLink.describe({:tls_alert, :bad})
  end

  test "a request the far end stops taking ends at its deadline, or at the caller's signal" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listener)
    base = Attach.http_base("http://127.0.0.1:#{port}")
    body = :binary.copy("x", 16 * 1024 * 1024)
    at = fn -> System.monotonic_time(:millisecond) end

    stalled = fn opts ->
      began = at.()
      {ProxyLink.exchange(base, "POST", "/v1/forward", %{}, body, opts), at.() - began}
    end

    {outcome, took} = stalled.(deadline: 300)
    assert {:error, :timeout, true} == outcome
    assert took < 2000, "dropped at the deadline, not waited on"

    stop = at.() + 300
    {outcome, took} = stalled.(deadline: 30_000, signal: fn -> at.() >= stop end)
    assert :aborted == outcome
    assert took < 2000, "dropped at the signal, not waited on"
    :gen_tcp.close(listener)
  end

  test "text is read as the fetcher reads it, and numbers print as javascript prints them" do
    assert "﻿a" == Attach.lossy_text(<<0xEF, 0xBB, 0xBF, 0x61>>), "the mark kept"
    assert "a�" == Attach.lossy_text(<<0x61, 0xFF>>), "a malformed byte replaced"
    assert "��a" == Attach.lossy_text(<<0xEF, 0xBB, 0x61>>), "byte by byte, as the fetcher scrubs"

    for {n, want} <- [
          {1.0, "1"},
          {-0.0, "0"},
          {1.5, "1.5"},
          {1.0e20, "100000000000000000000"},
          {73_786_976_294_838_206_464.0, "73786976294838210000"},
          {1.0e21, "1e+21"},
          {1.0e-7, "1e-7"},
          {0.000001, "0.000001"},
          {-2.5e-10, "-2.5e-10"},
          {7, "7"},
          {true, "true"},
          {"x", "x"}
        ] do
      assert want == Attach.js_string(n), inspect(n)
    end

    assert %{"x-d" => "2", "x-l" => ["1", "a"], "x-i" => "3"} ==
             Attach.envelope_of("http://h/", "get", %{"x-d" => 2.0, "x-l" => [1.0, "a"], "x-i" => 3}, nil)["headers"]
  end

  test "an event reaches the proxy with each number as the canonical writes it" do
    with_token(@token)
    fake = fake()
    st = station(%{"config" => nil, "proxy" => Fake.url(fake)})
    until(fn -> attached?(st) end)
    bound(st)
    until(fn -> has_sessions?(st) end)

    Station.emit(st, %{
      "t" => 1,
      "kind" => "station",
      "plugin" => "acme",
      "meta" => %{
        "note" => "numbers",
        "n" => 100.0,
        "big" => 9_223_372_036_854_775_807,
        "tiny" => 5.0e-324,
        "list" => [1.0e21, 0.1],
        "over" => -Integer.pow(2, 1024)
      }
    })

    lines = fn ->
      for x <- Fake.calls(fake, "/v1/events"),
          line <- String.split(x.body, "\n", trim: true),
          String.contains?(line, ~S("note":"numbers")),
          do: line
    end

    until(fn -> [] != lines.() end)

    assert [
             ~S({"kind":"station","meta":{"big":9223372036854776000,"list":[1e+21,0.1],"n":100,) <>
               ~S("note":"numbers","over":null,"tiny":5e-324},"plugin":"acme","t":1})
           ] == lines.()
  end

  # --- the real daemon ---

  defp free_port do
    {:ok, sock} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(sock)
    :gen_tcp.close(sock)
    port
  end

  defp wire(url, token, path, method \\ "GET", body \\ nil) do
    headers = %{"authorization" => "Bearer " <> token, "station-protocol" => "1"}

    {headers, body} =
      if nil == body,
        do: {headers, nil},
        else: {Map.put(headers, "content-type", "application/json"), Descriptor.canonical_serialize(body)}

    {:ok, _status, _raw, text} =
      ProxyLink.exchange(Attach.http_base(url), method, path, headers, body, deadline: 5000)

    Json.parse(text)
  end

  defp health(url) do
    case ProxyLink.exchange(Attach.http_base(url), "GET", "/v1/health", %{}, nil, deadline: 1000) do
      {:ok, status, _raw, _body} -> status
      _ -> 0
    end
  end

  defp start_daemon(args, home) do
    Port.open({:spawn_executable, @bin}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      args: args,
      env: [{~c"HOME", String.to_charlist(home)}]
    ])
  end

  defp stop_daemon(daemon) do
    case Port.info(daemon, :os_pid) do
      {:os_pid, pid} ->
        System.cmd("kill", [Integer.to_string(pid)])

        receive do
          {^daemon, {:exit_status, _}} -> :ok
        after
          5000 -> System.cmd("kill", ["-9", Integer.to_string(pid)])
        end

      nil ->
        :ok
    end
  end

  # A daemon whose config declares `sdk`, in front of an API `api` answers,
  # with the fake's `quirks`.
  defp with_daemon(sdk, api, run, quirks \\ []) do
    home = with_token(nil)
    config = Path.join(home, "station.json")

    File.write!(
      config,
      Descriptor.canonical_serialize(%{"station" => 1, "profiles" => %{"default" => %{"sdk" => sdk}}})
    )

    {:ok, upstream} = Fake.start(api, quirks)
    keep(:fakes, upstream)
    port = free_port()
    url = "http://127.0.0.1:#{port}"
    daemon = start_daemon(["run", "--listen", "127.0.0.1:#{port}", "--config", config], home)

    try do
      token_file = Path.join(home, ".voxgig/station/token")
      until(fn -> File.exists?(token_file) and 200 == health(url) end, 10_000)
      token = String.trim(File.read!(token_file))
      run.(%{url: url, api: Fake.url(upstream), wire: &wire(url, token, &1)})
    after
      stop_daemon(daemon)
    end
  end

  # The daemon in testkit mode: its clock moves only when told, and the
  # transcript answers for the API, so nothing here reaches a network.
  defp with_testkit(config, transcript, run) do
    home = with_token(nil)
    config_file = Path.join(home, "station.json")
    transcript_file = Path.join(home, "transcript.json")
    File.write!(config_file, Descriptor.canonical_serialize(config))
    File.write!(transcript_file, Descriptor.canonical_serialize(transcript))

    daemon =
      start_daemon(
        ["testkit", "--config", config_file, "--transcript", transcript_file, "--session-ttl", "1h"],
        home
      )

    try do
      info = Json.parse(info_line(daemon, "", 10_000))
      token = String.trim(File.read!(info["tokenFile"]))
      run.(%{url: info["url"], wire: fn path, method, body -> wire(info["url"], token, path, method, body) end})
    after
      stop_daemon(daemon)
    end
  end

  # The line that describes it, among what it logs.
  defp info_line(daemon, got, ms) do
    {lines, _partial} = Enum.split(String.split(got, "\n"), -1)

    case Enum.find(lines, &String.starts_with?(&1, "{")) do
      nil ->
        receive do
          {^daemon, {:data, data}} -> info_line(daemon, got <> data, ms)
        after
          ms -> flunk("the testkit never described itself: " <> got)
        end

      line ->
        line
    end
  end

  @tag skip: @no_daemon
  test "the real daemon forwards, captures without the credential, and ends the session" do
    with_daemon(
      %{"acme" => %{"capture" => "full"}},
      fn req, _n ->
        {200, [{"Content-Type", "text/plain"}, {"X-Rep", "a"}, {"X-Rep", "b"}],
         "you sent " <> (req.headers["authorization"] || "")}
      end,
      fn d ->
        st = station(%{"config" => nil, "proxy" => d.url})
        until(fn -> attached?(st) end, 5000)
        b = bound(st, key: @daemon_value, corr: "k9", inner: &nothing_direct/3)
        {res, nil} = send_op(b, d.api <> "/echo")

        assert 200 == S.getprop(res, "status")
        assert "b" == S.getprop(S.getprop(res, "headers"), "x-rep"), "a repeated header: the last"
        assert "you sent Bearer " <> @daemon_value == S.getprop(res, "body"), "the API got the real value"

        traffic = d.wire.("/v1/traffic?plugin=acme")
        assert [cap] = traffic["captures"]
        assert "k9" == cap["corr"]
        assert 200 == cap["status"]
        assert "full" == cap["depth"], "Station-Redact let the daemon keep the bodies"
        refute Descriptor.canonical_serialize(cap) =~ @daemon_value, "the capture never holds the value"

        assert Descriptor.canonical_serialize(d.wire.("/v1/status")) =~ "acme",
               "the session is live in the daemon's status"

        Station.close(st)

        refute Descriptor.canonical_serialize(d.wire.("/v1/status")["sessions"] || []) =~ "acme",
               "close() ended the session"
      end
    )
  end

  @tag skip: @no_daemon
  test "the real daemon places a credential in the query and carries bytes, capturing neither" do
    me = self()

    with_daemon(
      %{"acme" => %{"capture" => "full"}},
      fn req, _n ->
        send(me, {:upstream, req.body})
        {200, [{"Content-Type", "text/plain"}], "you sent " <> req.target}
      end,
      fn d ->
        st = station(%{"config" => nil, "proxy" => d.url})
        until(fn -> attached?(st) end, 5000)
        b = bound(st, key: @daemon_value, corr: "k9", inner: &nothing_direct/3)
        target = d.api <> "/up?key=" <> encoded(apikey(b))

        {res, nil} =
          send_op(b, target, %{
            "method" => "PUT",
            "body" => <<0, 0xFF, 0xFE, 1>>,
            "headers" => %{"content-type" => "application/octet-stream"}
          })

        assert 200 == S.getprop(res, "status")
        assert "you sent /up?key=" <> @daemon_value == S.getprop(res, "body"), "the value in its query"
        assert_received {:upstream, <<0, 0xFF, 0xFE, 1>>}, "and the bytes as the SDK sent them"

        cap = hd(d.wire.("/v1/traffic?plugin=acme")["captures"])
        assert target == cap["reqUrl"], "the capture keeps the placeholder"
        assert true == cap["reqBinary"]
        assert 4 == cap["reqBodyBytes"]
        assert nil == cap["reqBody"], "bytes are recorded by their size alone"
        assert false == cap["replayable"]
        assert "you sent /up?key=[redacted]" == cap["resBody"], "the echo, redacted"
        refute Descriptor.canonical_serialize(cap) =~ @daemon_value
      end
    )
  end

  @tag skip: @no_daemon
  test "the real daemon cuts short a body the API cuts short, and the station stays attached" do
    with_daemon(
      %{"acme" => %{"capture" => "full"}},
      fn req, _n ->
        case req.path do
          "/short" -> {200, [{"Content-Type", "application/json"}], ~s({"partial":"seven)}
          "/gzip" -> {200, [{"Content-Type", "text/plain"}, {"Content-Encoding", "gzip"}], "this is not gzip"}
          _ -> {200, [{"Content-Type", "text/plain"}], "whole"}
        end
      end,
      fn d ->
        st = station(%{"config" => nil, "proxy" => d.url})
        until(fn -> attached?(st) end, 5000)
        b = bound(st, key: @daemon_value, inner: &nothing_direct/3)

        for path <- ["/short", "/gzip"] do
          assert {nil, "answer cut short"} == send_op(b, d.api <> path), path
        end

        assert attached?(st), "the daemon answered"
        {res, nil} = send_op(b, d.api <> "/whole")
        assert "whole" == S.getprop(res, "body")

        failed =
          Enum.count(
            d.wire.("/v1/traffic?plugin=acme")["captures"],
            &((&1["reason"] || "") =~ "upstream body failed")
          )

        assert 2 == failed, "the daemon says why in its capture"
      end,
      cut_short: ["/short"]
    )
  end

  @tag skip: @no_daemon
  test "a grant the testkit clock expires renews by re-registering, and the operation goes once more" do
    config = %{
      "station" => 1,
      "profiles" => %{
        "default" => %{
          "secrets" => %{
            "providers" => [%{"kind" => "memory", "values" => %{"ACME_APIKEY" => @daemon_value}}]
          },
          "sdk" => %{
            "acme" => %{
              "resolve" => "proxy",
              "capture" => "full",
              "policy" => %{"hosts" => ["api.acme.test"]}
            }
          }
        }
      }
    }

    transcript = %{
      "transcript" => 1,
      "exchanges" =>
        for name <- ["first", "second"] do
          %{
            "name" => name,
            "request" => %{
              "method" => "GET",
              "url" => "https://api.acme.test/item",
              "headers" => %{"authorization" => "Bearer " <> @daemon_value}
            },
            "response" => %{"headers" => %{"content-type" => "text/plain"}, "body" => name}
          }
        end
    }

    with_testkit(config, transcript, fn k ->
      k.wire.("/v1/approve/acme", "POST", nil)
      st = station(%{"config" => via_proxy(), "proxy" => k.url})
      until(fn -> attached?(st) end, 5000)
      b = bound(st, key: "", corr: "k9", inner: &nothing_direct/3)
      refute to_string(apikey(b)) =~ @daemon_value, "the application never holds the value"

      {res, nil} = send_op(b, "https://api.acme.test/item")
      assert "first" == S.getprop(res, "body")
      before = for x <- k.wire.("/v1/status", "GET", nil)["sessions"], do: x["session"]

      assert "2026-01-01T00:16:00Z" ==
               k.wire.("/v1/testkit/clock", "POST", %{"advance" => "16m"})["clock"]

      {res, nil} = send_op(b, "https://api.acme.test/item")
      assert "second" == S.getprop(res, "body"), "renewed, and sent once more"

      after_ = for x <- k.wire.("/v1/status", "GET", nil)["sessions"], do: x["session"]
      assert Enum.any?(after_, &(&1 not in before)), "renewal registered a new session"
      kit = k.wire.("/v1/testkit", "GET", nil)
      assert [true, true] == Enum.map(kit["exchanges"], & &1["used"])
      assert 0 == kit["unmatched"]
      traffic = k.wire.("/v1/traffic?plugin=acme", "GET", nil)
      assert 2 == length(traffic["captures"])
      refute Descriptor.canonical_serialize(traffic) =~ @daemon_value
    end)
  end

  @tag skip: @no_daemon
  test "an approval and a revocation reach a running station through its policy poll" do
    config = %{
      "station" => 1,
      "profiles" => %{
        "default" => %{
          "secrets" => %{
            "providers" => [%{"kind" => "memory", "values" => %{"ACME_APIKEY" => @daemon_value}}]
          },
          "sdk" => %{
            "acme" => %{
              "resolve" => "proxy",
              "capture" => "full",
              "policy" => %{"hosts" => ["api.acme.test"]}
            }
          }
        }
      }
    }

    transcript = %{
      "transcript" => 1,
      "exchanges" => [
        %{
          "name" => "item",
          "request" => %{
            "method" => "GET",
            "url" => "https://api.acme.test/item",
            "headers" => %{"authorization" => "Bearer " <> @daemon_value}
          },
          "response" => %{"headers" => %{"content-type" => "text/plain"}, "body" => "item"}
        }
      ]
    }

    with_testkit(config, transcript, fn k ->
      sessions = fn -> for x <- k.wire.("/v1/status", "GET", nil)["sessions"], do: x["session"] end
      st = station(%{"config" => via_proxy(), "proxy" => k.url})
      b = bound(st, key: "", corr: "k9", inner: &nothing_direct/3)
      until(fn -> ["pending"] == states(st) end, 5000)
      pending = sessions.()

      k.wire.("/v1/approve/acme", "POST", nil)
      until(fn -> ["approved"] == states(st) end, 5000)
      until(fn -> 1 == length(sessions.()) end, 5000)
      [approved] = sessions.()
      assert approved not in pending, "the approval registered the instance again, before any call"

      {res, nil} = send_op(b, "https://api.acme.test/item")
      assert "item" == S.getprop(res, "body")
      assert [approved] == sessions.(), "the call went with the grant that registration brought"

      k.wire.("/v1/grants/acme", "DELETE", nil)

      until(
        fn ->
          case sessions.() do
            [now] -> now != approved
            _ -> false
          end
        end,
        5000
      )

      assert ["approved"] == states(st),
             "a revocation ends the grant, and the instance registers again under its approval"
    end)
  end
end
