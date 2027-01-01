defmodule FluxChannel.KISS.Serial do
  @moduledoc """
  KISS-over-serial channel: drives a hardware KISS TNC (or a soundmodem exposing
  a serial/PTY) via `Circuits.UART`. Outbound AX.25 frames are KISS-framed and
  written to the port; inbound bytes are deframed (partial frames carried across
  reads) and routed to the matching link — the same contract as `KISS.TCP`.

  The process serves one radio channel of the TNC: it takes the data frames whose
  command byte names it and sends on it (`KISS`, "Radio channels"). Frames for
  other channels are ignored and counted (`ignored/1`).

  ## Options (`start_link/1`)
    * `:device` — port name, e.g. `"/dev/ttyUSB0"`, `"COM3"`, or a PTY (required)
    * `:speed` — baud (default 9600)
    * `:channel` — the TNC's radio channel, 0..15 (default 0); `:crc` limits it
    * `:line` — a `FluxChannel.Line` that owns the device, when other channels
      of this TNC have ports of their own; `:device` then only names it in logs
    * `:crc` — link CRC: `:none` (default), `:rmnc`, or `:smack`
    * `:channel_access` — `true` (default): frames go through
      `FluxChannel.TxQueue`, FlexNet's host-side channel access. A KISS link
      reports no DCD, so only the kernel's **post-burst wait** applies: after
      each burst the port waits `slot x (1..4) + base`, with the slot 0 (KISS
      has no TX delay to read: FlexNet's `KISS.DLL` returns 0) and the base
      `scale x 6 + 1000` ms once a station has been heard (scale from
      `:speed`: 1384 ms at 9600 Bd). That is what FlexNet does on a KISS port
      (both kernels). `false`: write each frame at once.
    * `:duplex` — FlexNet's duplex port mode: backoff `slot x 2 + 100` ms
      (default false)
    * `:own_calls` — this station's calls, for the heard-station count
    * `:reopen_ms` — retry interval while the port is missing or unplugged
      (default 5000). A port that cannot be opened does **not** stop the channel
      or the station: the channel stays up, "down" (frames to it are dropped,
      like `KISS.TCP` with `reconnect`), and retries; state changes are logged
      once. A symlink such as `/dev/serial/by-id/...` is resolved on each attempt
      (`FluxChannel.SerialPort`).
    * `:name` — optional GenServer name

  FluxNet sends **no KISS parameter frames** (TXDELAY, P, SlotTime, …), like
  FlexNet's `KISS.DLL`. Whether the TNC does carrier sense with its own stored
  settings depends on its firmware (the KISS spec says it should; unverified).

  Available serial ports can be listed with `Circuits.UART.enumerate/0`.
  """
  @behaviour FluxChannel
  use GenServer
  alias Circuits.UART
  alias FluxChannel.{KISS, Line, SerialPort, TxQueue}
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

  @doc "Packets dropped for want of a frame end: `%{too_long: count}`."
  def drops(channel), do: GenServer.call(channel, :drops)

  @doc "Frames ignored as belonging to another radio channel: `%{channel => count}`."
  def ignored(channel), do: GenServer.call(channel, :ignored)

  # ---- GenServer ---------------------------------------------------------------
  @impl GenServer
  def init(opts) do
    FluxChannel.PortMode.put(self(), Keyword.get(opts, :port_mode, 0))
    FluxChannel.Turns.register(self())
    device = Keyword.fetch!(opts, :device)
    speed = Keyword.get(opts, :speed, 9600)
    crc = Keyword.get(opts, :crc, :none)

    tq =
      if Keyword.get(opts, :channel_access, true),
        do:
          TxQueue.new(
            txd: 0,
            baud: speed,
            duplex: Keyword.get(opts, :duplex, false),
            own_calls: Keyword.get(opts, :own_calls, [])
          ),
        else: nil

    line = Keyword.get(opts, :line)
    uart_mod = Keyword.get(opts, :uart_mod, SerialPort.UART)
    # a shared line has the device open, not this port
    # a port that owns the device sees its UART process end (SerialPort.helper_gone/2)
    unless line, do: Process.flag(:trap_exit, true)
    {:ok, uart} = if line, do: {:ok, nil}, else: uart_mod.start_link()

    {:ok,
     %{
       uart_mod: uart_mod,
       uart: uart,
       device: device,
       speed: speed,
       # framing None: KISS framing is done here, not by the UART layer.
       uart_opts: [framing: UART.Framing.None],
       reopen_ms: Keyword.get(opts, :reopen_ms, 5_000),
       up: false,
       last_err: nil,
       buf: <<>>,
       routes: %{},
       crc: crc,
       channel: Keyword.get(opts, :channel, 0),
       line: line,
       line_ref: nil,
       ignored: %{},
       drops: %{},
       tq: tq
     }, {:continue, :open}}
  end

  @impl GenServer
  def handle_continue(:open, s), do: {:noreply, open(s)}

  defp open(%{line: nil} = s), do: SerialPort.connect(s)
  defp open(s), do: Line.join(%{s | buf: <<>>})

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call(:connected?, _from, s), do: {:reply, s.up, s}
  def handle_call(:ignored, _from, s), do: {:reply, s.ignored, s}
  def handle_call(:drops, _from, s), do: {:reply, s.drops, s}

  @impl GenServer
  # Port down: drop, like KISS.TCP while disconnected.
  def handle_cast({:tx, _ax25}, %{up: false} = s), do: {:noreply, s}

  def handle_cast({:tx, ax25}, %{tq: nil} = s) do
    write(s, ax25)
    {:noreply, s}
  end

  def handle_cast({:tx, ax25}, s), do: {:noreply, %{s | tq: TxQueue.push(s.tq, ax25, sender(s))}}

  defp write(s, ax25) do
    if transmit(s, KISS.frame(ax25, s.crc, s.channel)) == :ok, do: FluxChannel.Monitor.tx(ax25)
  end

  defp transmit(%{line: nil} = s, bytes), do: SerialPort.write(s, bytes)
  defp transmit(%{up: false}, _bytes), do: :down
  defp transmit(s, bytes), do: Line.write(s.line, bytes)

  defp sender(s) do
    fn ax25 ->
      write(s, ax25)
      :sent
    end
  end

  @impl GenServer
  def handle_info({:circuits_uart, _device, data}, %{up: true} = s) when is_binary(data),
    do: {:noreply, on_bytes(s, data)}

  def handle_info({:line, {:data, data}}, %{up: true} = s), do: {:noreply, on_bytes(s, data)}
  def handle_info({:line, :up}, s), do: {:noreply, %{s | up: true, buf: <<>>}}
  def handle_info({:line, :down}, s), do: {:noreply, %{s | up: false, buf: <<>>}}

  def handle_info({:DOWN, ref, :process, _, _}, %{line_ref: ref} = s),
    do: {:noreply, Line.rejoin(%{s | buf: <<>>})}

  # port mode s: in or out of our transmitter turn
  def handle_info({:turn_blocked, b}, %{tq: tq} = s) when tq != nil,
    do: {:noreply, %{s | tq: TxQueue.set_turn(tq, b, sender(s))}}

  def handle_info({:turn_blocked, _}, s), do: {:noreply, s}

  def handle_info({:dama_now, on?}, %{tq: tq} = s) when tq != nil,
    do: {:noreply, %{s | tq: TxQueue.dama_now(tq, on?, sender(s))}}

  def handle_info({:dama_now, _}, s), do: {:noreply, s}

  def handle_info({:tx_queue, :tick}, %{tq: tq} = s) when tq != nil,
    do: {:noreply, %{s | tq: TxQueue.tick(tq, sender(s))}}

  def handle_info({:circuits_uart, _device, {:error, reason}}, %{up: true} = s),
    do: {:noreply, %{SerialPort.lost(s, reason) | buf: <<>>}}

  def handle_info(:reopen, %{up: false} = s), do: {:noreply, open(s)}

  def handle_info({:EXIT, uart, reason}, %{uart: uart} = s) when is_pid(uart),
    do: {:noreply, %{SerialPort.helper_gone(s, reason) | buf: <<>>}}

  # any other linked process: as without trap_exit
  def handle_info({:EXIT, _pid, reason}, s) when reason != :normal, do: {:stop, reason, s}

  # stale port messages (down, or a timer that fired after reconnecting)
  def handle_info(_msg, s), do: {:noreply, s}

  # ---- receive -----------------------------------------------------------------
  defp on_bytes(s, data) do
    {frames, buf, dropped} = KISS.stream(s.buf, data, s.crc)
    s = Line.count_overrun(%{s | buf: buf}, "KISS #{s.device}", dropped)
    Enum.reduce(frames, s, &on_frame/2)
  end

  defp on_frame({cmd, payload}, s) do
    case KISS.data_channel(cmd, s.crc) do
      nil -> s
      ch when ch == s.channel -> dispatch(payload, s)
      ch -> Line.count_ignored(s, "KISS #{s.device}", ch, cmd)
    end
  end

  # ---- routing + monitor (same as KISS.TCP) -----------------------------------
  defp dispatch(<<>>, s), do: s

  defp dispatch(payload, s) do
    case FluxChannel.PortMode.decode(payload) do
      {:ok, f} ->
        FluxChannel.PortMode.dispatch(f, payload, s.routes)

        if s.tq, do: %{s | tq: TxQueue.on_rx(s.tq, f, sender(s))}, else: s

      {:error, _} ->
        s
    end
  end

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()
end
