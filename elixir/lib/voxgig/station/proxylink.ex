# The link to the proxy (docs/design/station-attach.md): the probe, a
# session per instance with its heartbeat, event batches and the reprobe
# backoff, in a process of its own that never holds the caller. Ports
# typescript/src/attach.ts's ProxyLink. Each exchange is HTTP/1.1 over a
# connection of its own: the link speaks http only.

defmodule Voxgig.Station.ProxyLink do
  use GenServer

  alias Voxgig.Station.Attach
  alias Voxgig.Station.Descriptor
  alias Voxgig.Station.Json

  @poll 50

  # Refused before a byte left the process, so a direct send cannot repeat it.
  @undelivered [:econnrefused, :nxdomain, :ehostunreach, :enetunreach, :eaddrnotavail]

  # --- the caller's side ---

  # nil for `off`; else the link, already solo where the opening says so.
  def start(proxy, warn, app, owner) do
    token = Attach.read_token()
    open = Attach.opening(proxy, System.get_env("VOXGIG_STATION_URL"), nil != token)

    if "off" == open["link"] do
      nil
    else
      args = %{proxy: proxy, open: open, token: token, warn: warn, app: app, owner: owner}
      {:ok, link} = GenServer.start(__MODULE__, args)
      if "solo" == open["link"], do: warn.(open["cause"])
      link
    end
  end

  # The state `route` reads; a probe that outlived its wait counts as failed
  # once settled. A lost proxy is probed again first, with backoff.
  def link_state(link, settled \\ false), do: call(link, {:state, settled}, "solo")

  def attached?(link), do: "attached" == call(link, {:state, false}, "solo")

  # Attached within the wait? A probe that already failed answers at once.
  def attached(link, wait), do: call(link, {:attached, wait}, false)

  def bind(link, ref, descriptor, instance), do: GenServer.cast(link, {:bind, ref, descriptor, instance})

  def session(link, ref, wait \\ Attach.attach_wait()), do: call(link, {:session, ref, wait}, nil)

  # A fresh session and grant (design station.md 3.4: a grant renews only by
  # re-registering).
  def renew(link, ref), do: call(link, {:renew, ref}, nil)

  def ageing?(session) do
    ttl = session.binding["grantTtlSeconds"]
    is_number(ttl) and ttl > 0 and now() - session.at > ttl * 1000 * 2 / 3
  end

  # Lost after attaching (station.md 14): solo now, and probe again with
  # backoff.
  def lose(link, cause), do: call(link, {:lose, cause}, :ok)

  def queue_event(link, ev), do: GenServer.cast(link, {:event, ev})

  def status(link), do: call(link, :status, nil)

  # Flushes, then ends every session, within its bound; the final status.
  def close(link), do: call(link, :close, nil)

  # One operation through POST /v1/forward, from the caller's process. The
  # outcome holds `response`, `refused`, `lost`, `aborted` by the caller's
  # signal, or `failed` reading a relayed answer.
  def forward(link, session, corr, env, extra) do
    case call(link, :endpoint, nil) do
      nil ->
        %{"lost" => %{"delivered" => false}, "message" => "the link is closed"}

      {base, token} ->
        headers =
          Attach.wire_headers(
            token,
            "/v1/forward",
            Attach.forward_headers(
              session.id,
              session.instance,
              corr,
              extra[:grant],
              extra[:redact],
              extra[:credential]
            )
          )

        sent =
          exchange(base, "POST", "/v1/forward", headers, Descriptor.canonical_serialize(env),
            deadline: Attach.forward_timeout(),
            signal: extra[:signal],
            relayed: true
          )

        forwarded(sent)
    end
  end

  defp forwarded({:ok, status, raw, body}) do
    case Attach.answer_of(raw, body) do
      %{"lost" => lost} ->
        %{
          "lost" => lost,
          "message" => "proxy answered " <> Integer.to_string(status) <> " without an upstream status"
        }

      %{"refused" => _} = refused ->
        refused

      %{"response" => response} ->
        %{"response" => Map.put(response, "body", body)}
    end
  end

  defp forwarded(:aborted), do: %{"aborted" => true}
  defp forwarded({:failed, why}), do: %{"failed" => why}

  defp forwarded({:error, reason, delivered}),
    do: %{"lost" => %{"delivered" => delivered}, "message" => describe(reason)}

  defp call(link, msg, default) do
    case GenServer.call(link, msg, :infinity) do
      {value, [], _warn} ->
        value

      {value, warnings, warn} ->
        Enum.each(warnings, warn)
        value
    end
  catch
    :exit, _ -> default
  end

  # --- the link's own process ---

  @impl true
  def init(args) do
    Process.monitor(args.owner)
    open = args.open
    url = open["url"]
    mode = if "require" == args.proxy, do: "require", else: "auto"

    st = %{
      mode: mode,
      url: url,
      base: Attach.http_base(url),
      token: args.token,
      state: :probing,
      cause: "",
      probe: nil,
      probe_waiters: [],
      ever: false,
      next_probe: 0,
      backoff: Attach.backoff_min(),
      known: %{},
      sessions: %{},
      registering: %{},
      regs: %{},
      polls: %{},
      queue: :queue.new(),
      queued: 0,
      drops: 0,
      flushing: 0,
      again: false,
      flush_timer: nil,
      beat_timer: nil,
      beat_every: 0,
      closing: false,
      close: nil,
      warnings: [],
      warn: args.warn,
      app: args.app
    }

    # The opening's own warning is the caller's to emit.
    st =
      if "solo" == open["link"],
        do: %{solo(st, open["cause"]) | warnings: []},
        else: start_probe(st)

    {:ok, st}
  end

  @impl true
  def handle_call({:state, settled}, _from, st) do
    st = maybe_reprobe(st)

    state =
      cond do
        :closed == st.state -> "solo"
        settled and :probing == st.state -> "solo"
        true -> Atom.to_string(st.state)
      end

    reply(state, st)
  end

  def handle_call({:attached, wait}, from, st) do
    st = maybe_reprobe(st)

    case st.state do
      :attached ->
        reply(true, st)

      :probing ->
        timer = Process.send_after(self(), {:probe_wait_over, from}, wait)
        noreply(%{st | probe_waiters: [{from, timer} | st.probe_waiters]})

      _ ->
        reply(false, st)
    end
  end

  def handle_call({:session, ref, wait}, from, st), do: await_session(st, ref, wait, from)

  def handle_call({:renew, ref}, from, st) do
    await_session(drop_session(st, ref), ref, Attach.attach_wait(), from)
  end

  def handle_call({:lose, cause}, _from, st), do: reply(:ok, lose_link(st, cause))

  def handle_call(:endpoint, _from, st) do
    if :closed == st.state or nil == st.token, do: reply(nil, st), else: reply({st.base, st.token}, st)
  end

  def handle_call(:status, _from, st), do: reply(status_of(st), st)

  def handle_call(:close, from, st) do
    was = st.state
    st = unfollow_all(stop_timers(%{st | closing: true}))

    if :attached == was do
      timer = Process.send_after(self(), :close_over, Attach.close_wait())
      st = flush(%{st | close: %{from: from, timer: timer, phase: :flush, pending: 0}})
      noreply(check_close(st))
    else
      st = %{st | state: :closed, sessions: %{}}
      GenServer.reply(from, {status_of(st), [], st.warn})
      {:stop, :normal, st}
    end
  end

  def handle_call({:registered, tag, result}, _from, st) do
    {reg, regs} = Map.pop(st.regs, tag)
    st = %{st | regs: regs}
    ref = reg && reg.ref
    current = ref != nil and st.registering[ref] == tag
    st = if current, do: %{st | registering: Map.delete(st.registering, ref)}, else: st

    {session, st} =
      case result do
        {:ok, s} when current and :attached == st.state and not st.closing ->
          st = %{st | sessions: Map.put(st.sessions, ref, s)}
          {s, follow(schedule_flush(start_beat(st)), s)}

        {:ok, s} when :attached == st.state and st.closing and nil != ref ->
          {own, st} = take_own(st, ref)
          {nil, end_session(st, s.id, :closing, own)}

        {:ok, s} ->
          {nil, end_session(st, s.id, :closing)}

        {:lost, cause} ->
          {nil, if(current, do: lose_link(st, cause), else: st)}
      end

    Enum.each((reg && reg.waiters) || [], fn {from, timer} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, {session, [], st.warn})
    end)

    reply(:ok, check_close(st))
  end

  @impl true
  def handle_cast({:bind, ref, descriptor, instance}, st) do
    st = %{st | known: Map.put(st.known, ref, %{descriptor: descriptor, instance: instance})}
    noreply(if :attached == st.state, do: ensure_registering(st, ref), else: st)
  end

  def handle_cast({:event, ev}, st), do: noreply(queue(st, ev))

  @impl true
  def handle_info({:probed, tag, result}, %{probe: tag} = st) do
    st = %{st | probe: nil}

    st =
      case result do
        %{"link" => "attached"} when :closed != st.state and not st.closing -> attach(st)
        %{"cause" => cause} -> failed(st, cause)
        _ -> st
      end

    noreply(st)
  end

  def handle_info({:probed, _tag, _result}, st), do: noreply(st)

  def handle_info({:probe_wait_over, from}, st) do
    case List.keytake(st.probe_waiters, from, 0) do
      {{^from, _}, rest} ->
        GenServer.reply(from, {false, [], st.warn})
        noreply(%{st | probe_waiters: rest})

      nil ->
        noreply(st)
    end
  end

  def handle_info({:session_wait_over, tag, from}, st) do
    case st.regs[tag] do
      %{waiters: waiters} = reg ->
        case List.keytake(waiters, from, 0) do
          {{^from, _}, rest} ->
            GenServer.reply(from, {nil, [], st.warn})
            noreply(%{st | regs: Map.put(st.regs, tag, %{reg | waiters: rest})})

          nil ->
            noreply(st)
        end

      _ ->
        noreply(st)
    end
  end

  def handle_info(:flush, st), do: noreply(flush(%{st | flush_timer: nil}))

  def handle_info({:posted, id, count, status}, st) do
    st = posted(st, id, count, status)
    st = %{st | flushing: st.flushing - 1}

    st =
      if 0 == st.flushing and st.again,
        do: flush(%{st | again: false}),
        else: st

    noreply(check_close(st))
  end

  def handle_info({:beat_posted, id, status}, st), do: noreply(posted(st, id, 0, status))

  def handle_info({:own_posted, id, count, status}, st), do: noreply(posted(st, id, count, status))

  def handle_info(:beat, st) do
    if :attached == st.state and not st.closing do
      st = Enum.reduce(Map.values(st.sessions), st, &follow(&2, &1))
      st = flush(%{st | beat_timer: Process.send_after(self(), :beat, st.beat_every)})
      Enum.each(st.sessions, fn {_ref, s} -> post(st, s.id, [], :beat_posted) end)
      noreply(st)
    else
      noreply(%{st | beat_timer: nil})
    end
  end

  def handle_info({:polled, id, tag, answered}, st) do
    case st.polls[id] do
      {^tag, _pid} ->
        st = %{st | polls: Map.delete(st.polls, id)}
        s = Enum.find(Map.values(st.sessions), &(id == &1.id))

        cond do
          nil == answered or st.closing or nil == s -> noreply(st)
          answered != s.binding["version"] -> noreply(ensure_registering(drop_session(st, s.ref), s.ref))
          true -> noreply(follow(st, s))
        end

      _ ->
        noreply(st)
    end
  end

  def handle_info({:ended, :closing}, st) do
    noreply(check_close(update_in_close(st, &%{&1 | pending: &1.pending - 1})))
  end

  def handle_info({:ended, _}, st), do: noreply(st)

  def handle_info(:close_over, st), do: finish_close(st)

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, st), do: {:stop, :normal, st}

  def handle_info(_msg, st), do: noreply(st)

  @impl true
  def terminate(_reason, st), do: unfollow_all(st)

  # A warning a call brings about goes back to the caller to emit; any other
  # is emitted from a process of its own, as the station's taps may call the
  # link.
  defp reply(value, st) do
    {:reply, {value, Enum.reverse(st.warnings), st.warn}, %{st | warnings: []}}
  end

  defp noreply(%{warnings: []} = st), do: {:noreply, st}

  defp noreply(st) do
    warnings = Enum.reverse(st.warnings)
    warn = st.warn
    spawn(fn -> Enum.each(warnings, warn) end)
    {:noreply, %{st | warnings: []}}
  end

  # --- sessions ---

  defp await_session(st, ref, wait, from) do
    case st.sessions[ref] do
      nil ->
        st = ensure_registering(st, ref)

        case st.registering[ref] do
          nil ->
            reply(nil, st)

          tag ->
            timer = Process.send_after(self(), {:session_wait_over, tag, from}, wait)
            reg = st.regs[tag]
            noreply(%{st | regs: Map.put(st.regs, tag, %{reg | waiters: [{from, timer} | reg.waiters]})})
        end

      s ->
        reply(s, st)
    end
  end

  # An instance bound before the probe answers registers when it does.
  defp ensure_registering(st, ref) do
    cond do
      Map.has_key?(st.registering, ref) or not Map.has_key?(st.known, ref) ->
        st

      :attached == st.state ->
        register(st, ref)

      :probing == st.state ->
        tag = make_ref()
        regs = Map.put(st.regs, tag, %{ref: ref, waiters: [], started: false})
        %{st | registering: Map.put(st.registering, ref, tag), regs: regs}

      true ->
        st
    end
  end

  defp register(st, ref, tag \\ nil) do
    tag = tag || make_ref()
    known = st.known[ref]
    link = self()
    base = st.base
    token = st.token

    body =
      Descriptor.canonical_serialize(%{
        "descriptor" => known.descriptor,
        "process" => %{"pid" => os_pid(), "lang" => "elixir", "app" => st.app},
        "instance" => known.instance
      })

    spawn(fn ->
      result = registration(base, token, ref, known.instance, body)

      case hand_over(link, {:registered, tag, result}) do
        {_ok, warnings, warn} -> Enum.each(warnings, warn)
        # A link closed before the answer cannot end the session it names.
        :gone -> with({:ok, s} <- result, do: delete_session(base, token, s.id))
      end
    end)

    reg = Map.get(st.regs, tag, %{ref: ref, waiters: []})
    regs = Map.put(st.regs, tag, Map.put(reg, :started, true))
    %{st | registering: Map.put(st.registering, ref, tag), regs: regs}
  end

  defp registration(base, token, ref, instance, body) do
    headers = Attach.wire_headers(token, "/v1/register", %{"content-type" => "application/json"})

    case exchange(base, "POST", "/v1/register", headers, body, deadline: Attach.call_timeout()) do
      {:ok, status, _raw, text} ->
        parsed =
          try do
            Json.parse(text)
          rescue
            _ -> nil
          end

        case parsed do
          %{"session" => id} = answer when 200 == status and is_binary(id) ->
            binding = if is_map(answer["binding"]), do: answer["binding"], else: %{}
            {:ok, %{id: id, ref: ref, instance: instance, binding: binding, at: now()}}

          _ ->
            code = (Attach.wire_error(text) || %{})["code"] || "status " <> Integer.to_string(status)
            {:lost, "register refused: " <> code}
        end

      {:error, reason, _delivered} ->
        {:lost, "lost: " <> describe(reason)}
    end
  end

  # A grant renews only by registering again (station.md 3.4).
  defp drop_session(st, ref) do
    {old, sessions} = Map.pop(st.sessions, ref)
    st = %{st | sessions: sessions}
    if nil != old, do: end_session(unfollow(st, old.id), old.id, nil), else: st
  end

  # Held open while the session lives: a version that moves registers the
  # instance again, and a poll that fails waits for the next heartbeat. A
  # poll ends with its process, which closes its socket.
  defp follow(st, s) do
    version = s.binding["version"]

    if st.closing or :attached != st.state or Map.has_key?(st.polls, s.id) or
         not is_number(version) or s.id != st.sessions[s.ref][:id] do
      st
    else
      tag = make_ref()
      link = self()
      base = st.base
      token = st.token
      id = s.id

      path =
        "/v1/policy/" <>
          URI.encode(s.instance, &URI.char_unreserved?/1) <> "?version=" <> Attach.js_string(version)

      pid =
        spawn(fn ->
          headers = Attach.wire_headers(token, path, %{})
          sent = exchange(base, "GET", path, headers, nil, deadline: Attach.poll_timeout())
          send(link, {:polled, id, tag, polled(sent)})
        end)

      %{st | polls: Map.put(st.polls, id, {tag, pid})}
    end
  end

  defp polled({:ok, 200, _raw, text}) do
    case Json.parse(text) do
      %{"version" => version} when is_number(version) -> version
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp polled(_failed), do: nil

  defp unfollow(st, id) do
    case Map.pop(st.polls, id) do
      {{_tag, pid}, polls} ->
        Process.exit(pid, :kill)
        %{st | polls: polls}

      {nil, _} ->
        st
    end
  end

  defp unfollow_all(st) do
    Enum.each(Map.values(st.polls), fn {_tag, pid} -> Process.exit(pid, :kill) end)
    %{st | polls: %{}}
  end

  # What waited for the session goes under it before it ends.
  defp end_session(st, id, why, own \\ []) do
    link = self()
    base = st.base
    token = st.token

    spawn(fn ->
      if [] != own, do: send(link, {:own_posted, id, length(own), post_lines(base, token, id, own)})
      delete_session(base, token, id)
      send(link, {:ended, why})
    end)

    if :closing == why, do: update_in_close(st, &%{&1 | pending: &1.pending + 1}), else: st
  end

  defp hand_over(link, msg) do
    GenServer.call(link, msg, :infinity)
  catch
    :exit, _ -> :gone
  end

  defp delete_session(base, token, id) do
    headers = Attach.wire_headers(token, "/v1/session", %{"station-session" => id})
    exchange(base, "DELETE", "/v1/session", headers, nil, deadline: Attach.close_wait())
  end

  # --- the probe and the link's state ---

  defp start_probe(st) do
    tag = make_ref()
    link = self()
    base = st.base
    token = st.token
    spawn(fn -> send(link, {:probed, tag, probe(base, token)}) end)
    %{st | state: :probing, probe: tag}
  end

  # Nothing the far end sends may raise here: nobody awaits it under auto.
  defp probe(base, token) do
    nonce = Attach.new_nonce()
    ask = Attach.probe_request(token, nonce)

    case exchange(base, "GET", ask["path"], ask["headers"], nil, deadline: Attach.probe_timeout()) do
      {:ok, status, raw, body} ->
        health = %{
          "status" => status,
          "proof" => Attach.raw_header(raw, "station-proof"),
          "body" => Attach.lossy_text(body)
        }

        Attach.verdict(token, nonce, health)

      {:error, reason, delivered} ->
        none = Attach.verdict(token, nonce, nil)["cause"]
        cause = if delivered, do: none <> ": " <> describe(reason), else: none
        %{"link" => "solo", "cause" => cause}
    end
  rescue
    e -> %{"link" => "solo", "cause" => "not found: " <> Exception.message(e)}
  end

  defp attach(st) do
    st = %{st | state: :attached, cause: "", ever: true, backoff: Attach.backoff_min()}
    st = answer_probe_waiters(st, true)

    st =
      Enum.reduce(Map.keys(st.known), st, fn ref, st ->
        case st.registering[ref] do
          nil -> register(st, ref)
          tag -> if false == st.regs[tag].started, do: register(st, ref, tag), else: st
        end
      end)

    schedule_flush(start_beat(st))
  end

  defp failed(st, cause) do
    st = if :closed != st.state, do: solo(st, cause), else: st
    st = answer_probe_waiters(st, false)

    # Registrations waiting on the probe answer with no session.
    {waiting, regs} = Enum.split_with(st.regs, fn {_tag, reg} -> false == reg.started end)

    Enum.each(waiting, fn {_tag, reg} ->
      Enum.each(reg.waiters, fn {from, timer} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, {nil, [], st.warn})
      end)
    end)

    dropped = MapSet.new(waiting, &elem(&1, 0))

    %{
      st
      | regs: Map.new(regs),
        registering: Map.reject(st.registering, fn {_ref, tag} -> MapSet.member?(dropped, tag) end)
    }
  end

  defp answer_probe_waiters(st, value) do
    Enum.each(st.probe_waiters, fn {from, timer} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, {value, [], st.warn})
    end)

    %{st | probe_waiters: []}
  end

  defp lose_link(st, cause) do
    if :attached == st.state,
      do: solo(%{unfollow_all(st) | sessions: %{}, registering: %{}}, cause),
      else: st
  end

  defp solo(st, cause) do
    st = stop_timers(%{st | state: :solo, cause: cause})

    st =
      if Attach.reprobes?(st.mode, st.ever),
        do: %{st | next_probe: now() + st.backoff, backoff: Attach.next_backoff(st.backoff)},
        else: st

    %{st | warnings: [cause | st.warnings]}
  end

  defp maybe_reprobe(st) do
    cond do
      :solo != st.state or nil == st.base or not Attach.reprobes?(st.mode, st.ever) ->
        st

      now() < st.next_probe ->
        st

      true ->
        # A proxy started since the last probe may have written the token, or
        # a new one.
        case Attach.read_token() do
          nil -> failed(%{st | token: nil}, "not found")
          token -> start_probe(%{st | token: token})
        end
    end
  end

  # --- events ---

  defp queue(st, ev) do
    cond do
      :closed == st.state ->
        st

      :solo == st.state and not Attach.reprobes?(st.mode, st.ever) ->
        st

      true ->
        line = Descriptor.canonical_serialize(ev)
        ref = if is_map(ev) and is_binary(ev["plugin"]), do: ev["plugin"]
        queue = :queue.in({line, ref}, st.queue)
        st = %{st | queue: queue, queued: st.queued + 1}
        schedule_flush(trim(st))
    end
  end

  defp trim(st) do
    if st.queued > Attach.queue_max() do
      {_, queue} = :queue.out(st.queue)
      trim(%{st | queue: queue, queued: st.queued - 1, drops: st.drops + 1})
    else
      st
    end
  end

  defp schedule_flush(st) do
    if st.closing or nil != st.flush_timer or :attached != st.state or 0 == st.queued do
      st
    else
      %{st | flush_timer: Process.send_after(self(), :flush, Attach.flush_delay())}
    end
  end

  # What was queued behind a batch in flight goes once that batch settles.
  defp flush(st) do
    if 0 < st.flushing, do: %{st | again: true}, else: send_queued(st)
  end

  defp send_queued(st) do
    if :attached != st.state or 0 == map_size(st.sessions) do
      st
    else
      any = st.sessions |> Map.values() |> hd()

      {batches, keep} =
        Enum.reduce(:queue.to_list(st.queue), {%{}, []}, fn {line, ref} = item, {batches, keep} ->
          s =
            cond do
              nil == ref -> any
              Map.has_key?(st.sessions, ref) -> st.sessions[ref]
              Map.has_key?(st.known, ref) -> nil
              true -> any
            end

          if nil == s,
            do: {batches, [item | keep]},
            else: {Map.update(batches, s.id, [line], &[line | &1]), keep}
        end)

      keep = Enum.reverse(keep)
      Enum.each(batches, fn {id, lines} -> post(st, id, Enum.reverse(lines), :posted) end)

      %{
        st
        | queue: :queue.from_list(keep),
          queued: length(keep),
          flushing: st.flushing + map_size(batches)
      }
    end
  end

  defp post(st, id, lines, kind) do
    link = self()
    base = st.base
    token = st.token

    spawn(fn ->
      status = post_lines(base, token, id, lines)

      case kind do
        :posted -> send(link, {:posted, id, length(lines), status})
        :beat_posted -> send(link, {:beat_posted, id, status})
      end
    end)
  end

  defp post_lines(base, token, id, lines) do
    headers =
      Attach.wire_headers(token, "/v1/events", %{
        "station-session" => id,
        "content-type" => "application/x-ndjson"
      })

    body = if [] == lines, do: "", else: Enum.join(lines, "\n") <> "\n"

    case exchange(base, "POST", "/v1/events", headers, body, deadline: Attach.call_timeout()) do
      {:ok, status, _raw, _body} -> status
      _ -> 0
    end
  end

  # The events that waited for this instance's session, which a close ends at once.
  defp take_own(st, ref) do
    {own, keep} = Enum.split_with(:queue.to_list(st.queue), fn {_line, r} -> ref == r end)
    {Enum.map(own, &elem(&1, 0)), %{st | queue: :queue.from_list(keep), queued: length(keep)}}
  end

  # A 404 to a batch means the proxy has dropped that session.
  defp posted(st, id, count, status) do
    st = if 200 != status, do: %{st | drops: st.drops + count}, else: st

    if 404 == status do
      gone = for {ref, s} <- st.sessions, s.id == id, do: ref
      st = %{unfollow(st, id) | sessions: Map.drop(st.sessions, gone)}
      Enum.reduce(gone, st, fn ref, st -> ensure_registering(st, ref) end)
    else
      st
    end
  end

  # Every third of the shortest session TTL, so none lapses while idle.
  defp start_beat(st) do
    every =
      Enum.reduce(Map.values(st.sessions), 60_000, fn s, every ->
        ttl = s.binding["ttlSeconds"]
        if is_number(ttl) and ttl > 0, do: min(every, max(1, trunc(ttl * 1000 / 3))), else: every
      end)

    cond do
      :attached != st.state ->
        st

      nil != st.beat_timer and every >= st.beat_every ->
        st

      true ->
        if nil != st.beat_timer, do: Process.cancel_timer(st.beat_timer)
        %{st | beat_every: every, beat_timer: Process.send_after(self(), :beat, every)}
    end
  end

  defp stop_timers(st) do
    if nil != st.flush_timer, do: Process.cancel_timer(st.flush_timer)
    if nil != st.beat_timer, do: Process.cancel_timer(st.beat_timer)
    %{st | flush_timer: nil, beat_timer: nil}
  end

  # --- close ---

  defp update_in_close(%{close: nil} = st, _fun), do: st
  defp update_in_close(st, fun), do: %{st | close: fun.(st.close)}

  # A registration still in flight ends its own session.
  defp check_close(%{close: %{phase: :flush}} = st) do
    if 0 == st.flushing and not st.again do
      st = Enum.reduce(st.sessions, st, fn {_ref, s}, st -> end_session(st, s.id, :closing) end)
      st = %{st | sessions: %{}, close: %{st.close | phase: :end}}
      check_close(st)
    else
      st
    end
  end

  defp check_close(%{close: %{phase: :end}} = st) do
    if 0 == st.close.pending and 0 == map_size(st.regs) do
      send(self(), :close_over)
    end

    st
  end

  defp check_close(st), do: st

  defp finish_close(%{close: nil} = st), do: {:noreply, st}

  defp finish_close(st) do
    Process.cancel_timer(st.close.timer)
    st = %{st | state: :closed, sessions: %{}}
    GenServer.reply(st.close.from, {status_of(st), [], st.warn})
    {:stop, :normal, %{st | close: nil}}
  end

  defp status_of(st) do
    sessions =
      st.sessions
      |> Map.values()
      |> Enum.map(fn s ->
        %{
          "instance" => s.ref,
          "state" => s.binding["state"],
          "resolve" => s.binding["resolve"] || "library"
        }
      end)
      |> Enum.sort_by(& &1["instance"])

    base = %{
      "url" => st.url,
      "state" => Atom.to_string(st.state),
      "sessions" => sessions,
      "events" => %{"queued" => st.queued, "dropped" => st.drops}
    }

    if "" == st.cause, do: base, else: Map.put(base, "cause", st.cause)
  end

  # --- one exchange: HTTP/1.1 over a connection of its own ---

  # {:ok, status, headers, body}, {:error, reason, delivered}, :aborted by
  # the caller's signal, or {:failed, why} reading a relayed answer. The
  # deadline runs to the answer's last byte, except a relayed answer's,
  # which it covers to the end of its headers.
  def exchange(base, method, path, headers, body, opts) do
    until = now() + Keyword.fetch!(opts, :deadline)
    signal = opts[:signal]

    cond do
      "https" == base.scheme ->
        {:error, :https_unsupported, true}

      signalled?(signal) ->
        :aborted

      true ->
        case connect(base, until) do
          {:ok, sock} ->
            try do
              request = request_bytes(base, method, path, headers, body)

              case :gen_tcp.send(sock, request) do
                :ok -> read_answer(sock, method, until, signal, true == opts[:relayed])
                {:error, reason} -> {:error, reason, true}
              end
            after
              let_go(sock)
            end

          {:error, reason} ->
            {:error, reason, reason not in @undelivered}
        end
    end
  end

  defp connect(base, until) do
    port = base.port || 80
    opts = [:binary, active: false, packet: :raw, nodelay: true]

    case :inet.parse_address(String.to_charlist(base.host)) do
      {:ok, ip} when tuple_size(ip) == 8 -> :gen_tcp.connect(ip, port, [:inet6 | opts], remaining(until))
      {:ok, ip} -> :gen_tcp.connect(ip, port, [:inet | opts], remaining(until))
      _ -> connect_name(String.to_charlist(base.host), port, opts, until)
    end
  end

  # gen_tcp tries each of a name's addresses in the one family it is given,
  # so the IPv6 ones are tried once the IPv4 ones fail.
  defp connect_name(name, port, opts, until) do
    case :gen_tcp.connect(name, port, [:inet | opts], remaining(until)) do
      {:error, reason} = failed when :timeout != reason ->
        case :gen_tcp.connect(name, port, [:inet6 | opts], remaining(until)) do
          {:ok, _} = made -> made
          other when :nxdomain == reason -> other
          _ -> failed
        end

      made ->
        made
    end
  end

  # The send returns once the request is queued, and a plain close waits
  # for the far end to take the queue, so one it has not taken is dropped.
  defp let_go(sock) do
    case :inet.getstat(sock, [:send_pend]) do
      {:ok, [send_pend: pending]} when 0 < pending -> :inet.setopts(sock, linger: {true, 0})
      _ -> :ok
    end

    :gen_tcp.close(sock)
  end

  defp request_bytes(base, method, path, headers, body) do
    prefix = String.replace(base.path || "", ~r{/+\z}, "")
    host = if String.contains?(base.host, ":"), do: "[" <> base.host <> "]", else: base.host
    host = if nil == base.port or 80 == base.port, do: host, else: host <> ":" <> Integer.to_string(base.port)
    sized = if nil == body, do: [], else: [{"content-length", Integer.to_string(byte_size(body))}]

    lines =
      [{"host", host}, {"connection", "close"}] ++ Enum.to_list(headers) ++ sized

    [
      method,
      " ",
      prefix <> path,
      " HTTP/1.1\r\n",
      Enum.map(lines, fn {k, v} -> [k, ": ", v, "\r\n"] end),
      "\r\n",
      body || ""
    ]
  end

  defp read_answer(sock, method, until, signal, relayed) do
    with {:ok, head, rest} <- read_head(sock, "", until, signal),
         {:ok, status, raw} <- parse_head(head) do
      # A relayed body is read past the deadline, as the canonical streams it.
      relays = relayed and nil != Attach.raw_header(raw, "station-status")
      body_until = if relays, do: :never, else: until

      case read_body(sock, method, status, raw, rest, body_until, signal) do
        {:ok, body} -> {:ok, status, raw, body}
        :aborted -> :aborted
        {:error, _reason} when relays -> {:failed, "answer cut short"}
        {:error, reason} -> {:error, reason, true}
      end
    else
      :aborted -> :aborted
      {:error, reason} -> {:error, reason, true}
    end
  end

  defp read_head(sock, got, until, signal) do
    case :binary.split(got, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_] ->
        case recv(sock, until, signal) do
          {:ok, more} -> read_head(sock, got <> more, until, signal)
          {:error, :closed} -> {:error, if("" == got, do: :econnreset, else: :cut_short)}
          other -> other
        end
    end
  end

  defp parse_head(head) do
    [line | fields] = String.split(head, "\r\n")

    case Regex.run(~r/\AHTTP\/1\.[01] ([0-9]{3})/, line) do
      [_, code] ->
        raw =
          for field <- fields,
              [name, value] <- [String.split(field, ":", parts: 2)],
              do: {latin1(ows(name)), latin1(ows(value))}

        {:ok, String.to_integer(code), raw}

      _ ->
        {:error, :bad_answer}
    end
  end

  defp ows(bytes), do: Regex.replace(~r/\A[ \t]+|[ \t]+\z/, bytes, "")

  # Header bytes read as latin1, as javascript reads them.
  defp latin1(bytes), do: :unicode.characters_to_binary(bytes, :latin1)

  defp read_body(sock, method, status, raw, got, until, signal) do
    length = Attach.raw_header(raw, "content-length")
    chunked = String.downcase(Attach.raw_header(raw, "transfer-encoding") || "") =~ "chunked"

    cond do
      "HEAD" == method or status in [204, 304] or status < 200 ->
        {:ok, ""}

      chunked ->
        read_chunked(sock, got, "", until, signal)

      nil != length ->
        case Integer.parse(String.trim(length)) do
          {n, ""} when n >= 0 -> read_exactly(sock, got, n, until, signal)
          _ -> {:error, :bad_answer}
        end

      true ->
        read_to_close(sock, got, until, signal)
    end
  end

  defp read_exactly(sock, got, n, until, signal) do
    case fill(sock, got, n, until, signal) do
      {:ok, buf} -> {:ok, binary_part(buf, 0, n)}
      other -> other
    end
  end

  # At least n bytes, and whatever came with them.
  defp fill(_sock, got, n, _until, _signal) when byte_size(got) >= n, do: {:ok, got}

  defp fill(sock, got, n, until, signal) do
    case recv(sock, until, signal) do
      {:ok, more} -> fill(sock, got <> more, n, until, signal)
      {:error, :closed} -> {:error, :cut_short}
      other -> other
    end
  end

  defp read_to_close(sock, got, until, signal) do
    case recv(sock, until, signal) do
      {:ok, more} -> read_to_close(sock, got <> more, until, signal)
      {:error, :closed} -> {:ok, got}
      other -> other
    end
  end

  defp read_chunked(sock, got, body, until, signal) do
    case :binary.split(got, "\r\n") do
      [size_line, rest] ->
        size = size_line |> String.split(";", parts: 2) |> hd() |> String.trim()

        case Integer.parse(size, 16) do
          {0, ""} ->
            {:ok, body}

          {n, ""} when n > 0 ->
            case fill(sock, rest, n + 2, until, signal) do
              {:ok, buf} ->
                tail = binary_part(buf, n + 2, byte_size(buf) - n - 2)
                read_chunked(sock, tail, body <> binary_part(buf, 0, n), until, signal)

              other ->
                other
            end

          _ ->
            {:error, :bad_answer}
        end

      [_] ->
        case recv(sock, until, signal) do
          {:ok, more} -> read_chunked(sock, got <> more, body, until, signal)
          {:error, :closed} -> {:error, :cut_short}
          other -> other
        end
    end
  end

  defp recv(sock, until, signal) do
    cond do
      signalled?(signal) ->
        :aborted

      :never == until ->
        case :gen_tcp.recv(sock, 0, if(nil == signal, do: :infinity, else: @poll)) do
          {:error, :timeout} -> recv(sock, until, signal)
          other -> other
        end

      true ->
        left = remaining(until)

        if 0 == left do
          {:error, :timeout}
        else
          wait = if nil == signal, do: left, else: min(left, @poll)

          case :gen_tcp.recv(sock, 0, wait) do
            {:error, :timeout} -> recv(sock, until, signal)
            other -> other
          end
        end
    end
  end

  defp signalled?(signal), do: is_function(signal, 0) and true == signal.()

  defp remaining(until), do: max(0, until - now())

  # As node describes a failed request.
  def describe(:timeout), do: "timed out"
  def describe(:nxdomain), do: "ENOTFOUND"
  def describe(:closed), do: "ECONNRESET"
  def describe(:cut_short), do: "answer cut short"
  def describe(:bad_answer), do: "not an HTTP answer"
  def describe(:https_unsupported), do: "elixir attaches over http only"
  def describe(reason) when is_atom(reason), do: String.upcase(Atom.to_string(reason))
  def describe(reason), do: inspect(reason)

  defp os_pid, do: String.to_integer(System.pid())

  defp now, do: System.monotonic_time(:millisecond)
end
