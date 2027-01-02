# VENDORED: voxgig/plugin (elixir/lib/voxgig_plugin/types.ex), renamed into Voxgig.Station.Plugin
# Source: https://github.com/voxgig/plugin, as the checkout vendor-check reads it
# License: MIT (c) voxgig - see repository LICENSE. Do not edit: run make vendor-refresh.
defmodule Voxgig.Station.Plugin.Types do
  @moduledoc """
  Shared types and the value helpers every module reads data through.

  Deliberately small: the design's section 19 budget says the library owns
  naming, configuration, lifecycle, ordering, binding and teardown, and
  nothing else.

  ELIXIR IS THE FIRST PORT THAT NEEDS NO TRICKS FOR THE VALUE MODEL, and
  it is worth saying which tricks it does without:

    * `%{}` and `[]` are DIFFERENT TYPES, so the empty-map-versus-empty-list
      distinction php cannot draw and lua needs tagged tables for is free
      here.
    * A map holds `nil`, so `Map.has_key?` separates ABSENT from
      present-and-null with no sentinel - perl and lua both carry one.
    * `1 == 1.0` is true and `true == 1`, `"1" == 1` are both false, which
      is exactly JSON's one number type plus JSON's type-strict equality.
      php, perl and lua each need a guard for that; ruby, rust, java and
      this port do not.

  What it does NOT give free is mutation, and `Voxgig.Station.Plugin.Host` says
  what that cost.
  """

  @doc "Section 5.1's seven statuses, and no more."
  def statuses, do: ~w(declared loaded pending live failed loading closing)

  @doc """
  Section 12's detail fields, IN THIS FIXED ORDER.

  The order is part of the contract, not a formatting preference. An
  earlier draft named six fields while other sections promised diagnostics
  that had nowhere to go, which would have left each port inventing its own
  order and breaking message parity.
  """
  def detail_order do
    ~w(host ref name tag point key capability range version match
       candidates cycle holders refs path cause)
  end

  @doc "The value at a key, or nil. Absence and null read the same here."
  def get(map, key) when is_map(map), do: Map.get(map, key)
  def get(_, _), do: nil

  @doc "PRESENCE, which is what distinguishes an authored null from absence."
  def has(map, key) when is_map(map), do: Map.has_key?(map, key)
  def has(_, _), do: false

  def at(list, index) when is_list(list), do: Enum.at(list, index)
  def at(_, _), do: nil

  @doc "The keys of a map, SORTED - every walk of a map goes through here."
  def keys(map) when is_map(map), do: map |> Map.keys() |> Enum.sort()
  def keys(_), do: []

  @doc """
  Ruby's truthiness, which is not elixir's: present, and not `false`. `0`
  and `""` are values the corpus distinguishes from absence, and elixir
  already agrees about those two - only `nil` and `false` are falsy.
  """
  def truthy(value), do: not (is_nil(value) or false == value)

  @doc """
  A STABLE sort by a key function.

  Stability is load-bearing, not tidiness: the canonical's comparators fall
  through to a `pos` or ref tie-break that javascript's stable sort then
  resolves by POSITION, and a port that shuffled equal keys would order a
  teardown differently between two runs of the same process. Replacing this
  with an unstable sort fails `order/order/seqtie`.

  `Enum.sort_by/2` is already that sort. Its documented promise is
  conditional - `Enum.sort/2` is "stable as long as the given function
  returns true for equal terms" - and the `<=` comparator `sort_by/2`
  builds from a key function is exactly one that does. THE NAME IS WHAT
  THIS FUNCTION IS FOR: every sort in the port goes through one place that
  says stability is required, so the next reader does not have to re-derive
  that conditional from the docs.
  """
  def stable_sort_by(list, keyfun), do: Enum.sort_by(list, keyfun)

  @doc """
  JSON equality: same type, then same value.

  `==` is exactly right here: it reads `1 == 1.0` as true (JSON has one
  number type) and `true == 1`, `"1" == 1` as false (JSON is type-strict).
  Map and list comparison is structural and key order does not matter,
  which is what the corpus asserts.
  """
  def same(a, b), do: a == b

  @doc """
  `plugin/<code>: <text> [<key>=<value> ...]`

  Values render as COMPACT JSON, so a value containing a space or a bracket
  cannot break the parse, and a list renders as a JSON array. The bracket
  is absent entirely when no field applies.
  """
  def formaterror(code, text, details) do
    parts =
      detail_order()
      |> Enum.filter(&has(details, &1))
      |> Enum.map(fn k -> "#{k}=#{encode(Map.get(details, k))}" end)

    tail = if [] == parts, do: "", else: " [" <> Enum.join(parts, " ") <> "]"
    "plugin/#{code}: #{text}#{tail}"
  end

  @doc "Throw a section 12 error. One spelling, so every raise site reads the same."
  def fail(code, text, details \\ %{}) do
    raise Voxgig.Station.Plugin.Error,
      code: code,
      text: text,
      details: details,
      message: formaterror(code, text, details)
  end

  @doc """
  The section 12 code of an error, or "" for one this library did not
  raise. The corpus compares by code, so the driver needs one place that
  knows how to read it.
  """
  def codeof(%Voxgig.Station.Plugin.Error{code: code}), do: code
  def codeof(_), do: ""

  def message(%Voxgig.Station.Plugin.Error{message: message}), do: message
  def message(error) when is_exception(error), do: Exception.message(error)
  def message(other), do: inspect(other)

  @exact 9_007_199_254_740_992

  @doc """
  Compact JSON, map keys in sorted order. A number is written as
  `JSON.stringify` writes it.

  Written here rather than in `Json` so that `formaterror` - which every
  module reaches - does not pull the parser in behind it.
  """
  def encode(nil), do: "null"
  def encode(true), do: "true"
  def encode(false), do: "false"

  def encode(value) when is_integer(value) and value <= @exact and -@exact <= value,
    do: Integer.to_string(value)

  # A whole number past 2^53 is written as the double nearest it. It goes
  # through its decimal text: `:erlang.float/1` is a step off for some. One
  # past every double stands for an infinite one.
  def encode(value) when is_integer(value) do
    number_text(String.to_float(Integer.to_string(value) <> ".0"))
  rescue
    ArgumentError -> "null"
  end

  def encode(value) when is_float(value), do: number_text(value)

  def encode(value) when is_binary(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace("\t", "\\t")

    "\"" <> escaped <> "\""
  end

  def encode(value) when is_list(value) do
    "[" <> Enum.map_join(value, ",", &encode/1) <> "]"
  end

  def encode(value) when is_map(value) and not is_struct(value) do
    "{" <> Enum.map_join(keys(value), ",", fn k -> encode(k) <> ":" <> encode(Map.get(value, k)) end) <> "}"
  end

  # A host object published through `exports` (section 11) - the library
  # never inspects one and nothing in the corpus compares one.
  def encode(_), do: "\"(opaque)\""

  # The fewest digits that read back, plain from 1e-6 up to 1e21 and with
  # an exponent outside that. `Float.to_string` has those digits, laid out
  # as 1.0e-7 and 1.0e21.
  defp number_text(value) when value == 0, do: "0"

  defp number_text(value) do
    {mantissa, exp} =
      case String.split(Float.to_string(abs(value)), "e") do
        [mantissa, exp] -> {mantissa, String.to_integer(exp)}
        [mantissa] -> {mantissa, 0}
      end

    {whole, frac} =
      case String.split(mantissa, ".") do
        [whole, frac] -> {whole, frac}
        [whole] -> {whole, ""}
      end

    all = whole <> frac
    digits = String.trim_leading(all, "0")
    point = byte_size(whole) + exp - (byte_size(all) - byte_size(digits))
    digits = String.trim_trailing(digits, "0")
    count = byte_size(digits)
    sign = if value < 0, do: "-", else: ""

    cond do
      count <= point and point <= 21 ->
        sign <> digits <> String.duplicate("0", point - count)

      0 < point and point <= 21 ->
        sign <> binary_part(digits, 0, point) <> "." <> binary_part(digits, point, count - point)

      -6 < point and point <= 0 ->
        sign <> "0." <> String.duplicate("0", -point) <> digits

      true ->
        rest = if 1 < count, do: "." <> binary_part(digits, 1, count - 1), else: ""
        mark = if point < 1, do: "e-", else: "e+"
        sign <> binary_part(digits, 0, 1) <> rest <> mark <> Integer.to_string(abs(point - 1))
    end
  end
end
