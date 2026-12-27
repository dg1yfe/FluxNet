defmodule FluxChannel.AXUDP do
  @moduledoc """
  AXUDP channel — AX.25 carried over **UDP/IP** (the internet-linked packet path;
  interoperates with axip/AXUDP peers and Direwolf's AXUDP mode).

  Each UDP datagram is a raw AX.25 frame with a **CRC-16/X-25 FCS appended
  little-endian** (`FluxNative.fcs_append/1`) — the same FCS the on-air TNC would
  add. On receive the FCS is verified (`fcs_check/1`) and stripped, then the frame
  is decoded and routed to the matching link (by `{dest, src}` callsign pair), and
  fanned out to monitor subscribers — the same contract as `KISS.TCP`.

  Peers are configured as `{host, port}`; received datagrams are accepted only
  from a configured peer (source IP + port), or from anyone if no peers are set.

  A peer given by **name** is looked up in the background and looked up again
  every `:refresh_ms` (dynamic DNS), so the channel never waits for DNS. Sending
  and accepting follow the current address. A lookup that fails keeps the last
  address; a name not resolved yet is tried every `:retry_ms`, and until then
  nothing is sent to or accepted from that peer. Peers given as IP addresses are
  taken as they are.

  ## Options (`start_link/1`)
    * `:port` — local UDP port to bind (default 93, the AXUDP port; use a high
      port in tests / unprivileged runs)
    * `:peers` — `[{host, port}]` to transmit to and accept from
    * `:refresh_ms` — how often names are looked up again (default 300 000)
    * `:retry_ms` — the same while a name has no address yet (default 30 000)
    * `:resolver` — `fn host -> {:ok, [ip]} | {:error, reason}` (tests)
    * `:name` — optional GenServer name

  > AXIP (AX.25 over **raw IP** protocol 93, no UDP) uses the identical framing but
  > a raw-socket transport; it is a straightforward variant of this module and is
  > not yet implemented (raw sockets need elevated privileges).
  """
  @behaviour FluxChannel
  use GenServer
  require Logger
  alias FluxCore.AX25.Address

  @default_port 93
  @refresh_ms 300_000
  @retry_ms 30_000

  def start_link(opts) do
    {gen, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen)
  end

  @impl FluxChannel
  def send_frame(channel, ax25) when is_binary(ax25),
    do: FluxChannel.PortMode.send(channel, ax25, &GenServer.cast(channel, {:tx, &1}))

  @impl FluxChannel
  def attach(channel, local, remote, link),
    do: GenServer.call(channel, {:attach, key(local, remote), link})

  @doc """
  Subscribe `pid` to this channel's frames: `{:ax25_monitor, frame}` for received,
  `{:ax25_monitor_tx, frame}` for transmitted.
  """
  def monitor(channel, pid), do: FluxChannel.Monitor.subscribe(channel, pid)

  @doc "Add a transmit/accept peer at runtime (`host` is a string, charlist, or IP tuple)."
  def add_peer(channel, host, port), do: GenServer.call(channel, {:add_peer, {host, port}})

  @doc "The bound local UDP port (useful when bound to an ephemeral port)."
  def port(channel), do: GenServer.call(channel, :port)

  @impl GenServer
  def init(opts) do
    FluxChannel.PortMode.put(self(), Keyword.get(opts, :port_mode, 0))
    bind = Keyword.get(opts, :port, @default_port)

    case :gen_udp.open(bind, [:binary, active: true]) do
      {:ok, sock} ->
        state = %{
          sock: sock,
          routes: %{},
          # id => %{host, port, ip (nil: not known), name?, failed?}
          peers: %{},
          # monitor ref of a running lookup => peer id
          lookups: %{},
          refresh_ms: Keyword.get(opts, :refresh_ms, @refresh_ms),
          retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
          resolver: Keyword.get(opts, :resolver, &:inet.getaddrs(&1, :inet))
        }

        {:ok, Enum.reduce(Keyword.get(opts, :peers, []), state, &put_peer(&2, &1))}

      {:error, reason} ->
        {:stop, {:udp_open, reason}}
    end
  end

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call({:add_peer, hp}, _from, s),
    do: {:reply, :ok, put_peer(s, hp)}

  def handle_call(:port, _from, s) do
    {:ok, p} = :inet.port(s.sock)
    {:reply, p, s}
  end

  @impl GenServer
  def handle_cast({:tx, ax25}, s) do
    payload = FluxNative.fcs_append(ax25)

    for {_id, %{ip: ip, port: port}} <- s.peers,
        ip != nil,
        do: :gen_udp.send(s.sock, ip, port, payload)

    FluxChannel.Monitor.tx(ax25)
    {:noreply, s}
  end

  @impl GenServer
  def handle_info({:udp, sock, ip, port, payload}, %{sock: sock} = s) do
    if peer_ok?(s.peers, ip, port) and FluxNative.fcs_check(payload) do
      len = byte_size(payload) - 2
      <<ax25::binary-size(^len), _fcs::binary-2>> = payload
      dispatch(ax25, s)
    end

    {:noreply, s}
  end

  def handle_info({:resolve, id}, s), do: {:noreply, lookup(s, id)}

  def handle_info({:DOWN, ref, :process, _pid, reason}, s) do
    case Map.pop(s.lookups, ref) do
      {nil, _} ->
        {:noreply, s}

      {id, lookups} ->
        {:noreply, resolved(%{s | lookups: lookups}, id, reason)}
    end
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # ---- routing + monitor (same contract as KISS.TCP) --------------------------
  defp dispatch(ax25, s) do
    case FluxChannel.PortMode.decode(ax25) do
      {:ok, f} ->
        FluxChannel.Monitor.rx(f)

        case Map.get(s.routes, key(Address.to_string(f.dest), Address.to_string(f.src))) do
          nil -> :ok
          link -> FluxChannel.PortMode.deliver(link, ax25)
        end

      {:error, _} ->
        :ok
    end
  end

  # no peers configured: anyone
  defp peer_ok?(peers, _ip, _port) when map_size(peers) == 0, do: true

  defp peer_ok?(peers, ip, port),
    do: Enum.any?(peers, fn {_id, p} -> p.ip == ip and p.port == port end)

  # ---- peers and their names ---------------------------------------------------
  defp put_peer(s, {host, port}) do
    host = to_charlist_if_binary(host)
    ip = literal_ip(host)
    id = map_size(s.peers)
    peer = %{host: host, port: port, ip: ip, name?: ip == nil, failed?: false}
    s = %{s | peers: Map.put(s.peers, id, peer)}
    if peer.name?, do: lookup(s, id), else: s
  end

  defp literal_ip(host) when is_tuple(host), do: host

  defp literal_ip(host) do
    case :inet.parse_address(host) do
      {:ok, ip} -> ip
      {:error, _} -> nil
    end
  end

  # in a process of its own: a slow DNS must not hold up the channel
  defp lookup(s, id) do
    %{host: host} = s.peers[id]
    resolver = s.resolver
    {_pid, ref} = spawn_monitor(fn -> exit({:resolved, resolver.(host)}) end)
    %{s | lookups: Map.put(s.lookups, ref, id)}
  end

  defp resolved(s, id, reason) do
    peer = s.peers[id]
    name = "#{peer.host}:#{peer.port}"

    {peer, delay} =
      case reason do
        {:resolved, {:ok, [_ | _] = ips}} ->
          # stay with the address in use while the name still has it
          ip = if peer.ip in ips, do: peer.ip, else: hd(ips)
          log_resolved(name, peer, ip)
          {%{peer | ip: ip, failed?: false}, s.refresh_ms}

        other ->
          log_failed(name, peer, other)
          delay = if peer.ip, do: s.refresh_ms, else: min(s.retry_ms, s.refresh_ms)
          {%{peer | failed?: true}, delay}
      end

    Process.send_after(self(), {:resolve, id}, delay)
    %{s | peers: Map.put(s.peers, id, peer)}
  end

  defp log_resolved(_name, %{ip: ip, failed?: false}, ip), do: :ok

  defp log_resolved(name, %{ip: old}, ip) do
    was = if old && old != ip, do: " (was #{:inet.ntoa(old)})", else: ""
    Logger.info("AXUDP: peer #{name} resolves to #{:inet.ntoa(ip)}#{was}")
  end

  defp log_failed(_name, %{failed?: true}, _why), do: :ok

  defp log_failed(name, %{ip: ip}, why) do
    keeping = if ip, do: "keeping #{:inet.ntoa(ip)}", else: "will try again"

    why =
      case why do
        {:resolved, {:error, reason}} -> reason
        other -> other
      end

    Logger.warning("AXUDP: cannot resolve peer #{name} (#{inspect(why)}); #{keeping}")
  end

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()

  defp to_charlist_if_binary(h) when is_binary(h), do: String.to_charlist(h)
  defp to_charlist_if_binary(h), do: h
end
