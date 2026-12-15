# The station side of the plugin contract (design station.md 3), in ONE
# place: feature_binding/2 is what both entry paths delegate to -
#  - the GENERATED station feature (sdkgen-station's elixir template,
#    lib/<name>/feature/station.ex) calls it from its installed init
#    closure and forwards its hook closures to hook/3;
#  - the library's carried adapter (adapter_feature/2, the connect/adopt
#    retrofit for SDKs generated without the feature) is a thin shell
#    over the same call.
# Registration at init, wrap position verified, transport wrapped with
# copy-on-inject, hooks bridged to op events. Anything changed here
# changes both paths - which is the point.
#
# A port of typescript/src/adapter.ts (plus the struct-facing half of
# Station.ts's _transport), which is canonical.
#
# THE STRUCT SEAM. Generated Elixir SDKs represent every runtime object
# (client, utility, ctx, features, options) as a reference-stable
# Voxgig.Struct node - the vendored ETS-backed struct port each SDK
# carries under lib/utility/struct/. That module ships INSIDE the SDK,
# not on hex, so this library resolves it at runtime: any generated SDK
# loads it into the same VM. no_warn_undefined keeps the standalone
# compile (this repo's own mix test, which exercises only the pure
# modules) quiet; calling into this module without a generated SDK
# loaded raises UndefinedFunctionError for Voxgig.Struct, which is the
# truthful failure.
#
# ELIXIR-SPECIFIC MAPPINGS, pinned by the target notes:
#  - the transport is a closure returning a {response, err} TUPLE;
#  - anonymous functions cannot carry a marker property, so the
#    double-wrap flag lives as a companion prop on the reference-stable
#    utility node ("__station_wrap__") rather than on the closure;
#  - the station handle rides the options as a ZERO-ARITY CLOSURE: the
#    generated make_options deep-clones its options node, and closures
#    pass through that clone by reference while nested nodes do not;
#  - the carried adapter installs ALL its closures in adapter_feature/2
#    (never in init): an extend-supplied instance passes through that
#    same deep clone, and a closure installed after cloning would be
#    invisible to the copy the client's features list holds. Every
#    closure captures the ORIGINAL node, so shared state (_binding)
#    still flows;
#  - the generated feature factory FALLS BACK to an inert base feature
#    for unknown names, so an activated station entry on a pre-station
#    SDK appends a stray named "base" (the ts constructor skips such
#    names instead). A base feature has a no-op init - it can never wrap
#    or record the transport - so strays are excluded from the position
#    check (the rb/perl ports' idiom), which keeps the guard's actual
#    meaning: nothing that could wrap sits between the base transport
#    and station.

