defmodule FluxChannel.KISS.TCP do
  @moduledoc """
  KISS-over-TCP channel: a `gen_tcp` client to a KISS server (Direwolf's KISS
  port, soundmodem, UZ7HO, or another FluxNet node). Outbound AX.25 frames are
  KISS-framed and written to the socket; inbound bytes are deframed (with partial
  frames carried across reads) and routed to the matching link.

  The process serves one radio channel: it takes the data frames whose command
  byte names it and sends on it (`KISS`, "Radio channels"). Frames for other
  channels are ignored and counted (`ignored/1`).

  ## Options (`start_link/1`)
    * `:host` — hostname/IP (string or charlist), `:port` — TCP port (required)
    * `:channel` — the radio channel, 0..15 (default 0); `:crc` limits it
    * `:line` — a `FluxChannel.Line` that owns the connection, when other
      channels of this server have ports of their own; it then does the
      reconnecting, and `:host`/`:port` only name it in logs
    * `:crc` — link CRC: `:none` (default), `:rmnc`, or `:smack`
      (plain KISS `cmd 0x00`, as a standard TNC expects)
    * `:reconnect` — keep the channel alive and retry when the endpoint is down
      (for always-on service use); default `false` (connect once, stop on close)
    * `:reconnect_ms` — retry interval when `:reconnect` (default 5000)
    * `:send_timeout_ms` — a TNC that takes no data for this long counts as
      lost (default 3000); nothing else happens on the port meanwhile. A shared
      line has its own.
    * `:name` — optional GenServer name
  """
  @behaviour FluxChannel
  use GenServer
  require Logger
  alias FluxChannel.{KISS, Line}
  alias FluxCore.AX25.Address

  # ---- API ---------------------------------------------------------------------
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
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

  @doc "Whether the underlying socket is currently connected."
  def connected?(channel), do: GenServer.call(channel, :connected?)

  @doc "Packets dropped for want of a frame end: `%{too_long: count}`."
  def drops(channel), do: GenServer.call(channel, :drops)

  @doc "Frames ignored as belonging to another radio channel: `%{channel => count}`."
  def ignored(channel), do: GenServer.call(channel, :ignored)

  # ---- GenServer ---------------------------------------------------------------
  @impl GenServer
  def init(opts) do
    FluxChannel.PortMode.put(self(), Keyword.get(opts, :port_mode, 0))

    state = %{
      host: opts |> Keyword.fetch!(:host) |> host_charlist(),
      port: Keyword.fetch!(opts, :port),
      crc: Keyword.get(opts, :crc, :none),
      reconnect: Keyword.get(opts, :reconnect, false),
      reconnect_ms: Keyword.get(opts, :reconnect_ms, 5_000),
      send_timeout_ms: Line.send_timeout_ms(opts),
      sock: nil,
      buf: <<>>,
      routes: %{},
      channel: Keyword.get(opts, :channel, 0),
      line: Keyword.get(opts, :line),
      line_ref: nil,
      # a shared line's state; with a socket of our own, `sock` says it
      up: false,
      ignored: %{},
      drops: %{}
    }

    if state.reconnect || state.line do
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
  def handle_continue(:connect, %{line: nil} = state), do: {:noreply, ensure_connected(state)}
  def handle_continue(:connect, state), do: {:noreply, Line.join(state)}

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call(:connected?, _from, %{line: nil} = s), do: {:reply, s.sock != nil, s}
  def handle_call(:connected?, _from, s), do: {:reply, s.up, s}
  def handle_call(:ignored, _from, s), do: {:reply, s.ignored, s}
  def handle_call(:drops, _from, s), do: {:reply, s.drops, s}

  @impl GenServer
  def handle_cast({:tx, _ax25}, %{line: nil, sock: nil} = s), do: {:noreply, s}

  def handle_cast({:tx, ax25}, %{line: nil} = s) do
    case :gen_tcp.send(s.sock, KISS.frame(ax25, s.crc, s.channel)) do
      :ok ->
        FluxChannel.Monitor.tx(ax25)
        {:noreply, s}

      {:error, reason} ->
        send_failed(s, reason)
    end
  end

  def handle_cast({:tx, _ax25}, %{up: false} = s), do: {:noreply, s}

  def handle_cast({:tx, ax25}, s) do
    if Line.write(s.line, KISS.frame(ax25, s.crc, s.channel)) == :ok,
      do: FluxChannel.Monitor.tx(ax25)

    {:noreply, s}
  end

  @impl GenServer
  def handle_info({:tcp, sock, data}, %{sock: sock} = s), do: {:noreply, on_bytes(s, data)}
  def handle_info({:line, {:data, data}}, %{up: true} = s), do: {:noreply, on_bytes(s, data)}
  def handle_info({:line, :up}, s), do: {:noreply, %{s | up: true, buf: <<>>}}
  def handle_info({:line, :down}, s), do: {:noreply, %{s | up: false, buf: <<>>}}

  def handle_info({:DOWN, ref, :process, _, _}, %{line_ref: ref} = s),
    do: {:noreply, Line.rejoin(%{s | buf: <<>>})}

  def handle_info(:reopen, %{up: false} = s), do: {:noreply, Line.join(%{s | buf: <<>>})}

  def handle_info({:tcp_closed, sock}, %{sock: sock} = s), do: closed(s, :normal)

  def handle_info({:tcp_error, sock, reason}, %{sock: sock} = s),
    do: closed(s, {:tcp_error, reason})

  def handle_info(:reconnect, s), do: {:noreply, ensure_connected(s)}
  def handle_info(_msg, s), do: {:noreply, s}

  # ---- connection management --------------------------------------------------
  defp connect(state) do
    case :gen_tcp.connect(state.host, state.port, Line.tcp_opts(state.send_timeout_ms)) do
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

  # A failed send ends the connection. What arrived while it waited is still in
  # the mailbox: take that in first.
  defp send_failed(%{sock: sock} = s, reason) do
    receive do
      {:tcp, ^sock, data} -> send_failed(on_bytes(s, data), reason)
    after
      0 ->
        if reason == :timeout,
          do:
            Logger.warning(
              "TNC #{s.host}:#{s.port}: took no data for #{s.send_timeout_ms} ms; " <>
                "connection dropped"
            )

        :gen_tcp.close(sock)
        closed(s, if(reason == :closed, do: :normal, else: {:tcp_error, reason}))
    end
  end

  # Socket dropped: retry if reconnecting, else stop.
  defp closed(%{reconnect: true} = s, _reason) do
    Process.send_after(self(), :reconnect, s.reconnect_ms)
    {:noreply, %{s | sock: nil, buf: <<>>}}
  end

  defp closed(%{reconnect: false} = s, :normal), do: {:stop, :normal, s}
  defp closed(%{reconnect: false} = s, reason), do: {:stop, reason, s}

  # ---- receive -----------------------------------------------------------------
  defp on_bytes(s, data) do
    {frames, buf, dropped} = KISS.stream(s.buf, data, s.crc)
    s = Line.count_overrun(%{s | buf: buf}, "KISS #{s.host}:#{s.port}", dropped)
    Enum.reduce(frames, s, &on_frame/2)
  end

  defp on_frame({cmd, payload}, s) do
    case KISS.data_channel(cmd, s.crc) do
      nil ->
        s

      ch when ch == s.channel ->
        dispatch(payload, s)
        s

      ch ->
        Line.count_ignored(s, "KISS #{s.host}:#{s.port}", ch, cmd)
    end
  end

  # ---- routing + monitor -------------------------------------------------------
  defp dispatch(<<>>, _s), do: :ok

  defp dispatch(payload, s) do
    case FluxChannel.PortMode.decode(payload) do
      {:ok, f} ->
        FluxChannel.PortMode.dispatch(f, payload, s.routes)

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
