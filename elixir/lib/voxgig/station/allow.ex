# The allowlist, as station enforces it (design station.md 16, the `allow`
# corpus section): the keys a generated SDK checks against its own
# `allow.op`.
#
# A port of typescript/src/allow.ts, which is canonical. An operation is a
# plain map, `entity`, `name` and `action`; Voxgig.Station.Adapter.op_of/1
# reads one off an SDK's context.

defmodule Voxgig.Station.Allow do
  alias Voxgig.Station.Error

  @raw ["direct", "graphql"]

  def allow_check(policy, op, method) do
    cond do
      not is_map(policy) or is_struct(policy) ->
        "ok"

      nil != op and is_list(policy["op"]) and not admits?(policy["op"], op_keys(op)) ->
        "station_op_allow"

      nil != method and is_list(policy["method"]) and not admits?(policy["method"], [method]) ->
        "station_method_allow"

      true ->
        "ok"
    end
  end

  # The keys an operation is admitted by, most specific first. Raw access
  # is admitted by its own name alone.
  def op_keys(op) do
    entity = op["entity"]
    name = op["name"]

    if nil == entity and name in @raw do
      [name]
    else
      keys =
        if nil == entity do
          []
        else
          base = entity <> "." <> name
          if nil == op["action"], do: [base], else: [base <> ":" <> op["action"], base]
        end

      keys ++ [name, "*"]
    end
  end

  def allow_refusal("station_op_allow" = code, plugin, op, _method) do
    Error.new(
      code,
      "operation \"" <>
        hd(op_keys(op)) <> "\" denied by the allow.op policy of plugin \"" <> plugin <> "\""
    )
  end

  def allow_refusal(code, plugin, _op, method) do
    Error.new(
      code,
      "method \"" <>
        String.upcase(to_string(method)) <>
        "\" denied by the allow.method policy of plugin \"" <> plugin <> "\""
    )
  end

  defp admits?(list, keys) do
    admitted =
      for entry <- list, is_binary(entry), entry = String.upcase(String.trim(entry)), "" != entry,
        do: entry

    Enum.any?(keys, &(String.upcase(&1) in admitted))
  end
end