defmodule Voxgig.Station.Adapter do
  @compile {:no_warn_undefined, Voxgig.Struct}

  alias Voxgig.Station
  alias Voxgig.Station.Attach
  alias Voxgig.Station.Error
  alias Voxgig.Station.Json
  alias Voxgig.Station.Profile
  alias Voxgig.Station.ProxyLink
  alias Voxgig.Station.Ref
  alias Voxgig.Station.Secrets

  alias Voxgig.Struct, as: S

  # --- binding forms (the node-building half of Station.options/connect) ---

  # Inverted binding (design station.md 3.1): the plain options node a
  # generated constructor already accepts - the caller's opts plus the
  # activation entry carrying the handle. A name takes its block's options
  # under the caller's.
  def binding_options(station, extra \\ nil, name \\ nil) do
    extra_node = to_node(extra)
    given = if S.ismap(extra_node), do: S.clone(extra_node), else: S.jm([])
    if nil != name, do: S.setprop(given, "instance", name)
    calleropts = declared(station, given)
    out = S.clone(calleropts)
    activate(out, station, calleropts)
    station_keys(out)
  end

  # connect/adopt options: the activation entry PLUS the carried adapter
  # on options.extend, for SDKs generated without the station feature
  # (design station.md 3.1 adopt - construction-time sugar, not post-hoc
  # attachment). When the generated feature exists both are active on one
  # client; the second arrival into feature_binding is made inert by
  # Station.bound_entry, so behavior is identical either way.
  def construct_options(station, opts \\ nil) do
    opts_node = to_node(opts)
    calleropts = if S.ismap(opts_node), do: declared(station, opts_node), else: S.jm([])
    out = S.clone(calleropts)
    activate(out, station, calleropts)
    station_keys(out)

    adapter = adapter_feature(station, keyless(calleropts))
    current = S.getprop(out, "extend")

    if S.islist(current) do
      S.setprop(current, S.size(current), adapter)
    else
      S.setprop(out, "extend", S.jt([adapter]))
    end

    out
  end

  # station.md 3.5: a named instance's block sits under the caller's
  # options, per top-level key.
  defp declared(station, opts) do
    case named_ref(opts) do
      nil ->
        opts

      ref ->
        merged = to_node(Profile.instance_options(Station.block_for(station, ref), nil))
        Enum.each(S.keysof(opts), fn key -> S.setprop(merged, key, S.getprop(opts, key)) end)
        merged
    end
  end

  # The ref a caller names before construction: an explicit instance, or
  # an `as` that is a full ref. A bare tag needs the SDK's api, so not.
  def named_ref(opts) do
    entry = station_entry(S.getprop(opts, "feature"))
    pick = fn key -> Enum.find([S.getprop(opts, key), S.getprop(entry, key)], &textual?/1) end
    Ref.named_ref(%{"instance" => pick.("instance"), "as" => pick.("as")})
  end

  defp textual?(val), do: is_binary(val) and "" != val

  @doc false
  def absent_keys(options, keys), do: Enum.reject(keys, &(nil != S.getprop(options, &1)))

  defp activate(options, station, calleropts) do
    entry = station_slot(options)
    S.setprop(entry, "active", true)
    S.setprop(entry, "station", fn -> station end)
    S.setprop(entry, "calleropts", keyless(calleropts))
    options
  end

  # The activation entry rides in the SDK's options, which an app may
  # inspect: it keeps no caller key.
  defp keyless(calleropts) do
    if S.ismap(calleropts), do: S.delprop(S.clone(calleropts), "apikey"), else: calleropts
  end

  # `as` and `instance` are station's own: they ride the feature entry,
  # never the SDK's options, which a generated SDK checks as closed.
  defp station_keys(options) do
    entry = station_entry(S.getprop(options, "feature"))

    Enum.each(["as", "instance"], fn key ->
      val = S.getprop(options, key)
      if nil != val, do: S.setprop(entry, key, val)
      S.delprop(options, key)
    end)

    options
  end

  # sdkgen's ordered form of options.feature is a list of named entries.
  defp station_entry(feature) do
    if S.islist(feature),
      do: Enum.find(entries(feature), &("station" == S.getprop(&1, "name"))),
      else: S.getprop(feature, "station")
  end

  # A list is init order as given, so station takes its pinned place itself.
  defp station_slot(options) do
    feature = S.getprop(options, "feature")

    if S.islist(feature) do
      found = station_entry(feature)
      entry = if S.ismap(found), do: found, else: S.jm(["name", "station"])
      rest = Enum.reject(entries(feature), &("station" == S.getprop(&1, "name")))
      at = (Enum.find_index(rest, &("test" == S.getprop(&1, "name"))) || -1) + 1
      S.setprop(options, "feature", S.jt(List.insert_at(rest, at, entry)))
      entry
    else
      ensure_map(ensure_map(options, "feature"), "station")
    end
  end

  defp entries(list) do
    n = S.size(list)
    if 0 == n, do: [], else: Enum.map(0..(n - 1), &S.getelem(list, &1))
  end

  defp ensure_map(node, key) do
    cur = S.getprop(node, key)

    if S.ismap(cur) do
      cur
    else
      fresh = S.jm([])
      S.setprop(node, key, fresh)
      fresh
    end
  end

  # --- the binding (design station.md 3 items 1-4) ---

  # Resolve the station this activation binds to: an explicit handle in
  # the feature options (connect/adopt and Station.options/2 pass one,
  # as a zero-arity closure), else the ambient instance. No station open
  # -> nil: an activated feature with no opened station is an inert
  # no-op that emits nothing and fails nothing (design station.md 3.1).
  def feature_binding(ctx, fopts) do
    station =
      resolve_station(if(S.ismap(fopts), do: S.getprop(fopts, "station"), else: nil)) ||
        Station.current()

    if nil == station do
      nil
    else
      bind(station, ctx, fopts)
    end
  end

  defp resolve_station(v) do
    cond do
      is_function(v, 0) ->
        handle = safe_call(v)
        if Station.alive?(handle), do: handle, else: nil

      Station.alive?(v) ->
        v

      true ->
        nil
    end
  end

  defp safe_call(f) do
    try do
      f.()
    rescue
      _ -> nil
    end
  end

  defp bind(station, ctx, fopts) do
    client = S.getprop(ctx, "client")

    # Same construction, second arrival (generated feature + carried
    # adapter both active on one client): the first bind won, this one
    # is inert. See Station.bound_entry.
    if nil != Station.bound_entry(station, client) do
      nil
    else
      utility = S.getprop(ctx, "utility")
      options = S.getprop(ctx, "options")
      calleropts = if S.ismap(fopts), do: S.getprop(fopts, "calleropts"), else: nil

      guard_position(client)

      ident =
        if S.ismap(fopts),
          do: Map.new(["as", "instance", "secret"], &{&1, S.getprop(fopts, &1)}),
          else: %{}

      {binding, profile_plugin} =
        Station.register(station, client, plain(S.getprop(ctx, "config")), ident)

      slug = binding.plugin

      # Base URL precedence (design station.md 3.5): caller opts (7) beat
      # the profile (4), which beats the SDK's config default (1) already
      # in options.base. calleropts is knowable on every binding form
      # (connect/adopt and Station.options/2 all pass it).
      if S.ismap(calleropts) and nil == S.getprop(calleropts, "base") and
           is_map(profile_plugin) and is_binary(profile_plugin["base"]) do
        S.setprop(options, "base", profile_plugin["base"])
      end

      if "none" != binding.rung do
        placeholder = binding.placeholder

        # A real credential already resident in the options is hoisted
        # into the broker and replaced by the placeholder before
        # construction completes (design station.md 3.1 adopt) -
        # options_map/1 and prepare/2 output become placeholder-safe
        # from here on.
        resident = S.getprop(options, "apikey")

        if is_binary(resident) and resident != "" and resident != placeholder do
          Station.hoist(station, slug, resident)
        end

        S.setprop(options, "apikey", placeholder)
      end

      # Wrap the transport. Copy-on-inject (design station.md 5.3)
      # happens inside transport/6; auth-inactive plugins skip credential
      # planning but the wrap still observes.
      if true == S.getprop(utility, "__station_wrap__") do
        Error.fail(
          "station_bound_twice",
          "plugin \"" <> slug <> "\" already carries a station wrap"
        )
      end

      inner = S.getprop(utility, "fetcher")

      S.setprop(utility, "fetcher", fn fctx, fullurl, fetchdef ->
        transport(station, slug, inner, fctx, fullurl, fetchdef)
      end)

      S.setprop(utility, "__station_wrap__", true)

      %{station: station, slug: slug}
    end
  end

  # Position guard (design station.md 3.3): the wrap must sit immediately
  # outside the base transport - inside retry/cache/ratelimit - or its
  # http events stop being wire truth. Position in the client's features
  # list IS init order, so verify it and fail loudly. Inert "base" strays
  # (the factory fallback, see the module doc) are excluded.
  defp guard_position(client) do
    features = S.getprop(client, "features")
    features = if is_list(features), do: features, else: []

    names =
      Enum.map(features, fn f ->
        n = if S.ismap(f), do: S.getprop(f, "name"), else: nil
        if is_binary(n), do: n, else: ""
      end)

    order = Enum.reject(names, &("base" == &1))
    self_at = Enum.find_index(order, &("station" == &1))
    test_at = Enum.find_index(order, &("test" == &1))
    expected = if nil == test_at, do: 0, else: test_at + 1

    if self_at != expected do
      Error.fail(
        "station_wrap_order",
        "station must init immediately after the base transport; " <>
          "feature order is [" <> Enum.join(names, ", ") <> "]"
      )
    end

    nil
  end

  # --- the transport middleware (design station.md 3.3, 5.3) ---
  #
  # Called by the wrap closure; `inner` is the transport that was current
  # at init time. Returns the SDK's {response, err} tuple; a raised
  # exception propagates (after events), the retry feature's convention.
  def transport(station, slug, inner, fctx, fullurl, fetchdef) do
    corr = corr_of(fctx)

    try do
      entry = Station.plugin_entry(station, slug)
      rung = if nil != entry, do: entry.rung, else: "none"
      live = live?(fctx)
      require = "require" == Station.proxy_mode(station)

      # Fail-closed means traffic (station.md 2.1): under `require` every
      # operation waits, bounded, for attachment - the operation path, never
      # the constructor.
      if require and Map.has_key?(Station.routed(station, rung, live), "raise") do
        throw({:station_ret, no_proxy_require(station, slug, corr)})
      end

      block = Station.block_for(station, slug)
      policy = if is_map(block), do: block["policy"], else: nil
      mode = if is_map(policy) and nil != policy["mode"], do: policy["mode"], else: "live"

      if "live" != mode and live do
        err =
          if "block" == mode do
            Error.new(
              "station_blocked",
              "egress denied: plugin \"" <>
                slug <> "\" is policy mode \"block\", the kill switch (§16)"
            )
          else
            link = Station.link_of(station)

            Error.new(
              "station_no_proxy",
              "policy mode \"" <>
                to_string(mode) <>
                "\" for plugin \"" <>
                slug <>
                "\" needs " <>
                if(nil != link and ProxyLink.attached?(link),
                  do: "a proxy that serves it, and the attached one does not",
                  else: "an attached proxy, and none is attached"
                )
            )
          end

        Station.emit_err(station, slug, corr, err)
        throw({:station_ret, {nil, err}})
      end

      # Egress policy (design station.md 16), solo half: the hosts
      # allowlist is enforced at the seam every request crosses. When a
      # policy is present, redirects come back manual - a 3xx is a
      # response like any other, so a Location off the allowlist cannot
      # pull an automatic credentialed follow-up to an unapproved host
      # (station.md 8.2's rule, applied at the library seam; the
      # generated transport honors the fetchdef redirect slot).
      hosts =
        case policy do
          %{"hosts" => hosts} when is_list(hosts) -> hosts
          _ -> nil
        end

      if nil != hosts and live do
        {_host, hostname, _path} = Station.parse_url(fullurl)

        if not Enum.member?(hosts, hostname) do
          err =
            Error.new(
              "station_host_allow",
              "egress to \"" <>
                hostname <> "\" denied by the hosts policy of plugin \"" <> slug <> "\""
            )

          Station.emit_err(station, slug, corr, err)
          throw({:station_ret, {nil, err}})
        end
      end

      senddef =
        if nil != hosts and live do
          d = S.clone(fetchdef)
          S.setprop(d, "redirect", "manual")
          d
        else
          fetchdef
        end

      next = Station.routed(station, rung, live)
      link = Station.link_of(station)

      cond do
        Map.has_key?(next, "raise") ->
          if require,
            do: no_proxy_require(station, slug, corr),
            else: no_proxy_r2(station, slug, corr)

        "forward" == next["then"] and nil != link ->
          via_proxy(station, link, slug, entry, inner, fctx, fullurl, senddef, fetchdef)

        true ->
          direct(station, slug, entry, inner, fctx, fullurl, senddef, fetchdef)
      end
    catch
      {:station_ret, ret} -> ret
    end
  end

  defp no_proxy_require(station, slug, corr) do
    err =
      Error.new(
        "station_no_proxy",
        "proxy: \"require\" is set and no proxy is attached" <> Station.cause_of(station)
      )

    Station.emit_err(station, slug, corr, err)
    {nil, err}
  end

  # station.md 14: an R2 instance never falls back to the library's own chain.
  defp no_proxy_r2(station, slug, corr) do
    err =
      Error.new(
        "station_no_proxy",
        "instance \"" <>
          slug <>
          "\" resolves its secret through the proxy (resolve: proxy), and no proxy is attached" <>
          Station.cause_of(station)
      )

    Station.emit_err(station, slug, corr, err)
    {nil, err}
  end

  defp direct(station, slug, entry, inner, fctx, fullurl, senddef, fetchdef) do
    corr = corr_of(fctx)
    live = live?(fctx)

    if live and nil != entry and "R2" == entry.rung do
      no_proxy_r2(station, slug, corr)
    else
      placeholder = Secrets.placeholder_for(slug)

      # Injection: at the last boundary, below every recording feature,
      # and never into mock transports (station.md 3.3) - in test/mock
      # modes the placeholder rides through untouched, so real
      # credentials never enter in-memory mock stores. Copy-on-inject:
      # fetchdef.headers IS spec.headers and ctrl.explain holds the
      # fetchdef by reference, so the fetchdef (headers included) is
      # cloned before the swap - the object graph reachable from
      # ctx/spec/ctrl keeps the placeholder, ever (station.md 5.3).
      {senddef, sendurl, placed} =
        if live and nil != entry and "R1" == entry.rung do
          value = secret_of(station, slug, corr)
          d = if senddef == fetchdef, do: S.clone(fetchdef), else: senddef
          headers = S.getprop(d, "headers")
          {sendurl, sent} = Secrets.substitute(fullurl, plain(headers), placeholder, value)

          if S.ismap(headers) do
            Enum.each(sent, fn {h, v} -> if is_binary(v), do: S.setprop(headers, h, v) end)
          end

          defurl = S.getprop(d, "url")

          defplaced =
            if is_binary(defurl) do
              {url, _} = Secrets.substitute(defurl, nil, placeholder, value)
              S.setprop(d, "url", url)
              url != defurl
            else
              false
            end

          {d, sendurl, sendurl != fullurl or defplaced}
        else
          {senddef, fullurl, false}
        end

      method = S.getprop(senddef, "method")
      started = Station.now_ms()

      {res, err} =
        try do
          inner.(fctx, sendurl, senddef)
        rescue
          e ->
            Station.emit_http(station, slug, corr, fullurl, method, 0, started, 0)
            Station.emit_err(station, slug, corr, e)
            reraise(scrubbed(station, e, placed), __STACKTRACE__)
        end

      if nil != err do
        Station.emit_http(station, slug, corr, fullurl, method, 0, started, 0)
        Station.emit_err(station, slug, corr, err)
        {res, scrubbed(station, err, placed)}
      else
        responded(station, slug, corr, fullurl, method, res, started, if(live, do: :whole))
      end
    end
  end

  defp secret_of(station, slug, corr) do
    case Station.secret_value(station, slug) do
      {:ok, value} ->
        value

      {:error, err} ->
        Station.emit_err(station, slug, corr, err)
        throw({:station_ret, {nil, err}})
    end
  end

  # http.bytes is the declared Content-Length, else what was read. A direct
  # answer arrives read whole, so only a live one counts its body: the test
  # mock answers with a body no response carried.
  defp responded(station, slug, corr, fullurl, method, res, started, read) do
    status = int_of(if S.ismap(res), do: S.getprop(res, "status"), else: nil)

    bytes =
      case declared_length(res) do
        nil when is_integer(read) -> read
        nil when :whole == read -> body_bytes(res)
        nil -> 0
        n -> n
      end

    Station.emit_http(station, slug, corr, fullurl, method, status, started, bytes)
    {res, nil}
  end

  # The envelope (design station.md 8.2, station-attach.md 4). A gap the
  # wire cannot carry goes direct with a warning, or refuses where that
  # would leak.
  defp via_proxy(station, link, slug, entry, inner, fctx, fullurl, senddef, fetchdef) do
    rung = if nil != entry, do: entry.rung, else: "none"

    op = %{
      station: station,
      link: link,
      slug: slug,
      entry: entry,
      rung: rung,
      r2: "R2" == rung,
      proxy: Station.proxy_mode(station),
      inner: inner,
      fctx: fctx,
      fullurl: fullurl,
      senddef: senddef,
      fetchdef: fetchdef,
      corr: corr_of(fctx)
    }

    case ProxyLink.session(link, slug) do
      nil ->
        sideways(
          op,
          "instance \"" <>
            slug <> "\" is not registered with the proxy" <> Station.cause_of(station)
        )

      session ->
        value = if "R1" == rung, do: secret_of(station, slug, op.corr), else: ""
        method = S.getprop(senddef, "method")
        body = S.getprop(senddef, "body")
        streamed = nil != body and not is_binary(body) and nil != Enumerable.impl_for(body)
        given = plain(S.getprop(senddef, "headers"))

        # The fetcher sends a body with these methods alone.
        sent =
          if String.downcase(to_string(method || "GET")) in ["post", "put", "patch", "delete"] and
               (is_binary(body) or streamed),
             do: body

        # A grant comes only with a registration, so an approval given since
        # the last one shows up only on the next.
        session =
          if op.r2 and nil == session.binding["grant"],
            do: ProxyLink.renew(link, slug) || session,
            else: session

        op =
          Map.merge(op, %{
            value: value,
            method: method,
            body: sent,
            given: if(is_map(given), do: given, else: %{}),
            started: Station.now_ms()
          })

        attempt(op, session, 0)
    end
  end

  defp sideways(op, why) do
    if Map.has_key?(Attach.aside(op.proxy, op.rung), "raise") do
      err = Error.new("station_no_proxy", why)
      Station.emit_err(op.station, op.slug, op.corr, err)
      {nil, err}
    else
      Station.warn_once(op.station, op.slug, why <> "; it goes directly instead")
      direct(op.station, op.slug, op.entry, op.inner, op.fctx, op.fullurl, op.senddef, op.fetchdef)
    end
  end

  defp attempt(op, session, n) do
    %{station: station, link: link, slug: slug, r2: r2} = op

    session =
      if r2 and ProxyLink.ageing?(session),
        do: ProxyLink.renew(link, slug) || session,
        else: session

    # What a forward can carry is the binding's to say, and a renewal may
    # change it.
    carries = session.binding["carries"]

    put =
      Attach.placed(op.rung, op.fullurl, op.given, Secrets.placeholder_for(slug), op.value, carries)

    if Map.has_key?(put, "gap") do
      sideways(
        op,
        "the credential of \"" <>
          slug <>
          "\" goes in the URL, where the proxy " <>
          if(r2, do: "cannot place it", else: "would capture it") <> " (station-attach.md §7)"
      )
    else
      env = Attach.envelope_of(op.fullurl, op.method, typed(put["headers"], op.body), op.body, carries)
      grant = session.binding["grant"]
      state = session.binding["state"]

      cond do
        nil == env ->
          sideways(
            op,
            "the request body of \"" <>
              slug <>
              "\" is " <>
              if(Attach.carried?(carries, "body"), do: "neither text nor bytes", else: "not text") <>
              ", which the proxy cannot carry (station-attach.md §7)"
          )

        r2 and nil == grant ->
          err =
            Error.new(
              "station_no_proxy",
              "the proxy holds no grant for \"" <>
                slug <>
                "\": it reports state \"" <>
                to_string(state) <>
                "\" and resolve \"" <>
                to_string(session.binding["resolve"] || "library") <>
                "\"" <>
                if("pending" == state,
                  do: "; approve it with `voxgig-station approve " <> slug <> "`",
                  else: ""
                )
            )

          Station.emit_err(station, slug, op.corr, err)
          {nil, err}

        true ->
          out =
            ProxyLink.forward(link, session, op.corr, env, %{
              grant: if(r2, do: grant),
              redact: put["redact"],
              credential: put["credential"],
              signal: S.getprop(op.senddef, "signal")
            })

          outcome(op, n, out, [] != put["redact"] or nil != put["credential"])
      end
    end
  end

  # The fetcher types a body its headers leave untyped.
  defp typed(headers, nil), do: headers

  defp typed(headers, _body) do
    if Enum.any?(Map.keys(headers), &("content-type" == String.downcase(to_string(&1)))),
      do: headers,
      else: Map.put(headers, "content-type", "application/json")
  end

  defp outcome(op, n, out, secret) do
    %{station: station, slug: slug, corr: corr, fullurl: fullurl, method: method, started: started} =
      op

    cond do
      Map.has_key?(out, "response") ->
        case relayed(out["response"], reader_of(op.inner)) do
          {:ok, res, read} ->
            responded(station, slug, corr, fullurl, method, res, started, read)

          {:error, message} ->
            Station.emit_http(station, slug, corr, fullurl, method, 0, started, 0)
            Station.emit_err(station, slug, corr, message)
            {nil, message}
        end

      # Cancelled as a direct send would be, and the link stays as it is.
      Map.has_key?(out, "aborted") ->
        err = "request aborted by its signal"
        Station.emit_http(station, slug, corr, fullurl, method, 0, started, 0)
        Station.emit_err(station, slug, corr, err)
        {nil, err}

      # The upstream answered, and its body was cut short, as a direct read
      # may be.
      Map.has_key?(out, "failed") ->
        Station.emit_http(station, slug, corr, fullurl, method, 0, started, 0)
        Station.emit_err(station, slug, corr, out["failed"])
        {nil, scrubbed(station, out["failed"], secret)}

      true ->
        next = Attach.after_forward(op.proxy, op.rung, n, out)
        fresh = if "renew" == next["then"], do: ProxyLink.renew(op.link, slug)

        cond do
          nil != fresh -> attempt(op, fresh, n + 1)
          "renew" == next["then"] -> settle(op, Attach.after_forward(op.proxy, op.rung, n + 1, out), out, secret)
          true -> settle(op, next, out, secret)
        end
    end
  end

  defp settle(op, next, out, secret) do
    %{station: station, slug: slug, corr: corr, fullurl: fullurl, method: method, started: started} =
      op

    if true == next["detach"] do
      ProxyLink.lose(
        op.link,
        if(Map.has_key?(out, "lost"),
          do: "lost: " <> out["message"],
          else: "refused: " <> out["refused"]
        )
      )
    end

    cond do
      "direct" == next["then"] ->
        direct(station, slug, op.entry, op.inner, op.fctx, fullurl, op.senddef, op.fetchdef)

      Map.has_key?(out, "lost") ->
        Station.emit_http(station, slug, corr, fullurl, method, 0, started, 0)

        if Map.has_key?(next, "raise") do
          err =
            Error.new(
              "station_no_proxy",
              "the proxy was lost during the operation (" <> out["message"] <> ")"
            )

          Station.emit_err(station, slug, corr, err)
          {nil, err}
        else
          err = "proxy lost during the operation: " <> out["message"]
          Station.emit_err(station, slug, corr, err)
          {nil, scrubbed(station, err, secret)}
        end

      not Map.has_key?(next, "raise") ->
        message = Station.redact(station, to_string(out["message"]))
        Station.emit_http(station, slug, corr, fullurl, method, 0, started, 0)
        Station.emit_err(station, slug, corr, message)
        {nil, message}

      true ->
        message = Station.redact(station, to_string(out["message"]))
        code = next["raise"]

        err =
          Error.new(
            code,
            cond do
              true == next["detach"] ->
                "the proxy refused the operation (" <> out["refused"] <> ": " <> message <> ")"

              code == out["refused"] ->
                message

              true ->
                "the proxy refused a request this library built: " <> message
            end
          )

        Station.emit_err(station, slug, corr, err)
        {nil, err}
    end
  end

  # The fetcher's own answer (its answered/3), from what the proxy relayed:
  # the body read whole and decoded, its JSON parsed once.
  defp relayed(response, reader) do
    raw = if response["empty"], do: "", else: response["body"]

    headers =
      Enum.reduce(response["headers"], S.jm([]), fn [name, value], acc ->
        S.setprop(acc, String.downcase(name), value)
      end)

    case decoded(raw, S.getprop(headers, "content-encoding")) do
      {:ok, text} ->
        {json, unreadable} =
          if "" != String.trim(text) do
            case reader.(text) do
              {:ok, node} -> {node, false}
              _ -> {nil, true}
            end
          else
            {nil, false}
          end

        status = response["status"]

        res =
          S.jm([
            "status",
            status,
            "statusText",
            if(status < 400, do: "OK", else: "Error"),
            "headers",
            headers,
            "json",
            fn -> json end,
            "body",
            Attach.lossy_text(text),
            "bytes",
            fn -> text end,
            "unreadable",
            unreadable
          ])

        {:ok, res, byte_size(raw)}

      error ->
        error
    end
  end

  # The generated fetcher's own JSON reader, which keeps a body's key order;
  # station's where the transport is not that fetcher.
  defp reader_of(inner) do
    with true <- is_function(inner),
         {:module, mod} <- Function.info(inner, :module),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :safe_json, 1) do
      &mod.safe_json/1
    else
      _ -> &own_json/1
    end
  end

  defp own_json(text) do
    {:ok, to_node(Json.parse(text))}
  rescue
    _ -> :error
  end

  defp decoded("", _encoding), do: {:ok, ""}

  defp decoded(body, encoding) do
    enc = encoding |> to_string() |> String.trim() |> String.downcase()

    try do
      case enc do
        e when e in ["gzip", "x-gzip"] ->
          {:ok, :zlib.gunzip(body)}

        "deflate" ->
          {:ok,
           try do
             :zlib.uncompress(body)
           rescue
             _ -> :zlib.unzip(body)
           end}

        _ ->
          {:ok, body}
      end
    rescue
      e -> {:error, "response body is not valid " <> enc <> " data: " <> Exception.message(e)}
    end
  end

  defp live?(fctx) do
    client = S.getprop(fctx, "client")
    nil != client and "live" == S.getprop(client, "mode")
  end

  # A transport error may quote its URL, which carries a query-placed value,
  # and so may an exception it holds. The error comes back as a scrubbed
  # copy, every binary field rewritten and every exception it holds scrubbed
  # the same way; one whose message still reads unclean becomes a
  # RuntimeError carrying the scrubbed text.
  @doc false
  def scrubbed(_station, err, false), do: err

  def scrubbed(station, err, true) do
    cond do
      is_binary(err) -> Station.redact(station, err)
      is_exception(err) -> scrubbed_exception(station, err)
      true -> err
    end
  end

  defp scrubbed_exception(station, err) do
    copy =
      Enum.reduce(Map.from_struct(err), err, fn
        {key, val}, acc when is_binary(val) -> Map.put(acc, key, Station.redact(station, val))
        {key, val}, acc when is_exception(val) -> Map.put(acc, key, scrubbed_exception(station, val))
        _, acc -> acc
      end)

    text = Exception.message(copy)
    clean = Station.redact(station, text)
    if clean == text, do: copy, else: RuntimeError.exception(clean)
  end

  defp int_of(v) when is_integer(v), do: v
  defp int_of(v) when is_float(v), do: trunc(v)
  defp int_of(_), do: 0

  defp declared_length(res) do
    headers = if S.ismap(res), do: S.getprop(res, "headers"), else: nil

    declared =
      if S.ismap(headers) do
        Enum.find_value(S.keysof(headers), fn k ->
          if "content-length" == String.downcase(to_string(k)), do: S.getprop(headers, k)
        end)
      end

    case declared do
      nil ->
        nil

      v ->
        case Integer.parse(String.trim(to_string(v))) do
          {n, _} -> n
          :error -> 0
        end
    end
  end

  defp body_bytes(res) do
    bytes = if S.ismap(res), do: S.getprop(res, "bytes")
    body = if S.ismap(res), do: S.getprop(res, "body")

    cond do
      is_function(bytes, 0) ->
        case bytes.() do
          read when is_binary(read) -> byte_size(read)
          _ -> 0
        end

      is_binary(body) ->
        byte_size(body)

      true ->
        0
    end
  end

  defp corr_of(fctx) do
    stn = if S.ismap(fctx), do: S.getprop(fctx, "station$"), else: nil
    if S.ismap(stn), do: S.getprop(stn, "corr"), else: nil
  end

  # --- the hook bridge (design station.md 3 item 3) ---
  #
  # Operation semantics correlated with the HTTP events via a
  # per-operation id carried on the SDK's own ctx (the "station$" prop).
  # Hook dispatch ignores return values (the SDK contract), so hook/3
  # always returns nil.
  def hook(nil, _name, _ctx), do: nil

  def hook(%{station: station, slug: slug}, name, ctx) do
    case name do
      "PrePoint" ->
        S.setprop(
          ctx,
          "station$",
          S.jm(["corr", next_corr(), "start", Station.now_ms()])
        )

      "PreDone" ->
        op_event(station, slug, ctx, result_outcome(ctx))

      "PreUnexpected" ->
        op_event(station, slug, ctx, "unexpected")

      _ ->
        nil
    end

    nil
  end

  defp next_corr do
    "c" <> Integer.to_string(:erlang.unique_integer([:positive, :monotonic]))
  end

  def result_outcome(ctx) do
    result = S.getprop(ctx, "result")

    cond do
      nil == result -> "unknown"
      not S.ismap(result) -> "unknown"
      nil != S.getprop(result, "err") -> "err"
      false == S.getprop(result, "ok") -> "err"
      true -> "ok"
    end
  end

  # PrePoint opens the operation; its first terminal stage alone emits.
  defp op_event(station, slug, ctx, outcome) do
    stn = S.getprop(ctx, "station$")

    if S.ismap(stn) and true != S.getprop(stn, "closed") do
      S.setprop(stn, "closed", true)
      emit_op(station, slug, ctx, stn, outcome)
    end
  end

  defp emit_op(station, slug, ctx, stn, outcome) do
    corr = S.getprop(stn, "corr")
    start = S.getprop(stn, "start")

    # ctx.op is the SDK's resolved Operation: name + entity, with "_" as
    # the generated Elixir SDKs' absence sentinel.
    op = S.getprop(ctx, "op")
    entity = sentinel(if(S.ismap(op), do: S.getprop(op, "entity"), else: nil))

    entity =
      if "" == entity do
        ent = S.getprop(ctx, "entity")
        sentinel(if(S.ismap(ent), do: S.getprop(ent, "_name"), else: nil))
      else
        entity
      end

    opname = sentinel(if(S.ismap(op), do: S.getprop(op, "name"), else: nil))

    Station.op_event(station, slug, corr, %{
      "entity" => entity,
      "op" => opname,
      "outcome" => outcome,
      "durationMs" => if(is_integer(start), do: Station.now_ms() - start, else: 0)
    })
  end

  defp sentinel(v), do: if(is_binary(v) and v != "_", do: v, else: "")

  # --- the carried adapter (design station.md 3.1 adopt) ---
  #
  # The retrofit path for SDKs generated without the station feature: a
  # struct feature node shaped exactly like the generated factory's
  # output (Feature.base + installed closures), added via options.extend.
  # It must stay behaviorally identical to the generated feature template
  # in sdkgen-station. See the module doc for why every closure is
  # installed HERE and captures this original node.
  def adapter_feature(station, calleropts) do
    f = S.jm([])
    S.setprop(f, "name", "station")
    S.setprop(f, "version", "0.0.1")
    S.setprop(f, "active", true)
    S.setprop(f, "options", S.jm([]))
    S.setprop(f, "_options", adapter_anchor(S.getprop(calleropts, "feature")))

    S.setprop(f, "init", fn ctx, fopts ->
      merged = if S.ismap(fopts), do: S.clone(fopts), else: S.jm([])
      S.setprop(merged, "station", fn -> station end)
      S.setprop(merged, "calleropts", calleropts)
      S.setprop(f, "_binding", feature_binding(ctx, merged))
      nil
    end)

    Enum.each(["PrePoint", "PreDone", "PreUnexpected"], fn name ->
      S.setprop(f, name, fn ctx ->
        hook(S.getprop(f, "_binding"), name, ctx)
        nil
      end)
    end)

    f
  end

  # The generated constructor adds the active features, in list order or
  # else test first and the rest by name, and only then the carried
  # adapter, at its anchor or else last.
  def adapter_anchor(feature) do
    names =
      cond do
        S.islist(feature) ->
          entries(feature)
          |> Enum.filter(fn entry ->
            "station" != S.getprop(entry, "name") and true == S.getprop(entry, "active")
          end)
          |> Enum.map(&S.getprop(&1, "name"))

        S.ismap(feature) ->
          S.keysof(feature)
          |> Enum.filter(fn name ->
            entry = S.getprop(feature, name)
            "station" != name and S.ismap(entry) and true == S.getprop(entry, "active")
          end)
          |> Enum.sort()

        true ->
          []
      end

    cond do
      Enum.member?(names, "test") -> S.jm(["__after__", "test"])
      [] == names -> S.jm([])
      true -> S.jm(["__before__", hd(names)])
    end
  end

  # --- plain <-> node conversion (the struct seam's edge) ---

  # Deep-convert a struct node into plain Elixir data (string-keyed maps,
  # lists, scalars) for the pure modules (descriptor normalization).
  # Non-node values (closures included) pass through.
  def plain(v) do
    cond do
      S.ismap(v) ->
        Map.new(S.keysof(v), fn k -> {k, plain(S.getprop(v, k))} end)

      S.islist(v) ->
        n = S.size(v)

        if n == 0 do
          []
        else
          Enum.map(0..(n - 1), fn i -> plain(S.getelem(v, i)) end)
        end

      true ->
        v
    end
  end

  # Deep-convert plain Elixir maps/lists into struct nodes; existing
  # nodes (and scalars/closures) pass through.
  def to_node(v) do
    cond do
      S.ismap(v) or S.islist(v) ->
        v

      is_map(v) and not is_struct(v) ->
        S.jm(Enum.flat_map(v, fn {k, x} -> [to_string(k), to_node(x)] end))

      # A keyword list is options, as Station.new reads one; [] stays a list.
      is_list(v) and [] != v and Keyword.keyword?(v) ->
        S.jm(Enum.flat_map(v, fn {k, x} -> [to_string(k), to_node(x)] end))

      is_list(v) ->
        S.jt(Enum.map(v, &to_node/1))

      true ->
        v
    end
  end
end
