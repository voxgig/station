# station.json's shape (design station-declarative-config.md 4.3): defaults
# applied by normalize_config/1, then validate_config/1 at open(), which
# reports every fault in the file at once. struct's validate checks the
# shape; the scan here checks what a shape cannot say, credential values
# above all (5.2). A port of typescript/src/shape.ts.

defmodule Voxgig.Station.Shape do
  @compile {:no_warn_undefined, Voxgig.Struct}

  alias Voxgig.Station.Adapter
  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Error
  alias Voxgig.Station.Json
  alias Voxgig.Station.Ref
  alias Voxgig.Station.Secrets
  alias Voxgig.Struct, as: S

  # `make sync-shape` copies spec/config-shape.json here, as a package
  # carries no spec/.
  @shape_file Path.join(__DIR__, "config-shape.json")
  @external_resource @shape_file
  @shape_text File.read!(@shape_file)
  @shape Json.parse(@shape_text)

  def shape_text, do: @shape_text

  def config_shape, do: @shape

  @profile_defaults [
    {"secrets", %{"providers" => [%{"kind" => "env"}]}},
    {"api", %{}},
    {"sdk", %{}},
    {"feature", %{}}
  ]

  @block_defaults [{"active", true}, {"feature", %{}}]

  def normalize_config(raw) do
    if plainmap?(raw) do
      out = raw |> Map.put_new("station", 1) |> Map.put_new("profiles", %{})

      if plainmap?(out["profiles"]),
        do:
          Map.put(
            out,
            "profiles",
            Map.new(out["profiles"], fn {p, prof} -> {p, normprofile(prof)} end)
          ),
        else: out
    else
      raw
    end
  end

  defp normprofile(prof) do
    if plainmap?(prof) do
      prof = Enum.reduce(@profile_defaults, prof, fn {k, v}, m -> Map.put_new(m, k, v) end)
      secrets = prof["secrets"]

      prof =
        if plainmap?(secrets) and not Map.has_key?(secrets, "providers"),
          do: Map.put(prof, "secrets", Map.put(secrets, "providers", [%{"kind" => "env"}])),
          else: prof

      prof = Map.put(prof, "feature", normfeatures(prof["feature"]))

      Enum.reduce(["api", "sdk"], prof, fn bkey, prof ->
        if plainmap?(prof[bkey]),
          do: Map.put(prof, bkey, Map.new(prof[bkey], fn {ref, b} -> {ref, normblock(b)} end)),
          else: prof
      end)
    else
      prof
    end
  end

  defp normblock(block) do
    if plainmap?(block) do
      block = Enum.reduce(@block_defaults, block, fn {k, v}, m -> Map.put_new(m, k, v) end)
      Map.put(block, "feature", normfeatures(block["feature"]))
    else
      block
    end
  end

  defp normfeatures(f) do
    if plainmap?(f) do
      Map.new(f, fn {name, e} ->
        {name,
         if(plainmap?(e) and not Map.has_key?(e, "active"),
           do: Map.put(e, "active", true),
           else: e
         )}
      end)
    else
      f
    end
  end

  def validate_config(normalized) do
    errs = struct_faults(normalized)

    # The budget check's faults join struct's in the same raise.
    found = scan_config(normalized)

    if [] != errs or [] != found.invalid do
      Error.fail(
        "station_config_invalid",
        Enum.join(errs ++ found.invalid, "; ") <> renamehint(normalized)
      )
    end

    keys = checkkeys(normalized)
    if [] != keys, do: Error.fail("station_instance_api", Enum.join(keys, "; "))

    if [] != found.reserved,
      do: Error.fail("station_feature_reserved", Enum.join(found.reserved, "; "))

    if [] != found.secrets,
      do: Error.fail("station_config_secret", Enum.join(found.secrets, "; "))

    normalized
  end

  # The port declares no struct dependency: the generated SDK beside it
  # carries struct's elixir port, and the tests load a checkout's.
  defp struct_faults(normalized) do
    if not Code.ensure_loaded?(Voxgig.Struct) do
      raise "station: voxgig/struct is not loaded, so station.json cannot be " <>
              "validated; a generated SDK carries it, so open() with a config " <>
              "needs one built into the application"
    end

    errs = S.jt([])
    S.validate(Adapter.to_node(normalized), Adapter.to_node(@shape), S.jm(["errs", errs]))
    Enum.map(Adapter.plain(errs), &to_string/1)
  end

  defp profiles_of(cfg) do
    profiles = if plainmap?(cfg), do: cfg["profiles"], else: nil
    if plainmap?(profiles), do: profiles, else: %{}
  end

  defp sorted(m), do: m |> Map.to_list() |> Enum.sort_by(&elem(&1, 0))

  # An `sdk` key is a canonical ref and an `api` key a name (3.1);
  # any other key could never be reached by the ref an SDK binds under.
  # Sorted, so every port reports the same faults in the same order.
  def checkkeys(cfg) do
    Enum.flat_map(sorted(profiles_of(cfg)), fn {pname, prof} ->
      if plainmap?(prof) do
        where = "profile \"" <> to_string(pname) <> "\" "
        apikeys(where, prof["api"]) ++ sdkkeys(where, prof["sdk"])
      else
        []
      end
    end)
  end

  defp apikeys(where, api) do
    if plainmap?(api) do
      for {key, _} <- sorted(api), not Ref.check_name(key) do
        where <>
          "api \"" <>
          key <> "\": an api block is keyed by a name, and " <> Ref.name_rule() <> " (§3.1)"
      end
    else
      []
    end
  end

  defp sdkkeys(where, sdk) do
    if plainmap?(sdk) do
      Enum.flat_map(sorted(sdk), fn {key, _} ->
        {name, tag, cut} =
          case String.split(key, "$", parts: 2) do
            [name, tag] -> {name, tag, true}
            [name] -> {name, "", false}
          end

        cond do
          not Ref.check_name(name) ->
            [
              where <>
                "sdk \"" <>
                key <>
                "\": invalid instance name \"" <> name <> "\": " <> Ref.name_rule() <> " (§6.1)"
            ]

          cut and "" == tag ->
            [
              where <>
                "sdk \"" <>
                key <>
                "\": an empty tag is written without its `$`, so the key is \"" <>
                name <> "\" (§6.1)"
            ]

          not Ref.check_tag(tag) ->
            [
              where <>
                "sdk \"" <>
                key <>
                "\": invalid instance tag \"" <> tag <> "\": " <> Ref.tag_rule() <> " (§6.1)"
            ]

          true ->
            []
        end
      end)
    else
      []
    end
  end

  defp renamehint(cfg) do
    hit =
      for {p, prof} <- sorted(profiles_of(cfg)), plainmap?(prof), Map.has_key?(prof, "plugin") do
        "profiles." <> to_string(p)
      end

    if [] == hit,
      do: "",
      else:
        "; rename `plugin` to `sdk` in " <>
          Enum.join(hit, ", ") <>
          " - the keys are unchanged, an untagged ref IS an api slug (§3.4)"
  end

  @credential_keys [
    "apikey",
    "auth",
    "authorization",
    "token",
    "secret",
    "password",
    "credential",
    "bearer"
  ]

  @credential_suffix ["_KEY", "_TOKEN", "_SECRET", "_PASSWORD"]

  @run_bound 24

  @budget_keys ["concurrency", "rps"]

  defp scan_config(cfg) do
    found =
      Enum.reduce(sorted(profiles_of(cfg)), %{secrets: [], reserved: [], invalid: []}, fn
        {pname, prof}, found ->
          if plainmap?(prof),
            do: scan_profile("profiles." <> to_string(pname), prof, found),
            else: found
      end)

    Map.new(found, fn {kind, list} -> {kind, Enum.reverse(list)} end)
  end

  defp scan_profile(ppath, prof, found) do
    found = checkfeatures(prof["feature"], ppath <> ".feature", found)

    Enum.reduce(["api", "sdk"], found, fn bkey, found ->
      blocks = prof[bkey]

      if plainmap?(blocks) do
        Enum.reduce(sorted(blocks), found, fn {ref, block}, found ->
          if plainmap?(block),
            do: scan_block(ppath <> "." <> bkey <> "." <> to_string(ref), block, found),
            else: found
        end)
      else
        found
      end
    end)
  end

  # The block's own `secret` holds NAMES, checked here for the whole file
  # at once.
  defp scan_block(bpath, block, found) do
    found =
      if Map.has_key?(block, "secret"),
        do: secretnames(block["secret"], bpath <> ".secret", found),
        else: found

    found =
      if is_binary(block["base"]),
        do: userinfo(block["base"], bpath <> ".base", found),
        else: found

    found = scan(block["options"], bpath <> ".options", found)
    found = checkfeatures(block["feature"], bpath <> ".feature", found)
    checkpolicy(block["policy"], bpath <> ".policy", found)
  end

  # `station` is reserved: station composes its own wrap, and a config that
  # reconfigures it asks for a state the ordering rules cannot express.
  defp checkfeatures(f, path, found) do
    if plainmap?(f) do
      Enum.reduce(sorted(f), found, fn {name, entry}, found ->
        found =
          if "station" == name,
            do:
              add(
                found,
                :reserved,
                path <>
                  ".station is reserved: station composes its own wrap and it " <>
                  "cannot be configured from station.json"
              ),
            else: found

        scan(entry, path <> "." <> to_string(name), found)
      end)
    else
      found
    end
  end

  defp checkpolicy(policy, path, found) do
    budget = if plainmap?(policy), do: policy["budget"], else: nil

    unknown =
      if plainmap?(budget),
        do:
          budget
          |> Map.keys()
          |> Enum.map(&to_string/1)
          |> Enum.sort()
          |> Enum.reject(&(&1 in @budget_keys)),
        else: []

    if [] != unknown,
      do:
        add(
          found,
          :invalid,
          "Unexpected keys at field " <> path <> ".budget: " <> Enum.join(unknown, ", ")
        ),
      else: found
  end

  # Every nested map and list: a credential one level down is the case a
  # top-level scan misses.
  defp scan(node, path, found) when is_list(node) do
    node
    |> Enum.with_index()
    |> Enum.reduce(found, fn {v, i}, found ->
      scan(v, path <> "." <> Integer.to_string(i), found)
    end)
  end

  defp scan(node, path, found) when is_binary(node), do: userinfo(node, path, found)

  defp scan(node, path, found) do
    if plainmap?(node) do
      Enum.reduce(sorted(node), found, fn {k, val}, found ->
        key = to_string(k)
        kpath = path <> "." <> key

        cond do
          "feature" == key ->
            add(
              found,
              :reserved,
              kpath <>
                " is reserved: configure features under the block's own " <>
                "`feature` key, not through `options`"
            )

          "secret" == String.downcase(key) ->
            secretvalue(val, kpath, found)

          credentialkey?(key) ->
            add(
              found,
              :secrets,
              kpath <>
                " is a credential-shaped key: station.json holds secret NAMES, " <>
                "never values (§5.2)"
            )

          true ->
            scan(val, kpath, found)
        end
      end)
    else
      found
    end
  end

  defp credentialkey?(key) do
    low = key |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "")
    tok = Descriptor.envtoken(key)
    low in @credential_keys or Enum.any?(@credential_suffix, &String.ends_with?(tok, &1))
  end

  # One name, or one per credential position.
  defp secretnames(val, path, found) when is_list(val) do
    found =
      if 2 < length(val),
        do:
          add(
            found,
            :invalid,
            path <>
              " lists " <>
              Integer.to_string(length(val)) <>
              " secret names, but an instance has at most two credentials (§5.1)"
          ),
        else: found

    val
    |> Enum.with_index()
    |> Enum.reduce(found, fn {name, i}, found ->
      secretvalue(name, path <> "." <> Integer.to_string(i), found)
    end)
  end

  defp secretnames(val, path, found), do: secretvalue(val, path, found)

  defp secretvalue(val, path, found) do
    cond do
      not is_binary(val) ->
        add(
          found,
          :secrets,
          path <> " must be a secret name (a string), but found " <> kindof(val)
        )

      not Secrets.validname(val) ->
        add(
          found,
          :secrets,
          path <>
            " is not a valid sekreto name, so it cannot be a name and must not " <>
            "be a value: " <> Descriptor.canonical_serialize(val)
        )

      Regex.match?(~r/[A-Za-z0-9]{24,}/, val) ->
        add(
          found,
          :secrets,
          path <>
            " contains an unbroken alphanumeric run of " <>
            Integer.to_string(@run_bound) <>
            " or more characters, which is not a name anybody writes"
        )

      true ->
        found
    end
  end

  # The `proxy` feature makes this concrete:
  # `http://user:pass@proxy.internal:8080`. The userinfo is what precedes
  # the authority's last `@`, as a URL parser reads it.
  defp userinfo(val, path, found) do
    with [_, authority] <- Regex.run(~r/\A[a-zA-Z][a-zA-Z0-9+.\-]*:\/\/([^\/?#]*)/, val),
         {at, _} <- List.last(:binary.matches(authority, "@")),
         true <- at > 0 and ":" != binary_part(authority, 0, at) do
      add(
        found,
        :secrets,
        path <>
          " is a URL carrying userinfo, which puts a credential in the config " <>
          "file; use the proxy feature's `fromEnv` option instead (§8.6)"
      )
    else
      _ -> found
    end
  end

  defp kindof(nil), do: "null"
  defp kindof(v) when is_list(v), do: "list"
  defp kindof(v) when is_integer(v), do: "integer"
  defp kindof(v) when is_float(v), do: if(v == Float.round(v), do: "integer", else: "decimal")
  defp kindof(v) when is_boolean(v), do: "boolean"
  defp kindof(v) when is_function(v), do: "function"
  defp kindof(v) when is_map(v), do: "object"
  defp kindof(_), do: "string"

  defp add(found, kind, msg), do: Map.update!(found, kind, &[msg | &1])

  defp plainmap?(v), do: is_map(v) and not is_struct(v)
end
