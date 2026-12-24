# What station hands an SDK's constructor (design station.md 3.6, the
# `construct` corpus section). Nothing is written into an SDK's options
# after this.
#
# A port of typescript/src/construct.ts, which is canonical, over plain
# string-keyed maps.

defmodule Voxgig.Station.Construct do
  # The names any sdkgen SDK has used for a credential option.
  @credential_options ["apikey", "token", "username", "password", "secret"]

  def credential_names, do: @credential_options

  def credential_options(auth) do
    if ismap(auth) and true == auth["active"],
      do: for(%{"option" => option} <- listv(auth["credential"]), is_binary(option), do: option),
      else: []
  end

  # Auth is switched off where the options' `auth` is null or not active.
  def switched_off(opts) do
    ismap(opts) and Map.has_key?(opts, "auth") and
      (nil == opts["auth"] or (ismap(opts["auth"]) and false == opts["auth"]["active"]))
  end

  # The credential options taken out of `opts`, the options without them,
  # and, for a known API key or bearer token, the placeholder at each.
  # Returns {options, calleropts, taken}; `taken` holds every one, whatever
  # its value.
  def strip(auth, known, opts, placeholder) do
    ids = credential_options(auth)
    signs = ismap(auth) and "hmac" == auth["kind"]

    names =
      if known,
        do: (@credential_options ++ ids) |> Enum.uniq() |> Enum.sort() |> Enum.reject(&(signs and &1 in ids)),
        else: @credential_options

    {options, taken} =
      Enum.reduce(names, {mapv(opts), %{}}, fn name, {options, taken} ->
        case take_out(options, String.split(name, ".")) do
          {:had, map, value} -> {map, Map.put(taken, name, value)}
          :none -> {options, taken}
        end
      end)

    calleropts =
      Enum.reduce(@credential_options ++ ["key"] ++ if(known, do: ids, else: []), options, &without/2)

    options =
      if known and ismap(auth) and true == auth["active"] and not switched_off(opts) and
           auth["kind"] in ["apikey", "bearer"],
         do: Enum.reduce(ids, options, &put_at(&2, String.split(&1, "."), placeholder)),
         else: options

    {options, calleropts, taken}
  end

  def rung_of(auth, switched, resolve) do
    cond do
      not ismap(auth) or true != auth["active"] or "hmac" == auth["kind"] or switched -> "none"
      "proxy" == resolve -> "R2"
      true -> "R1"
    end
  end

  # What became of the values construction took out, once the instance's
  # auth is known, and which credential options the SDK still holds.
  # Returns {hoisted, dropped, kept}.
  def classify(auth, taken, options, placeholder, rung) do
    ids = credential_options(auth)

    {hoisted, dropped} =
      taken
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce({%{}, []}, fn name, {hoisted, dropped} ->
        value = taken[name]

        cond do
          not is_binary(value) or "" == value or placeholder == value -> {hoisted, dropped}
          "none" != rung and name in ids -> {Map.put(hoisted, name, value), dropped}
          true -> {hoisted, dropped ++ [name]}
        end
      end)

    kept =
      ids
      |> Enum.filter(fn id ->
        value = option_value(options, id)
        is_binary(value) and "" != value and placeholder != value
      end)
      |> Enum.sort()

    {hoisted, dropped, kept}
  end

  # Where the transport wrap puts the placeholder the SDK did not.
  def place_of(auth, opts, rung) do
    if "none" == rung or not ismap(auth) do
      false
    else
      own = if ismap(opts) and ismap(opts["auth"]), do: opts["auth"], else: %{}
      where = String.downcase(to_string(if nil == auth["in"], do: "header", else: auth["in"]))
      at = if where in ["query", "cookie"], do: where, else: "header"

      name =
        cond do
          nonempty?(own["name"]) -> own["name"]
          nonempty?(auth["name"]) -> auth["name"]
          true -> "Authorization"
        end

      %{
        "in" => at,
        "name" => if("header" == at, do: String.downcase(name), else: name),
        "prefix" => if(is_binary(own["prefix"]), do: own["prefix"], else: to_string(auth["prefix"]))
      }
    end
  end

  # The whole construction step, as the corpus states it.
  def construct(spec, placeholder) do
    auth = spec["auth"]
    {options, calleropts, taken} = strip(auth, true == spec["known"], spec["opts"], placeholder)
    rung = rung_of(auth, switched_off(spec["opts"]), spec["resolve"])
    {hoisted, dropped, kept} = classify(auth, taken, options, placeholder, rung)

    %{
      "calleropts" => calleropts,
      "dropped" => dropped,
      "hoisted" => hoisted,
      "kept" => kept,
      "options" => options,
      "place" => place_of(auth, options, rung),
      "rung" => rung
    }
  end

  def option_value(options, id), do: getpath(options, String.split(id, "."))

  defp without(name, map) do
    case take_out(map, String.split(name, ".")) do
      {:had, out, _value} -> out
      :none -> map
    end
  end

  # A map emptied by taking out its last key goes too.
  defp take_out(map, [key | rest]) do
    cond do
      not ismap(map) or not Map.has_key?(map, key) ->
        :none

      [] == rest ->
        {:had, Map.delete(map, key), map[key]}

      true ->
        case take_out(map[key], rest) do
          :none ->
            :none

          {:had, inner, value} ->
            out =
              if ismap(inner) and 0 == map_size(inner),
                do: Map.delete(map, key),
                else: Map.put(map, key, inner)

            {:had, out, value}
        end
    end
  end

  defp put_at(map, [key | rest], value) do
    base = mapv(map)
    Map.put(base, key, if([] == rest, do: value, else: put_at(base[key], rest, value)))
  end

  defp getpath(map, []), do: map

  defp getpath(map, [key | rest]) do
    if ismap(map) and Map.has_key?(map, key), do: getpath(map[key], rest), else: nil
  end

  defp ismap(v), do: is_map(v) and not is_struct(v)
  defp mapv(v), do: if(ismap(v), do: v, else: %{})
  defp listv(v), do: if(is_list(v), do: v, else: [])
  defp nonempty?(v), do: is_binary(v) and "" != v
end
