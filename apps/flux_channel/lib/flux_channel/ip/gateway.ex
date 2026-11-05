defmodule FluxChannel.IP.Gateway do
  @moduledoc """
  IP over AX.25 for a FluxNet station (phase 1: datagram mode). Moves IPv4
  between the host (a TUN device, through `flux_tun`) and the radio ports:

  * **Host → radio:** the route table (`FluxCore.IP.Routes`) picks the AX.25
    station (callsign, digipeaters, port); the datagram goes out as UI frames
    with PID `0xCC` from the IP callsign, fragmented per RFC 791 to 256 bytes
    as FlexNet/32 does. With DF set and too big: dropped, and ICMP 3/4
    (RFC 792, next-hop MTU 256 per RFC 1191) goes back to the host. Routes in
    mode `vc` are sent as UI too until connected mode lands (phase 2).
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
  takes `{:from_tun, ip}` — or `nil`), `:name`.
  """
  use GenServer
  require Logger

  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.IP.{ARP, Fragment, Packet, Prefix, Routes}

  @pid_ip 0xCC
  @pid_arp 0xCD
  @mtu_ax25 256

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

    {:ok,
     %{
       ip: ip,
       call: call,
       channels: Map.new(channels, &{&1.port_id, &1}),
       routes: Routes.new(ip.routes, ip.learn),
       tun: tun,
       tun_state: if(tun, do: :starting, else: :none),
       tun_stats: %{},
       warned_vc: false,
       stats: %{
         to_radio: 0,
         fragments: 0,
         from_radio: 0,
         to_host: 0,
         arp_answered: 0,
         icmp_sent: 0,
         no_route: 0,
         not_for_us: 0,
         bad: 0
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
      s = maybe_warn_vc(r, s)

      case Fragment.fragment(ip, @mtu_ax25) do
        {:ok, frags} ->
          Enum.each(frags, &send_ui(&1, @pid_ip, r.via, r.digis, r.port, s))

          bump(s, to_radio: 1, fragments: if(length(frags) > 1, do: length(frags), else: 0))

        {:error, :df} ->
          icmp_to_host(ip, 3, 4, <<0::16, @mtu_ax25::16>>, s)

        {:error, _} ->
          bump(s, bad: 1)
      end
    else
      {:route, nil} -> bump(s, no_route: 1)
      _ -> bump(s, bad: 1)
    end
  end

  defp maybe_warn_vc(%{mode: :vc, prefix: p}, %{warned_vc: false} = s) do
    Logger.warning(
      "[ip] route #{Prefix.format(p)} is mode \"vc\"; connected mode is not available yet, sending UI"
    )

    %{s | warned_vc: true}
  end

  defp maybe_warn_vc(_r, s), do: s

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
    case Packet.parse(f.info) do
      {:ok, h, _} ->
        s = learn(s, h.src, f, port)
        s = bump(s, from_radio: 1)

        if h.dst in s.ip.addresses do
          s |> to_tun(binary_part(f.info, 0, h.total_length)) |> bump(to_host: 1)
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
        s = learn(s, a.spa, f, port)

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

  defp learn(s, ip, f, port) do
    if ip in s.ip.addresses do
      s
    else
      src = plain(f.src)
      now = System.monotonic_time(:millisecond)
      %{s | routes: Routes.learn(s.routes, ip, src, reply_path(f), port, :ui, now)}
    end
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
