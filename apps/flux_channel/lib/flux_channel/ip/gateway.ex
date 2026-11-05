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
    link to its station (all protocols with `vc_all = true`; others go UI),
    as FlexNet/32's mode rule does. A datagram over 256 bytes is segmented
    with PID `0x08` in the original's even split (`FluxCore.IP.Segment`);
    received `0x08` segments are reassembled, and Van Jacobson frames (PID
    `0x06`/`0x07`) are decompressed (`FluxCore.IP.VJ`). FluxNet sends no VJ:
    FlexNet/32 compresses toward a peer only when its route to that peer
    enables VJ or once VJ from that peer has decoded.
    Link management is FluxNet's own (_TODO: verify_ against the original):
    connect on demand, reuse per station, datagrams wait for the link up to
    `vc_queue` seconds, idle disconnect after `vc_idle` seconds, a failed
    connect makes datagrams for that station drop for `vc_retry` seconds,
    incoming links to the IP callsign are accepted with `vc_accept`, unless
    that callsign is inside the node's SSID range (the node answers those
    connects; give IP its own SSID to use connected mode with a node).
  * **Radio → host:** UI frames to the IP callsign (all digis repeated), PID
    `0xCC`: the header is checked, the source is learned (inside the learn
    table), and datagrams for one of the host's addresses go to the TUN as
    they are (fragments included: the host reassembles). Forwarding between
    radio ports is off in this phase; other datagrams are dropped and counted.
  * **ARP (PID `0xCD`)**, to the IP callsign or `QST`: requests for one of the
    host's addresses are answered (op 1 → 2; op 3 for our callsign → 4), as
    FlexNet/32 does; the THA of a received reply is never read (FlexNet's is
    garbage). The sender is learned (inside the learn table), which FlexNet
    does not do. FluxNet sends no ARP requests in this phase.
  * IPv6 never reaches the radio: the sidecar drops and counts it.

  Options: `:ip` (`%FluxCore.IP.Config{}`), `:call` (the IP callsign),
  `:channels` (`[%{port_id, mod, channel}]`), `:tun` (`{:port, executable}`,
  `{:fake, pid}` for tests — the pid gets `{:to_tun, ip}` and the gateway
  takes `{:from_tun, ip}` — or `nil`), `:link_opts` (L2 timing for VC
  links: `t1`, `t3`, `t1_max`, `n2`), `:node` (`%{call, ssid_lo, ssid_hi}`
  of the station's node, or `nil`), `:tick_ms` (housekeeping period, 5 s),
  `:name`.
  """
  use GenServer
  require Logger

  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.IP.{ARP, Fragment, Packet, Prefix, Routes, Segment, VJ}
  alias FluxCore.L2.Link

  @pid_ip 0xCC
  @pid_arp 0xCD
  @mtu_ax25 256
  @pid_seg 0x08
  @pid_vj_c 0x06
  @pid_vj_u 0x07
  @tick_ms 5_000
  # A VC's datagram queue holds at most this many.
  @vc_queue_max 64
  # A stalled 0x08 reassembly is dropped after this long (FluxNet hardening).
  @seg_stale_ms 60_000

  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Routes and counters, for the web console."
  def info(gw), do: GenServer.call(gw, :info)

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

    tun =
      case Keyword.get(opts, :tun) do
        {:port, exe} when is_binary(exe) ->
          if File.exists?(exe) do
            {:port, FluxChannel.IP.Tun.open(exe, ip.tun, ip.mtu)}
          else
            Logger.error("[ip] flux_tun #{inspect(exe)} not found; no host side")
            nil
          end

        {:fake, pid} ->
          {:fake, pid}

        _ ->
          nil
      end

    tick_ms = Keyword.get(opts, :tick_ms, @tick_ms)
    Process.send_after(self(), :tick, tick_ms)
    node_call? = node_served?(call, Keyword.get(opts, :node))

    if node_call? and (ip.vc_accept or Enum.any?(ip.routes, &(&1.mode == :vc))) do
      Logger.warning(
        "[ip] IP callsign #{Address.to_string(call)} is inside the node's SSID range: " <>
          "the node answers incoming connects to it, and IP links share the node's " <>
          "link slots; give [ip] call its own SSID for connected mode"
      )
    end

    {:ok,
     %{
       ip: ip,
       link_opts: Keyword.get(opts, :link_opts, []),
       tick_ms: tick_ms,
       accept_in: ip.vc_accept and not node_call?,
       vcs: %{},
       links: %{},
       failed: %{},
       call: call,
       channels: Map.new(channels, &{&1.port_id, &1}),
       routes: Routes.new(ip.routes, ip.learn),
       tun: tun,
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
         not_for_us: 0,
         bad: 0,
         vc_connects: 0,
         vc_failed: 0,
         vc_dropped: 0,
         vc_segments_rx: 0,
         vc_reassembled: 0,
         vj_decoded: 0
       }
     }}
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
       vcs:
         for {{port, peer}, v} <- s.vcs do
           %{port: port, peer: peer, state: v.state, queued: length(v.queue)}
         end,
       routes:
         for e <- Routes.entries(s.routes) do
           %{
             dest: Prefix.format(e.prefix),
             via: Address.to_string(e.via),
             digis: Enum.map(e.digis, &Address.to_string/1),
             port: e.port,
             mode: e.mode,
             kind: e.kind
           }
         end
     }, s}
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
    do: {:stop, {:flux_tun_exited, st}, s}

  def handle_info(_other, s), do: {:noreply, s}

  defp on_tun({:packet, ip}, s), do: from_host(ip, s)

  defp on_tun({:state, st, info}, s) do
    level = if st == :up, do: :info, else: :warning
    Logger.log(level, "[ip] TUN #{st}: #{info}")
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
    with {:ok, h, _} <- Packet.parse(ip),
         {:route, %{} = r} <- {:route, Routes.lookup(s.routes, h.dst)} do
      if r.mode == :vc and (h.protocol == 6 or s.ip.vc_all),
        do: vc_send(binary_part(ip, 0, h.total_length), r, s),
        else: ui_send(ip, r, s)
    else
      {:route, nil} -> bump(s, no_route: 1)
      _ -> bump(s, bad: 1)
    end
  end

  defp ui_send(ip, r, s) do
    case Fragment.fragment(ip, @mtu_ax25) do
      {:ok, frags} ->
        Enum.each(frags, &send_ui(&1, @pid_ip, r.via, r.digis, r.port, s))

        bump(s, to_radio: 1, fragments: if(length(frags) > 1, do: length(frags), else: 0))

      {:error, :df} ->
        icmp_to_host(ip, 3, 4, <<0::16, @mtu_ax25::16>>, s)

      {:error, _} ->
        bump(s, bad: 1)
    end
  end

  defp icmp_to_host(original, type, code, rest, s) do
    src = List.first(s.ip.addresses) || 0

    case Packet.icmp_error(original, type, code, src, rest) do
      nil -> s
      icmp -> s |> to_tun(icmp) |> bump(icmp_sent: 1)
    end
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

  defp for_us?(%Frame{dest: d}, @pid_ip, s), do: Address.same?(d, s.call)

  defp for_us?(%Frame{dest: d}, @pid_arp, s),
    do: Address.same?(d, s.call) or String.upcase(d.call) == "QST"

  # The path back: the digis in reverse order, not repeated.
  defp reply_path(%Frame{digis: d}),
    do: d |> Enum.reverse() |> Enum.map(&plain/1)

  defp ip_from_radio(f, port, s) do
    s = learn(s, src_ip(f.info), plain(f.src), reply_path(f), port, :ui)
    deliver(f.info, s)
  end

  defp src_ip(dgram) do
    case Packet.parse(dgram) do
      {:ok, h, _} -> h.src
      _ -> nil
    end
  end

  # A received datagram (from UI or a VC): to the host if it is for one of its
  # addresses, else dropped (no forwarding yet).
  defp deliver(dgram, s) do
    case Packet.parse(dgram) do
      {:ok, h, _} ->
        s = bump(s, from_radio: 1)

        if h.dst in s.ip.addresses do
          s |> to_tun(binary_part(dgram, 0, h.total_length)) |> bump(to_host: 1)
        else
          bump(s, not_for_us: 1)
        end

      {:error, _} ->
        bump(s, bad: 1)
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
            send_ui(ARP.encode(reply), @pid_arp, f.src, reply_path(f), port, s)
            bump(s, arp_answered: 1)
        end

      {:error, _} ->
        bump(s, bad: 1)
    end
  end

  defp learn(s, nil, _via, _path, _port, _mode), do: s

  defp learn(s, ip, via, path, port, mode) do
    if ip in s.ip.addresses,
      do: s,
      else: %{s | routes: Routes.learn(s.routes, ip, via, path, port, mode, now())}
  end

  defp now, do: System.monotonic_time(:millisecond)

  # ---- connected mode (VC) -------------------------------------------------------
  defp vc_key(port, %Address{} = via), do: {port, Address.to_string(via)}

  defp vc_send(dgram, r, s) do
    key = vc_key(r.port, r.via)
    t = now()

    case Map.get(s.vcs, key) do
      %{state: :up, link: link} = v ->
        send_fields(link, dgram)
        put_in(s.vcs[key], %{v | last: t}) |> bump(to_radio: 1)

      %{} = v ->
        q = Enum.take(v.queue ++ [{t, dgram}], -@vc_queue_max)
        put_in(s.vcs[key], %{v | queue: q})

      nil ->
        if (until = Map.get(s.failed, key)) && until > t do
          bump(s, vc_dropped: 1)
        else
          case open_link(r.port, r.via, r.digis, s) do
            {:ok, link, s} ->
              Link.connect(link)
              v = new_vc(link, :connecting, [{t, dgram}], r.digis)

              %{s | vcs: Map.put(s.vcs, key, v), links: Map.put(s.links, link, key)}
              |> bump(vc_connects: 1)

            :error ->
              bump(s, no_route: 1)
          end
        end
    end
  end

  defp new_vc(link, state, queue, path),
    do: %{
      link: link,
      state: state,
      queue: queue,
      last: now(),
      path: path,
      vj: VJ.new(),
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
        :ok = mod.attach(ch, local, remote, link)
        {:ok, link, s}

      nil ->
        :error
    end
  end

  # One datagram as I-fields, each <= 256 bytes (0x08 segments if longer).
  defp send_fields(link, dgram) do
    for {pid, info} <- Segment.segment(dgram, @pid_ip), do: Link.send_data(link, info, pid)
  end

  # An incoming SABM to the IP callsign that no link of ours answers yet.
  defp incoming_link(%Frame{} = f, port, s) do
    key = vc_key(port, f.src)

    if s.accept_in and arrived?(f) and Address.same?(f.dest, s.call) and
         not Map.has_key?(s.vcs, key) do
      case open_link(port, plain(f.src), reply_path(f), s) do
        {:ok, link, s} ->
          # The link answers the SABM itself (UA, path from the SABM's digis).
          Link.deliver(link, Frame.encode(f))
          v = new_vc(link, :connecting, [], reply_path(f))
          %{s | vcs: Map.put(s.vcs, key, v), links: Map.put(s.links, link, key)}

        :error ->
          s
      end
    else
      s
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
    t = now()
    max_age = s.ip.vc_queue * 1000
    {fresh, old} = Enum.split_with(v.queue, fn {at, _} -> t - at <= max_age end)
    for {_, d} <- fresh, do: send_fields(v.link, d)

    put_in(s.vcs[key], %{v | state: :up, queue: [], last: t})
    |> bump(to_radio: length(fresh), vc_dropped: length(old))
  end

  defp vc_event(key, v, {:disconnected, reason}, s) do
    s =
      if v.state == :connecting and reason != :remote do
        Logger.info("[ip] IP link to #{elem(key, 1)} failed (#{inspect(reason)})")

        %{s | failed: Map.put(s.failed, key, now() + s.ip.vc_retry * 1000)}
        |> bump(vc_failed: 1, vc_dropped: length(v.queue))
      else
        bump(s, vc_dropped: length(v.queue))
      end

    drop_vc(key, v, s)
  end

  defp vc_event(key, v, {:data, info, pid}, s) do
    v = %{v | last: now()}
    {_port, peer} = key
    vc_rx(key, v, pid, info, Address.parse(peer), s)
  end

  defp vc_event(_key, _v, _event, s), do: s

  defp vc_rx(key, v, @pid_ip, dgram, peer, s), do: vc_datagram(key, v, dgram, peer, s)

  defp vc_rx(key, v, @pid_vj_c, info, peer, s) do
    case VJ.compressed(v.vj, info) do
      {:ok, d, vj} -> vc_datagram(key, %{v | vj: vj}, d, peer, bump(s, vj_decoded: 1))
      {:error, _, vj} -> put_in(s.vcs[key], %{v | vj: vj}) |> bump(bad: 1)
    end
  end

  defp vc_rx(key, v, @pid_vj_u, info, peer, s) do
    case VJ.uncompressed(v.vj, info) do
      {:ok, d, vj} -> vc_datagram(key, %{v | vj: vj}, d, peer, bump(s, vj_decoded: 1))
      {:error, _, vj} -> put_in(s.vcs[key], %{v | vj: vj}) |> bump(bad: 1)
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
            Link.send_data(v.link, ARP.encode(reply), @pid_arp)
            bump(s, arp_answered: 1)
        end

      {:error, _} ->
        bump(s, bad: 1)
    end
  end

  defp vc_rx(key, v, _pid, _info, _peer, s), do: put_in(s.vcs[key], v)

  defp vc_datagram(key, v, dgram, peer, s) do
    {port, _} = key
    s = put_in(s.vcs[key], v)
    s = learn(s, src_ip(dgram), peer, v.path, port, :vc)
    deliver(dgram, s)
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

  # Idle links are disconnected; stalled reassemblies dropped; failures forgotten.
  defp tick(s) do
    t = now()
    idle = s.ip.vc_idle * 1000

    vcs =
      Map.new(s.vcs, fn {k, v} ->
        if v.state == :up and t - v.last > idle, do: Link.disconnect(v.link)
        v = if Segment.stale?(v.seg, t - @seg_stale_ms), do: %{v | seg: Segment.new_rx()}, else: v
        {k, v}
      end)

    %{s | vcs: vcs, failed: Map.reject(s.failed, fn {_k, until} -> until <= t end)}
  end

  # ---- helpers -----------------------------------------------------------------
  defp plain(%Address{} = a), do: %Address{a | command: false, last: false}

  defp to_tun(s, ip) do
    case s.tun do
      {:port, p} -> Port.command(p, FluxChannel.IP.Tun.packet(ip))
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
