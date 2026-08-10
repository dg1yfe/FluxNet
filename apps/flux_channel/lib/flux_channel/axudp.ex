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

  ## Options (`start_link/1`)
    * `:port` — local UDP port to bind (default 93, the AXUDP port; use a high
      port in tests / unprivileged runs)
    * `:peers` — `[{host, port}]` to transmit to and accept from
    * `:name` — optional GenServer name

  > AXIP (AX.25 over **raw IP** protocol 93, no UDP) uses the identical framing but
  > a raw-socket transport; it is a straightforward variant of this module and is
  > not yet implemented (raw sockets need elevated privileges).
  """
  @behaviour FluxChannel
  use GenServer
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  @default_port 93

  def start_link(opts) do
    {gen, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen)
  end

  @impl FluxChannel
  def send_frame(channel, ax25) when is_binary(ax25), do: GenServer.cast(channel, {:tx, ax25})

  @impl FluxChannel
  def attach(channel, local, remote, link),
    do: GenServer.call(channel, {:attach, key(local, remote), link})

  @doc """
  Subscribe `pid` to this channel's frames: `{:ax25_monitor, frame}` for received,
  `{:ax25_monitor_tx, frame}` for transmitted.
  """
  def monitor(channel, pid), do: GenServer.call(channel, {:monitor, pid})

  @doc "Add a transmit/accept peer at runtime (`host` is a string, charlist, or IP tuple)."
  def add_peer(channel, host, port), do: GenServer.call(channel, {:add_peer, {host, port}})

  @doc "The bound local UDP port (useful when bound to an ephemeral port)."
  def port(channel), do: GenServer.call(channel, :port)

  @impl GenServer
  def init(opts) do
    bind = Keyword.get(opts, :port, @default_port)
    peers = opts |> Keyword.get(:peers, []) |> Enum.map(&resolve_peer/1)

    case :gen_udp.open(bind, [:binary, active: true]) do
      {:ok, sock} ->
        {:ok, %{sock: sock, peers: peers, routes: %{}, monitors: []}}

      {:error, reason} ->
        {:stop, {:udp_open, reason}}
    end
  end

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call({:monitor, pid}, _from, s),
    do: {:reply, :ok, %{s | monitors: [pid | s.monitors]}}

  def handle_call({:add_peer, hp}, _from, s),
    do: {:reply, :ok, %{s | peers: [resolve_peer(hp) | s.peers]}}

  def handle_call(:port, _from, s) do
    {:ok, p} = :inet.port(s.sock)
    {:reply, p, s}
  end

  @impl GenServer
  def handle_cast({:tx, ax25}, s) do
    payload = FluxNative.fcs_append(ax25)
    Enum.each(s.peers, fn {ip, port} -> :gen_udp.send(s.sock, ip, port, payload) end)
    FluxChannel.Monitor.tx(s.monitors, ax25)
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

  def handle_info(_msg, s), do: {:noreply, s}

  # ---- routing + monitor (same contract as KISS.TCP) --------------------------
  defp dispatch(ax25, s) do
    case Frame.decode(ax25) do
      {:ok, f} ->
        Enum.each(s.monitors, &send(&1, {:ax25_monitor, f}))

        case Map.get(s.routes, key(Address.to_string(f.dest), Address.to_string(f.src))) do
          nil -> :ok
          link -> Link.deliver(link, ax25)
        end

      {:error, _} ->
        :ok
    end
  end

  defp peer_ok?([], _ip, _port), do: true
  defp peer_ok?(peers, ip, port), do: {ip, port} in peers

  defp resolve_peer({host, port}) do
    case :inet.getaddr(to_charlist_if_binary(host), :inet) do
      {:ok, ip} -> {ip, port}
      {:error, _} -> {host, port}
    end
  end

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()

  defp to_charlist_if_binary(h) when is_binary(h), do: String.to_charlist(h)
  defp to_charlist_if_binary(h), do: h
end
