defmodule FluxChannel.AXIP do
  @moduledoc """
  AXIP channel — AX.25 carried directly in **raw IP** datagrams (IP protocol
  **93**, the IANA "AX.25" number), with no UDP header. This is the older
  internet-link encapsulation; `FluxChannel.AXUDP` is the NAT-friendly variant
  that wraps the same payload in UDP.

  The IP payload is identical to AXUDP's: a raw AX.25 frame with a **CRC-16/X-25
  FCS appended little-endian** (`FluxNative.fcs_append/1`). On receive the kernel
  hands a raw socket the **whole IP datagram including its header**, so this
  module strips the IP header (`strip_ip_header/1`), authenticates by **source
  IP** (raw IP has no ports), verifies + strips the FCS, decodes, routes to the
  matching link (by `{dest, src}` callsign pair) and fans out to monitors — the
  same contract as the other channels.

  ## Privilege
  Opening a raw socket needs `CAP_NET_RAW` (Linux) or root. So that the FluxNet
  core can stay **unprivileged**, by default AXIP does not open the socket itself —
  it obtains the already-open fd from the tiny privileged `flux_rawfd` helper via
  `FluxChannel.RawFd` (FD-4 / FD-12); only that helper carries the privilege. Set
  `socket_source: :direct` to instead open `SOCK_RAW` in-process (which requires
  the whole VM to be privileged). IPv4 only.

  ## Options (`start_link/1`)
    * `:peers` — hosts (`"1.2.3.4"` / `~c"host"` / `{a,b,c,d}`, or `{host, _port}`
      tuples whose port is ignored) to transmit to and accept datagrams from
    * `:socket_source` — `:helper` (default; fd from `flux_rawfd`, core stays
      unprivileged) or `:direct` (open `SOCK_RAW` in-process; needs the VM
      privileged)
    * `:helper` — path to the `flux_rawfd` binary (defaults to `priv/flux_rawfd`)
    * `:name` — optional GenServer name
    * `:open?` — when `false`, build the channel without any socket, for feeding it
      received datagrams directly (used in tests)
  """
  @behaviour FluxChannel
  use GenServer
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  @proto 93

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

  @doc "Add a transmit/accept peer at runtime (host string, charlist, or IP tuple)."
  def add_peer(channel, host), do: GenServer.call(channel, {:add_peer, host})

  @impl GenServer
  def init(opts) do
    peers =
      opts |> Keyword.get(:peers, []) |> Enum.map(&resolve_peer_ip/1) |> Enum.reject(&is_nil/1)

    state = %{sock: nil, receiver: nil, peers: peers, routes: %{}, monitors: []}

    case acquire_socket(opts) do
      :none ->
        {:ok, state}

      {:ok, sock} ->
        parent = self()
        receiver = spawn_link(fn -> recv_loop(sock, parent) end)
        {:ok, %{state | sock: sock, receiver: receiver}}

      {:error, reason} ->
        {:stop, {:socket_open, reason}}
    end
  end

  # How the raw socket is obtained (see the module doc):
  #   open?: false  → :none      (no socket; datagrams fed directly, for tests)
  #   :helper       → fd from the privileged flux_rawfd helper (core stays unpriv)
  #   :direct       → open SOCK_RAW in-process (needs the whole VM privileged)
  defp acquire_socket(opts) do
    if Keyword.get(opts, :open?, true) == false do
      :none
    else
      case Keyword.get(opts, :socket_source, :helper) do
        :helper -> FluxChannel.RawFd.open(mode: :raw, helper: opts[:helper])
        :direct -> :socket.open(:inet, :raw, @proto)
      end
    end
  end

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call({:monitor, pid}, _from, s),
    do: {:reply, :ok, %{s | monitors: [pid | s.monitors]}}

  def handle_call({:add_peer, host}, _from, s) do
    case resolve_peer_ip(host) do
      nil -> {:reply, {:error, :unresolved}, s}
      ip -> {:reply, :ok, %{s | peers: [ip | s.peers]}}
    end
  end

  @impl GenServer
  def handle_cast({:tx, _ax25}, %{sock: nil} = s), do: {:noreply, s}

  def handle_cast({:tx, ax25}, s) do
    payload = FluxNative.fcs_append(ax25)

    Enum.each(s.peers, fn ip ->
      :socket.sendto(s.sock, payload, %{family: :inet, port: 0, addr: ip})
    end)

    FluxChannel.Monitor.tx(s.monitors, ax25)
    {:noreply, s}
  end

  @impl GenServer
  def handle_info({:axip_rx, _source, packet}, s) do
    with {:ok, src, body} <- strip_ip_header(packet),
         true <- peer_ok?(s.peers, src),
         true <- FluxNative.fcs_check(body) do
      len = byte_size(body) - 2
      <<ax25::binary-size(^len), _fcs::binary-2>> = body
      dispatch(ax25, s)
    end

    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  @impl GenServer
  def terminate(_reason, %{sock: sock}) when sock != nil, do: :socket.close(sock)
  def terminate(_reason, _s), do: :ok

  # ---- IP header ---------------------------------------------------------------
  @doc """
  Strip the IPv4 header from a raw datagram, returning `{:ok, source_ip, payload}`
  (payload = the protocol-93 body: AX.25 + FCS), or `:error` if it is not a
  well-formed IPv4 packet. The source IP is read from the header (offset 12).
  """
  @spec strip_ip_header(binary()) :: {:ok, :inet.ip4_address(), binary()} | :error
  def strip_ip_header(<<4::4, ihl_words::4, _::binary>> = pkt) do
    ihl = ihl_words * 4

    if ihl >= 20 and byte_size(pkt) >= ihl do
      <<_::binary-size(12), a, b, c, d, _::binary>> = pkt
      <<_::binary-size(^ihl), body::binary>> = pkt
      {:ok, {a, b, c, d}, body}
    else
      :error
    end
  end

  def strip_ip_header(_), do: :error

  # ---- routing + monitor (same contract as AXUDP) -----------------------------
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

  defp peer_ok?([], _ip), do: true
  defp peer_ok?(peers, ip), do: ip in peers

  defp recv_loop(sock, parent) do
    case :socket.recvfrom(sock) do
      {:ok, {source, data}} ->
        send(parent, {:axip_rx, source, data})
        recv_loop(sock, parent)

      {:error, _} ->
        :ok
    end
  end

  defp resolve_peer_ip({host, _port}), do: resolve_peer_ip(host)
  defp resolve_peer_ip(ip) when is_tuple(ip), do: ip

  defp resolve_peer_ip(host) do
    case :inet.getaddr(to_charlist_if_binary(host), :inet) do
      {:ok, ip} -> ip
      {:error, _} -> nil
    end
  end

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()

  defp to_charlist_if_binary(h) when is_binary(h), do: String.to_charlist(h)
  defp to_charlist_if_binary(h), do: h
end
