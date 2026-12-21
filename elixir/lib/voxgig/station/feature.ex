# SDK features in station.json (design station-declarative-config.md 8): the merge
# across the config's levels (8.3), activation and order (8.4), and the
# checker derived from the SDK's own declaration (8.5). A port of
# typescript/src/feature.ts; the order is plugin's resolve_order.

defmodule Voxgig.Station.Feature do
  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Error
  alias Voxgig.Station.Plugin

  @reserved_keys ["active", "order"]

  def reserved_keys, do: @reserved_keys

  def merge(sources) do
    Enum.reduce(sources, %{}, fn src, out ->
      if plainmap?(src) do
        Enum.reduce(src, out, fn {name, entry}, out ->
          prior = if plainmap?(out[name]), do: out[name], else: %{}
          Map.put(out, name, if(plainmap?(entry), do: Map.merge(prior, entry), else: entry))
        end)
      else
        out
      end
    end)
  end

  def sources(base, overlay, api, ref) do
    [
      get(base, "feature"),
      get(get(get(base, "api"), api), "feature"),
      get(get(get(base, "sdk"), ref), "feature"),
      get(overlay, "feature"),
      get(get(get(overlay, "api"), api), "feature"),
      get(get(get(overlay, "sdk"), ref), "feature")
    ]
  end

  def defaultband("test"), do: 200
  def defaultband("station"), do: 100
  def defaultband(_), do: 0

  defp active?(entry) do
    if plainmap?(entry), do: false != entry["active"], else: false != entry
  end

  defp text(v) when is_binary(v), do: v
  defp text(v), do: Descriptor.canonical_serialize(v)

  # Each feature goes to plugin as its position, never its name: plugin
  # matches a constraint by a ref's name part too, so `cache` would catch
  # `cache$eu`.
  defp order_ref(at), do: "f" <> Integer.to_string(at)

  defp order_at(ref), do: ref |> binary_part(1, byte_size(ref) - 1) |> String.to_integer()

  # plugin reads a band as an integer, and one with a fraction as 0, so
  # each goes as its rank, counted by value: `0` and `0.0` are one band.
  defp rank(bands, band) do
    bands
    |> Enum.filter(&(&1 < band))
    |> Enum.reduce([], fn b, seen ->
      if Enum.any?(seen, &(&1 == b)), do: seen, else: [b | seen]
    end)
    |> length()
  end

  # Outermost first. Constraints are edges between present features (one
  # naming an absent feature holds vacuously); among the ready, the lower
  # band goes first, then the name, as a map keeps no declared order.
  def resolve_order(merged) do
    names = merged |> Map.keys() |> Enum.filter(&active?(merged[&1])) |> Enum.sort()
    pos = names |> Enum.with_index() |> Map.new()

    orderof = fn n ->
      order = get(merged[n], "order")
      if plainmap?(order), do: order, else: %{}
    end

    band = fn n ->
      b = orderof.(n)["band"]
      if is_number(b), do: b, else: defaultband(n)
    end

    places = fn v ->
      Enum.flat_map(List.wrap(v), fn one ->
        case pos[text(one)] do
          nil -> []
          at -> [order_ref(at)]
        end
      end)
    end

    bands = Enum.map(names, band)

    nodes =
      for {{name, b}, at} <- Enum.with_index(Enum.zip(names, bands)) do
        order = orderof.(name)

        %{
          ref: order_ref(at),
          pos: at,
          order: %{
            "band" => rank(bands, b),
            "after" => places.(order["after"]),
            "before" => places.(order["before"])
          }
        }
      end

    named = List.to_tuple(names)
    banded = List.to_tuple(bands)

    placed =
      try do
        Plugin.Order.resolve_order(nodes)
      rescue
        err in Plugin.Error ->
          if "plugin_order_cycle" != err.code, do: reraise(err, __STACKTRACE__)

          stuck =
            err.details["cycle"]
            |> List.wrap()
            |> Enum.map(&elem(named, order_at(&1)))
            |> Enum.sort()

          Error.fail(
            "station_feature_order",
            "feature ordering constraints form a cycle among [" <> Enum.join(stuck, ", ") <> "]"
          )
      end

    for ref <- placed do
      at = order_at(ref)
      %{name: elem(named, at), band: elem(banded, at), entry: merged[elem(named, at)]}
    end
  end

  # station is the innermost wrapper: last, or immediately outside the
  # base-transport feature when one is active.
  def check_pin(ordered) do
    at = Enum.find_index(ordered, &("station" == &1.name))
    base = Enum.find_index(ordered, &("test" == &1.name))
    want = if nil == base, do: length(ordered) - 1, else: base - 1

    if nil != at and at != want do
      Error.fail(
        "station_feature_order",
        "an ordering would move `station` away from immediately outside the " <>
          "base transport; its position is pinned innermost and is not " <>
          "orderable (§8.4)"
      )
    end

    nil
  end

  def fault_messages(faults), do: Enum.map_join(faults, "; ", & &1.message)

  def check(merged, descriptor) do
    declared = get(descriptor, "features")

    byname =
      Enum.reduce(if(is_list(declared), do: declared, else: []), %{}, fn f, acc ->
        Map.put(acc, text(get(f, "name")), f)
      end)

    merged
    |> Map.keys()
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      case byname[name] do
        nil ->
          [
            fault(
              "station_feature_unknown",
              name,
              nil,
              "the SDK has no feature \"" <>
                name <> "\"; it declares [" <> Enum.join(Enum.sort(Map.keys(byname)), ", ") <> "]"
            )
          ]

        spec ->
          if plainmap?(merged[name]), do: option_faults(name, merged[name], spec), else: []
      end
    end)
  end

  defp option_faults(name, entry, spec) do
    defaults = mapof(get(spec, "options"))
    typed = mapof(get(spec, "optspec"))

    entry
    |> Map.keys()
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      cond do
        key in @reserved_keys ->
          []

        # A feature the SDK does not close is $OPEN in its own option
        # spec, so refusing the key would be stricter than the SDK.
        not Map.has_key?(defaults, key) and not Map.has_key?(typed, key) ->
          if true != get(spec, "strict"),
            do: [],
            else: [
              fault(
                "station_feature_option",
                name,
                key,
                "feature \"" <>
                  name <>
                  "\" declares no option \"" <>
                  key <>
                  "\"; it declares [" <>
                  ((Map.keys(defaults) ++ Map.keys(typed))
                   |> Enum.uniq()
                   |> Enum.sort()
                   |> Enum.join(", ")) <>
                  "]"
              )
            ]

        # sdkgen widens every declared option to admit null, and a null
        # default constrains nothing.
        nil == entry[key] ->
          []

        true ->
          # The type outranks the default, as in sdkgen's option spec.
          want =
            cond do
              Map.has_key?(typed, key) -> speckinds(typed[key])
              nil == defaults[key] -> nil
              true -> [kindof(defaults[key])]
            end

          got = kindof(entry[key])

          if nil != want and got not in want,
            do: [
              fault(
                "station_feature_option",
                name,
                key,
                "feature \"" <>
                  name <>
                  "\" option \"" <>
                  key <>
                  "\" expects " <>
                  Enum.join(want, " or ") <>
                  ", but found " <> got <> ": " <> stringify(entry[key])
              )
            ],
            else: []
      end
    end)
  end

  defp fault(code, feature, key, message),
    do: %{code: code, feature: feature, key: key, message: message}

  @token_kind %{
    "MAP" => "map",
    "LIST" => "list",
    "ARRAY" => "list",
    "STRING" => "string",
    "NUMBER" => "number",
    "INTEGER" => "number",
    "DECIMAL" => "number",
    "BOOLEAN" => "boolean",
    "FUNCTION" => "function",
    "NULL" => "null",
    "NIL" => "null"
  }

  # The kinds an `optspec` type admits, or nil when it admits any.
  defp speckinds(spec) when is_binary(spec) do
    case Regex.run(~r/\A`\$([A-Z]+)`\z/, spec) do
      nil ->
        [kindof(spec)]

      [_, token] ->
        case @token_kind[token] do
          nil -> nil
          kind -> [kind]
        end
    end
  end

  # A value has one kind, so the alternatives bound it only when at least
  # one of them has to admit it.
  defp speckinds(["`$NOF`" | rest]) do
    {count, alts} =
      case rest do
        [count | alts] -> {count, alts}
        [] -> {nil, []}
      end

    if leastof(count) < 1 do
      nil
    else
      Enum.reduce_while(alts, [], fn alt, kinds ->
        case speckinds(alt) do
          nil -> {:halt, nil}
          some -> {:cont, Enum.uniq(kinds ++ some)}
        end
      end)
    end
  end

  defp speckinds(["`$EXACT`" | values]), do: values |> Enum.map(&kindof/1) |> Enum.uniq()

  defp speckinds(spec), do: [kindof(spec)]

  # The fewest alternatives a `$NOF` count requires to admit a value.
  defp leastof(count) when is_number(count), do: count

  defp leastof(count) do
    min = get(count, "min")
    if is_number(min), do: min, else: 0
  end

  defp kindof(nil), do: "null"
  defp kindof(v) when is_list(v), do: "list"
  defp kindof(v) when is_number(v), do: "number"
  defp kindof(v) when is_map(v) and not is_struct(v), do: "map"
  defp kindof(v) when is_binary(v), do: "string"
  defp kindof(v) when is_boolean(v), do: "boolean"
  defp kindof(v) when is_function(v), do: "function"
  defp kindof(_), do: "object"

  # JSON.stringify's rendering: a whole float as the integer it is.
  defp stringify(v) do
    cond do
      plainmap?(v) ->
        "{" <>
          Enum.map_join(Enum.sort(Map.to_list(v)), ",", fn {k, x} ->
            Descriptor.canonical_serialize(to_string(k)) <> ":" <> stringify(x)
          end) <> "}"

      is_list(v) ->
        "[" <> Enum.map_join(v, ",", &stringify/1) <> "]"

      true ->
        Descriptor.canonical_serialize(v)
    end
  end

  # The resolver runs outermost first; the list form is init order,
  # innermost first, as each wrapper wraps what the earlier ones left.
  def compose(ordered) do
    ordered
    |> Enum.map(fn o ->
      entry = if plainmap?(o.entry), do: Map.drop(o.entry, @reserved_keys), else: %{}
      Map.merge(%{"name" => o.name, "active" => true}, entry)
    end)
    |> Enum.reverse()
  end

  # sdkgen's ordered list form of `options.feature`, or a map, as a map.
  def featuremap(feature) when is_list(feature) do
    for f <- feature, plainmap?(f), is_binary(f["name"]), into: %{} do
      {f["name"], Map.delete(f, "name")}
    end
  end

  def featuremap(feature), do: if(plainmap?(feature), do: feature, else: %{})

  defp mapof(v), do: if(plainmap?(v), do: v, else: %{})

  defp get(m, k), do: if(plainmap?(m), do: Map.get(m, k), else: nil)

  defp plainmap?(v), do: is_map(v) and not is_struct(v)
end
