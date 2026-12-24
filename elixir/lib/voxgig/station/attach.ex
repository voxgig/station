# The library's half of the wire (docs/design/station-attach.md), ported
# from typescript/src/attach.ts: discovery, the proof and the envelope, as
# pure decisions the corpus runs as they are. ProxyLink holds the sessions.

defmodule Voxgig.Station.Attach do
  alias Voxgig.Station.Error
  alias Voxgig.Station.Json
  alias Voxgig.Station.Secrets

  @protocol "1"
  @default_url "http://127.0.0.1:8299"
  @backoff_min 1000
  @backoff_max 30000
  @exact Integer.pow(2, 53)
  # The least integer that rounds to infinity: the tie halfway to 2^1024.
  @infinite Integer.pow(2, 1024) - Integer.pow(2, 970)

  def protocol, do: @protocol
  def default_url, do: @default_url
  def probe_timeout, do: 1000
  def attach_wait, do: 3000
  def call_timeout, do: 5000
  # The proxy's own upstream timeout is 30s; a relayed body may run past this.
  def forward_timeout, do: 35000
  # The proxy holds a long-poll for 25s by default.
  def poll_timeout, do: 35000
  def flush_delay, do: 250
  def queue_max, do: 1000
  def close_wait, do: 1000
  def backoff_min, do: @backoff_min
  def backoff_max, do: @backoff_max

  def token_path, do: Path.join([home(), ".voxgig", "station", "token"])

  # Read anew at each call: lossy UTF-8, trimmed as javascript trims.
  def read_token do
    with false <- "" == home(),
         {:ok, bytes} <- File.read(token_path()),
         text when "" != text <- js_trim(lossy_text(bytes)) do
      text
    else
      _ -> nil
    end
  end

  defp home, do: System.get_env("HOME") || System.get_env("USERPROFILE") || ""

  def proof(token, nonce) do
    Base.encode16(:crypto.mac(:hmac, :sha256, token, nonce), case: :lower)
  end

  def new_nonce, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  # The `app` of the nearest mix.exs up from the root, within its repository,
  # else the release's name, else the program's file name.
  def app_name(root, main \\ nil) do
    mix_app_up(Path.expand(root)) || release_or(main)
  end

  defp mix_app_up(dir) do
    case mix_app(Path.join(dir, "mix.exs")) do
      nil ->
        if File.exists?(Path.join(dir, ".git")) or Path.dirname(dir) == dir,
          do: nil,
          else: mix_app_up(Path.dirname(dir))

      name ->
        name
    end
  end

  defp mix_app(file) do
    with {:ok, text} <- File.read(file),
         [_, name] <- Regex.run(~r/\bapp:\s*:"?([A-Za-z_][A-Za-z0-9_@]*)/, text) do
      name
    else
      _ -> nil
    end
  end

  defp release_or(main) do
    case System.get_env("RELEASE_NAME") do
      name when is_binary(name) and "" != name -> name
      _ -> Path.basename(main || program())
    end
  end

  # The script the elixir command ran: its last argument before the program's.
  defp program do
    args = Enum.map(:init.get_plain_arguments(), &List.to_string/1)

    case List.last(Enum.drop(args, -length(System.argv()))) do
      nil -> ""
      file -> if File.regular?(file), do: file, else: ""
    end
  end

  # station.md 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.
  def discover(proxy, env) do
    cond do
      "auto" != proxy and "require" != proxy -> proxy
      is_binary(env) and "" != env -> env
      true -> @default_url
    end
  end

  # station-attach.md 1: where the link starts, before any probe answers.
  def opening("off", _env, _token), do: %{"link" => "off"}

  def opening(proxy, env, token) do
    url = discover(proxy, env)

    cond do
      nil == http_base(url) ->
        %{
          "link" => "solo",
          "url" => url,
          "cause" => "not found: \"" <> to_string(url) <> "\" is not an http(s) URL"
        }

      true == token ->
        %{"link" => "probing", "url" => url}

      true ->
        %{"link" => "solo", "url" => url, "cause" => "not found"}
    end
  end

  # station-attach.md 1: the probe carries a nonce for the proof, and no token.
  def probe_request(token, nonce) do
    path = "/v1/health?nonce=" <> nonce
    %{"method" => "GET", "path" => path, "headers" => wire_headers(token, path, %{})}
  end

  # station-attach.md 1: the link after the probe's answer, or after none.
  def verdict(_token, _nonce, nil), do: %{"link" => "solo", "cause" => "not found"}

  def verdict(token, nonce, health) do
    got = if is_binary(health["proof"]), do: health["proof"], else: ""

    cond do
      401 == health["status"] or 403 == health["status"] ->
        %{"link" => "solo", "cause" => "auth failed"}

      "station_protocol" == (wire_error(health["body"]) || %{})["code"] ->
        %{"link" => "solo", "cause" => "protocol " <> @protocol <> " not accepted"}

      not Regex.match?(~r/\A[0-9a-f]{64}\z/, got) or not same_text?(got, proof(token, nonce)) ->
        %{"link" => "solo", "cause" => "proof-of-token failed"}

      true ->
        %{"link" => "attached"}
    end
  end

  # station-attach.md 1 and 4: how one operation goes, by the link's state.
  def route(proxy, link, rung, live) do
    cond do
      "attached" == link -> %{"then" => if(live, do: "forward", else: "direct")}
      "require" != proxy and not (live and "R2" == rung) -> %{"then" => "direct"}
      "probing" == link -> %{"then" => "wait"}
      true -> %{"raise" => "station_no_proxy"}
    end
  end

  # station-attach.md 7: an operation the envelope cannot carry.
  def aside(proxy, rung) do
    if strict?(proxy, rung),
      do: %{"raise" => "station_no_proxy"},
      else: %{"then" => "direct", "warn" => true}
  end

  # station-attach.md 5 and 6: what follows a forward `lost` or `refused`.
  def after_forward(proxy, rung, attempt, outcome) do
    strictly = strict?(proxy, rung)
    code = outcome["refused"]

    cond do
      Map.has_key?(outcome, "lost") ->
        cond do
          strictly -> %{"detach" => true, "raise" => "station_no_proxy"}
          true == outcome["lost"]["delivered"] -> %{"detach" => true, "then" => "transport"}
          true -> %{"detach" => true, "then" => "direct"}
        end

      0 == attempt and code in ["station_no_session", "station_grant_expired"] ->
        %{"then" => "renew"}

      "station_upstream" == code ->
        %{"then" => "transport"}

      Error.known_code?(code) ->
        %{"raise" => code}

      code in ["station_forward_invalid", "station_register_invalid"] ->
        %{"raise" => "station_protocol"}

      strictly ->
        %{"detach" => true, "raise" => "station_no_proxy"}

      true ->
        %{"detach" => true, "then" => "direct"}
    end
  end

  # station-attach.md 6: under auto, a link that never attached stays solo.
  def reprobes?(proxy, ever), do: true == ever or "require" == proxy

  def next_backoff(wait), do: min(wait * 2, @backoff_max)

  # station-attach.md 4 and 7: an attached operation's headers, and what
  # Station-Redact and Station-Credential carry.
  def placed(rung, url, headers, placeholder, value, carries \\ nil) do
    urls = carried?(carries, "url")
    headers = if is_map(headers), do: headers, else: %{}

    cond do
      "R1" == rung ->
        {sent_url, sent} = Secrets.substitute(url, headers, placeholder, value)
        query = sent_url != url
        names = redact_names(for {h, v} <- sent, v != Map.get(headers, h), do: h)

        cond do
          query and not urls -> %{"gap" => "url"}
          query -> %{"headers" => sent, "redact" => names, "credential" => value}
          true -> %{"headers" => sent, "redact" => names}
        end

      "R2" == rung and not urls and
          elem(Secrets.substitute(url, nil, placeholder, <<0>>), 0) != url ->
        %{"gap" => "url"}

      true ->
        %{"headers" => headers, "redact" => []}
    end
  end

  # station-attach.md 4: protocol 1's envelope, nil for a body it cannot carry.
  def envelope_of(url, method, headers, body, carries \\ nil) do
    case envelope_body(body, carried?(carries, "body")) do
      nil ->
        nil

      sent ->
        %{
          "url" => url,
          "method" =>
            if(method in [nil, ""], do: "GET", else: String.upcase(to_string(method))),
          "headers" => envelope_headers(headers),
          "body" => sent
        }
    end
  end

  # station-attach.md 2: does the binding say the proxy carries this?
  def carried?(carries, what), do: is_list(carries) and what in carries

  # station-attach.md 4: the headers one POST /v1/forward adds.
  def forward_headers(session, instance, corr, grant, redact, credential \\ nil) do
    names = redact_names(Enum.map(redact || [], &to_string/1))

    [
      {"station-corr", if(is_binary(corr) and "" != corr, do: corr)},
      {"station-grant", grant},
      {"station-redact", if([] != names, do: Enum.join(names, ", "))},
      {"station-credential", if(nil != credential, do: Secrets.encode_query_value(credential))}
    ]
    |> Enum.reject(&(nil == elem(&1, 1)))
    |> Map.new()
    |> Map.merge(%{
      "station-session" => session,
      "station-plugin" => instance,
      "content-type" => "application/json"
    })
  end

  # station.md 8.1: each call names the protocol; all but the probe, the token.
  def wire_headers(token, path, headers) do
    all = Map.put(headers, "station-protocol", @protocol)

    if String.starts_with?(path, "/v1/health"),
      do: all,
      else: Map.put(all, "authorization", "Bearer " <> token)
  end

  # station-attach.md 4 and 5: a forward's answer, from its raw header pairs.
  def answer_of(raw, body) do
    case raw_header(raw, "station-status") do
      nil ->
        case wire_error(body) do
          nil -> %{"lost" => %{"delivered" => true}}
          err -> %{"refused" => err["code"], "message" => err["message"]}
        end

      text ->
        status = if Regex.match?(~r/\A[0-9]+\z/, text), do: String.to_integer(text)

        if is_integer(status) and status in 200..599 do
          headers =
            for {name, value} <- raw,
                lower = String.downcase(name),
                String.starts_with?(lower, "station-up-"),
                do: [binary_part(lower, 11, byte_size(lower) - 11), value]

          %{"response" => %{"status" => status, "headers" => headers, "empty" => status in [204, 205, 304]}}
        else
          %{
            "refused" => "station_upstream",
            "message" => "upstream status " <> text <> " cannot be carried"
          }
        end
    end
  end

  def raw_header(raw, name) do
    Enum.find_value(raw, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end

  def wire_error(body) when is_binary(body) do
    case Json.parse(body) do
      %{"error" => %{"code" => code} = err} when is_binary(code) ->
        %{"code" => code, "message" => if(is_binary(err["message"]), do: err["message"], else: "")}

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  def wire_error(_), do: nil

  def http_base(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host} = uri}
      when scheme in ["http", "https"] and is_binary(host) and "" != host ->
        uri

      _ ->
        nil
    end
  end

  def http_base(_), do: nil

  # The proxy reads names in any case; one spelling and order keeps ports alike.
  def redact_names(names), do: names |> Enum.map(&String.downcase/1) |> Enum.uniq() |> Enum.sort()

  # R2 and `require` never send around the proxy.
  defp strict?(proxy, rung), do: "require" == proxy or "R2" == rung

  # Text travels as a JSON string, and so do bytes that are UTF-8, byte order
  # mark included; other bytes only as base64.
  defp envelope_body(nil, _carried), do: ""

  defp envelope_body(body, carried) when is_binary(body) do
    cond do
      String.valid?(body) -> body
      carried -> %{"base64" => Base.encode64(body)}
      true -> nil
    end
  end

  defp envelope_body(_body, _carried), do: nil

  # The proxy's client negotiates compression and hands back plain bytes.
  defp envelope_headers(headers) when is_map(headers) do
    for {k, v} <- headers,
        name = to_string(k),
        nil != v and "accept-encoding" != String.downcase(name),
        into: %{},
        do: {name, if(is_list(v), do: Enum.map(v, &js_string/1), else: js_string(v))}
  end

  defp envelope_headers(_), do: %{}

  # What String(value) gives in JavaScript, for a value JSON can hold.
  def js_string(v) when is_binary(v), do: v
  def js_string(nil), do: "null"
  def js_string(v) when is_list(v), do: Enum.map_join(v, ",", &if(nil == &1, do: "", else: js_string(&1)))
  def js_string(v) when is_map(v), do: "[object Object]"
  def js_string(v) when is_integer(v) and abs(v) <= @exact, do: Integer.to_string(v)
  def js_string(v) when is_integer(v) and v >= @infinite, do: "Infinity"
  def js_string(v) when is_integer(v) and v <= -@infinite, do: "-Infinity"

  # :erlang.float/1 can miss the nearest double; the decimal reader cannot.
  def js_string(v) when is_integer(v),
    do: js_string(:erlang.binary_to_float(Integer.to_string(v) <> ".0"))

  def js_string(v) when is_float(v) and v == 0, do: "0"
  def js_string(v) when is_float(v) and v < 0, do: "-" <> js_string(-v)

  # ECMAScript's Number::toString, from the shortest digits that round-trip.
  def js_string(v) when is_float(v) do
    {digits, n} = shortest(v)
    k = byte_size(digits)

    cond do
      k <= n and n <= 21 ->
        digits <> String.duplicate("0", n - k)

      0 < n and n <= 21 ->
        binary_part(digits, 0, n) <> "." <> binary_part(digits, n, k - n)

      -6 < n and n <= 0 ->
        "0." <> String.duplicate("0", -n) <> digits

      true ->
        mantissa =
          if 1 == k, do: digits, else: binary_part(digits, 0, 1) <> "." <> binary_part(digits, 1, k - 1)

        mantissa <> "e" <> if(n - 1 < 0, do: "-", else: "+") <> Integer.to_string(abs(n - 1))
    end
  end

  def js_string(v) when is_atom(v), do: Atom.to_string(v)
  def js_string(v), do: inspect(v)

  # How JSON.stringify writes a number: null for one past a double's range.
  def json_number(v) when is_integer(v) and abs(v) >= @infinite, do: "null"
  def json_number(v), do: js_string(v)

  # The digits of the shortest decimal that reads back as v, and where the
  # point goes: v is 0.digits times 10 to the n.
  defp shortest(v) do
    {mantissa, exponent} =
      case String.split(Float.to_string(v), "e") do
        [m, e] -> {m, String.to_integer(e)}
        [m] -> {m, 0}
      end

    [whole, fraction] = String.split(mantissa, ".")
    significant = String.trim_leading(whole <> fraction, "0")
    lead = byte_size(whole <> fraction) - byte_size(significant)
    {String.trim_trailing(significant, "0"), byte_size(whole) + exponent - lead}
  end

  # Each byte that does not decode becomes U+FFFD, as the SDK's fetcher reads.
  def lossy_text(bytes), do: if(String.valid?(bytes), do: bytes, else: scrub(bytes, ""))

  defp scrub(<<char::utf8, rest::binary>>, text), do: scrub(rest, <<text::binary, char::utf8>>)
  defp scrub(<<_, rest::binary>>, text), do: scrub(rest, <<text::binary, 0xFFFD::utf8>>)
  defp scrub(<<>>, text), do: text

  @js_blank [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F] ++
              [0x205F, 0x3000, 0xFEFF] ++ Enum.to_list(0x2000..0x200A)

  # JavaScript's trim, which strips U+FEFF but keeps U+0085, where Elixir's
  # does the opposite of each.
  def js_trim(text) do
    text
    |> String.to_charlist()
    |> Enum.drop_while(&(&1 in @js_blank))
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 in @js_blank))
    |> Enum.reverse()
    |> List.to_string()
  end

  defp same_text?(a, b) when byte_size(a) != byte_size(b), do: false

  defp same_text?(a, b) do
    import Bitwise

    0 ==
      Enum.reduce(Enum.zip(:binary.bin_to_list(a), :binary.bin_to_list(b)), 0, fn {x, y}, acc ->
        acc ||| bxor(x, y)
      end)
  end
end
