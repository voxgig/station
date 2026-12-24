# The descriptor is a VIEW over the embedded config every generated SDK
# carries, never a second model (design station.md 4). This module holds
# the identity grammar (envtoken/secretname), the normalizer (with the
# legacy-config sentinels), and the canonical serializer whose bytes every
# port must reproduce.
#
# A port of typescript/src/descriptor.ts, which is canonical. All values
# here are plain Elixir data - string-keyed maps, lists, scalars - the
# same shapes the conformance corpus speaks; nothing in this module knows
# about the SDKs' struct nodes (Voxgig.Station.Adapter converts).

defmodule Voxgig.Station.Descriptor do
  alias Voxgig.Station.{Attach, Error, Secrets}

  # The ONLY way to build an env-var token in station, mirroring sdkgen's
  # packageMeta envToken exactly: 'gnarly-pets' -> 'GNARLY_PETS'. The
  # `secretname` corpus section pins the round-trip against sekreto's
  # envkey() and sdkgen's envName() - the one place three grammars meet.
  def envtoken(name) do
    to_string(name || "")
    |> String.upcase()
    |> then(&Regex.replace(~r/[^A-Z0-9]+/u, &1, "_"))
    |> then(&Regex.replace(~r/^_+|_+$/, &1, ""))
  end

  # The default sekreto name for a plugin (design station.md 5.1):
  # envtoken(slug) lowercased, plus '.apikey', or '.secret' for a second
  # credential. sekreto's envkey() then yields exactly the env var the SDK's
  # README documents: gnarly_pets.apikey -> GNARLY_PETS_APIKEY. omni reads
  # every number as a float, so the index compares by value.
  def secretname_default(slug, index \\ nil) do
    String.downcase(envtoken(slug)) <> if(1 == index, do: ".secret", else: ".apikey")
  end

  # A block's `secret` names credentials by position; a string is a list of one.
  def written_secret(secret, index) do
    name =
      cond do
        is_list(secret) -> Enum.at(secret, index)
        0 == index -> secret
        true -> nil
      end

    if is_binary(name) and "" != name, do: name, else: nil
  end

  @secret_ordinals ["first", "second"]

  def secret_ordinals, do: @secret_ordinals

  # A profile's `secret` and the station feature's option are checked alike:
  # one name, or a list of at most two, each a name sekreto accepts.
  def check_secret(secret, where) when is_list(secret) do
    if length(@secret_ordinals) < length(secret) do
      Error.fail(
        "station_config_invalid",
        where <>
          "secret lists " <>
          Integer.to_string(length(secret)) <>
          " secret names, but an instance has at most two credentials (§5.1)"
      )
    end

    secret
    |> Enum.zip(@secret_ordinals)
    |> Enum.each(fn {name, ordinal} ->
      if not Secrets.validname(name) do
        Error.fail(
          "station_secret_name",
          where <> ordinal <> " secret name rejected by sekreto: " <> canonical_serialize(name)
        )
      end
    end)
  end

  def check_secret(secret, where) do
    if not Secrets.validname(secret) do
      Error.fail(
        "station_secret_name",
        where <> "secret name rejected by sekreto: " <> canonical_serialize(secret)
      )
    end
  end

  # The station feature's own `secret` option: unset when nil or '', its
  # default, and otherwise checked, since the SDK passes any value through.
  def secret_option(_ref, option) when option in [nil, ""], do: nil

  def secret_option(ref, option) do
    check_secret(
      option,
      "instance \"" <> to_string(ref) <> "\" feature \"station\" option \"secret\": "
    )
    option
  end

  # The option replaces the block's whole wherever it is set.
  def secretname_of(ref, index, secret \\ nil, option \\ nil) do
    governing =
      case secret_option(ref, option) do
        nil -> secret
        set -> set
      end

    written_secret(governing, index) || secretname_default(ref, index)
  end

  # Best-effort slug from a camel name, for SDKs whose embedded config
  # predates main.slug (design station.md 4 legacy sentinels). The hyphen
  # caveat is real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT
  # 'voxgig-solardemo' - callers surface a warning event when this path is
  # taken.
  defp legacy_slug(name), do: String.downcase(to_string(name || ""))

  # Normalize a generated SDK's embedded config into descriptor v1
  # (design station.md 4). The config is the one every SDK carries
  # (Config main/feature/options/entity) as a plain string-keyed map; the
  # descriptor is a VIEW over it. Returns {descriptor, warnings}.
  def normalize(config, active_features \\ nil) do
    main = mmap(mget(config, "main"))
    options = mmap(mget(config, "options"))

    name = text_or_none(main["name"])

    {slug, warnings} =
      case text(main["slug"], "") do
        s when s != "" ->
          {s, []}

        _ ->
          s = legacy_slug(name)

          {s,
           [
             "descriptor: legacy config has no main.slug; derived \"" <>
               s <> "\" from the camel name - hyphens in the original name are lost"
           ]}
      end

    version = text(main["version"], "0.0.0")
    target = text(main["target"], "unknown")

    svr =
      case mmap(options["server"]) do
        %{"variable" => variable} when is_map(variable) and not is_struct(variable) -> variable
        server -> server
      end

    server =
      svr
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.sort()
      |> Enum.map(fn k -> %{"name" => k, "value" => Attach.js_string(svr[k])} end)

    auth = auth_of(config, options["auth"], slug)

    entities =
      mmap(mget(config, "entity"))
      |> Map.new(fn {ename, e} -> {to_string(ename), entity_view(mmap(e))} end)

    factive = mmap(active_features)
    fdefs = mmap(mget(config, "feature"))

    features =
      fdefs
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.sort()
      |> Enum.map(fn fname -> feature_row(fname, mmap(fdefs[fname]), factive) end)

    descriptor = %{
      "station" => 1,
      "name" => name,
      "slug" => slug,
      "envtoken" => envtoken(slug),
      "version" => version,
      "target" => target,
      "base" => text_or_none(options["base"]),
      "server" => server,
      "auth" => auth,
      "entities" => entities,
      "features" => features
    }

    {descriptor, warnings}
  end

  # sdkgen writes `auth.name` and `auth.in` only where they differ from a
  # header named Authorization, and its newer configs `in` on the scheme alone.
  defp auth_of(config, given, slug) do
    opts = mmap(given)
    active = nil != given and false != opts["active"]

    auth = %{
      "active" => active,
      "prefix" => text_or_none(opts["prefix"]),
      "secretname" => secretname_default(slug),
      "credential" => []
    }

    if active do
      primary = primary_scheme(config)
      where = if nonempty?(opts["in"]), do: opts["in"], else: mget(mget(primary, "auth"), "in")
      kind = credential_kind(mget(primary, "kind"), opts, where)
      needs = mget(config, "needs")

      options =
        cond do
          is_list(needs) and [] != needs -> needs |> Enum.take(2) |> Enum.map(&Attach.js_string/1)
          "basic" == kind -> ["apikey", "secret"]
          true -> ["apikey"]
        end

      credential =
        options
        |> Enum.with_index()
        |> Enum.map(fn {option, i} ->
          %{"option" => option, "secretname" => secretname_default(slug, i)}
        end)

      auth
      |> put_nonempty("name", opts["name"])
      |> put_nonempty("in", where)
      |> Map.merge(%{"kind" => kind, "credential" => credential})
    else
      auth
    end
  end

  # The scheme whose `needs` are the config's, else the first.
  defp primary_scheme(config) do
    schemes = for s <- listv(mget(config, "schemes")), is_map(s) and not is_struct(s), do: s
    needs = mget(config, "needs")
    Enum.find(schemes, &(is_list(&1["needs"]) and &1["needs"] == needs)) || List.first(schemes)
  end

  defp credential_kind(declared, _opts, _where) when declared in ["apikey", "bearer", "basic", "hmac"],
    do: declared

  defp credential_kind(_declared, opts, where) do
    cond do
      true == opts["basic"] -> "basic"
      "bearer" == String.downcase(text_or_none(opts["prefix"])) and where in [nil, "header"] -> "bearer"
      true -> "apikey"
    end
  end

  defp put_nonempty(map, key, value),
    do: if(nonempty?(value), do: Map.put(map, key, value), else: map)

  # station.md 7.4: each row carries the feature's declared schema and
  # its transport role.
  defp feature_row(fname, fdef, factive) do
    row = %{"name" => fname, "active" => true == mget(mmap(factive[fname]), "active")}

    row =
      Enum.reduce(["options", "optspec"], row, fn key, acc ->
        case fdef[key] do
          m when is_map(m) and not is_struct(m) -> Map.put(acc, key, m)
          _ -> acc
        end
      end)

    row = if is_boolean(fdef["strict"]), do: Map.put(row, "strict", fdef["strict"]), else: row

    case text(fdef["transport"], "") do
      "" -> row
      transport -> Map.put(row, "transport", transport)
    end
  end

  defp text(nil, alt), do: alt
  defp text(v, _alt), do: Attach.js_string(v)

  # The text of a field for which 0 and false are none.
  defp text_or_none(v) when v in [nil, false] or v == 0, do: ""
  defp text_or_none(v), do: Attach.js_string(v)

  defp entity_view(e) do
    fields =
      listv(e["fields"])
      |> Enum.reduce(%{}, fn f, acc ->
        f = mmap(f)

        if nil != f["name"] do
          kind = if nonempty?(f["kind"]), do: f["kind"], else: kind_of(f["type"])
          field = %{"kind" => kind}
          field = if true == f["req"], do: Map.put(field, "req", true), else: field
          Map.put(acc, Attach.js_string(f["name"]), field)
        else
          acc
        end
      end)

    opdefs = mmap(e["op"])

    ops =
      opdefs
      |> Map.new(fn {opname, op} ->
        points =
          listv(mget(mmap(op), "points"))
          |> Enum.reject(&is_nil/1)
          |> Enum.map(fn p ->
            p = mmap(p)

            params =
              listv(p["parts"])
              |> Enum.map(&param_of/1)
              |> Enum.reject(&is_nil/1)

            orig = text_or_none(p["orig"])

            point = %{
              "method" => text_or_none(p["method"]),
              "path" => if("" == orig, do: text_or_none(p["path"]), else: orig),
              "params" => params
            }

            if nil != p["select"], do: Map.put(point, "select", p["select"]), else: point
          end)

        {to_string(opname), %{"points" => points}}
      end)

    %{"fields" => fields, "ops" => ops}
  end

  # Canonical serialization (design station.md 4): UTF-8, object keys
  # sorted bytewise, no insignificant whitespace, minimal JSON escaping.
  # The proxy dedupes registrations by a hash of this, so every language
  # must produce identical bytes - the `canonical-serialize` corpus
  # section carries the adversarial cases.
  #
  # Elixir binary comparison IS a bytewise comparison, so a plain sort of
  # the (string) keys gives the pinned order; a number renders as
  # JSON.stringify writes the double nearest it.
  def canonical_serialize(value) do
    cond do
      is_nil(value) ->
        "null"

      is_boolean(value) ->
        if value, do: "true", else: "false"

      is_number(value) ->
        Attach.json_number(value)

      is_binary(value) ->
        json_string(value)

      is_list(value) ->
        "[" <> Enum.map_join(value, ",", &canonical_serialize/1) <> "]"

      is_map(value) and not is_struct(value) ->
        keys = value |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()

        "{" <>
          Enum.map_join(keys, ",", fn k ->
            json_string(k) <> ":" <> canonical_serialize(mget(value, k))
          end) <> "}"

      # Elixir-side superset for opaque terms the wire never carries:
      # atoms render as their string, anything else as null (the ts
      # reference's fallthrough).
      is_atom(value) ->
        json_string(Atom.to_string(value))

      true ->
        "null"
    end
  end

  defp json_string(s) do
    inner =
      for <<c::utf8 <- Attach.lossy_text(s)>>, into: "" do
        case c do
          ?" -> "\\\""
          ?\\ -> "\\\\"
          8 -> "\\b"
          12 -> "\\f"
          10 -> "\\n"
          13 -> "\\r"
          9 -> "\\t"
          c when c < 0x20 -> "\\u" <> hex4(c)
          _ -> <<c::utf8>>
        end
      end

    "\"" <> inner <> "\""
  end

  defp hex4(c) do
    c |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0")
  end

  # -- small plain-data guards (nil-tolerant reads over untyped input) --

  defp mget(m, k) when is_map(m), do: Map.get(m, k)
  defp mget(_, _), do: nil

  defp mmap(v) when is_map(v) and not is_struct(v), do: v
  defp mmap(_), do: %{}

  defp listv(v) when is_list(v), do: v
  defp listv(_), do: []

  defp nonempty?(v), do: is_binary(v) and v != ""

  # A path parameter is written `:name`, or `{name}` as sdkgen writes it.
  defp param_of(":" <> name), do: name

  defp param_of("{" <> rest) do
    if String.ends_with?(rest, "}"), do: binary_part(rest, 0, byte_size(rest) - 1), else: nil
  end

  defp param_of(_), do: nil

  # A type is a backticked struct sentinel, or a `$ONE` list of them.
  defp kind_of("`$" <> rest = type) do
    if String.ends_with?(rest, "`"), do: binary_part(rest, 0, byte_size(rest) - 1), else: type
  end

  defp kind_of(type) when is_binary(type), do: type

  defp kind_of(["`$ONE`", members]) when is_list(members),
    do: Enum.map_join(members, "|", &kind_of/1)

  defp kind_of(_), do: ""

  # Convenience: the sekreto env key of this plugin's default secret name
  # (used by remediation messages; the mapping itself lives in Secrets).
  def envkey(name, prefix \\ ""), do: Secrets.envkey(name, prefix)
end
