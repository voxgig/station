# voxgig/station - one control surface for outbound integrations.
#
# The station library core, solo mode (design D1): fully functional
# in-process with no other component running. The proxy (D2) is a
# deferred amplifier - `require` therefore fails on the operation path
# (design station.md 2.1/14), and `auto` degrades to solo with one
# warning event.
#
# A port of typescript/src/Station.ts, which is canonical, split along
# the Elixir seam the generated SDKs force: everything in THIS module and
# its pure siblings (Descriptor/Profile/Secrets/Events/Error/Json) is
# plain Elixir data and compiles and unit-tests with no SDK present;
# everything that touches the SDKs' Voxgig.Struct nodes lives in
# Voxgig.Station.Adapter, which resolves the vendored struct module at
# runtime inside a generated SDK.
#
# STATE. A station instance is a tagged reference `{:station, id}` whose
# state lives in a public named ETS table: hooks are synchronous closures
# run in whatever process performed the operation, so instance state must
# be mutable and reference-stable across processes with no server
# round-trip. A process of its own holds the table, so a station outlives
# the process that made it. That process ends when the application of the
# first station's maker stops, and every station with it. A dead handle
# raises on use; current() treats a dead ambient instance as "no station
# open", which per design station.md 3.1 makes bound features inert no-ops
# rather than failures.
#
# SECRETS. The broker resolves through the `Sekreto` a generated SDK
# carries for its own `secrets` feature, and is env-only without it
# (design station.md 2.2) - see Voxgig.Station.Secrets.

