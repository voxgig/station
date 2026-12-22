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

  defp parse_value("{" <> rest), do: parse_map(skipws(rest), %{})
  defp parse_value("[" <> rest), do: parse_list(skipws(rest), [])
  defp parse_value("\"" <> rest), do: parse_string(rest, [])
  defp parse_value("true" <> rest), do: {true, rest}
  defp parse_value("false" <> rest), do: {false, rest}
  defp parse_value("null" <> rest), do: {nil, rest}
  defp parse_value(""), do: raise("station: unexpected end of JSON")
  defp parse_value(text), do: parse_number(text)

  defp parse_map("}" <> rest, out), do: {out, rest}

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

  defp parse_list("]" <> rest, out), do: {Enum.reverse(out), rest}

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

  # An escaped pair is one character. A lone surrogate has no UTF-8 form
  # and raises here; the config reader refuses one before it gets here.
  defp parse_string("\\u" <> rest, out) do
    <<hex::binary-size(4), more::binary>> = rest
    {code, ""} = Integer.parse(hex, 16)

    case {code, more} do
      {high, "\\u" <> <<lowhex::binary-size(4), tail::binary>>}
      when high in 0xD800..0xDBFF ->
        case Integer.parse(lowhex, 16) do
          {low, ""} when low in 0xDC00..0xDFFF ->
            pair = 0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00)
            parse_string(tail, [<<pair::utf8>> | out])

          _ ->
            parse_string(more, [<<code::utf8>> | out])
        end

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

  defp parse_string(<<ch::utf8, rest::binary>>, out),
    do: parse_string(rest, [<<ch::utf8>> | out])

  defp parse_string("", _out), do: raise("station: unterminated JSON string")

  defp parse_number(text) do
    {span, rest} = take_number(text, [])
    span = span |> Enum.reverse() |> IO.iodata_to_binary()

    if String.contains?(span, ".") or String.contains?(span, "e") or
         String.contains?(span, "E") do
      case Float.parse(span) do
        {value, ""} -> {value, rest}
        :error -> {past_range(span), rest}
        _ -> raise "station: bad JSON number [#{span}]"
      end
    else
      case Integer.parse(span) do
        {value, ""} -> {value, rest}
        _ -> raise "station: bad JSON number [#{span}]"
      end
    end
  end

  defp take_number(<<ch, rest::binary>>, out)
       when ch in ?0..?9 or ch in [?-, ?+, ?., ?e, ?E],
       do: take_number(rest, [<<ch>> | out])

  defp take_number(text, out), do: {out, text}

  # Float.parse refuses a number past a double's range, which JSON.parse
  # reads as infinity and no BEAM float holds.
  defp past_range(span) do
    unless Regex.match?(~r/^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$/, span),
      do: raise("station: bad JSON number [#{span}]")

    if String.starts_with?(span, "-"), do: -@past, else: @past
  end
end
