defmodule FluxNode.Listener do
  @moduledoc """
  The node's incoming-connect demux — the FlexNet "listen for the node's SSID
  range" behaviour. It subscribes to a channel's monitor stream and, for each
  heard SABM whose **destination is this node's call within its SSID range** (and
  which isn't already in a session), spins up a `FluxNode.Session` to answer it.
  Every heard frame's source is also fed to MHeard.

  This is why a node and a user terminal coexist on one station: the node claims
  connects to its SSID range; connects to any other SSID are simply not picked up
  here and are handled by whichever client owns that call.

  A connect from a configured routing neighbour (on that neighbour's port) to the
  node call itself is **not** a user: it is the routing link, which belongs to
  `FluxCore.L3.Neighbor` and is left to it. Both ends use the one link between
  the two node calls, whoever connects first; connects that cross end up as the
  same link (both answer UA).

  ## Options
    * `:mod` / `:channel` — the channel module + pid (must expose `monitor/2`,
      `attach/4`, `send_frame/2`)
    * `:router` — the L3 router used to resolve CONNECT targets
    * `:node_call` — the node's base callsign; `:ssid_lo`/`:ssid_hi` — served range
    * `:neighbors` — `[{port_id, call}]`, the routing neighbours of the ports
    * `:mheard` — MHeard process (optional); `:session_sup` — a DynamicSupervisor
      for sessions; `:link_opts`; `:name`
    * `:seen` — the `FluxNode.Seen` shared with the other ports' listeners
      (default: one of its own); `:seen_ttl_ms` (30 000)
  """
  use GenServer
  require Logger
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L3.Protocol.FlexNet
  alias FluxCore.L3.Router
  alias FluxCore.{PortHeard, Reach}
  alias FluxNode.{Discovery, MHeard, Search, Seen, Session}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Connected users: `[{remote_call, since_unix}]`."
  def users(listener), do: GenServer.call(listener, :users)

  @doc """
  Locate `dest` the way CONNECT does (`FluxCore.Reach`): `{:found, dest,
  next_hop}` (`:local`: reached from here), else flood a
  `FlexNet-Search` toward the search neighbours and return `{:searching, dest, n}`
  — or `{:no_route, dest}` when there is nothing to flood to.
  `{:invalid, dest}` if `dest` is no callsign.
  """
  def search(listener, dest), do: GenServer.call(listener, {:search, dest})

  @impl true
  def init(opts) do
    mod = Keyword.fetch!(opts, :mod)
    channel = Keyword.fetch!(opts, :channel)
    :ok = mod.monitor(channel, self())

    {:ok,
     %{
       mod: mod,
       channel: channel,
       port_id: Keyword.get(opts, :port_id, 0),
       ports: Keyword.get(opts, :ports, %{}),
       reach: Keyword.get_lazy(opts, :reach, fn -> %Reach{router: opts[:router]} end),
       router: Keyword.fetch!(opts, :router),
       node_call: opts |> Keyword.fetch!(:node_call) |> up(),
       # the call of our routing links, SSID and all
       own: opts |> Keyword.fetch!(:node_call) |> Address.parse(),
       routing_peers: routing_peers(opts),
       lo: Keyword.get(opts, :ssid_lo, 0),
       hi: Keyword.get(opts, :ssid_hi, 15),
       mheard: Keyword.get(opts, :mheard),
       session_sup: Keyword.get(opts, :session_sup),
       started_at: System.monotonic_time(:second),
       link_opts: Keyword.get(opts, :link_opts, []),
       search_neighbors: Keyword.get(opts, :search_neighbors, []),
       search_paths: Keyword.get(opts, :search_paths, []),
       idle_minutes: Keyword.get(opts, :idle_minutes, 0),
       seen_ttl_ms: Keyword.get(opts, :seen_ttl_ms, 30_000),
       seen: Keyword.get_lazy(opts, :seen, &own_seen/0),
       sessions: %{}
     }}
  end

  defp own_seen do
    {:ok, pid} = Seen.start_link([])
    pid
  end

  @impl true
  def handle_call(:users, _from, s) do
    {:reply, Enum.map(s.sessions, fn {call, %{since: since}} -> {call, since} end), s}
  end

  def handle_call({:search, dest}, _from, s) do
    if Address.valid?(dest),
      do: find(dest, s),
      else: {:reply, {:invalid, dest}, s}
  end

  @impl true
  def handle_info({:ax25_monitor, %Frame{} = f}, s) do
    if s.mheard, do: MHeard.record(s.mheard, Address.to_string(f.src))
    if s.reach.heard, do: PortHeard.record(s.reach.heard, s.port_id, f)

    s =
      if s.reach.node do
        node_frame(f, s)
      else
        case FlexNet.find_target(f) do
          {:ok, searched} -> inbound_find(searched, f, s)
          :error -> maybe_accept(f, s)
        end
      end

    {:noreply, s}
  end

  # a session that only finishes its onward link: the user may call anew
  def handle_info({:detach, pid}, s),
    do: {:noreply, %{s | sessions: drop_pid(s.sessions, pid)}}

  def handle_info({:DOWN, _ref, :process, pid, _reason}, s) do
    {:noreply, %{s | sessions: drop_pid(s.sessions, pid)}}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # the same lookup as CONNECT: static routes, routing table, heard stations
  defp find(dest, s) do
    dest = key(dest)

    case Reach.locate(s.reach, dest) do
      {:ok, hit} ->
        {:reply, {:found, dest, next_hop(hit)}, s}

      :unknown ->
        if s.search_neighbors == [] do
          {:reply, {:no_route, dest}, s}
        else
          # our own search coming back is not passed on again
          :ok = Seen.mark(s.seen, key(dest), s.seen_ttl_ms)
          flood(dest, s, nil)
          {:reply, {:searching, dest, length(s.search_neighbors)}, s}
        end
    end
  end

  defp next_hop(%{source: :route, hop: hop}), do: hop
  defp next_hop(%{via: []}), do: :local
  defp next_hop(%{via: [digi | _]}), do: digi

  # Transit search requests follow the same path as other UI frames.
  # Only a poll that has reached this station gets a local response.
  defp node_frame(f, s) do
    Discovery.receive_announcement(f, s.port_id)

    cond do
      FluxCore.NodePath.find_reply?(s.reach, f) and not FluxChannel.Claims.claimed?(f, s.channel) ->
        Search.result(f)
        s

      f.type == :ui and f.command and f.pf and arrived?(f) and for_us?(f.dest, s) and
          not Map.has_key?(s.sessions, Address.to_string(f.src)) ->
        Search.answer(f, s)
        s

      true ->
        maybe_accept(f, s)
    end
  end

  # ---- accept an incoming connect to our SSID range ---------------------------
  defp maybe_accept(%Frame{type: :sabm, dest: dest, src: src} = f, s) do
    remote = Address.to_string(src)

    if for_us?(dest, s) and arrived?(f) and not routing_link?(dest, remote, s) and
         not Map.has_key?(s.sessions, remote) do
      me = self()

      spec =
        {Session,
         node_call: Address.to_string(dest),
         remote: remote,
         sabm: Frame.encode(f),
         incoming_path: f.digis,
         search_paths: s.search_paths,
         idle_minutes: s.idle_minutes,
         tx: fn b -> s.mod.send_frame(s.channel, b) end,
         attach: fn link, local, rem ->
           FluxChannel.Rejoin.attach(s.mod, s.channel, local, rem, link)
         end,
         port_id: s.port_id,
         ports: s.ports,
         reach: s.reach,
         router: s.router,
         mheard: s.mheard,
         users_fun: fn -> users(me) end,
         detach_fun: fn -> send(me, {:detach, self()}) end,
         search_fun: fn dest -> search(me, dest) end,
         node_info: %{call: s.node_call, ssid_lo: s.lo, ssid_hi: s.hi, started_at: s.started_at},
         link_opts: s.link_opts}

      {:ok, pid} = start_session(s.session_sup, spec)
      Process.monitor(pid)

      %{
        s
        | sessions: Map.put(s.sessions, remote, %{pid: pid, since: System.system_time(:second)})
      }
    else
      s
    end
  end

  defp maybe_accept(_frame, s), do: s

  defp start_session(nil, spec), do: Supervisor.child_spec(spec, []) |> start_unsupervised()
  defp start_session(sup, spec), do: DynamicSupervisor.start_child(sup, spec)

  defp start_unsupervised(%{start: {mod, fun, args}}), do: apply(mod, fun, args)

  # ---- FlexNet-Search: flood / relay / answer ---------------------------------
  # Emit a FlexNet-Search UI frame (searching for `dest`) toward each search
  # neighbour except `exclude`, each on that neighbour's own port.
  defp flood(dest, s, exclude) do
    ex = if exclude, do: up(exclude), else: nil

    s.search_neighbors
    |> Enum.reject(&(up(&1) == ex))
    |> Enum.each(fn nb ->
      frame = dest |> FlexNet.find_frame(s.node_call, [nb]) |> Frame.encode()
      %{mod: mod, channel: channel} = neighbor_channel(nb, s)
      mod.send_frame(channel, frame)
    end)
  end

  # The port configured for this neighbour, else where the lookup finds it, else
  # the port this listener serves.
  defp neighbor_channel(nb, s) do
    Map.get(s.ports, neighbor_port_id(key(nb), s), %{mod: s.mod, channel: s.channel})
  end

  defp neighbor_port_id(nb, s) do
    with nil <- Map.get(s.reach.neighbor_port, nb),
         {:ok, %{port: port}} <- Reach.locate(s.reach, nb) do
      port
    else
      :unknown -> nil
      port -> port
    end
  end

  # Legacy search without port SSIDs. Relay an unknown destination once
  # even if the request was heard on several ports.
  defp inbound_find(searched, f, s) do
    if Address.valid?(searched) and Seen.new?(s.seen, key(searched), s.seen_ttl_ms) do
      cond do
        reachable?(searched, s) ->
          Logger.debug("FlexNet-Search: #{searched} reachable from #{s.node_call}")

        s.search_neighbors == [] ->
          :ok

        true ->
          flood(searched, s, Address.to_string(f.src))
      end
    end

    s
  end

  defp reachable?(searched, s) do
    match?({:ok, _}, Router.resolve(s.router, searched)) or
      up(searched) == s.node_call or
      Map.has_key?(s.sessions, key(searched))
  end

  defp key(call), do: call |> Address.parse() |> Address.to_string()

  defp for_us?(%Address{call: call, ssid: ssid}, s),
    do: up(call) == s.node_call and ssid >= s.lo and ssid <= s.hi

  # a frame with a digipeater still to pass is on its way, not yet for us
  defp arrived?(%Frame{digis: digis}), do: Enum.all?(digis, &Address.repeated?/1)

  defp routing_link?(dest, remote, s),
    do:
      Address.same?(dest, s.own) and
        (MapSet.member?(s.routing_peers, remote) or
           (not is_nil(s.reach.node) and Discovery.member?(s.port_id, remote)))

  # the neighbours configured on the port this listener serves
  defp routing_peers(opts) do
    port = Keyword.get(opts, :port_id, 0)
    for {^port, call} <- Keyword.get(opts, :neighbors, []), into: MapSet.new(), do: key(call)
  end

  defp drop_pid(sessions, pid),
    do: sessions |> Enum.reject(fn {_c, v} -> v.pid == pid end) |> Map.new()

  # Uppercased call *part* only (ignore SSID) so "DB0XYZ" matches "DB0XYZ-1".
  defp up(call), do: call |> Address.parse() |> Map.fetch!(:call) |> String.upcase()
end
