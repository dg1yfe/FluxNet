defmodule FluxChannel.KISS.TCP do
  @moduledoc """
  KISS-over-TCP channel: a `gen_tcp` client to a KISS server (Direwolf's KISS
  port, soundmodem, UZ7HO, or another FluxNet node). Outbound AX.25 frames are
  KISS-framed and written to the socket; inbound bytes are deframed (with partial
  frames carried across reads) and routed to the matching link.

  ## Options (`start_link/1`)
    * `:host` — hostname/IP (string or charlist), `:port` — TCP port (required)
    * `:crc` — link CRC: `:none` (default), `:rmnc`, or `:smack`
      (plain KISS `cmd 0x00`, as a standard TNC expects)
    * `:reconnect` — keep the channel alive and retry when the endpoint is down
      (for always-on service use); default `false` (connect once, stop on close)
    * `:reconnect_ms` — retry interval when `:reconnect` (default 5000)
    * `:name` — optional GenServer name
  """
  @behaviour FluxChannel
  use GenServer
  require Logger
  alias FluxChannel.KISS
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  # ---- API ---------------------------------------------------------------------
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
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

  @doc "Whether the underlying socket is currently connected."
  def connected?(channel), do: GenServer.call(channel, :connected?)

  # ---- GenServer ---------------------------------------------------------------
  @impl GenServer
  def init(opts) do
    state = %{
      host: opts |> Keyword.fetch!(:host) |> host_charlist(),
      port: Keyword.fetch!(opts, :port),
      crc: Keyword.get(opts, :crc, :none),
      reconnect: Keyword.get(opts, :reconnect, false),
      reconnect_ms: Keyword.get(opts, :reconnect_ms, 5_000),
      sock: nil,
      buf: <<>>,
      routes: %{},
      monitors: []
    }

    if state.reconnect do
      # Non-fatal connect: come up even if the endpoint is down, then retry.
      {:ok, state, {:continue, :connect}}
    else
      case connect(state) do
        {:ok, connected} -> {:ok, connected}
        {:error, reason} -> {:stop, {:tcp_connect, reason}}
      end
    end
  end

  @impl GenServer
  def handle_continue(:connect, state), do: {:noreply, ensure_connected(state)}

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call({:monitor, pid}, _from, s),
    do: {:reply, :ok, %{s | monitors: [pid | s.monitors]}}

  def handle_call(:connected?, _from, s), do: {:reply, s.sock != nil, s}

  @impl GenServer
  def handle_cast({:tx, _ax25}, %{sock: nil} = s), do: {:noreply, s}

  def handle_cast({:tx, ax25}, s) do
    # Ignore send errors; a broken socket will surface as tcp_closed/tcp_error.
    _ = :gen_tcp.send(s.sock, KISS.frame(ax25, s.crc))
    FluxChannel.Monitor.tx(s.monitors, ax25)
    {:noreply, s}
  end

  @impl GenServer
  def handle_info({:tcp, sock, data}, %{sock: sock} = s) do
    {frames, rest} = KISS.deframe(s.buf <> data, s.crc)
    Enum.each(frames, fn {_cmd, payload} -> dispatch(payload, s) end)
    {:noreply, %{s | buf: rest}}
  end

  def handle_info({:tcp_closed, _sock}, s), do: closed(s, :normal)
  def handle_info({:tcp_error, _sock, reason}, s), do: closed(s, {:tcp_error, reason})
  def handle_info(:reconnect, s), do: {:noreply, ensure_connected(s)}
  def handle_info(_msg, s), do: {:noreply, s}

  # ---- connection management --------------------------------------------------
  defp connect(state) do
    case :gen_tcp.connect(state.host, state.port, [:binary, active: true, packet: :raw]) do
      {:ok, sock} -> {:ok, %{state | sock: sock, buf: <<>>}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_connected(state) do
    case connect(state) do
      {:ok, connected} ->
        connected

      {:error, reason} ->
        Logger.debug(
          "KISS.TCP #{state.host}:#{state.port} connect failed (#{inspect(reason)}); retrying"
        )

        Process.send_after(self(), :reconnect, state.reconnect_ms)
        state
    end
  end

  # Socket dropped: retry if reconnecting, else stop.
  defp closed(%{reconnect: true} = s, _reason) do
    Process.send_after(self(), :reconnect, s.reconnect_ms)
    {:noreply, %{s | sock: nil, buf: <<>>}}
  end

  defp closed(%{reconnect: false} = s, :normal), do: {:stop, :normal, s}
  defp closed(%{reconnect: false} = s, reason), do: {:stop, reason, s}

  # ---- routing + monitor -------------------------------------------------------
  defp dispatch(<<>>, _s), do: :ok

  defp dispatch(payload, s) do
    case Frame.decode(payload) do
      {:ok, f} ->
        Enum.each(s.monitors, &send(&1, {:ax25_monitor, f}))

        case Map.get(s.routes, key(Address.to_string(f.dest), Address.to_string(f.src))) do
          nil -> :ok
          link -> Link.deliver(link, payload)
        end

      {:error, _} ->
        :ok
    end
  end

  # Normalise callsign text so attach/route keys match regardless of case/format.
  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()

  defp host_charlist(h) when is_binary(h), do: String.to_charlist(h)
  defp host_charlist(h), do: h
end