defmodule Voxgig.Station do
  alias Voxgig.Station.Adapter
  alias Voxgig.Station.Allow
  alias Voxgig.Station.Attach
  alias Voxgig.Station.Construct
  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Error
  alias Voxgig.Station.Events
  alias Voxgig.Station.Factory
  alias Voxgig.Station.Feature
  alias Voxgig.Station.Profile
  alias Voxgig.Station.ProxyLink
  alias Voxgig.Station.Secrets
  alias Voxgig.Station.Shape

  @table :voxgig_station_state
  @ambient_key {__MODULE__, :ambient}

  # --- ambient instance (design station.md 10.2) ---

  # open() is the idempotent process-wide singleton; a second open() with
  # conflicting options is an error; new/1 stays isolated for tests and
  # multi-tenant hosts. open() is non-blocking - solo involves no
  # network, and the deferred proxy probe must never change that.
  def open(opts \\ nil) do
    key = opts_key(opts)

    case ambient() do
      nil ->
        station = new(opts)
        :persistent_term.put(@ambient_key, {station, key})
        station

      {station, ^key} ->
        station

      {_station, _other} ->
        Error.fail(
          "station_open_conflict",
          "Station.open() was already called with different options"
        )
    end
  end

  # The ambient instance, or nil - never creates one. The generated
  # station feature binds through this when no explicit handle rides its
  # options (design station.md 3.1: binding is never implicit; only
  # open() creates the ambient instance). A dead handle reads as "no
  # station open".
  def current do
    case ambient() do
      nil -> nil
      {station, _key} -> station
    end
  end

  # Test seam: drop the ambient instance.
  def reset do
    :persistent_term.erase(@ambient_key)
    nil
  end

  defp ambient do
    case :persistent_term.get(@ambient_key, nil) do
      nil ->
        nil

      {station, key} ->
        if alive?(station), do: {station, key}, else: nil
    end
  end

  defp opts_key(opts) do
    Descriptor.canonical_serialize(normalize_opts(opts))
  end

  # --- construction ---

  def new(opts \\ nil) do
    ensure_table()
    o = normalize_opts(opts)

    config =
      if Map.has_key?(o, "config"), do: o["config"], else: Profile.load_config(o["folder"])

    if nil != config, do: Shape.validate_config(Shape.normalize_config(config))

    profile = Profile.resolve(config, Profile.select(o["profile"]))
    broker = Secrets.broker(profile["providers"], o["plugins"] || [])
    proxy = if nil != o["proxy"], do: o["proxy"], else: "auto"
    require = "require" == proxy

    state = %{
      ver: 0,
      opts: o,
      raw: config,
      profile: profile,
      proxy_mode: if(proxy in ["off", "require"], do: proxy, else: "auto"),
      link: nil,
      link_status: nil,
      warned: MapSet.new(),
      closed: false,
      registry: %{},
      order: [],
      clients: %{},
      alias_of: %{},
      descriptors: %{},
      broker: broker,
      buffer: Events.buffer()
    }

    id = :erlang.unique_integer([:positive, :monotonic])
    station = {:station, id}
    :ets.insert(@table, {id, state})

    # The probe runs in the background (station.md 2.1); absence degrades to
    # solo with a warning naming the cause (station.md 14), and `require`
    # fails each operation instead.
    warn = fn cause ->
      emit(station, %{
        "t" => now_ms(),
        "kind" => "station",
        "meta" => %{
          "warn" =>
            if(require,
              do:
                "proxy not attached (" <>
                  cause <> "); every operation fails station_no_proxy until it is",
              else: "proxy absent (" <> cause <> "); running solo"
            )
        }
      })
    end

    root = Path.expand(o["folder"] || File.cwd!())
    owner = :ets.info(@table, :owner)
    link = if is_pid(owner), do: ProxyLink.start(proxy, warn, Attach.app_name(root), owner)
    update!(station, &%{&1 | link: link})

    # Env-only honesty (design station.md 2.2): a chain naming stores
    # this station has no sekreto for is SAID, at construction, not
    # discovered at first request.
    case Secrets.unsupported_kinds(broker) do
      [] ->
        :ok

      kinds ->
        emit(station, %{
          "t" => now_ms(),
          "kind" => "station",
          "meta" => %{
            "warn" =>
              "sekreto is not loaded: provider kind(s) " <>
                Enum.join(kinds, ", ") <>
                " are unavailable in solo mode - secrets are env-only " <>
                "(§2.2), and resolution reaching such a provider " <>
                "fails rather than falling through. A generated SDK " <>
                "carries sekreto with its `secrets` feature"
          }
        })
    end

    warn_packages(station, profile)
    station
  end

  # `package` stays in the grammar, so one config serves a polyglot fleet,
  # and this port says once per api at open that it ignores it.
  defp warn_packages(station, profile) do
    blocks = Map.merge(mapof(profile["api"]), mapof(profile["sdk"]))

    blocks
    |> Map.keys()
    |> Enum.sort()
    |> Enum.filter(fn ref -> textual?(mapof(blocks[ref])["package"]) end)
    |> Enum.map(&Profile.refapi/1)
    |> Enum.uniq()
    |> Enum.each(fn api ->
      emit(station, %{
        "t" => now_ms(),
        "kind" => "station",
        "plugin" => api,
        "api" => api,
        "meta" => %{
          "warn" =>
            "`package` is not honoured in the Elixir port: Mix compiles a " <>
              "dependency in, with nothing to load by package name. api \"" <>
              api <>
              "\" must arrive by Station.provide (§6.3); everything else in " <>
              "this config still applies"
        }
      })
    end)
  end

  defp normalize_opts(nil), do: %{}

  defp normalize_opts(opts) when is_map(opts) and not is_struct(opts) do
    Map.new(opts, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_opts(opts) when is_list(opts) do
    Map.new(opts, fn {k, v} -> {to_string(k), v} end)
  end

  # --- binding forms (design station.md 3.1) ---
  #
  # For Elixir the PRIMARY form is the inverted binding: the generated
  # SDKs are functional (client = ProjectName.new(options)), so
  # options/3 builds the options node every generated constructor already
  # accepts. connect/adopt are the same construction as sugar - module
  # names are first-class, so `connect(st, Solardemo)` is natural - and
  # additionally ride the library's carried adapter on options.extend so
  # they work on SDKs generated WITHOUT the station feature (the retrofit
  # path). Construction takes every credential out of the options it hands
  # the SDK (design station.md 3.6). Node building lives in
  # Voxgig.Station.Adapter.

  def connect(station, sdk_module, opts \\ nil), do: construct(station, sdk_module, opts)

  def adopt(station, sdk_module, opts \\ nil), do: construct(station, sdk_module, opts)

  defp construct(station, sdk_module, opts) do
    if closed?(station) do
      Error.fail("station_no_plugin", "station is closed")
    end

    given = Adapter.plain_options(opts)
    names = names_of(given, nil)
    ref = named_ref(given, names)
    client = sdk_module.new(assemble(station, ref, names, given, true))
    if nil == ref, do: warn_unapplied(station, client, given)
    client
  end

  # Design 3.6: what a construction path hands the SDK's constructor. The
  # values it takes out wait, in the activation entry's handle, for the
  # registration that names them.
  defp assemble(station, ref, names, given, carry) do
    merged = if nil == ref, do: given, else: Profile.instance_options(block_for(station, ref), given)
    auth = if nil != ref, do: factory_auth(Profile.refapi(ref))
    placeholder = if nil == ref, do: "", else: Secrets.placeholder_for(ref)

    {options, calleropts, taken} =
      Construct.strip(auth, nil != auth, Map.drop(merged, ["as", "instance"]), placeholder)

    handle = Adapter.handle(station, %{taken: taken, named: nil != ref})
    own = Map.merge(%{"active" => true, "station" => handle, "calleropts" => calleropts}, names)
    Adapter.assembled(Map.put(options, "feature", with_station(options["feature"], own)), carry)
  end

  defp factory_auth(api) do
    case Factory.factory_for(api) do
      nil -> nil
      entry -> entry.descriptor["auth"]
    end
  end

  # `as` and `instance` are station's own: they ride the feature entry,
  # never the SDK's options, which a generated SDK checks as closed.
  defp names_of(given, name) do
    names = for key <- ["as", "instance"], nil != given[key], into: %{}, do: {key, given[key]}
    if nil == name, do: names, else: Map.put(names, "instance", name)
  end

  # The ref a caller names before construction: an explicit instance, or
  # an `as` that is a full ref. A bare tag needs the SDK's api, so not.
  defp named_ref(given, names),
    do: Voxgig.Station.Ref.named_ref(Map.merge(station_of(given["feature"]), names))

  defp station_of(feature) when is_list(feature) do
    case Enum.find(feature, &(is_map(&1) and "station" == &1["name"])) do
      nil -> %{}
      own -> Map.delete(own, "name")
    end
  end

  defp station_of(feature), do: mapof(mapof(feature)["station"])

  # A list is init order as given, so station takes its pinned place itself.
  defp with_station(feature, own) when is_list(feature) do
    rest = Enum.reject(feature, &(is_map(&1) and "station" == &1["name"]))
    at = (Enum.find_index(rest, &(is_map(&1) and "test" == &1["name"])) || -1) + 1
    List.insert_at(rest, at, Map.merge(%{"name" => "station"}, Map.merge(station_of(feature), own)))
  end

  defp with_station(feature, own),
    do: Map.put(mapof(feature), "station", Map.merge(station_of(feature), own))

  # An unnamed connect learns its api from the SDK's config during
  # construction: too late for the block's options or base to reach the SDK.
  defp warn_unapplied(station, client, given) do
    entry = bound_entry(station, client)
    block = if nil != entry, do: block_for(station, entry.name)

    missed =
      if is_map(block) do
        declared = block["options"] |> mapof() |> Map.keys() |> Enum.map(&to_string/1)
        Enum.filter(declared ++ if(nil == block["base"], do: [], else: ["base"]), &(nil == given[&1]))
      else
        []
      end

    if [] != missed do
      emit(station, %{
        "t" => now_ms(),
        "kind" => "station",
        "plugin" => entry.name,
        "api" => entry.api,
        "meta" => %{
          "warn" =>
            "instance \"" <>
              entry.name <>
              "\" declares options [" <>
              Enum.join(Enum.sort(missed), ", ") <>
              "] that reach the SDK only when the instance is named before " <>
              "construction; pass { instance: \"" <> entry.name <> "\" }"
        }
      })
    end
  end

  # Inverted binding: the options node a generated constructor already
  # accepts. `options(st, "name", extra)` names the instance, which takes
  # its block's options and base under the caller's (3.5).
  def options(station, name_or_extra \\ nil, extra \\ nil)

  def options(station, name, extra) when is_binary(name), do: inverted(station, name, extra)

  def options(station, extra, nil), do: inverted(station, nil, extra)

  defp inverted(station, name, extra) do
    given = Adapter.plain_options(extra)
    names = names_of(given, name)
    assemble(station, named_ref(given, names), names, given, false)
  end

  # --- registration (design station.md 3 item 1, called by the adapter) ---

  # The registry entry whose client IS this term, or nil. Used by
  # feature_binding for idempotency: connect/adopt activate the station
  # entry AND ride the carried adapter on extend, so on an SDK whose
  # generated feature factory carries a real station feature the same
  # construction reaches feature_binding twice - the second arrival must
  # no-op, while a genuinely second client of the same SDK still fails
  # register's slug check (design station.md 10.2). Struct client handles
  # are tagged references, so plain equality is identity.
  @doc false
  def bound_entry(station, client) do
    state = state!(station)

    Enum.find_value(state.order, fn name ->
      entry = state.registry[name]
      if nil != client and entry.client == client, do: entry, else: nil
    end)
  end

  # `ident` carries the station entry's `as`, `instance`, `secret` and
  # handle: an instance named before construction registers under its ref
  # (design 7.5), and a bare binding under the descriptor's slug. `options`
  # are the SDK's own, which registration reads and never writes.
  @doc false
  def register(station, client, config, ident, options \\ %{}) do
    {descriptor, warnings} = describe(station, config)
    state = state!(station)
    api = descriptor["slug"]
    name = Voxgig.Station.Ref.instance_ref(api, ident)

    if Map.has_key?(state.registry, name) do
      Error.fail(
        "station_bound_twice",
        "instance \"" <>
          name <> "\" is already registered; binding one client twice is an error (§10.2)"
      )
    end

    declared = declared_ref(state, name)
    block = Profile.block_of(state.profile, declared)
    option = Descriptor.secret_option(declared, mapof(ident)["secret"])
    auth = descriptor["auth"]
    options = mapof(options)
    rung = Construct.rung_of(auth, Construct.switched_off(options), mapof(block)["resolve"])

    secretnames =
      if "none" == rung,
        do: [],
        else:
          auth["credential"]
          |> Enum.with_index()
          |> Enum.map(fn {_, i} ->
            Descriptor.secretname_of(declared, i, mapof(block)["secret"], option)
          end)

    binding = %{
      plugin: name,
      api: api,
      placeholder: if("none" == rung, do: nil, else: Secrets.placeholder_for(name)),
      secretname: List.first(secretnames),
      rung: rung
    }

    entry = %{
      name: name,
      api: api,
      descriptor: descriptor,
      rung: rung,
      client: client,
      warnings: warnings,
      secretname: List.first(secretnames),
      secretnames: secretnames,
      place: Construct.place_of(auth, options, rung)
    }

    update!(station, &%{&1 | registry: Map.put(&1.registry, name, entry), order: &1.order ++ [name]})
    if nil != state.link, do: ProxyLink.bind(state.link, name, descriptor, declared)

    Enum.each(warnings, &warn(station, name, api, &1))
    settle_credentials(station, name, api, auth, options, rung, ident)

    emit(station, %{
      "t" => now_ms(),
      "kind" => "construct",
      "plugin" => name,
      "api" => api,
      "meta" => %{
        "name" => descriptor["name"],
        "version" => descriptor["version"],
        "rung" => rung
      }
    })

    {binding, block}
  end

  defp warn(station, name, api, text),
    do: emit(station, %{"t" => now_ms(), "kind" => "station", "plugin" => name, "api" => api, "meta" => %{"warn" => text}})

  # What construction took out, now that the instance is known, and what
  # the SDK's options still hold: one warning for each (design 3.6).
  defp settle_credentials(station, name, api, auth, options, rung, ident) do
    pending = Adapter.pending_of(mapof(ident)["station"])
    taken = if nil == pending, do: %{}, else: pending.taken
    {hoisted, dropped, kept} = Construct.classify(auth, taken, options, Secrets.placeholder_for(name), rung)
    ids = Construct.credential_options(auth)
    took = hoisted |> Map.keys() |> Enum.sort()

    Enum.each(took, &hoist(station, name, hoisted[&1], Enum.find_index(ids, fn id -> id == &1 end)))

    if [] != took do
      warn(
        station,
        name,
        api,
        "a resident credential [" <>
          Enum.join(took, ", ") <>
          "] was hoisted out of the SDK's options into the broker, for instance \"" <>
          name <>
          "\", which places it on each request; prefer configuring the secret name " <>
          "and letting sekreto resolve it"
      )
    end

    Enum.each(kept, &hold(station, Attach.js_string(Construct.option_value(options, &1))))

    # The SDK sends a Basic pair it keeps as one value, which neither half matches.
    kept_at = fn index ->
      id = Enum.at(ids, index)
      if nil != id and id in kept, do: Attach.js_string(Construct.option_value(options, id))
    end

    if "basic" == auth["kind"] and nil != kept_at.(0) do
      hold(station, Secrets.basic_composite(kept_at.(0), kept_at.(1) || ""))
    end

    found =
      if([] == kept,
        do: [],
        else: [
          "the SDK's options [" <>
            Enum.join(kept, ", ") <>
            "] hold a credential station did not put there, which the SDK places itself " <>
            "and station holds only to scrub" <>
            if("hmac" == auth["kind"], do: ", since station does not hold an hmac key", else: "")
        ]
      ) ++
        if([] == dropped,
          do: [],
          else: [
            "construction took [" <>
              Enum.join(dropped, ", ") <>
              "] out of the SDK's options, and instance \"" <> name <> "\" does not use them"
          ]
        )

    if [] != found do
      fix =
        cond do
          nil == pending -> "; construct the SDK through station to have it hold the credential"
          pending.named -> ""
          true -> "; pass { instance: \"" <> name <> "\" } to name the instance before construction"
        end

      warn(station, name, api, Enum.join(found, "; ") <> fix)
    end
  end

  # One descriptor per api, shared by every instance of it (design
  # station-declarative-config.md 7.4): it describes the api, not any use of it.
  defp describe(station, config) do
    state = state!(station)
    slug = mapof(mapof(config)["main"])["slug"]

    case nil != slug and state.descriptors[Attach.js_string(slug)] do
      {_, _} = hit ->
        hit

      _ ->
        {descriptor, _} = out = Descriptor.normalize(config, nil)
        update!(station, &%{&1 | descriptors: Map.put(&1.descriptors, descriptor["slug"], out)})
        out
    end
  end

  @doc false
  def hoist(station, name, value, index \\ 0) do
    update!(station, &%{&1 | broker: Secrets.hoist(&1.broker, name, value, index)})
    nil
  end

  # A value the scrub keeps out of events and errors, which station never
  # places.
  @doc false
  def hold(station, value) do
    update!(station, &%{&1 | broker: Secrets.hold(&1.broker, value)})
    nil
  end

  # --- transport decisions (called by Voxgig.Station.Adapter's wrap) ---

  @doc false
  def plugin_entry(station, name), do: state!(station).registry[name]

  # The block that governs an instance, read by registration and the
  # transport alike: an auto-tagged instance keeps its declared one's.
  @doc false
  def block_for(station, name) do
    state = state!(station)
    Profile.block_of(state.profile, declared_ref(state, name))
  end

  defp declared_ref(state, name), do: Map.get(state.alias_of, name, name)

  # Resolve an instance's secret through the broker: a hoisted value by
  # instance, else one cached or resolved by its secret name. `index` is
  # the credential's position, the second a Basic password.
  @doc false
  def secret_value(station, name, index \\ 0) do
    state = state!(station)
    secretname = secretname_of(state, name, index)

    case Secrets.value(state.broker, name, secretname, index) do
      {:ok, value, broker} ->
        update!(station, &%{&1 | broker: Secrets.join(&1.broker, state.broker, broker)})
        {:ok, value}

      {:error, err} ->
        {:error, err}
    end
  end

  # A Basic credential is placed as one value, its second empty where no
  # store has it (design 5.3).
  @doc false
  def credential_of(station, name) do
    entry = state!(station).registry[name]

    with {:ok, first} <- secret_value(station, name, 0) do
      if nil == entry or "basic" != entry.descriptor["auth"]["kind"] do
        {:ok, first}
      else
        second =
          case nil != Enum.at(entry.secretnames, 1) and secret_value(station, name, 1) do
            false -> {:ok, ""}
            {:ok, value} -> {:ok, value}
            {:error, %Error{code: "station_secret_no_value"}} -> {:ok, ""}
            {:error, err} -> {:error, err}
          end

        with {:ok, password} <- second do
          composite = Secrets.basic_composite(first, password)
          hold(station, composite)
          {:ok, composite}
        end
      end
    end
  end

  # Design 16: an entity operation the allowlist does not admit, refused
  # before its request.
  @doc false
  def refused(station, name, op, corr) do
    policy = mapof(mapof(block_for(station, name))["policy"])["allow"]

    if nil == policy or nil == mapof(op)["entity"] do
      nil
    else
      case Allow.allow_check(policy, op, nil) do
        "ok" ->
          nil

        code ->
          err = Allow.allow_refusal(code, name, op, nil)
          emit_err(station, name, corr, err)
          err
      end
    end
  end

  defp secretname_of(state, name, index) do
    entry = state.registry[name]
    declared = declared_ref(state, name)

    case entry && Enum.at(entry.secretnames, index) do
      nil ->
        block = Profile.block_of(state.profile, declared)
        Descriptor.secretname_of(declared, index, mapof(block)["secret"])

      secretname ->
        secretname
    end
  end

  # --- the factory table and construction from the config (design
  # station-declarative-config.md 6.2, 6.4) ---

  # `construct` is the generated module, or a function of the options;
  # `config` is the SDK's embedded config, which carries the feature
  # option schemas before anything is constructed.
  def provide(api, config, construct), do: Factory.provide(api, config, construct)

  def factory_for(api), do: Factory.factory_for(api)

  def provided, do: Factory.provided()

  def reset_factories, do: Factory.reset()

  def sdk(station, name) do
    case state!(station).clients do
      %{^name => client} ->
        client

      _ ->
        client = Adapter.keep(build(station, name, nil, nil))
        update!(station, &%{&1 | clients: Map.put(&1.clients, name, client)})
        client
    end
  end

  # `overrides` are the per-call options, `feature` among them.
  def create(station, name, overrides \\ nil),
    do: build(station, name, autotag(station, name), overrides)

  # A declared ref reserves its name whether or not it has been built, so a
  # tag a profile declares is never assigned to another client.
  defp autotag(station, name) do
    state = state!(station)
    api = Profile.refapi(name)
    declared = mapof(state.profile["sdk"])

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&(api <> "$" <> Integer.to_string(&1)))
    |> Enum.find(&(not Map.has_key?(state.registry, &1) and not Map.has_key?(declared, &1)))
  end

  defp build(station, name, as, overrides) do
    if closed?(station), do: Error.fail("station_no_plugin", "station is closed")

    declared = mapof(state!(station).profile["sdk"])
    block = declared[name]

    if not (is_map(block) and not is_struct(block)) do
      Error.fail(
        "station_no_instance",
        "no declared instance \"" <>
          to_string(name) <>
          "\"; declared: [" <> Enum.join(Enum.sort(Map.keys(declared)), ", ") <> "]"
      )
    end

    if false == block["active"] do
      Error.fail(
        "station_instance_inactive",
        "instance \"" <>
          name <>
          "\" is declared with `active: false`, which bars it from running " <>
          "while keeping it visible in instances()"
      )
    end

    entry = resolve_factory(Profile.refapi(name))
    overrides = strmap(overrides)

    # Per-call features join the merge last (3.3 step 9). Station's own
    # entry is placed by the activation, so no config can switch off its
    # reader; a caller's per-call entry rides on it.
    extra = Feature.featuremap(overrides["feature"])
    own = extra["station"]
    merged = Feature.merge([features_of(station, name)["merged"], Map.delete(extra, "station")])

    case Feature.check(merged, entry.descriptor) do
      [] -> :ok
      [first | _] = faults -> Error.fail(first.code, Feature.fault_messages(faults))
    end

    feature =
      merged
      |> order_pinned()
      |> Enum.reject(&("station" == &1.name))
      |> Feature.compose()

    feature = if is_map(own), do: feature ++ [Map.put(own, "name", "station")], else: feature

    if nil != as and as != name do
      update!(station, &%{&1 | alias_of: Map.put(&1.alias_of, as, name)})
    end

    opts = block |> Profile.instance_options(overrides) |> Map.put("feature", feature)

    # The instance name reaches the adapter as on the imperative path (7.5).
    names = %{"instance" => as || name}
    Factory.construct(entry, assemble(station, named_ref(opts, names), names, opts, true))
  end

  defp resolve_factory(api) do
    case Factory.factory_for(api) do
      nil ->
        Error.fail(
          "station_no_factory",
          "no factory for api \"" <>
            api <>
            "\"; call Station.provide(\"" <>
            api <>
            "\", config, construct) with the generated package's embedded " <>
            "config and its module. `package` is not honoured in the Elixir " <>
            "port: Mix compiles a dependency in, with nothing to load by " <>
            "package name and no module-init hook for a package to " <>
            "self-register from (§6.3)"
        )

      entry ->
        entry
    end
  end

  # --- features (design station-declarative-config.md 8) ---

  @levels ["feature", "api", "sdk"]

  def features_of(station, name) do
    state = state!(station)
    ref = declared_ref(state, name)
    pname = state.profile["name"]
    profiles = mapof(mapof(state.raw)["profiles"])
    base = mapof(profiles["default"])
    overlay = if "default" == pname, do: %{}, else: mapof(profiles[pname])
    sources = Feature.sources(base, overlay, Profile.refapi(ref), ref)

    levels =
      Enum.map(@levels, &("default." <> &1)) ++ Enum.map(@levels, &(pname <> "." <> &1))

    from =
      sources
      |> Enum.zip(levels)
      |> Enum.reduce(%{}, fn {src, level}, from ->
        Enum.reduce(mapof(src), from, fn {fname, entry}, from ->
          if is_map(entry) and not is_struct(entry),
            do:
              Map.put(
                from,
                fname,
                Map.merge(Map.get(from, fname, %{}), Map.new(entry, fn {k, _} -> {k, level} end))
              ),
            else: from
        end)
      end)

    {merged, from} =
      budget(
        Feature.merge(sources),
        from,
        mapof(mapof(block_for(station, name))["policy"])["budget"]
      )

    ordered = order_pinned(merged)
    %{"ordered" => Enum.map(ordered, & &1.name), "merged" => merged, "from" => from}
  end

  # station is never in the merge, as feature.station is reserved, but it
  # joins the order so a constraint against it meets its pin.
  defp order_pinned(merged) do
    ordered = Feature.resolve_order(Map.put(merged, "station", %{"active" => true}))
    Feature.check_pin(ordered)
    ordered
  end

  # A block's budget is the SDK's ratelimit feature, configured by station:
  # an SDK without one fails as an unknown feature.
  defp budget(merged, from, budget) when is_map(budget) and not is_struct(budget) do
    pairs = [{"active", true}, {"rate", budget["rps"]}, {"burst", budget["concurrency"]}]
    set = for {key, val} <- pairs, nil != val, do: {key, val}
    entry = Map.merge(mapof(merged["ratelimit"]), Map.new(set))

    into =
      Map.merge(
        Map.get(from, "ratelimit", %{}),
        Map.new(set, fn {k, _} -> {k, "policy.budget"} end)
      )

    {Map.put(merged, "ratelimit", entry), Map.put(from, "ratelimit", into)}
  end

  defp budget(merged, from, _), do: {merged, from}

  # A string filter is loose: an instance name or an api.
  def features(station, filter \\ nil) do
    loose = is_binary(filter)
    f = if loose, do: %{}, else: strmap(filter)
    instance = if loose, do: filter, else: f["instance"]
    api = if loose, do: filter, else: f["api"]

    rows =
      for row <- instances(station),
          nil == instance or row["name"] == instance or row["api"] == instance,
          loose or nil == api or row["api"] == api do
        Map.merge(
          %{"instance" => row["name"], "api" => row["api"]},
          features_of(station, row["name"])
        )
      end

    case f["feature"] do
      nil ->
        rows

      want ->
        for row <- rows, nil != row["merged"][want] do
          %{
            "instance" => row["instance"],
            "api" => row["api"],
            "ordered" => Enum.filter(row["ordered"], &(&1 == want)),
            "merged" => %{want => row["merged"][want]},
            "from" => %{want => Map.get(row["from"], want, %{})}
          }
        end
    end
  end

  def instances(station) do
    state = state!(station)
    declared = mapof(state.profile["sdk"])

    for name <- declared |> Map.keys() |> Enum.sort() do
      entry = state.registry[name]

      %{
        "name" => name,
        "api" => Profile.refapi(name),
        "active" => false != mapof(declared[name])["active"],
        "live" => nil != entry,
        "rung" => if(nil == entry, do: "none", else: entry.rung),
        "block" => declared[name]
      }
    end
  end

  # The feature checker runs first, where a factory is provided, so a
  # fault is reported with nothing constructed.
  def check(station) do
    {ok, failed} =
      instances(station)
      |> Enum.filter(&(true == &1["active"]))
      |> Enum.reduce({[], []}, fn row, {ok, failed} ->
        case check_one(station, row) do
          :ok -> {[row["name"] | ok], failed}
          fault -> {ok, [fault | failed]}
        end
      end)

    %{"ok" => Enum.reverse(ok), "failed" => Enum.reverse(failed)}
  end

  defp check_one(station, %{"name" => name, "api" => api}) do
    faults =
      case Factory.factory_for(api) do
        nil -> []
        entry -> Feature.check(features_of(station, name)["merged"], entry.descriptor)
      end

    case faults do
      [] ->
        sdk(station, name)
        :ok

      [first | _] ->
        %{"name" => name, "code" => first.code, "message" => Feature.fault_messages(faults)}
    end
  rescue
    err in Error -> %{"name" => name, "code" => err.code, "message" => Exception.message(err)}
    err -> %{"name" => name, "message" => Exception.message(err)}
  end

  # Resolve secrets now, once per distinct secret name: a hoisted
  # credential answers for its own instance alone, and a name nobody
  # declared or registered is a miss, not a lookup.
  def warm(station, names \\ nil) do
    wanted = names || for row <- instances(station), true == row["active"], do: row["name"]
    state = state!(station)
    declared = mapof(state.profile["sdk"])

    {warmed, missed, plan} =
      Enum.reduce(wanted, {[], [], []}, fn name, {warmed, missed, plan} ->
        cond do
          not Map.has_key?(state.registry, name) and not Map.has_key?(declared, name) ->
            {warmed, [name | missed], plan}

          # R2 runs no chain here: warm means the proxy holds a grant for it.
          r2?(state, name) ->
            if granted?(state, name),
              do: {[name | warmed], missed, plan},
              else: {warmed, [name | missed], plan}

          Secrets.hoisted?(state.broker, name) ->
            {[name | warmed], missed, plan}

          true ->
            {warmed, missed, [{name, secretname_of(state, name, 0)} | plan]}
        end
      end)

    groups = plan |> Enum.reverse() |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))

    {warmed, missed} =
      Enum.reduce(groups, {warmed, missed}, fn {secretname, group}, {warmed, missed} ->
        case secret_resolve(station, hd(group), secretname) do
          :ok -> {group ++ warmed, missed}
          :error -> {warmed, group ++ missed}
        end
      end)

    %{"warmed" => Enum.sort(warmed), "missed" => Enum.sort(missed)}
  end

  defp r2?(state, name) do
    entry = state.registry[name]

    (nil != entry and "R2" == entry.rung) or
      "proxy" == mapof(Profile.block_of(state.profile, declared_ref(state, name)))["resolve"]
  end

  defp granted?(state, name) do
    link = state.link

    session =
      if nil != link and Map.has_key?(state.registry, name) and
           ProxyLink.attached(link, Attach.attach_wait()),
         do: ProxyLink.session(link, name)

    nil != session and nil != session.binding["grant"]
  end

  defp secret_resolve(station, name, secretname) do
    state = state!(station)

    case Secrets.value(state.broker, name, secretname) do
      {:ok, _value, broker} ->
        update!(station, &%{&1 | broker: Secrets.join(&1.broker, state.broker, broker)})
        :ok

      {:error, _err} ->
        :error
    end
  end

  # --- the query/observe surface (design station.md 3.2, 6) ---

  # Every LIVE instance, auto-tagged ones included; `slug` names the api.
  def plugins(station) do
    state = state!(station)

    Enum.map(state.order, fn name ->
      entry = state.registry[name]

      row = %{
        "name" => entry.name,
        "api" => entry.api,
        "slug" => entry.api,
        "descriptor" => entry.descriptor,
        "rung" => entry.rung,
        "warnings" => entry.warnings
      }

      if nil != entry.secretname, do: Map.put(row, "secretname", entry.secretname), else: row
    end)
  end

  def descriptor_of(station, name) do
    state = state!(station)

    case state.registry[name] do
      nil ->
        Error.fail(
          "station_no_plugin",
          "unknown plugin \"" <>
            to_string(name) <> "\"; known: [" <> Enum.join(state.order, ", ") <> "]"
        )

      entry ->
        entry.descriptor
    end
  end

  def canonical_descriptor(station, name) do
    Descriptor.canonical_serialize(descriptor_of(station, name))
  end

  def events(station), do: Events.events(state!(station).buffer)

  # Subscribe a live tap; returns a zero-arity unsubscribe function.
  # Callbacks are serialized, and a raising tap never fails the operation
  # that emitted the event.
  def tap(station, fun) do
    ref = make_ref()
    update!(station, &%{&1 | buffer: Events.tap(&1.buffer, ref, fun)})

    fn ->
      update!(station, &%{&1 | buffer: Events.untap(&1.buffer, ref)})
      nil
    end
  end

  def status(station) do
    state = state!(station)
    proxy = if nil != state.link, do: ProxyLink.status(state.link), else: state.link_status

    out = %{
      "mode" => if(nil != proxy and "attached" == proxy["state"], do: "attached", else: "solo"),
      "profile" => state.profile["name"],
      "plugins" =>
        Enum.map(state.order, fn name ->
          entry = state.registry[name]
          %{"name" => name, "api" => entry.api, "slug" => entry.api, "rung" => entry.rung}
        end),
      "events" => Events.status(state.buffer)
    }

    out = if Secrets.env_only?(state.broker), do: Map.put(out, "secrets", "env-only"), else: out
    if nil != proxy, do: Map.put(out, "proxy", proxy), else: out
  end

  def redact(station, text), do: Secrets.scrub(state!(station).broker, text)

  def refresh_secrets(station) do
    update!(station, &%{&1 | broker: Secrets.refresh(&1.broker)})
    nil
  end

  # close: warn of what validation cannot see - a typo'd key silently
  # configuring nothing is the worst outcome for this file - then flush
  # the events still queued for the proxy and end its sessions, within
  # the link's bound. Idempotent; drops the ambient slot when this
  # instance holds it.
  def close(station) do
    state = state!(station)

    if not state.closed do
      Enum.each(unused(state), fn warn ->
        emit(station, %{"t" => now_ms(), "kind" => "station", "meta" => %{"warn" => warn}})
      end)

      update!(station, &%{&1 | closed: true})

      case :persistent_term.get(@ambient_key, nil) do
        {^station, _key} -> reset()
        _ -> nil
      end

      if nil != state.link do
        final = ProxyLink.close(state.link)
        update!(station, &%{&1 | link: nil, link_status: final || &1.link_status})
      end
    end

    nil
  end

  # A declared instance nothing built, and an api block whose free-form key
  # no instance shares.
  defp unused(state) do
    sdk = state.profile["sdk"] || %{}
    refs = sdk |> Map.keys() |> Enum.sort()
    built = MapSet.new(Map.keys(state.registry), &declared_ref(state, &1))
    apis = MapSet.new(Map.keys(state.registry) ++ refs, &Profile.refapi/1)

    instances =
      for ref <- refs,
          not MapSet.member?(built, ref),
          false != (sdk[ref] || %{})["active"],
          do: "declared instance \"" <> ref <> "\" was never built"

    blocks =
      for slug <- (state.profile["api"] || %{}) |> Map.keys() |> Enum.sort(),
          not MapSet.member?(apis, slug),
          do: "api block \"" <> slug <> "\" is referenced by no instance"

    instances ++ blocks
  end

  def closed?(station), do: state!(station).closed

  # --- the proxy, for the adapter's transport (station-attach.md) ---

  @doc false
  def link_of(station), do: state!(station).link

  @doc false
  def proxy_mode(station), do: state!(station).proxy_mode

  # A lost proxy is probed again first (station-attach.md 6), and an
  # operation that must wait for the probe waits once.
  @doc false
  def routed(station, rung, live) do
    state = state!(station)
    mode = state.proxy_mode

    case state.link do
      nil ->
        Attach.route(mode, "off", rung, live)

      link ->
        first = Attach.route(mode, ProxyLink.link_state(link), rung, live)

        if "wait" == first["then"] do
          ProxyLink.attached(link, Attach.attach_wait())
          Attach.route(mode, ProxyLink.link_state(link, true), rung, live)
        else
          first
        end
    end
  end

  @doc false
  def cause_of(station) do
    link = state!(station).link
    cause = if nil != link, do: (ProxyLink.status(link) || %{})["cause"]
    if is_binary(cause) and "" != cause, do: " (" <> cause <> ")", else: ""
  end

  @doc false
  def warn_once(station, name, warn) do
    {fresh, _} =
      modify!(station, fn state ->
        key = {name, warn}

        if MapSet.member?(state.warned, key),
          do: {false, state},
          else: {true, %{state | warned: MapSet.put(state.warned, key)}}
      end)

    if fresh do
      emit(station, %{
        "t" => now_ms(),
        "kind" => "station",
        "plugin" => name,
        "api" => Profile.refapi(name),
        "meta" => %{"warn" => warn}
      })
    end

    nil
  end

  # --- event emission (shared by this module and the adapter) ---

  @doc false
  def emit(station, ev) do
    {taps, state} =
      modify!(station, fn state ->
        {buffer, taps} = Events.emit(state.buffer, ev)
        {taps, %{state | buffer: buffer}}
      end)

    if nil != state.link, do: ProxyLink.queue_event(state.link, ev)

    # Taps run OUTSIDE the state write (they may re-enter events/status),
    # serialized, and a throwing tap must not fail the operation that
    # emitted the event.
    Enum.each(taps, fn fun ->
      try do
        fun.(ev)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end)

    nil
  end

  @doc false
  def emit_http(station, slug, corr, fullurl, method, status, started, bytes) do
    {host, _hostname, path} = parse_url(fullurl)

    emit(
      station,
      with_corr(
        %{
          "t" => started,
          "kind" => "http",
          "plugin" => slug,
          "api" => Profile.refapi(slug),
          "http" => %{
            "method" => if(is_binary(method) and method != "", do: method, else: "GET"),
            "host" => host,
            "path" => path,
            "status" => status,
            "durationMs" => now_ms() - started,
            "bytes" => bytes
          }
        },
        corr
      )
    )
  end

  @doc false
  def emit_err(station, slug, corr, err) do
    code =
      case err do
        %{code: code} when is_binary(code) and code != "" -> code
        _ -> nil
      end

    # The scrub keeps an upstream echo of a credential out of the event
    # stream (design station.md 7 as revised: exact-value, no length
    # floor).
    message = redact(station, err_text(err))

    ev_err =
      if nil != code, do: %{"code" => code, "message" => message}, else: %{"message" => message}

    emit(
      station,
      with_corr(
        %{
          "t" => now_ms(),
          "kind" => "error",
          "plugin" => slug,
          "api" => Profile.refapi(slug),
          "err" => ev_err
        },
        corr
      )
    )
  end

  # Op events from the hook bridge (design station.md 3 item 3); the
  # adapter extracts the fields from the SDK's ctx node.
  @doc false
  def op_event(station, slug, corr, op) do
    emit(
      station,
      with_corr(
        %{
          "t" => now_ms(),
          "kind" => "op",
          "plugin" => slug,
          "api" => Profile.refapi(slug),
          "op" => op
        },
        corr
      )
    )
  end

  defp with_corr(ev, corr) do
    if is_binary(corr) and corr != "", do: Map.put(ev, "corr", corr), else: ev
  end

  defp err_text(err) do
    cond do
      is_exception(err) -> Exception.message(err)
      is_binary(err) -> err
      true -> inspect(err)
    end
  end

  # --- state cell (see STATE above) ---

  @doc false
  def alive?({:station, id}) do
    :undefined != :ets.whereis(@table) and [] != :ets.lookup(@table, id)
  end

  def alive?(_), do: false

  # The holder sleeps in a tail call: a process that is still inside this
  # module's code is killed when the module is loaded twice more.
  defp ensure_table do
    if :undefined == :ets.whereis(@table) do
      caller = self()

      {holder, ref} =
        spawn_monitor(fn ->
          if new_table?() do
            send(caller, {:held, self()})
            Process.sleep(:infinity)
          end
        end)

      receive do
        {:held, ^holder} -> Process.demonitor(ref, [:flush])
        {:DOWN, ^ref, _, _, _} -> :ok
      end
    end
  end

  # False where another caller's holder came first.
  defp new_table? do
    :ets.new(@table, [:set, :public, :named_table])
    true
  rescue
    ArgumentError -> false
  end

  defp state!({:station, id} = station) do
    case :ets.whereis(@table) do
      :undefined ->
        dead!(station)

      _ ->
        case :ets.lookup(@table, id) do
          [{_, state}] -> state
          _ -> dead!(station)
        end
    end
  end

  defp state!(other) do
    raise ArgumentError,
          "Voxgig.Station: not a station handle: " <> inspect(other)
  end

  defp dead!(station) do
    raise ArgumentError,
          "Voxgig.Station: station handle " <>
            inspect(station) <>
            " is not alive - the application that made the first " <>
            "station has stopped, or the handle belongs to another VM"
  end

  # The caller and the process the link emits a background warning from
  # both write a station, so a write lands only on the state it was
  # computed from.
  defp update!(station, fun) do
    {_, state} = modify!(station, &{nil, fun.(&1)})
    state
  end

  defp modify!({:station, id} = station, fun) do
    old = state!(station)
    {value, new} = fun.(old)
    spec = [{{id, %{ver: old.ver}}, [], [{:const, {id, %{new | ver: old.ver + 1}}}]}]

    case :ets.select_replace(@table, spec) do
      1 -> {value, new}
      0 -> modify!(station, fun)
    end
  end

  defp textual?(v), do: is_binary(v) and "" != v

  defp mapof(v) when is_map(v) and not is_struct(v), do: v
  defp mapof(_), do: %{}

  # Options and filters arrive as string-keyed maps or keyword lists.
  defp strmap(v) when is_map(v) and not is_struct(v),
    do: Map.new(v, fn {k, x} -> {to_string(k), x} end)

  defp strmap(v) when is_list(v) and [] != v,
    do: if(Keyword.keyword?(v), do: strmap(Map.new(v)), else: %{})

  defp strmap(_), do: %{}

  @doc false
  def now_ms, do: System.system_time(:millisecond)

  # ( host-with-port, hostname, path ) from a URL. Mirrors ts URL
  # semantics: the host follows the LAST '@' and keeps an IPv6 literal's
  # brackets and a non-default port, hostname strips the port, and an
  # empty path reads as '/'. A non-URL yields the ts catch-branch's
  # {'', '', fullurl}.
  @doc false
  def parse_url(fullurl) do
    url = if is_binary(fullurl), do: fullurl, else: ""

    case Regex.run(~r{^([A-Za-z][A-Za-z0-9+.\-]*)://([^/?\#]*)([^?\#]*)}, url) do
      [_, scheme, authority, path] ->
        scheme = String.downcase(scheme)
        authority = authority |> String.split("@") |> List.last()

        {hostname, port} =
          case Regex.run(~r/^(.*?)(?::(\d*))?$/, authority) do
            [_, h, ""] -> {h, nil}
            [_, h, p] -> {h, String.to_integer(p)}
            [_, h] -> {h, nil}
            _ -> {authority, nil}
          end

        hostname = String.downcase(hostname, :ascii)

        default =
          case scheme do
            "http" -> 80
            "https" -> 443
            _ -> -1
          end

        host =
          if nil != port and port != default,
            do: hostname <> ":" <> Integer.to_string(port),
            else: hostname

        {host, hostname, if("" == path, do: "/", else: path)}

      _ ->
        {"", "", url}
    end
  end
end
