# The secret broker (design station.md 5): sekreto resolves, station places.
# A port of typescript/src/secrets.ts. The port declares no sekreto: a
# generated SDK carries sekreto's elixir port for its own `secrets` feature,
# and the broker resolves through that `Sekreto` wherever it is loaded.
# Without it the broker reads the environment alone, and says so (§2.2).

defmodule Voxgig.Station.Secrets do
  alias Voxgig.Station.Error

  @compile {:no_warn_undefined, [Sekreto, Sekreto.ProviderSpec, Sekreto.AuthSpec]}

  @namepart ~r/^[a-z0-9_]+$/

  defguardp is_hex(c) when c in ?0..?9 or c in ?a..?f or c in ?A..?F

  def placeholder_for(slug), do: "[station:" <> to_string(slug || "") <> "]"

  # A Basic credential's one value: the Base64 of the first, a colon and the second.
  def basic_composite(first, second), do: Base.encode64(first <> ":" <> second)

  # Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX.
  def encode_query_value(value), do: URI.encode(value, &URI.char_unreserved?/1)

  # The placeholder becomes the value in header values and in the URL query,
  # where an SDK percent-encodes it (any hex case) and the value is encoded in
  # turn. The path and fragment are never touched. Returns {url, headers}.
  def substitute(url, headers, placeholder, value) do
    headers = if is_map(headers), do: headers, else: %{}

    if "" == placeholder do
      {url, headers}
    else
      {query_swap(url, placeholder, encode_query_value(value)),
       Map.new(headers, fn {name, v} ->
         {name, if(is_binary(v), do: String.replace(v, placeholder, value), else: v)}
       end)}
    end
  end

  defp query_swap(url, _placeholder, _encoded) when not is_binary(url), do: url

  defp query_swap(url, placeholder, encoded) do
    case String.split(url, "?", parts: 2) do
      [_] ->
        url

      [head, tail] ->
        if String.contains?(head, "#") do
          url
        else
          {query, fragment} =
            case String.split(tail, "#", parts: 2) do
              [query] -> {query, ""}
              [query, fragment] -> {query, "#" <> fragment}
            end

          head <> "?" <> swap(query, placeholder, encoded, "") <> fragment
        end
    end
  end

  defp swap("", _placeholder, _encoded, acc), do: acc

  defp swap(<<byte, rest::binary>> = query, placeholder, encoded, acc) do
    case match_at(query, placeholder) do
      {:ok, tail} -> swap(tail, placeholder, encoded, acc <> encoded)
      :nomatch -> swap(rest, placeholder, encoded, <<acc::binary, byte>>)
    end
  end

  # Each placeholder byte, literal or as %XX in either hex case.
  defp match_at(text, ""), do: {:ok, text}

  defp match_at(<<a, rest::binary>>, <<b, more::binary>>) when a == b,
    do: match_at(rest, more)

  defp match_at(<<?%, hi, lo, rest::binary>>, <<ch, more::binary>>)
       when is_hex(hi) and is_hex(lo) do
    if ch == String.to_integer(<<hi, lo>>, 16), do: match_at(rest, more), else: :nomatch
  end

  defp match_at(_text, _placeholder), do: :nomatch

  # The placeholder in a header value, or in the URL query as substitute/4
  # finds it.
  def holds(url, headers, placeholder) do
    "" != placeholder and
      (Enum.any?(mapv(headers), fn {_name, v} -> is_binary(v) and String.contains?(v, placeholder) end) or
         query_holds(url, placeholder))
  end

  defp query_holds(url, placeholder) when is_binary(url) do
    hash = cut(url, "#")

    case :binary.match(url, "?") do
      {q, 1} when q < hash -> scan_holds(binary_part(url, q + 1, hash - q - 1), placeholder)
      _ -> false
    end
  end

  defp query_holds(_url, _placeholder), do: false

  defp scan_holds("", _placeholder), do: false

  defp scan_holds(<<_, rest::binary>> = query, placeholder),
    do: match?({:ok, _}, match_at(query, placeholder)) or scan_holds(rest, placeholder)

  # The placeholder where the SDK placed no credential, by the proxy's rules
  # (`fillCredential`): a request that holds one keeps what it holds.
  def fill(place, placeholder, url, defurl, headers) do
    out = mapv(headers)
    filled = %{"url" => url, "headers" => out}
    filled = if is_binary(defurl), do: Map.put(filled, "defurl", defurl), else: filled

    cond do
      not is_map(place) or holds(url, out, placeholder) or
          (is_binary(defurl) and holds(defurl, nil, placeholder)) ->
        filled

      "query" == place["in"] ->
        filled = Map.put(filled, "url", fill_query(url, place["name"], placeholder))

        if is_binary(defurl),
          do: Map.put(filled, "defurl", fill_query(defurl, place["name"], placeholder)),
          else: filled

      "cookie" == place["in"] ->
        Map.put(filled, "headers", fill_cookie(out, place["name"], placeholder))

      true ->
        Map.put(filled, "headers", fill_header(out, place, placeholder))
    end
  end

  defp fill_cookie(headers, name, placeholder) do
    pair = name <> "=" <> placeholder

    case Enum.find(Map.keys(headers), &("cookie" == String.downcase(to_string(&1)))) do
      nil ->
        Map.put(headers, "cookie", pair)

      at ->
        jar = if is_binary(headers[at]), do: headers[at], else: ""
        names = for c <- String.split(jar, ";"), do: hd(String.split(String.trim(c), "="))

        cond do
          name in names -> headers
          "" == jar -> Map.put(headers, at, pair)
          true -> Map.put(headers, at, jar <> "; " <> pair)
        end
    end
  end

  defp fill_header(headers, place, placeholder) do
    name = String.downcase(place["name"])
    same = Enum.filter(Map.keys(headers), &(name == String.downcase(to_string(&1))))

    if Enum.any?(same, &(is_binary(headers[&1]) and "" != headers[&1])) do
      headers
    else
      value = if "" == place["prefix"], do: placeholder, else: place["prefix"] <> " " <> placeholder
      headers |> Map.drop(same) |> Map.put(name, value)
    end
  end

  # A URL holding a parameter of that name, as a form decoder reads it,
  # keeps it.
  defp fill_query(url, name, placeholder) do
    hash = cut(url, "#")
    head = binary_part(url, 0, hash)

    sep =
      case :binary.match(head, "?") do
        :nomatch ->
          "?"

        {q, 1} ->
          query = binary_part(head, q + 1, hash - q - 1)

          if Enum.any?(String.split(query, "&"), &(name == form_decode(hd(String.split(&1, "=", parts: 2))))),
            do: :present,
            else: if(q == hash - 1, do: "", else: "&")
      end

    if :present == sep,
      do: url,
      else:
        head <> sep <> encode_query_value(name) <> "=" <> encode_query_value(placeholder) <>
          binary_part(url, hash, byte_size(url) - hash)
  end

  # A key with a malformed escape names no parameter, as Go's ParseQuery
  # skips it.
  defp form_decode(text) do
    decoded = URI.decode(String.replace(text, "+", " "))
    if String.valid?(decoded), do: decoded
  rescue
    ArgumentError -> nil
  end

  defp cut(text, char) do
    case :binary.match(text, char) do
      {at, 1} -> at
      :nomatch -> byte_size(text)
    end
  end

  defp mapv(v) when is_map(v) and not is_struct(v), do: v
  defp mapv(_), do: %{}

  # sekreto's validname: dot-separated lowercase segments.
  def validname(name) do
    is_binary(name) and name != "" and
      name |> String.split(".") |> Enum.all?(&Regex.match?(@namepart, &1))
  end

  # sekreto's envkey: 'voxgig_solardemo.apikey' -> 'VOXGIG_SOLARDEMO_APIKEY'.
  def envkey(name, prefix \\ "") do
    prefix <> (to_string(name) |> String.split(".") |> Enum.join("_") |> String.upcase())
  end

  # A generated SDK loads it with its own `secrets` feature.
  def sekreto?, do: Code.ensure_loaded?(Sekreto)

  # -- broker state (held by the station instance's ETS slot) --
  # overrides: the resident credentials construction took out, by instance
  # and position; cache: one resolved value per secret name, which
  # instances may share; held: every value this broker ever held, for the
  # exact-value scrub; refreshes: how many refreshes there have been;
  # sekreto: nil when env-only.
  defstruct overrides: %{}, cache: %{}, held: [], refreshes: 0, chain: [], sekreto: nil

  # `plugins` are the sekreto plugin definitions a chain may name beyond
  # the four built-in kinds. A chain sekreto cannot build fails here.
  def broker(providers \\ nil, plugins \\ []) do
    chain = chain(providers)
    sekreto = if sekreto?(), do: build(chain, plugins)
    %__MODULE__{chain: chain, sekreto: sekreto}
  end

  # The broker's cache is the only one, so a refresh reaches a lookup in
  # flight.
  defp build(chain, plugins) do
    Sekreto.new(Enum.map(chain, &spec/1), plugins: List.wrap(plugins), cache: false)
  rescue
    err -> Error.fail("station_secret_error", Exception.message(err))
  end

  # A provider from station.json as sekreto's spec struct. A key the struct
  # lacks is left out, and no atom is made for one.
  defp spec(provider) when is_map(provider) do
    Enum.reduce(provider, struct(Sekreto.ProviderSpec), fn {key, value}, spec ->
      case field(spec, key) do
        nil -> spec
        :values -> %{spec | values: pairs(value)}
        :auth -> %{spec | auth: auth(value)}
        name -> Map.put(spec, name, value)
      end
    end)
  end

  defp spec(other), do: other

  defp auth(value) when is_map(value) do
    Enum.reduce(value, struct(Sekreto.AuthSpec), fn {key, v}, auth ->
      case field(auth, key) do
        nil -> auth
        name -> Map.put(auth, name, v)
      end
    end)
  end

  defp auth(_other), do: nil

  defp field(struct, key) do
    name = String.to_existing_atom(to_string(key))
    if :__struct__ != name and Map.has_key?(struct, name), do: name
  rescue
    ArgumentError -> nil
  end

  # A memory store's values, as sekreto's ordered {key, value} pairs. A nil
  # is no value.
  defp pairs(values) when is_map(values),
    do: Enum.sort(for {k, v} <- values, nil != v, do: {to_string(k), v})

  defp pairs(values) when is_list(values), do: values
  defp pairs(_other), do: []

  # A resident credential construction took out, by instance and position
  # (design station.md 3.6). An empty one is held for its position, as a
  # blank Basic password is.
  def hoist(broker, instance, value, index \\ 0) do
    held = Map.put(Map.get(broker.overrides, instance, %{}), index, value)
    hold(%{broker | overrides: Map.put(broker.overrides, instance, held)}, value)
  end

  def hoisted?(broker, instance, index \\ 0), do: nil != override(broker, instance, index)

  # A value the scrub keeps out of events and errors, never placed.
  def hold(broker, value) do
    if is_binary(value) and "" != value and value not in broker.held,
      do: %{broker | held: [value | broker.held]},
      else: broker
  end

  defp override(broker, instance, index), do: get_in(broker.overrides, [instance, index])

  # Resolve the value for a plugin's secret name against the profile's
  # provider chain. Returns {:ok, value, broker'} | {:error, error} -
  # misses and store errors keep sekreto's distinction (design station.md
  # 5.2): a miss is station_secret_no_value, a store that could not answer
  # is station_secret_error, and never a retry against a weaker store.
  def value(broker, instance, name, index \\ 0) do
    cond do
      nil != override(broker, instance, index) ->
        {:ok, override(broker, instance, index), broker}

      nil != broker.cache[name] ->
        {:ok, broker.cache[name], broker}

      not validname(name) ->
        {:error,
         Error.new(
           "station_secret_error",
           "invalid secret name (sekreto name rules): " <> inspect(name)
         )}

      true ->
        case lookup(broker, name) do
          {:ok, value} ->
            {:ok, value, hold(%{broker | cache: Map.put(broker.cache, name, value)}, value)}

          :miss ->
            {:error,
             Error.new(
               "station_secret_no_value",
               "no store had \"" <> name <> "\" for plugin \"" <> to_string(instance) <> "\""
             )}

          {:error, err} ->
            {:error, err}
        end
    end
  end

  defp chain(providers) when is_list(providers), do: providers
  defp chain(_), do: [%{"kind" => "env"}]

  defp lookup(%{sekreto: nil, chain: chain}, name), do: from_env(chain, name)

  # A store sekreto could not ask raises, and a chain whose processes have
  # gone exits: both are errors, never a miss.
  defp lookup(%{sekreto: sekreto}, name) do
    case Sekreto.tryget(sekreto, name) do
      nil -> :miss
      value -> {:ok, value}
    end
  rescue
    err -> {:error, Error.new("station_secret_error", Exception.message(err))}
  catch
    :exit, _reason ->
      {:error,
       Error.new(
         "station_secret_error",
         "sekreto's chain has stopped: the process that opened the station has exited"
       )}
  end

  defp from_env([], _name), do: :miss

  defp from_env([p | rest], name) do
    kind = if is_map(p), do: p["kind"], else: nil

    if "env" == kind do
      prefix = if is_binary(p["prefix"]), do: p["prefix"], else: ""

      case System.get_env(envkey(name, prefix)) do
        nil -> from_env(rest, name)
        value -> {:ok, value}
      end
    else
      {:error,
       Error.new(
         "station_secret_error",
         "provider kind " <>
           inspect(kind) <>
           " is unavailable: sekreto is not loaded, so solo mode is " <>
           "env-only (§2.2); the chain stops here rather than " <>
           "falling through to a weaker store (§5.2)"
       )}
    end
  end

  # The provider kinds an env-only broker cannot serve, for the warning at
  # construction (design station.md 2.2); none when sekreto resolves.
  def unsupported_kinds(%{sekreto: nil, chain: chain}) do
    chain
    |> Enum.map(fn p -> if is_map(p), do: p["kind"], else: nil end)
    |> Enum.reject(&("env" == &1))
    |> Enum.map(&inspect/1)
    |> Enum.uniq()
  end

  def unsupported_kinds(_broker), do: []

  def env_only?(broker), do: nil == broker.sekreto

  # Exact-value scrub, WITHOUT sekreto's four-character readability floor
  # (design station.md 7): every held value goes whatever its length, and
  # every value sekreto resolves passes through value/3. Every form is
  # matched against the original text and the union of the matches
  # redacted, so no replacement can hide another form.
  def scrub(broker, text) do
    text = if is_binary(text), do: text, else: to_string(text)

    forms =
      Enum.flat_map(broker.held, fn value ->
        if is_binary(value) and value != "", do: [value, encode_query_value(value)], else: []
      end)

    redact_from(text, forms, 0, 0, [])
  end

  # `copied` is where the run not yet emitted starts; `at` is the scan position.
  defp redact_from(text, _forms, copied, at, acc) when at >= byte_size(text) do
    IO.iodata_to_binary(Enum.reverse([binary_part(text, copied, byte_size(text) - copied) | acc]))
  end

  defp redact_from(text, forms, copied, at, acc) do
    case reach(text, forms, at) do
      ^at ->
        redact_from(text, forms, copied, at + 1, acc)

      stop ->
        stop = extend(text, forms, at + 1, stop)
        acc = ["[redacted]", binary_part(text, copied, at - copied) | acc]
        redact_from(text, forms, stop, stop, acc)
    end
  end

  defp extend(text, forms, j, stop) when j < stop,
    do: extend(text, forms, j + 1, max(stop, reach(text, forms, j)))

  defp extend(_text, _forms, _j, stop), do: stop

  defp reach(text, forms, at) do
    Enum.reduce(forms, at, fn form, stop ->
      len = byte_size(form)

      if at + len > stop and at + len <= byte_size(text) and binary_part(text, at, len) == form do
        at + len
      else
        stop
      end
    end)
  end

  # Drop the caches so the next resolve asks the stores again (rotation
  # support, design station.md 5.3). Hoisted overrides survive, as in the
  # canonical broker.
  def refresh(broker) do
    if nil != broker.sekreto, do: refresh_sekreto(broker.sekreto)
    %{broker | cache: %{}, refreshes: broker.refreshes + 1}
  end

  # What a lookup from `before` learned, now in `later`, joined to the
  # broker as it stands: every value it read is held for the scrub, and
  # cached only if no refresh came in between.
  def join(current, before, later) do
    read = Enum.take(later.held, length(later.held) - length(before.held))

    cache =
      if current.refreshes == before.refreshes,
        do: Map.merge(current.cache, Map.drop(later.cache, Map.keys(before.cache))),
        else: current.cache

    Enum.reduce(read, %{current | cache: cache}, &hold(&2, &1))
  end

  # A stopped chain has no cache to drop, and its next lookup says so.
  defp refresh_sekreto(sekreto) do
    Sekreto.refresh(sekreto)
  catch
    :exit, _reason -> :ok
  end
end

# Reaches neither a held value nor sekreto's process, which has gone once
# the station's opener has.
defimpl Inspect, for: Voxgig.Station.Secrets do
  def inspect(broker, _opts) do
    kinds = Enum.map(broker.chain, &kind/1)
    mode = if nil == broker.sekreto, do: "env-only", else: "sekreto"
    Inspect.Algebra.concat(["#Voxgig.Station.Secrets<", mode, ": ", Enum.join(kinds, ", "), ">"])
  end

  defp kind(provider) when is_map(provider) do
    case Map.get(provider, "kind") do
      kind when is_binary(kind) -> kind
      _ -> "?"
    end
  end

  defp kind(_provider), do: "?"
end
