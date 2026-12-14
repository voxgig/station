# The joint ref grammar (design station-declarative-config.md 6.1), from
# typescript/src/ref.ts. elixir takes no plugin dependency, so carries
# plugin's checkname and checktag.

defmodule Voxgig.Station.Ref do
  alias Voxgig.Station.Error
  alias Voxgig.Station.Profile

  @name_rule "a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024"
  @tag_rule "a tag uses `[a-zA-Z0-9.~_-]`, max 1024"
  @ref_max 1024

  def name_rule, do: @name_rule
  def tag_rule, do: @tag_rule

  # Both patterns admit ASCII alone, so a byte count is a character count.
  def check_name(name) when is_binary(name) and "" != name do
    byte_size(name) <= @ref_max and Regex.match?(~r/\A[a-zA-Z@][a-zA-Z0-9.~_\-\/]*\z/, name)
  end

  def check_name(_), do: false

  # The empty tag is an ordinary tag: the single-instance case writes none.
  def check_tag(""), do: true

  def check_tag(tag) when is_binary(tag) do
    byte_size(tag) <= @ref_max and Regex.match?(~r/\A[a-zA-Z0-9.~_\-]+\z/, tag)
  end

  def check_tag(_), do: false

  # The registry key of the instance an SDK of `api` binds as: an explicit
  # `instance`, else the api with `as` as its tag, else the api itself.
  def instance_ref(api, fopts \\ nil) do
    case textual(get(fopts, "instance")) do
      nil -> by_tag(api, textual(get(fopts, "as")))
      explicit -> checkref(checkapi(api, explicit))
    end
  end

  # The bare fallback is a name: a `$` in it is invalid, never a tag.
  defp by_tag(api, nil) do
    if not check_name(api) do
      Error.fail(
        "station_instance_api",
        "invalid instance name \"" <> api <> "\": " <> @name_rule <> " (§6.1)"
      )
    end

    api
  end

  defp by_tag(api, as) do
    checkref(if String.contains?(as, "$"), do: checkapi(api, as), else: api <> "$" <> as)
  end

  # The ref nameable before construction; a bare `as` tag needs the api.
  def named_ref(fopts \\ nil) do
    explicit = textual(get(fopts, "instance"))
    as = textual(get(fopts, "as"))

    cond do
      nil != explicit -> checkref(explicit)
      nil != as and String.contains?(as, "$") -> checkref(as)
      true -> nil
    end
  end

  # The empty tag is never kept, so `stripe$` and `stripe` are one key.
  defp checkref(ref) do
    {name, tag} =
      case String.split(ref, "$", parts: 2) do
        [name, tag] -> {name, tag}
        [name] -> {name, ""}
      end

    cond do
      not check_name(name) ->
        Error.fail(
          "station_instance_api",
          "invalid instance name \"" <>
            name <> "\" in ref \"" <> ref <> "\": " <> @name_rule <> " (§6.1)"
        )

      not check_tag(tag) ->
        Error.fail(
          "station_instance_api",
          "invalid instance tag \"" <>
            tag <> "\" in ref \"" <> ref <> "\": " <> @tag_rule <> " (§6.1)"
        )

      "" == tag ->
        name

      true ->
        ref
    end
  end

  defp checkapi(api, ref) do
    named = Profile.refapi(ref)

    if named != api do
      Error.fail(
        "station_instance_api",
        "instance \"" <>
          ref <>
          "\" names api \"" <>
          named <>
          "\", but the SDK passed is api \"" <>
          api <> "\"; `as` is a tag, not a free name (§6.1)"
      )
    end

    ref
  end

  defp textual(v) when is_binary(v) and "" != v, do: v
  defp textual(_), do: nil

  defp get(m, k) when is_map(m) and not is_struct(m), do: Map.get(m, k)
  defp get(_, _), do: nil
end
