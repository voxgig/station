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
# THE STRUCT SCOPE. A generated SDK that runs each call in a struct scope
# frees, when the call ends, the nodes the call made that its result does
# not reach. Station keeps no node a call made, and moves no node-making
# work to another process; a client its cache holds goes through keep/1.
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
#  - the station handle rides the options as a CLOSURE (handle/2): the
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
  alias Voxgig.Station.Allow
  alias Voxgig.Station.Attach
  alias Voxgig.Station.Error
  alias Voxgig.Station.Json
  alias Voxgig.Station.ProxyLink
  alias Voxgig.Station.Secrets

  alias Voxgig.Struct, as: S

  # --- binding forms (the node-building half of Station.options/connect) ---

  @pending :"voxgig_station$pending"

  # A caller's options as plain data, which construction strips. A
  # feature on extend keeps its identity, since its closures hold it.
  def plain_options(opts) do
    cond do
      S.ismap(opts) ->
        Map.new(S.keysof(opts), &{&1, plain_option(&1, S.getprop(opts, &1))})

      is_map(opts) and not is_struct(opts) ->
        Map.new(opts, fn {k, v} -> {to_string(k), plain_option(to_string(k), v)} end)

      is_list(opts) and [] != opts and Keyword.keyword?(opts) ->
        plain_options(Map.new(opts))

      true ->
        %{}
    end
  end

  defp plain_option("extend", list) do
    cond do
      S.islist(list) -> entries(list)
      is_list(list) -> list
      true -> deep_plain(list)
    end
  end

  defp plain_option(_key, value), do: deep_plain(value)

  defp deep_plain(v) do
    cond do
      S.ismap(v) or S.islist(v) -> plain(v)
      is_map(v) and not is_struct(v) -> Map.new(v, fn {k, x} -> {to_string(k), deep_plain(x)} end)
      is_list(v) -> Enum.map(v, &deep_plain/1)
      true -> v
    end
  end

  # The activation entry's closure: it answers the station, and this
  # token alone the values its construction took out (design station.md
  # 3.6). It rides the options, which an app may inspect, and a closure
  # shows nothing it holds.
  def handle(station, pending), do: fn ask -> if @pending === ask, do: pending, else: station end

  def pending_of(handle) when is_function(handle, 1) do
    case safe_call(fn -> handle.(@pending) end) do
      %{taken: _, named: _} = pending -> pending
      _ -> nil
    end
  end

  def pending_of(_handle), do: nil

  # The node a generated constructor accepts. connect/adopt carry the
  # adapter on options.extend for SDKs generated without the station
  # feature (design station.md 3.1 adopt); when the generated feature
  # exists both are active on one client, and the second arrival into
  # feature_binding is made inert by Station.bound_entry.
  def assembled(options, carry) do
    out = to_node(options)

    if carry do
      own = station_entry(S.getprop(out, "feature"))
      adapter = adapter_feature(S.getprop(own, "station"), S.getprop(own, "calleropts"))
      current = S.getprop(out, "extend")

      if S.islist(current),
        do: S.setprop(current, S.size(current), adapter),
        else: S.setprop(out, "extend", S.jt([adapter]))
    end

    out
  end

  # sdkgen's ordered form of options.feature is a list of named entries.
  defp station_entry(feature) do
    if S.islist(feature),
      do: Enum.find(entries(feature), &("station" == S.getprop(&1, "name"))),
      else: S.getprop(feature, "station")
  end

  defp entries(list) do
    n = S.size(list)
    if 0 == n, do: [], else: Enum.map(0..(n - 1), &S.getelem(list, &1))
  end

  # The operation a context names, if it names one, as Voxgig.Station.Allow
  # reads it.
  def op_of(ctx) do
    op = if S.ismap(ctx), do: S.getprop(ctx, "op")
    name = if S.ismap(op), do: S.getprop(op, "name")

    if named?(name) do
      req = S.getprop(ctx, if("data" == S.getprop(op, "input"), do: "reqdata", else: "reqmatch"))
      action = if S.ismap(req), do: S.getprop(req, "$action")
      entity = S.getprop(op, "entity")
      found = %{"name" => name}
      found = if named?(entity), do: Map.put(found, "entity", entity), else: found
      if is_binary(action) and "" != action, do: Map.put(found, "action", action), else: found
    end
  end

  # An SDK names no entity as '' or '_'.
  defp named?(v), do: is_binary(v) and "" != v and "_" != v

  # --- the binding (design station.md 3 items 1-4) ---

  # Resolve the station this activation binds to: an explicit handle in
  # the feature options (connect/adopt and Station.options/3 pass one, as
  # a closure), else the ambient instance. No station open -> nil: an
  # activated feature with no opened station is an inert no-op that emits
  # nothing and fails nothing (design station.md 3.1).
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
      is_function(v, 1) ->
        handle = safe_call(fn -> v.(nil) end)
        if Station.alive?(handle), do: handle, else: nil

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

      guard_position(client)

      # `secret` is a name or a list of names, which registration checks.
      ident =
        if S.ismap(fopts),
          do:
            Map.new(["as", "instance", "station"], &{&1, S.getprop(fopts, &1)})
            |> Map.put("secret", plain(S.getprop(fopts, "secret"))),
          else: %{}

      # Registration reads the SDK's options and writes nothing into them:
      # an SDK reads its options once, before any feature inits (design
      # station.md 3.6).
      {binding, _block} =
        Station.register(
          station,
          client,
          plain(S.getprop(ctx, "config")),
          ident,
          plain(S.getprop(ctx, "options"))
        )

      slug = binding.plugin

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
      block = Station.block_for(station, slug)
      policy = if is_map(block), do: block["policy"], else: nil

      # Design station.md 16: the allowlist, in every mode, before every
      # other check.
      allowed(station, slug, corr, policy, fctx, fetchdef)

      # Fail-closed means traffic (station.md 2.1): under `require` every
      # operation waits, bounded, for attachment - the operation path, never
      # the constructor.
      if require and Map.has_key?(Station.routed(station, rung, live), "raise") do
        throw({:station_ret, no_proxy_require(station, slug, corr)})
      end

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

  defp allowed(station, slug, corr, policy, fctx, fetchdef) do
    allow = if is_map(policy), do: policy["allow"]

    if nil != allow do
      op = op_of(fctx)

      method =
        case S.getprop(fetchdef, "method") do
          m when m in [nil, ""] -> "GET"
          m -> to_string(m)
        end

      code = Allow.allow_check(allow, op, method)

      if "ok" != code do
        err = Allow.allow_refusal(code, slug, op, method)
        Station.emit_err(station, slug, corr, err)
        throw({:station_ret, {nil, err}})
      end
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
      {fullurl_filled, senddef} = filled(slug, entry, fullurl, senddef, fetchdef)

      # Injection: at the last boundary, below every recording feature,
      # and never into mock transports (station.md 3.3) - in test/mock
      # modes the placeholder rides through untouched, so real
      # credentials never enter in-memory mock stores. Copy-on-inject:
      # fetchdef.headers IS spec.headers and ctrl.explain holds the
      # fetchdef by reference, so the fetchdef (headers included) is
      # cloned before the swap - the object graph reachable from
      # ctx/spec/ctrl keeps what the SDK put there (station.md 5.3).
      {senddef, sendurl, placed} =
        if live and nil != entry and "R1" == entry.rung and
             carries?(placeholder, fullurl_filled, senddef) do
          value = credential_of(station, slug, corr)
          d = if senddef == fetchdef, do: S.clone(fetchdef), else: senddef
          headers = S.getprop(d, "headers")
          {sendurl, sent} = Secrets.substitute(fullurl_filled, plain(headers), placeholder, value)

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

          {d, sendurl, sendurl != fullurl_filled or defplaced}
        else
          {senddef, fullurl_filled, false}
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

  defp credential_of(station, slug, corr) do
    case Station.credential_of(station, slug) do
      {:ok, value} ->
        value

      {:error, err} ->
        Station.emit_err(station, slug, corr, err)
        throw({:station_ret, {nil, err}})
    end
  end

  # A request whose SDK placed its own credential needs no value (design
  # station.md 3.6).
  defp carries?(placeholder, url, def) do
    defurl = S.getprop(def, "url")

    Secrets.holds(url, plain(S.getprop(def, "headers")), placeholder) or
      (is_binary(defurl) and Secrets.holds(defurl, nil, placeholder))
  end

  # Design station.md 5.3: the placeholder where the SDK placed no
  # credential, in a copy of the fetchdef.
  defp filled(slug, entry, url, senddef, fetchdef) do
    if nil == entry or "none" == entry.rung or false == entry.place do
      {url, senddef}
    else
      defurl = S.getprop(senddef, "url")
      defurl = if is_binary(defurl), do: defurl

      headers =
        case plain(S.getprop(senddef, "headers")) do
          map when is_map(map) -> map
          _ -> %{}
        end

      out = Secrets.fill(entry.place, Secrets.placeholder_for(slug), url, defurl, headers)

      if out["headers"] == headers and out["url"] == url and out["defurl"] == defurl do
        {url, senddef}
      else
        d = if senddef == fetchdef, do: S.clone(fetchdef), else: senddef
        S.setprop(d, "headers", to_node(out["headers"]))
        if nil != defurl, do: S.setprop(d, "url", out["defurl"])
        {out["url"], d}
      end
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
    {fullurl, senddef} = filled(slug, entry, fullurl, senddef, fetchdef)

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
        value =
          if "R1" == rung and carries?(Secrets.placeholder_for(slug), fullurl, senddef),
            do: credential_of(station, slug, op.corr),
            else: ""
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
  # PrePoint answers the allowlist's refusal of the operation, which the
  # caller places at ctx.out.point, where the SDK's own short-circuit ends
  # the operation before its request (design station.md 16); every other
  # hook answers nil.
  def hook(nil, _name, _ctx), do: nil

  def hook(%{station: station, slug: slug}, name, ctx) do
    case name do
      "PrePoint" ->
        corr = next_corr()
        S.setprop(ctx, "station$", S.jm(["corr", corr, "start", Station.now_ms()]))
        Station.refused(station, slug, op_of(ctx), corr)

      "PreDone" ->
        op_event(station, slug, ctx, result_outcome(ctx))
        nil

      "PreUnexpected" ->
        op_event(station, slug, ctx, "unexpected")
        nil

      _ ->
        nil
    end
  end

  # The carried adapter cannot name the SDK's error module, so it places
  # station's own error, which the SDK's short-circuit takes as any other.
  defp place_refusal(ctx, refused) do
    out = if is_exception(refused) and S.ismap(ctx), do: S.getprop(ctx, "out")
    if S.ismap(out), do: S.setprop(out, "point", refused)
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
  def adapter_feature(handle, calleropts) do
    f = S.jm([])
    S.setprop(f, "name", "station")
    S.setprop(f, "version", "0.0.1")
    S.setprop(f, "active", true)
    S.setprop(f, "options", S.jm([]))
    S.setprop(f, "_options", adapter_anchor(S.getprop(calleropts, "feature")))

    S.setprop(f, "init", fn ctx, fopts ->
      merged = if S.ismap(fopts), do: S.clone(fopts), else: S.jm([])
      S.setprop(merged, "station", handle)
      S.setprop(merged, "calleropts", calleropts)
      S.setprop(f, "_binding", feature_binding(ctx, merged))
      nil
    end)

    Enum.each(["PrePoint", "PreDone", "PreUnexpected"], fn name ->
      S.setprop(f, name, fn ctx ->
        place_refusal(ctx, hook(S.getprop(f, "_binding"), name, ctx))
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

  # Struct copies without scopes have no keep/1, and need none.
  def keep(value) do
    if Code.ensure_loaded?(S) and function_exported?(S, :keep, 1), do: S.keep(value), else: value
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
