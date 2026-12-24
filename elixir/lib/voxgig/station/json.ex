# Minimal JSON parser for station.json (design station.md 3.5).
#
# The library carries its own parser rather than borrowing Jason, Poison,
# or the built-in JSON module (Elixir 1.18+) so it adds no dependency and
# runs on the same Elixir range the generated SDKs declare (~> 1.14) -
# the omni runner's own reasoning, and its parser is the model for this
# one. Its deliberate differences: a number without a fraction or exponent
# parses as an integer, held whole, and one past a double's range as an
# integer past every double; the serializer writes each as the canonical
# writes the double nearest it.
#
# Parses into plain Elixir values: string-keyed maps, lists, binaries,
# integers, floats, booleans and nil.

defmodule Voxgig.Station.Json do
  @past Integer.pow(2, 1024)

  def parse(text) do
    {value, rest} = parse_value(skipws(text))

    case skipws(rest) do
      "" -> value
      trailing -> raise "station: trailing JSON content: #{String.slice(trailing, 0, 20)}"
    end
  end

  defp skipws(<<ch, rest::binary>>) when ch in [?\s, ?\t, ?\n, ?\r], do: skipws(rest)
  defp skipws(text), do: text

  defp parse_value("{" <> rest) do
    case skipws(rest) do
      "}" <> more -> {%{}, more}
      member -> parse_map(member, %{})
    end
  end

  defp parse_value("[" <> rest) do
    case skipws(rest) do
      "]" <> more -> {[], more}
      item -> parse_list(item, [])
    end
  end

  defp parse_value("\"" <> rest), do: parse_string(rest, [])
  defp parse_value("true" <> rest), do: {true, rest}
  defp parse_value("false" <> rest), do: {false, rest}
  defp parse_value("null" <> rest), do: {nil, rest}
  defp parse_value(""), do: raise("station: unexpected end of JSON")
  defp parse_value(text), do: parse_number(text)

  defp parse_map(text, out) do
    {key, rest} =
      case skipws(text) do
        "\"" <> keytext -> parse_string(keytext, [])
        other -> raise "station: expected string key: #{String.slice(other, 0, 20)}"
      end

    rest =
      case skipws(rest) do
        ":" <> after_colon -> after_colon
        other -> raise "station: expected ':': #{String.slice(other, 0, 20)}"
      end

    {value, rest} = parse_value(skipws(rest))
    out = Map.put(out, key, value)

    case skipws(rest) do
      "," <> more -> parse_map(skipws(more), out)
      "}" <> more -> {out, more}
      other -> raise "station: expected ',' or '}': #{String.slice(other, 0, 20)}"
    end
  end

  defp parse_list(text, out) do
    {value, rest} = parse_value(skipws(text))
    out = [value | out]

    case skipws(rest) do
      "," <> more -> parse_list(skipws(more), out)
      "]" <> more -> {Enum.reverse(out), more}
      other -> raise "station: expected ',' or ']': #{String.slice(other, 0, 20)}"
    end
  end

  defp parse_string("\"" <> rest, out),
    do: {out |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  # An escaped pair is one character. A surrogate with no partner has no
  # UTF-8 form and reads as U+FFFD.
  defp parse_string("\\u" <> rest, out) do
    {code, more} =
      with <<hex::binary-size(4), more::binary>> <- rest,
           {:ok, <<code::16>>} <- Base.decode16(hex, case: :mixed) do
        {code, more}
      else
        _ -> raise "station: bad JSON escape [\\u#{String.slice(rest, 0, 4)}]"
      end

    case {code, more} do
      {high, "\\u" <> <<lowhex::binary-size(4), tail::binary>>}
      when high in 0xD800..0xDBFF ->
        case Base.decode16(lowhex, case: :mixed) do
          {:ok, <<low::16>>} when low in 0xDC00..0xDFFF ->
            pair = 0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00)
            parse_string(tail, [<<pair::utf8>> | out])

          _ ->
            parse_string(more, [<<0xFFFD::utf8>> | out])
        end

      {code, _} when code in 0xD800..0xDFFF ->
        parse_string(more, [<<0xFFFD::utf8>> | out])

      _ ->
        parse_string(more, [<<code::utf8>> | out])
    end
  end

  defp parse_string("\\" <> <<escape, rest::binary>>, out) do
    char =
      case escape do
        ?" -> "\""
        ?\\ -> "\\"
        ?/ -> "/"
        ?b -> "\b"
        ?f -> "\f"
        ?n -> "\n"
        ?r -> "\r"
        ?t -> "\t"
        other -> raise "station: bad JSON escape [#{<<other>>}]"
      end

    parse_string(rest, [char | out])
  end

  defp parse_string(<<ch, _::binary>>, _out) when ch < 0x20,
    do: raise("station: control character in JSON string")

  defp parse_string(<<ch::utf8, rest::binary>>, out),
    do: parse_string(rest, [<<ch::utf8>> | out])

  defp parse_string("", _out), do: raise("station: unterminated JSON string")

  # What this leaves of `01` or `1.` cannot follow a value.
  defp parse_number(text) do
    case Regex.run(~r/^-?(?:0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/, text) do
      nil ->
        raise "station: bad JSON value [#{String.slice(text, 0, 20)}]"

      [span] ->
        {String.to_integer(span), rest(text, span)}

      [span | _] ->
        case Float.parse(span) do
          {value, ""} -> {value, rest(text, span)}
          :error -> {past_range(span), rest(text, span)}
        end
    end
  end

  defp rest(text, span),
    do: binary_part(text, byte_size(span), byte_size(text) - byte_size(span))

  # Float.parse refuses a number past a double's range, which JSON.parse
  # reads as infinity and no BEAM float holds.
  defp past_range("-" <> _), do: -@past
  defp past_range(_), do: @past
end
