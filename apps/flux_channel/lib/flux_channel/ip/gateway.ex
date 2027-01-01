defmodule FluxChannel.IP.Gateway do
  @moduledoc """
  IP over AX.25 for a FluxNet station. Moves IPv4 between the host (a TUN
  device, through `flux_tun`) and the radio ports, in datagram (UI) or
  connected (VC) mode:

  * **Host → radio:** the route table (`FluxCore.IP.Routes`) picks the AX.25
    station (callsign, digipeaters, port); the datagram goes out as UI frames
    with PID `0xCC` from the IP callsign, fragmented per RFC 791 to 256 bytes
    as FlexNet/32 does. With DF set and too big: dropped, and ICMP 3/4
    (RFC 792, next-hop MTU 256 per RFC 1191) goes back to the host.
  * **Connected mode:** a route in mode `vc` carries **TCP** over an AX.25
    link to its station (others go UI; `vc_mode = "all"` / `vc_all = true`
    carries everything, `"all_but_udp"` everything but UDP as the older
    original did),
    as FlexNet/32 does; only such datagrams open a link. (An older FlexNet/32
    sent everything except UDP connected; a later compatibility profile may
    offer that.) A datagram over 256 bytes is segmented
    with PID `0x08` in the original's even split (`FluxCore.IP.Segment`);
    received `0x08` segments are reassembled, and Van Jacobson frames (PID
    `0x06`/`0x07`) are decompressed (`FluxCore.IP.VJ`). Compression toward a
    peer (`FluxCore.IP.VJEncode`) follows FlexNet/32's gate: on when the
    route to that peer has `vj = true`, or once VJ from that peer has
    decoded; FluxNet takes that second path only with `[ip] vj_auto = true`
    (off by default), so it never compresses unless configured to.
    Link management follows the original:
    - one link per station (full callsign with SSID), at most `vc_max` (100)
      links; beyond that no new link is opened (datagrams stay queued) and
      incoming connects are refused with DM;
    - datagrams waiting for a link are queued **per destination route**,
      bounded by age only (`vc_queue`, 59 s). A retransmitted TCP segment
      goes to the back of the queue with the current time and its older
      copy is removed; segments match on IP version/IHL, TOS, total
      length, flags/fragment field and source, and TCP ports, data offset,
      sequence number and flags (PSH ignored), never when the new one has
      URG set. `vc_queue_max` (off by default) is a FluxNet safety cap per
      destination;
    - everything runs in one service pass, as in the original: on every
      event and at least every 50 ms; a failed connect is retried on the
      next pass while datagrams are still queued, until they age out.
      FluxNet paces those retries to one per T1 (`:reconnect_ms`, default
      the link T1), so a peer that answers DM at once does not get a SABM
      per round trip; the original reconnects on the very next pass, which
      `flexnet_identical` restores (FD-14). One attempt runs at a time, and
      a silent peer is paced by the link's own T1/N2.
      `vc_retry` (seconds, 0 = off, the default) is a longer FluxNet
      hold-off between attempts;
    - a link with no I-frame received and nothing sent for `vc_idle` (180 s)
      is closed with a disconnect that discards unsent data; a link that is
      no longer connected is dropped;
    - the 4th consecutive I-frame with a PID other than IP, ARP, VJ or
      segment closes the link, discarding unsent data; an empty I-frame or
      one of 1515 bytes or more only resets the segment reassembly;
    - a datagram received over a link teaches its source as a learned `vc`
      route over that link;
    - incoming links are accepted on the IP callsign only (`vc_accept`),
      and not when that callsign is inside the node's SSID range (the node
      answers those connects; give IP its own SSID to use connected mode
      with a node).
  * **Radio → host:** UI frames to the IP callsign or `QST` (all digis
    repeated), PID `0xCC`; only IP and ARP UI frames are used: the header is checked, the source is learned (inside the learn
    table), and datagrams for one of the host's addresses go to the TUN as
    they are (fragments included: the host reassembles). Others are forwarded
    when `forwarding` is on and the destination is inside `[[ip.routed]]`
    (FD-15); otherwise they are dropped and counted.
  * **ARP (PID `0xCD`)**, to the IP callsign or `QST`: requests for one of the
    host's addresses are answered (op 1 → 2; op 3 for our callsign → 4), as
    FlexNet/32 does; the THA of a received reply is never read (FlexNet's is
    garbage). The sender is learned (inside the learn table), which FlexNet
    does not do. FluxNet sends no ARP requests in this phase.
  * IPv6 never reaches the radio: the sidecar drops and counts it.

  **`flexnet_identical`** (FD-14, default off) restores the original where
  FluxNet deviates on purpose: reconnects on the very next pass (no pacing);
  the retransmission drop on links (`FluxCore.IP.VJEncode`, counted as
  `tcp_dup_suppressed`); DF cleared on the host's DF-only datagrams (MTU
  1500); all IP options copied into every fragment. For forwarding (FD-15) it
  also restores the original's: no loop guard (a datagram may go back to the
  neighbour it came from), no ICMP 3/1 for datagrams that expire without a
  route, no ICMP rate limit by default (`icmp_rate` 0) and ICMP errors about
  any source or destination.

  Options: `:ip` (`%FluxCore.IP.Config{}`), `:call` (the IP callsign),
  `:channels` (`[%{port_id, mod, channel}]`), `:tun` (`{:port, executable}`,
  `{:fake, pid}` for tests — the pid gets `{:to_tun, ip}` and the gateway
  takes `{:from_tun, ip}` — or `nil`), `:link_opts` (L2 timing for VC
  links: `t1`, `t3`, `t1_max`, `n2`), `:node` (`%{call, ssid_lo, ssid_hi}`
  of the station's node, or `nil`), `:tick_ms` (service pass period, 50 ms), `:reconnect_ms` (least time
  between connect attempts to one station; default the link T1, 3 s),
  `:route_store` (the data directory for routes changed at runtime,
  `FluxCore.IP.RouteStore`; nil: not kept), `:clock` (a 0-arity fun giving
  milliseconds, for tests; default the monotonic clock), `:name`.

  Routes can be changed while it runs: `put_route/2`, `delete_route/2`,
  `reset_routes/1`.

  Without its host side (the sidecar missing or ended, the TUN refused or lost)
  the gateway keeps running and forwarding between the radio ports, warns once
  and tries again now and then (`FluxCore.AddOn`; `:retry` sets the timing).
  """
  use GenServer
  require Logger

  alias FluxCore.AddOn
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.IP.{ARP, Config, Fragment, Packet, Prefix, RouteStore, Routes, Segment, VJ}
  alias FluxCore.IP.VJEncode
  alias FluxCore.L2.Link

  @pid_ip 0xCC
  @pid_arp 0xCD
  @mtu_ax25 256
  @pid_seg 0x08
  @pid_vj_c 0x06
  @pid_vj_u 0x07
  # The service pass: on every event and at least this often.
  @tick_ms 50
  # the test clock (process dictionary key)
  @clock {__MODULE__, :clock}
  @tun_what "[ip] the host side of IP over AX.25"
  # The L2 default T1, the reconnect pace when the link options name none.
  @default_t1 3_000
  # The PIDs an IP link carries; more than @max_bad_pids others in a row close it.
  @link_pids [0xCC, 0xCD, 0x06, 0x07, 0x08]
  @max_bad_pids 3
  # A stalled 0x08 reassembly is dropped after this long (FluxNet hardening).
  @seg_stale_ms 60_000

  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  The gateway's state for the web console: `call`, `addresses`, `tun`
  (state), `tun_stats`, `stats` (counters), `settings`, `routes`, `learn`,
  `routed`, `vcs` (IP links) and `queues` (datagrams waiting for a link).
  """
  def info(gw), do: GenServer.call(gw, :info)

  @doc """
  Add or change the route for a destination, from an `[[ip.route]]` table
  (string keys: `dest` (address, prefix or `default`), `via`, `digis`,
  `port`, `mode` `ui`/`vc`, `vj`, `kind` `permanent`/`manual`), validated as
  the config file is. Kept in the route store. `{:ok, warnings}` or
  `{:error, why}`.
  """
  def put_route(gw, %{} = route), do: GenServer.call(gw, {:put_route, route})

  @doc """
  Remove the route for `dest` (as `[[ip.route]]` writes it), whatever its
  kind. A `station.toml` route stays removed across restarts until
  `reset_routes/1`. `:ok` or `{:error, why}`.
  """
  def delete_route(gw, dest), do: GenServer.call(gw, {:delete_route, dest})

  @doc """
  Drop every runtime change: the configured routes are `station.toml`'s
  again (learned entries stay).
  """
  def reset_routes(gw), do: GenServer.call(gw, :reset_routes)

  # ---- GenServer ---------------------------------------------------------------
  @impl true
  def init(opts) do
    ip = Keyword.fetch!(opts, :ip)
    call = opts |> Keyword.fetch!(:call) |> to_addr()
    channels = Keyword.get(opts, :channels, [])
    me = self()

    for %{port_id: id, channel: ch} <- channels do
      spawn_link(fn -> relay(ch, id, me) end)
    end

    # the sidecar ends through handle_info, whatever closes its port
    Process.flag(:trap_exit, true)

    {tun, tun_exe} =
      case Keyword.get(opts, :tun) do
        {:port, exe} when is_binary(exe) -> {nil, exe}
        {:fake, pid} -> {{:fake, pid}, nil}
        _ -> {nil, nil}
      end

    if clock = Keyword.get(opts, :clock), do: Process.put(@clock, clock)
    tick_ms = Keyword.get(opts, :tick_ms, @tick_ms)
    Process.send_after(self(), :tick, tick_ms)
    store = Keyword.get(opts, :route_store)
    {overlay, warnings} = RouteStore.load(store)
    for w <- warnings, do: Logger.warning("[ip] " <> w)
    node_call? = node_served?(call, Keyword.get(opts, :node))

    if node_call? and (ip.vc_accept or Enum.any?(ip.routes, &(&1.mode == :vc))) do
      Logger.warning(
        "[ip] IP callsign #{Address.to_string(call)} is inside the node's SSID range: " <>
          "the node answers incoming connects to it, and IP links share the node's " <>
          "link slots; give [ip] call its own SSID for connected mode"
      )
    end

    state =
      %{
        ip: ip,
        link_opts: Keyword.get(opts, :link_opts, []),
        tick_ms: tick_ms,
        reconnect_ms:
          Keyword.get(
            opts,
            :reconnect_ms,
            Keyword.get(Keyword.get(opts, :link_opts, []), :t1, @default_t1)
          ),
        accept_in: ip.vc_accept and not node_call?,
        vcs: %{},
        links: %{},
        queues: %{},
        unrouted: %{},
        icmp_buckets: %{},
        failed: %{},
        call: call,
        channels: Map.new(channels, &{&1.port_id, &1}),
        routes: RouteStore.apply_to(Routes.new(ip.routes, ip.learn), overlay),
        route_store: store,
        overlay: overlay,
        tun: tun,
        tun_exe: tun_exe,
        tun_retry: AddOn.retry(Keyword.get(opts, :retry, [])),
        tun_state: if(tun, do: :starting, else: :none),
        tun_stats: %{},
        stats: %{
          to_radio: 0,
          fragments: 0,
          from_radio: 0,
          to_host: 0,
          arp_answered: 0,
          icmp_sent: 0,
          no_route: 0,
          unrouted_expired: 0,
          oversize_dropped: 0,
          host_source_dropped: 0,
          forwarded: 0,
          ttl_expired: 0,
          loop_dropped: 0,
          permanent_to_host: 0,
          icmp_limited: 0,
          not_for_us: 0,
          bad: 0,
          vc_connects: 0,
          vc_failed: 0,
          vc_dropped: 0,
          vc_replaced: 0,
          vc_at_limit: 0,
          vc_refused: 0,
          vc_bad_pid_close: 0,
          vc_segments_rx: 0,
          vc_reassembled: 0,
          vj_decoded: 0,
          vj_compressed: 0,
          tcp_dup_suppressed: 0
        }
      }

    {:ok, if(tun_exe, do: open_tun(state), else: state)}
  end

  # ---- the host side -------------------------------------------------------------
  defp open_tun(%{tun_exe: exe, ip: ip} = s) do
    if File.exists?(exe) do
      port = FluxChannel.IP.Tun.open(exe, ip.tun, ip.mtu, ip.addresses, ip.host_routes)
      %{s | tun: {:port, port}, tun_state: :starting, tun_retry: AddOn.up(s.tun_retry)}
    else
      tun_down(s, "the helper #{inspect(exe)} is missing")
    end
  rescue
    error -> tun_down(s, Exception.message(error))
  end

  # the helper is gone: a new one later
  defp tun_down(s, cause) do
    {delay, s} = tun_failed(s, cause)
    Process.send_after(self(), :tun_reopen, delay)
    %{s | tun: nil, tun_state: if(s.tun_state == :none, do: :none, else: :down)}
  end

  defp tun_failed(s, cause) do
    {delay, tell?, retry} = AddOn.failed(s.tun_retry)

    retry =
      if tell? do
        AddOn.tell(
          retry,
          @tun_what,
          cause,
          "On Windows it needs the FluxNet service (administrator rights); elsewhere " <>
            "see the install guide. Traffic forwarded between radio ports is not affected."
        )
      else
        retry
      end

    {delay, %{s | tun_retry: retry}}
  end

  # One relay per channel: subscribe to its monitor and tag frames with the port.
  defp relay(channel, port_id, gw) do
    case FluxChannel.Monitor.subscribe(channel) do
      :ok -> relay_loop(port_id, gw)
      _ -> :ok
    end
  end

  defp relay_loop(port_id, gw) do
    receive do
      {:ax25_monitor, f} -> send(gw, {:radio, port_id, f})
      _ -> :ok
    end

    relay_loop(port_id, gw)
  end

  defp node_served?(%Address{} = a, %{call: call, ssid_lo: lo, ssid_hi: hi}),
    do: a.call == Address.parse(call).call and a.ssid >= lo and a.ssid <= hi

  defp node_served?(_a, _node), do: false

  defp to_addr(%Address{} = a), do: a
  defp to_addr(s) when is_binary(s), do: Address.parse(s)

  @impl true
  def handle_call(:info, _from, s) do
    {:reply,
     %{
       call: Address.to_string(s.call),
       addresses: Enum.map(s.ip.addresses, &Prefix.to_string/1),
       tun: s.tun_state,
       tun_stats: s.tun_stats,
       stats: s.stats,
       learn: Enum.map(s.routes.learn, &%{prefix: Prefix.format(&1.prefix), note: &1.note}),
       routed: Enum.map(s.ip.routed, &%{prefix: Prefix.format(&1.prefix), note: &1.note}),
       settings:
         Map.take(s.ip, [
           :mtu,
           :vc_mode,
           :flexnet_identical,
           :vc_idle,
           :vc_queue,
           :vc_max,
           :vc_accept,
           :vc_retry,
           :vc_queue_max,
           :vj_auto,
           :forwarding,
           :host_source_check,
           :deliver_from_permanent,
           :icmp_rate,
           :icmp_burst
         ]),
       vcs:
         for {{port, peer} = k, v} <- s.vcs do
           %{port: port, peer: peer, state: v.state, queued: queued_for(s, k)}
         end,
       queues:
         for {dest, q} <- s.queues do
           %{dest: Prefix.format(dest), peer: elem(q.key, 1), queued: length(q.items)}
         end,
       routes:
         for e <- Routes.entries(s.routes) do
           %{
             dest: Prefix.format(e.prefix),
             via: Address.to_string(e.via),
             digis: Enum.map(e.digis, &Address.to_string/1),
             port: e.port,
             mode: e.mode,
             vj: e.vj,
             kind: e.kind,
             source: route_source(e, s)
           }
         end
     }, s}
  end

  def handle_call({:put_route, r}, _from, s) do
    case Config.parse_route(r) do
      {:ok, route} ->
        {warnings, route} = Map.pop(route, :warnings)

        s = %{
          s
          | routes: Routes.put(s.routes, route),
            overlay: RouteStore.put(s.overlay, route)
        }

        {:reply, with_saved(s, {:ok, warnings}), tick(s)}

      {:error, why} ->
        {:reply, {:error, why}, s}
    end
  end

  def handle_call({:delete_route, dest}, _from, s) do
    with {:ok, p} <- Config.parse_dest(dest),
         %{} <- Routes.get(s.routes, p) || {:error, "no route for #{dest}"} do
      configured? = Enum.any?(s.ip.routes, &(&1.prefix == p))

      s = %{
        s
        | routes: Routes.delete(s.routes, p),
          overlay: RouteStore.delete(s.overlay, p, configured?)
      }

      {:reply, with_saved(s, :ok), s}
    else
      {:error, why} -> {:reply, {:error, why}, s}
    end
  end

  def handle_call(:reset_routes, _from, s) do
    learned = for %{kind: :learned} = e <- Routes.entries(s.routes), do: e
    base = Routes.new(s.ip.routes, s.routes.learn, max_learned: s.routes.max_learned)

    routes =
      Enum.reduce(learned, base, fn e, t ->
        if Routes.get(t, e.prefix), do: t, else: Routes.put(t, e)
      end)

    s = %{s | routes: routes, overlay: RouteStore.empty()}
    {:reply, with_saved(s, :ok), s}
  end

  # Where an entry comes from: station.toml, a runtime change, or learning.
  defp route_source(%{kind: :learned}, _s), do: :learned

  defp route_source(e, s),
    do: if(Map.has_key?(s.overlay.set, e.prefix), do: :runtime, else: :config)

  # Save the overlay; the change stands either way, a failed save is reported.
  defp with_saved(s, reply) do
    case RouteStore.save(s.overlay, s.route_store) do
      :ok ->
        reply

      {:error, reason} ->
        Logger.error("[ip] route store: #{inspect(reason)}")
        {:error, "changed, but not saved: #{inspect(reason)}"}
    end
  end

  @impl true
  def handle_info({:radio, port, %Frame{type: :ui} = f}, s),
    do: {:noreply, from_radio(f, port, s)}

  def handle_info({:radio, port, %Frame{type: :sabm} = f}, s),
    do: {:noreply, incoming_link(f, port, s)}

  def handle_info({:l2, link, event}, s), do: {:noreply, on_link(link, event, s)}

  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.tick_ms)
    {:noreply, tick(s)}
  end

  def handle_info({:radio, _port, _f}, s), do: {:noreply, s}

  def handle_info({:from_tun, ip}, s), do: {:noreply, from_host(ip, s)}

  def handle_info({port, {:data, body}}, %{tun: {:port, port}} = s),
    do: {:noreply, on_tun(FluxChannel.IP.Tun.decode(body), s)}

  def handle_info({port, {:exit_status, st}}, %{tun: {:port, port}} = s),
    do: {:noreply, tun_down(s, "flux_tun ended (#{inspect(st)})")}

  def handle_info({:EXIT, port, reason}, %{tun: {:port, port}} = s) do
    status = AddOn.exit_status(port, reason)
    {:noreply, tun_down(s, "flux_tun ended (#{inspect(status)})")}
  end

  # a sidecar closed earlier; anything else that is linked takes us with it, as
  # it would without trapping exits
  def handle_info({:EXIT, from, _reason}, s) when is_port(from), do: {:noreply, s}
  def handle_info({:EXIT, _from, :normal}, s), do: {:noreply, s}
  def handle_info({:EXIT, _from, reason}, s), do: {:stop, reason, s}

  def handle_info(:tun_reopen, %{tun: nil} = s), do: {:noreply, open_tun(s)}

  # only a device that is up has recovered, not a helper that is merely running
  def handle_info(:add_on_stable, %{tun_state: :up} = s),
    do: {:noreply, %{s | tun_retry: AddOn.recovered(s.tun_retry, @tun_what)}}

  # the helper runs but was refused the device: ask it again
  def handle_info(:tun_retry, %{tun: {:port, port}, tun_state: :refused, ip: ip} = s) do
    AddOn.command(
      port,
      FluxChannel.IP.Tun.config(ip.tun, ip.mtu, ip.addresses, ip.host_routes)
    )

    {:noreply, s}
  end

  def handle_info(_other, s), do: {:noreply, s}

  defp on_tun({:packet, ip}, s), do: from_host(ip, s)

  defp on_tun({:state, :up, info}, s) do
    Logger.info("[ip] TUN up: #{info}")
    retry = AddOn.up(s.tun_retry)
    AddOn.watch(retry)
    %{s | tun_state: :up, tun_retry: retry}
  end

  defp on_tun({:state, :refused, info}, s) do
    {delay, s} = tun_failed(s, info)
    Process.send_after(self(), :tun_retry, delay)
    %{s | tun_state: :refused}
  end

  # the device is lost, and the helper cannot attach a second time: a new one
  defp on_tun({:state, :down, info}, %{tun: {:port, port}} = s) do
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    tun_down(%{s | tun_state: :down}, info)
  end

  defp on_tun({:state, st, info}, s) do
    Logger.warning("[ip] TUN #{st}: #{info}")
    %{s | tun_state: st}
  end

  defp on_tun({:stats, st}, s), do: %{s | tun_stats: st}

  defp on_tun({:log, level, text}, s) do
    Logger.log(level, "[ip] flux_tun: #{text}")
    s
  end

  defp on_tun(_, s), do: s

  # ---- host -> radio -------------------------------------------------------------
  defp from_host(ip, s) do
    # flexnet_identical: the host's datagrams that carry only DF lose it (the
    # original's MTU is 1500, fragmenting to 256 on air)
    ip = if s.ip.flexnet_identical, do: Packet.clear_df_only(ip), else: ip

    case Packet.parse(ip) do
      {:ok, h, _} ->
        # host_source_check: only the host's own addresses go on air (FD-15)
        if s.ip.host_source_check and h.src not in s.ip.addresses,
          do: bump(s, host_source_dropped: 1),
          else: route_out(binary_part(ip, 0, h.total_length), :host, s)

      _ ->
        bump(s, bad: 1)
    end
  end

  # Toward the radio, for the host's datagrams (`:host`), forwarded ones
  # (`{port, call}`: the neighbour it came from) and our ICMP (`:local`): by the
  # route table, UI or over a link; with no route (not even a default) it waits
  # up to `vc_queue` seconds for one to be learned.
  defp route_out(dgram, origin, s) do
    {:ok, h, _} = Packet.parse(dgram)

    case Routes.lookup(s.routes, h.dst) do
      nil ->
        put_unrouted(s, h.dst, dgram, origin) |> bump(no_route: 1)

      r ->
        if loop?(r, origin, s) do
          # FluxNet: never back to the neighbour it came from (FD-15)
          s |> bump(loop_dropped: 1) |> send_icmp(dgram, 3, 1)
        else
          if r.mode == :vc and connected?(h.protocol, s.ip.vc_mode),
            do: vc_send(dgram, r, s),
            else: ui_send(dgram, r, s)
        end
    end
  end

  defp loop?(_r, origin, _s) when origin in [:host, :local], do: false
  defp loop?(_r, _origin, %{ip: %{flexnet_identical: true}}), do: false

  defp loop?(r, {port, call}, _s), do: r.port == port and Address.to_string(r.via) == call

  defp put_unrouted(s, dst, dgram, origin) do
    item = {now(), dgram, origin}
    %{s | unrouted: Map.update(s.unrouted, dst, [item], &(&1 ++ [item]))}
  end

  # Each pass: destinations that have a route now get their datagrams; those
  # older than vc_queue are dropped, with ICMP 3/1 to their source (FluxNet;
  # the original drops them silently).
  defp service_unrouted(s) do
    oldest = now() - s.ip.vc_queue * 1000

    Enum.reduce(s.unrouted, %{s | unrouted: %{}}, fn {dst, items}, s ->
      if Routes.lookup(s.routes, dst) do
        Enum.reduce(items, s, fn {_, d, o}, s -> route_out(d, o, s) end)
      else
        {keep, old} = Enum.split_with(items, fn {at, _, _} -> at >= oldest end)
        s = if keep == [], do: s, else: put_in(s.unrouted[dst], keep)

        Enum.reduce(old, s, fn {_, d, _}, s ->
          s = bump(s, unrouted_expired: 1)
          if s.ip.flexnet_identical, do: s, else: send_icmp(s, d, 3, 1)
        end)
      end
    end)
  end

  # What a vc route carries over its link: TCP (FlexNet/32), everything, or
  # everything but UDP (the older FlexNet/32).
  defp connected?(6, _mode), do: true
  defp connected?(_proto, :all), do: true
  defp connected?(proto, :all_but_udp), do: proto != 17
  defp connected?(_proto, _mode), do: false

  defp ui_send(ip, r, s) do
    case Fragment.fragment(ip, @mtu_ax25, copy_all_options: s.ip.flexnet_identical) do
      {:ok, frags} ->
        Enum.each(frags, &send_ui(&1, @pid_ip, r.via, r.digis, r.port, s))

        bump(s, to_radio: 1, fragments: if(length(frags) > 1, do: length(frags), else: 0))

      {:error, :df} ->
        # the next-hop MTU (RFC 1191); the original leaves the field 0
        mtu = if s.ip.flexnet_identical, do: 0, else: @mtu_ax25
        send_icmp(s, ip, 3, 4, <<0::16, mtu::16>>)

      {:error, _} ->
        bump(s, bad: 1)
    end
  end

  # An ICMP error about `original`, to its source: to the host (from the
  # datagram's destination: the host drops packets that claim one of its own
  # addresses as their source) or over the radio (from the host's address, like
  # the original), in the original's form (TTL 32, TOS and ID copied, up to 256
  # bytes quoted), rate-limited per destination (FD-15).
  defp send_icmp(s, original, type, code, rest \\ <<0::32>>) do
    with {:ok, h, _} <- Packet.parse(original),
         [host | _] <- s.ip.addresses,
         to_host? = h.src in s.ip.addresses,
         src = if(to_host?, do: h.dst, else: host),
         opts = [ttl: 32, copy_id: true, copy_tos: true, rfc1812: not s.ip.flexnet_identical],
         icmp when is_binary(icmp) <-
           Packet.icmp_error(original, type, code, src, rest, 256, opts),
         {:ok, s} <- icmp_token(s, h.src) do
      s = bump(s, icmp_sent: 1)
      if to_host?, do: to_tun(s, icmp), else: route_out(icmp, :local, s)
    else
      {:limited, s} -> bump(s, icmp_limited: 1)
      _ -> s
    end
  end

  # A token bucket per destination: icmp_rate per second, up to icmp_burst.
  defp icmp_token(%{ip: %{icmp_rate: rate}} = s, _dst) when rate == 0, do: {:ok, s}

  defp icmp_token(s, dst) do
    t = now()
    burst = s.ip.icmp_burst
    {tokens, last} = Map.get(s.icmp_buckets, dst, {burst * 1.0, t})
    tokens = min(burst * 1.0, tokens + (t - last) / 1000 * s.ip.icmp_rate)

    if tokens >= 1,
      do: {:ok, put_in(s.icmp_buckets[dst], {tokens - 1, t})},
      else: {:limited, put_in(s.icmp_buckets[dst], {tokens, t})}
  end

  defp send_ui(info, pid, via, digis, port, s) do
    case Map.get(s.channels, port) do
      %{mod: mod, channel: ch} ->
        f = %Frame{Frame.ui(info, pid) | dest: via, src: s.call, digis: digis}
        mod.send_frame(ch, Frame.encode(f))

      nil ->
        Logger.debug("[ip] no channel for port #{port}")
    end
  end

  # ---- radio -> host -------------------------------------------------------------
  # More than 300 info bytes: dropped silently, as the original does with any
  # frame (no reply, no ICMP).
  @max_info 300

  defp from_radio(%Frame{info: info}, _port, s) when byte_size(info) > @max_info,
    do: bump(s, oversize_dropped: 1)

  defp from_radio(%Frame{pid: pid} = f, port, s) when pid in [@pid_ip, @pid_arp] do
    if arrived?(f) and for_us?(f, pid, s) do
      case pid do
        @pid_ip -> ip_from_radio(f, port, s)
        @pid_arp -> arp_from_radio(f, port, s)
      end
    else
      s
    end
  end

  defp from_radio(_f, _port, s), do: s

  # Every digipeater has repeated it: it reached us, not a digi on the way.
  defp arrived?(%Frame{digis: d}), do: Enum.all?(d, &Address.repeated?/1)

  defp for_us?(%Frame{dest: d}, _pid, s),
    do: Address.same?(d, s.call) or String.upcase(d.call) == "QST"

  # The path back: the digis in reverse order, not repeated.
  defp reply_path(%Frame{digis: d}),
    do: d |> Enum.reverse() |> Enum.map(&plain/1)

  defp ip_from_radio(f, port, s) do
    s = learn(s, src_ip(f.info), plain(f.src), reply_path(f), port, :ui)
    deliver(f.info, {port, Address.to_string(plain(f.src))}, s)
  end

  defp src_ip(dgram) do
    case Packet.parse(dgram) do
      {:ok, h, _} -> h.src
      _ -> nil
    end
  end

  # A received datagram (from UI or a VC, `from` = {port, call} of the
  # neighbour): to the host if it is for one of its addresses; forwarded when
  # forwarding is on and the destination is inside [[ip.routed]]; else to the
  # host if deliver_from_permanent and the sender has a configured route; else
  # dropped.
  defp deliver(dgram, from, s) do
    case Packet.parse(dgram) do
      {:ok, h, _} ->
        s = bump(s, from_radio: 1)
        dgram = binary_part(dgram, 0, h.total_length)

        cond do
          s.ip.addresses == [] ->
            bump(s, not_for_us: 1)

          h.dst in s.ip.addresses ->
            s |> to_tun(dgram) |> bump(to_host: 1)

          s.ip.forwarding and Enum.any?(s.ip.routed, &Prefix.member?(&1.prefix, h.dst)) ->
            forward(dgram, from, s)

          s.ip.deliver_from_permanent and permanent?(s, h.src) ->
            s |> to_tun(dgram) |> bump(to_host: 1, permanent_to_host: 1)

          true ->
            bump(s, not_for_us: 1)
        end

      {:error, _} ->
        bump(s, bad: 1)
    end
  end

  defp forward(dgram, from, s) do
    case Packet.decrement_ttl(dgram) do
      {:ok, d} -> route_out(d, from, bump(s, forwarded: 1))
      :expired -> s |> bump(ttl_expired: 1) |> send_icmp(dgram, 11, 0)
    end
  end

  # The sender's address is covered by a configured route other than the default.
  defp permanent?(s, ip) do
    case Routes.lookup(s.routes, ip) do
      %{kind: :permanent, prefix: {_, len}} when len > 0 -> true
      _ -> false
    end
  end

  defp arp_from_radio(f, port, s) do
    case ARP.decode(f.info) do
      {:ok, a} ->
        s = learn(s, a.spa, plain(f.src), reply_path(f), port, :ui)

        case ARP.answer(a, s.call, s.ip.addresses) do
          nil ->
            s

          reply ->
            send_ui(arp_encode(reply, s), @pid_arp, f.src, reply_path(f), port, s)
            bump(s, arp_answered: 1)
        end

      {:error, _} ->
        bump(s, bad: 1)
    end
  end

  # The reply's target hardware address: the requester's call (FluxNet,
  # FD-15); zeros with flexnet_identical (the original leaves it unwritten).
  defp arp_encode(reply, s), do: ARP.encode(reply, tha_zero: s.ip.flexnet_identical)

  defp learn(s, nil, _via, _path, _port, _mode), do: s

  defp learn(s, ip, via, path, port, mode) do
    if ip in s.ip.addresses,
      do: s,
      else: %{s | routes: Routes.learn(s.routes, ip, via, path, port, mode, now())}
  end

  defp now do
    case Process.get(@clock) do
      nil -> System.monotonic_time(:millisecond)
      clock -> clock.()
    end
  end

  # ---- connected mode (VC) -------------------------------------------------------
  defp vc_key(port, %Address{} = via), do: {port, Address.to_string(via)}

  defp vc_send(dgram, r, s) do
    key = vc_key(r.port, r.via)

    case Map.get(s.vcs, key) do
      %{state: :up} = v ->
        {v, s} = vc_tx(v, dgram, r.vj, s)
        put_in(s.vcs[key], %{v | last: now()})

      %{} ->
        enqueue(s, r, key, dgram)

      nil ->
        s |> enqueue(r, key, dgram) |> connect(key, r.port, r.via, r.digis, true)
    end
  end

  # Open a link to `key` unless the link limit or a FluxNet hold-off says no.
  defp connect(s, key, port, via, digis, count_limit \\ false) do
    cond do
      Map.has_key?(s.vcs, key) ->
        s

      map_size(s.vcs) >= s.ip.vc_max ->
        if count_limit, do: bump(s, vc_at_limit: 1), else: s

      (until = Map.get(s.failed, key)) && until > now() ->
        s

      true ->
        case open_link(port, via, digis, s) do
          {:ok, link, s} ->
            Link.connect(link)
            v = new_vc(link, :connecting, digis, route_vj?(s, via))

            %{s | vcs: Map.put(s.vcs, key, v), links: Map.put(s.links, link, key)}
            |> bump(vc_connects: 1)

          :error ->
            bump(s, no_route: 1)
        end
    end
  end

  # The queue of datagrams waiting for a link, per destination route.
  defp enqueue(s, r, key, dgram) do
    t = now()
    q = Map.get(s.queues, r.prefix, %{key: key, route: r, items: []})
    {items, replaced} = put_item(q.items, {t, dgram, dup_key(dgram)})

    items =
      if s.ip.vc_queue_max > 0 and length(items) > s.ip.vc_queue_max,
        do: Enum.drop(items, length(items) - s.ip.vc_queue_max),
        else: items

    dropped = length(q.items) + if(replaced, do: 0, else: 1) - length(items)
    q = %{q | key: key, route: r, items: items}

    %{s | queues: Map.put(s.queues, r.prefix, q)}
    |> bump(vc_replaced: if(replaced, do: 1, else: 0), vc_dropped: dropped)
  end

  # Every datagram goes to the back; a retransmitted TCP segment's older copy
  # (the first match) is removed.
  defp put_item(items, {_t, _d, nil} = item), do: {items ++ [item], false}

  defp put_item(items, {_t, _d, dk} = item) do
    case Enum.find_index(items, fn {_, _, k} -> k == dk end) do
      nil -> {items ++ [item], false}
      i -> {List.delete_at(items, i) ++ [item], true}
    end
  end

  # What makes two TCP segments the same, as the original compares them: IP
  # version/IHL, TOS, total length, flags/fragment field, source (the
  # destination is the queue's); TCP ports, data offset, sequence number and
  # flags without PSH. Not the ack, window, IP ID or checksums. A segment with
  # URG set never matches.
  @tcp_psh 0x08
  @tcp_urg 0x20
  defp dup_key(<<vihl, tos, len::16, _id::16, ff::16, _ttl, 6, _sum::16, src::32, _::binary>> = d) do
    hl = Bitwise.band(vihl, 0x0F) * 4

    case d do
      <<_::binary-size(^hl), sp::16, dp::16, seq::32, _ack::32, off::4, _::4, flags, _::binary>> ->
        if Bitwise.band(flags, @tcp_urg) != 0,
          do: nil,
          else:
            {vihl, tos, len, ff, src, sp, dp, off, seq,
             Bitwise.band(flags, Bitwise.bnot(@tcp_psh))}

      _ ->
        nil
    end
  end

  defp dup_key(_), do: nil

  defp queued_for(s, key),
    do:
      s.queues
      |> Map.values()
      |> Enum.filter(&(&1.key == key))
      |> Enum.map(&length(&1.items))
      |> Enum.sum()

  # VJ for a link is fixed when the link is made, from the routes to that
  # station then (a later route change does not reach a live link; the
  # original behaves so); VJ from the peer can still switch it on (vj_auto).
  defp route_vj?(s, via),
    do: Enum.any?(Routes.entries(s.routes), &(&1.vj and Address.same?(&1.via, via)))

  defp new_vc(link, state, path, vj_route),
    do: %{
      link: link,
      vj_route: vj_route,
      state: state,
      last: now(),
      path: path,
      bad_pids: 0,
      vj: VJ.new(),
      vjtx: VJEncode.new(),
      vj_peer: false,
      seg: Segment.new_rx()
    }

  defp open_link(port, via, digis, s) do
    case Map.get(s.channels, port) do
      %{mod: mod, channel: ch} ->
        local = Address.to_string(s.call)
        remote = Address.to_string(via)

        opts =
          [
            local: local,
            remote: remote,
            tx: fn bytes -> mod.send_frame(ch, bytes) end,
            owner: self(),
            path: Enum.map(digis, &Address.to_string/1),
            data_pid: true
          ] ++ s.link_opts

        {:ok, link} = Link.start_link(opts)
        :ok = FluxChannel.Rejoin.attach(mod, ch, local, remote, link)
        {:ok, link, s}

      nil ->
        :error
    end
  end

  # One datagram over a link: through the compressor (always, so its slots stay
  # current; it compresses only when the gate is open), then as
  # I-fields of at most 256 bytes (0x08 segments of the compressed bytes if
  # longer).
  defp vc_tx(v, dgram, _route_vj, s) do
    on? = v.vj_route or (s.ip.vj_auto and v.vj_peer)
    drop = [drop_retransmissions: s.ip.flexnet_identical]

    case VJEncode.compress(v.vjtx, dgram, on?, now(), s.ip.addresses, drop) do
      {:drop, vjtx} ->
        {%{v | vjtx: vjtx}, bump(s, tcp_dup_suppressed: 1)}

      {pid, bytes, vjtx} ->
        for {p, info} <- Segment.segment(bytes, pid), do: Link.send_data(v.link, info, p)
        s = bump(s, to_radio: 1)
        {%{v | vjtx: vjtx}, if(pid == @pid_ip, do: s, else: bump(s, vj_compressed: 1))}
    end
  end

  # An incoming SABM to the IP callsign that no link of ours answers yet.
  defp incoming_link(%Frame{} = f, port, s) do
    key = vc_key(port, f.src)

    cond do
      not (s.accept_in and arrived?(f) and Address.same?(f.dest, s.call)) ->
        s

      Map.has_key?(s.vcs, key) ->
        s

      map_size(s.vcs) >= s.ip.vc_max ->
        dm = %Frame{Frame.dm(f.pf) | dest: plain(f.src), src: s.call, digis: reply_path(f)}
        send_frame(port, Frame.encode(dm), s)
        bump(s, vc_refused: 1)

      true ->
        case open_link(port, plain(f.src), reply_path(f), s) do
          {:ok, link, s} ->
            # The link answers the SABM itself (UA, path from the SABM's digis).
            Link.deliver(link, Frame.encode(f))
            v = new_vc(link, :connecting, reply_path(f), route_vj?(s, plain(f.src)))
            %{s | vcs: Map.put(s.vcs, key, v), links: Map.put(s.links, link, key)}

          :error ->
            s
        end
    end
  end

  defp send_frame(port, bytes, s) do
    case Map.get(s.channels, port) do
      %{mod: mod, channel: ch} -> mod.send_frame(ch, bytes)
      nil -> :ok
    end
  end

  defp on_link(link, event, s) do
    case Map.get(s.links, link) do
      nil -> s
      key -> vc_event(key, s.vcs[key], event, s)
    end
  end

  defp vc_event(key, v, :connected, s) do
    Logger.info("[ip] IP link to #{elem(key, 1)} up")
    s = age_queues(s)
    {mine, rest} = Enum.split_with(s.queues, fn {_dest, q} -> q.key == key end)

    items =
      mine
      |> Enum.flat_map(fn {_, q} -> Enum.map(q.items, &{&1, q.route.vj}) end)
      |> Enum.sort_by(fn {{at, _, _}, _} -> at end)

    {v, s} = Enum.reduce(items, {v, s}, fn {{_, d, _}, vj}, {v, s} -> vc_tx(v, d, vj, s) end)

    %{s | queues: Map.new(rest), failed: Map.delete(s.failed, key)}
    |> put_in([:vcs, key], %{v | state: :up, last: now()})
  end

  defp vc_event(key, v, {:disconnected, reason}, s) do
    s =
      if v.state == :connecting and reason != :remote do
        Logger.info("[ip] IP link to #{elem(key, 1)} failed (#{inspect(reason)})")
        s = bump(s, vc_failed: 1)
        # flexnet_identical: the original's next-pass reconnect, unpaced (FD-14)
        pace = if s.ip.flexnet_identical, do: 0, else: s.reconnect_ms
        hold = max(pace, s.ip.vc_retry * 1000)
        %{s | failed: Map.put(s.failed, key, now() + hold)}
      else
        s
      end

    drop_vc(key, v, s)
  end

  defp vc_event(key, v, {:data, info, _pid}, s)
       when byte_size(info) == 0 or byte_size(info) >= 1515,
       do: put_in(s.vcs[key], %{v | last: now(), seg: Segment.new_rx()})

  defp vc_event(_key, _v, {:data, info, _pid}, s) when byte_size(info) > @max_info,
    do: bump(s, oversize_dropped: 1)

  defp vc_event(key, v, {:data, info, pid}, s) do
    v = %{v | last: now()}
    {_port, peer} = key

    if pid in @link_pids do
      vc_rx(key, %{v | bad_pids: 0}, pid, info, Address.parse(peer), s)
    else
      bad_pid(key, %{v | bad_pids: v.bad_pids + 1}, s)
    end
  end

  defp vc_event(_key, _v, _event, s), do: s

  defp vc_rx(key, v, @pid_ip, dgram, peer, s), do: vc_datagram(key, v, dgram, peer, s)

  defp vc_rx(key, v, @pid_vj_c, info, peer, s) do
    case VJ.compressed(v.vj, info) do
      {:ok, d, vj} ->
        vc_datagram(key, %{v | vj: vj, vj_peer: true}, d, peer, bump(s, vj_decoded: 1))

      {:error, _, vj} ->
        put_in(s.vcs[key], %{v | vj: vj}) |> bump(bad: 1)
    end
  end

  defp vc_rx(key, v, @pid_vj_u, info, peer, s) do
    case VJ.uncompressed(v.vj, info) do
      {:ok, d, vj} ->
        vc_datagram(key, %{v | vj: vj, vj_peer: true}, d, peer, bump(s, vj_decoded: 1))

      {:error, _, vj} ->
        put_in(s.vcs[key], %{v | vj: vj}) |> bump(bad: 1)
    end
  end

  defp vc_rx(key, v, @pid_seg, info, peer, s) do
    s = bump(s, vc_segments_rx: 1)

    case Segment.rx(v.seg, info, now()) do
      {:done, inner, d, seg} ->
        vc_rx(key, %{v | seg: seg}, inner, d, peer, bump(s, vc_reassembled: 1))

      {:more, seg} ->
        put_in(s.vcs[key], %{v | seg: seg})

      {:drop, _why, seg} ->
        put_in(s.vcs[key], %{v | seg: seg}) |> bump(bad: 1)
    end
  end

  defp vc_rx(key, v, @pid_arp, info, peer, s) do
    s = put_in(s.vcs[key], v)

    case ARP.decode(info) do
      {:ok, a} ->
        {port, _} = key
        s = learn(s, a.spa, peer, v.path, port, :vc)

        case ARP.answer(a, s.call, s.ip.addresses) do
          nil ->
            s

          reply ->
            Link.send_data(v.link, arp_encode(reply, s), @pid_arp)
            bump(s, arp_answered: 1)
        end

      {:error, _} ->
        bump(s, bad: 1)
    end
  end

  defp vc_rx(key, v, _pid, _info, _peer, s), do: bad_pid(key, %{v | bad_pids: v.bad_pids + 1}, s)

  defp bad_pid(key, v, s) do
    if v.bad_pids > @max_bad_pids do
      Logger.info(
        "[ip] IP link to #{elem(key, 1)}: #{v.bad_pids} frames with unknown PIDs, closing"
      )

      Link.disconnect(v.link, :discard)
      put_in(s.vcs[key], %{v | bad_pids: 0}) |> bump(vc_bad_pid_close: 1)
    else
      put_in(s.vcs[key], v)
    end
  end

  defp vc_datagram(key, v, dgram, peer, s) do
    {port, _} = key
    s = put_in(s.vcs[key], v)
    s = learn(s, src_ip(dgram), peer, v.path, port, :vc)
    deliver(dgram, key, s)
  end

  defp drop_vc(key, v, s) do
    Process.unlink(v.link)

    try do
      Link.release(v.link)
    catch
      :exit, _ -> :ok
    end

    %{s | vcs: Map.delete(s.vcs, key), links: Map.delete(s.links, v.link)}
  end

  # The housekeeping pass: queued datagrams age out; destinations still waiting
  # get a link (again); idle links are closed, discarding unsent data; stalled
  # reassemblies are dropped.
  defp tick(s) do
    t = now()
    idle = s.ip.vc_idle * 1000
    s = s |> age_queues() |> service_unrouted()

    s =
      Enum.reduce(s.queues, s, fn {_dest, q}, s ->
        connect(s, q.key, q.route.port, q.route.via, q.route.digis)
      end)

    vcs =
      Map.new(s.vcs, fn {k, v} ->
        if v.state == :up and t - v.last > idle, do: Link.disconnect(v.link, :discard)
        v = if Segment.stale?(v.seg, t - @seg_stale_ms), do: %{v | seg: Segment.new_rx()}, else: v
        {k, v}
      end)

    %{s | vcs: vcs, failed: Map.reject(s.failed, fn {_k, until} -> until <= t end)}
  end

  defp age_queues(s) do
    oldest = now() - s.ip.vc_queue * 1000

    {queues, dropped} =
      Enum.reduce(s.queues, {%{}, 0}, fn {dest, q}, {acc, n} ->
        {keep, old} = Enum.split_with(q.items, fn {at, _, _} -> at >= oldest end)
        acc = if keep == [], do: acc, else: Map.put(acc, dest, %{q | items: keep})
        {acc, n + length(old)}
      end)

    %{s | queues: queues} |> bump(vc_dropped: dropped)
  end

  # ---- helpers -----------------------------------------------------------------
  defp plain(%Address{} = a), do: %Address{a | command: false, last: false}

  defp to_tun(s, ip) do
    case s.tun do
      {:port, p} -> AddOn.command(p, FluxChannel.IP.Tun.packet(ip))
      {:fake, pid} -> send(pid, {:to_tun, ip})
      nil -> :ok
    end

    s
  end

  defp bump(s, kv),
    do: %{
      s
      | stats: Enum.reduce(kv, s.stats, fn {k, n}, acc -> Map.update!(acc, k, &(&1 + n)) end)
    }
end
