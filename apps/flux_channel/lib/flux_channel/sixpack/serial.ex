defmodule FluxChannel.SixPack.Serial do
  @moduledoc """
  6PACK-over-serial channel: talks the **6PACK** host↔TNC protocol (an alternative
  to KISS) over `Circuits.UART` to a TNC running 6PACK firmware. Outbound AX.25
  frames are wrapped in 6PACK channel-data packets (`FluxChannel.SixPack.frame/2`)
  and written to the port; inbound bytes are deframed (`SixPack.deframe/2`, partial
  packets carried across reads), checksum-verified, the TX-delay byte stripped, and
  frames for the configured channel routed to the matching link — the same
  contract as `KISS.Serial`. Frames for other channels are ignored and counted
  (`ignored/1`). When ports exist for several channels of one TNC, a
  `FluxChannel.Line` owns the device and runs the address assignment.

  Per the 6PACK spec the TNC does **no channel access**: DCD/PTT are conveyed in
  real time so that the host does it, and FlexNet's kernel does (the TNC
  transmits on command). So frames go through `FluxChannel.TxQueue`
  (`FluxChannel.ChannelAccess`), fed from the TNC's **priority bytes**
  (`10xy zccc`), read the way FlexNet's 6PACK driver reads them:
    * z → **DCD**;
    * y → RX announced (+1, cleared after 20 s; −1 per received frame,
      _inferred_ from "delivered only with an announced RX");
    * x → TX count −1 (our TX sends the priority byte `0xA0|ch`, +1). A TX
      count above 0 counts as our own PTT.
  The gate holds while DCD or an announced RX is set. Slot = `:txd` x 10 ms;
  scale = `6144 / (baud / 100)` from the configured **on-air** `:baud`.
  With no "TX done" from the TNC for 20 s after the last frame sent, the TX count
  is set back to 0 and a warning is logged. TX count, announced RX and DCD are
  also reset when the port is lost or (re)opened and when the TNC (re)answers the
  address assignment, as a TNC that was off will not report their end.

  LED, calibration and the TNC-alive watchdog are not modelled.

  ## Address assignment (ring auto-config)
  After power-up a TNC has **no address**. It takes it from the auto-config byte
  `0xE8` (`1110 1ccc`, ccc = 0) and passes on `0xE8 | (ccc+1)`; with one TNC the
  host reads back `0xE9`, and `0xE8 | n` means n TNCs on the ring. Until then the
  TNC does not transmit frames sent to it, and everything it receives arrives
  with a checksum that is off by exactly 8 (sum `0xF7` instead of `0xFF`).
  So `0xE8` is sent as soon as the port is open and then **every second** for as
  long as it is open (a TNC may be power-cycled at any time). The reply is
  tracked: the first answer is logged with the TNC count, and a warning is
  logged when there has been no answer for about 4 s; further log lines only on a
  change of state. A checksum of `0xF7` is **not** accepted as valid: that would
  hide the unassigned state while transmit stays dead.

  Frames that cannot be decoded are not silently dropped: they are counted per
  reason (`drops/1`) and a warning is logged at most once a minute; for a sum of
  exactly `0xF7` it says that the TNC probably has no address yet.

  ## Options (`start_link/1`)
    * `:device` — port name, e.g. `"/dev/ttyUSB0"`, `"COM3"`, or a PTY (required)
    * `:speed` — baud (default 9600)
    * `:channel` — 6PACK channel / TNC address 0..7 (default 0)
    * `:line` — a `FluxChannel.Line` that owns the device, when other channels
      have ports of their own; `:device` then only names it in logs
    * `:txd` — TX delay in 10 ms units, sent with each packet and channel
      access's slot (clamped to 0xFB on the wire). Unset or nil: by `:baud`,
      25 below 4800, 16 below 9600, 12 from 9600
      (`FluxCore.Config.default_txd/1`, FluxNet's choice, not a FlexNet 6PACK
      default). 0 is a setting like any other
    * `:baud` — the radio's (HF) bit rate, the only source of channel
      access's scale (`0x1800 / (baud / 100)`). The TNC does **not** report its
      rate; FlexNet takes it from the channel's `Baudrates` value, and a missing or 0 rate disables
      the channel there. **The default 1200 is FluxNet's own**: FlexNet has none.
    * `:duplex` — FlexNet's duplex port mode: no carrier sense (default false)
    * `:own_calls` — this station's calls, for the heard-station count
    * `:reopen_ms` — retry interval while the port is missing or unplugged
      (default 5000). The channel and the station keep running with the port
      "down" (frames to it are dropped, as `KISS.TCP` does while disconnected);
      state changes are logged once. After a reconnect the address assignment
      starts again. A symlink such as `/dev/serial/by-id/...` is resolved on each
      attempt (`FluxChannel.SerialPort`).
    * `:tx_timeout_ms` — the "TX done" timeout above (default 20000)
    * `:name` — optional GenServer name

  > Not yet exercised against physical 6PACK hardware — the datapath is
  > golden-vector tested (`FluxNative.sixpack_encode/decode`) and round-trips
  > through the deframer, but no real TNC has driven it.
  """
  @behaviour FluxChannel
  use GenServer
  require Logger
  alias Circuits.UART
  alias FluxChannel.{Line, SerialPort, SixPack, TxQueue}
  alias FluxChannel.SixPack.Ring
  alias FluxCore.AX25.Address
  alias FluxCore.Config

  @drop_log_ms 60_000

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

  @doc "Frames dropped as undecodable so far, per reason: `%{reason => count}`."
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
    channel = Keyword.get(opts, :channel, 0)
    baud = Keyword.get(opts, :baud) || 1200
    # only an unset TX delay (nil) is filled in; 0 stays 0
    txd = Keyword.get(opts, :txd) || Config.default_txd(baud)

    tq =
      TxQueue.new(
        txd: txd,
        baud: baud,
        duplex: Keyword.get(opts, :duplex, false),
        own_calls: Keyword.get(opts, :own_calls, [])
      )

    line = Keyword.get(opts, :line)
    uart_mod = Keyword.get(opts, :uart_mod, SerialPort.UART)
    # a shared line has the device open, not this port
    # a port that owns the device sees its UART process end (SerialPort.helper_gone/2)
    unless line, do: Process.flag(:trap_exit, true)
    {:ok, uart} = if line, do: {:ok, nil}, else: uart_mod.start_link()

    {:ok,
     Map.merge(Ring.fields(), %{
       uart_mod: uart_mod,
       uart: uart,
       device: device,
       speed: speed,
       uart_opts: [framing: UART.Framing.None],
       reopen_ms: Keyword.get(opts, :reopen_ms, 5_000),
       up: false,
       last_err: nil,
       parser: SixPack.new(),
       channel: channel,
       txd: txd,
       routes: %{},
       tq: tq,
       dcd: false,
       tx_pending: 0,
       rx_announced: 0,
       rx_timer: nil,
       tx_timer: nil,
       tx_timeout_ms: Keyword.get(opts, :tx_timeout_ms, 20_000),
       line: line,
       line_ref: nil,
       ignored: %{},
       drops: %{},
       drops_pending: %{},
       drop_logged_at: nil
     }), {:continue, :open}}
  end

  @impl GenServer
  def handle_continue(:open, s), do: {:noreply, open_port(s)}

  defp open_port(%{line: nil} = s) do
    s = SerialPort.connect(s)
    # 0xE8 right after the open and then every second while the port is open.
    if s.up, do: s |> forget() |> Ring.start(), else: s
  end

  defp open_port(s), do: s |> Line.join() |> forget()

  # A port just (re)opened knows nothing of the TNC, nor of a packet half read.
  defp forget(s), do: %{reset_modem(s) | parser: SixPack.new()}

  defp on_ring(n, s) do
    {fresh?, s} = Ring.answered(s, n)
    if fresh?, do: reset_modem(s), else: s
  end

  # The port is gone: drop what was queued for it.
  defp lost(s) do
    s = forget(%{s | up: false})
    with_tq(s, &TxQueue.drain(&1, sender(&2)))
  end

  # Forget what the TNC reported or still owes us: it will not report the end of
  # a transmission or carrier it forgot (unplug, power cycle).
  defp reset_modem(s) do
    if s.rx_timer, do: Process.cancel_timer(s.rx_timer)
    if s.tx_timer, do: :erlang.cancel_timer(s.tx_timer)

    sync_state(%{s | dcd: false, tx_pending: 0, rx_announced: 0, rx_timer: nil, tx_timer: nil})
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call(:connected?, _from, s), do: {:reply, s.up, s}
  def handle_call(:drops, _from, s), do: {:reply, s.drops, s}
  def handle_call(:ignored, _from, s), do: {:reply, s.ignored, s}

  @impl GenServer
  def handle_cast({:tx, _ax25}, %{up: false} = s), do: {:noreply, s}
  def handle_cast({:tx, ax25}, s), do: {:noreply, push(s, ax25)}

  @impl GenServer
  def handle_info({:circuits_uart, _device, data}, %{up: true} = s) when is_binary(data),
    do: {:noreply, on_bytes(s, data)}

  def handle_info(:ring_tick, %{up: true} = s), do: {:noreply, Ring.tick(s)}

  def handle_info(:reopen, %{up: false} = s), do: {:noreply, open_port(s)}

  def handle_info({:line, {:data, data}}, %{up: true} = s), do: {:noreply, on_bytes(s, data)}
  def handle_info({:line, :up}, s), do: {:noreply, forget(%{s | up: true})}
  def handle_info({:line, :down}, s), do: {:noreply, lost(s)}

  def handle_info({:line, :tnc_reset}, s),
    do: {:noreply, with_tq(reset_modem(s), &TxQueue.drain(&1, sender(&2)))}

  def handle_info({:DOWN, ref, :process, _, _}, %{line_ref: ref} = s),
    do: {:noreply, s |> lost() |> Line.rejoin()}

  def handle_info({:tx_queue, :tick}, s),
    do: {:noreply, with_tq(s, &TxQueue.tick(&1, sender(&2)))}

  def handle_info({:sixpack_tx_sent}, %{up: true} = s) do
    if s.tx_timer, do: :erlang.cancel_timer(s.tx_timer)
    t = :erlang.start_timer(s.tx_timeout_ms, self(), :tx_done)
    {:noreply, sync_state(%{s | tx_pending: s.tx_pending + 1, tx_timer: t})}
  end

  # No "TX done" for the frame(s) sent: do not keep seeing our own PTT for good.
  def handle_info({:timeout, t, :tx_done}, %{tx_timer: t} = s) do
    if s.tx_pending > 0 do
      Logger.warning(
        "6PACK #{s.device}: no \"TX done\" from the TNC for " <>
          "#{s.tx_timeout_ms / 1000} s; assuming the transmitter is off"
      )
    end

    s = sync_state(%{s | tx_pending: 0, tx_timer: nil})
    {:noreply, with_tq(s, &TxQueue.drain(&1, sender(&2)))}
  end

  # No RX followed an announcement within 20 s (FlexNet's 6PACK driver's timeout).
  def handle_info(:rx_announce_timeout, s),
    do: {:noreply, %{s | rx_announced: 0, rx_timer: nil} |> sync_state()}

  # port mode s: in or out of our transmitter turn
  def handle_info({:turn_blocked, b}, %{tq: tq} = s) when tq != nil,
    do: {:noreply, with_tq(s, &TxQueue.set_turn(&1, b, sender(&2)))}

  def handle_info({:turn_blocked, _}, s), do: {:noreply, s}

  def handle_info({:dama_now, on?}, s),
    do: {:noreply, with_tq(s, &TxQueue.dama_now(&1, on?, sender(&2)))}

  def handle_info({:circuits_uart, _device, {:error, reason}}, %{up: true} = s),
    do: {:noreply, s |> SerialPort.lost(reason) |> Ring.stop() |> lost()}

  def handle_info({:EXIT, uart, reason}, %{uart: uart} = s) when is_pid(uart) do
    was_up = s.up
    s = SerialPort.helper_gone(s, reason)
    {:noreply, if(was_up, do: s |> Ring.stop() |> lost(), else: s)}
  end

  # any other linked process: as without trap_exit
  def handle_info({:EXIT, _pid, reason}, s) when reason != :normal, do: {:stop, reason, s}

  # stale port messages (down, or a timer that fired after reconnecting)
  def handle_info(_msg, s), do: {:noreply, s}

  @doc false
  # The receive path, public for tests (no serial port needed): feed `bytes`
  # as if read from the TNC.
  def on_bytes(s, bytes) do
    {frames, events, parser} = SixPack.deframe_events(s.parser, bytes)
    s = Enum.reduce(events, %{s | parser: parser}, &on_event/2)
    s = Enum.reduce(frames, s, &handle_frame/2)
    with_tq(sync_state(s), &TxQueue.drain(&1, sender(&2)))
  end

  # ---- TX + channel access -----------------------------------------------------
  defp push(s, ax25), do: with_tq(s, &TxQueue.push(&1, ax25, sender(&2)))

  # Run `f.(tq, s)` and store the queue; `s` in `f` is the state *before* the
  # call (the sender only needs the uart/channel/txd).
  defp with_tq(s, f), do: %{s | tq: f.(s.tq, s)}

  defp sender(s) do
    me = self()

    fn ax25 ->
      if transmit(s, SixPack.frame(ax25, channel: s.channel, txd: s.txd)) == :ok do
        FluxChannel.Monitor.tx(ax25)
        # The priority byte 0xA0|ch announces one more TX: count it once sent.
        send(me, {:sixpack_tx_sent})
      end

      :sent
    end
  end

  defp transmit(%{line: nil} = s, bytes), do: SerialPort.write(s, bytes)
  defp transmit(%{up: false}, _bytes), do: :down
  defp transmit(s, bytes), do: Line.write(s.line, bytes)

  defp on_event({:ring, n}, s), do: on_ring(n, s)
  defp on_event(:overrun, s), do: drop(s, :too_long)
  defp on_event(event, s), do: on_priority(event, s)

  defp on_priority({:priority, ch, tx, rx, dcd}, %{channel: ch} = s) do
    s = %{s | dcd: dcd}
    s = if tx, do: tx_done(s), else: s
    if rx, do: announce(s), else: s
  end

  defp on_priority(_other_channel, s), do: s

  defp tx_done(s) do
    s = %{s | tx_pending: max(s.tx_pending - 1, 0)}

    if s.tx_pending == 0 and s.tx_timer do
      :erlang.cancel_timer(s.tx_timer)
      %{s | tx_timer: nil}
    else
      s
    end
  end

  defp announce(s) do
    if s.rx_timer, do: Process.cancel_timer(s.rx_timer)
    t = Process.send_after(self(), :rx_announce_timeout, 20_000)
    %{s | rx_announced: s.rx_announced + 1, rx_timer: t}
  end

  defp sync_state(s) do
    flags = [dcd: s.dcd, rx_announced: s.rx_announced > 0, ptt: s.tx_pending > 0]
    %{s | tq: TxQueue.set_state(s.tq, flags)}
  end

  # ---- frame handling ----------------------------------------------------------
  defp handle_frame(wire, s) do
    case FluxNative.sixpack_decode(wire) do
      # A packet needs at least the TXD byte, even with no AX.25 payload.
      {:ok, {_ch, <<>>}} ->
        drop(s, :bad_frame)

      # Other ring channels have their own priority and data traffic. Their data
      # frames are counted, their status records (TXD 0xFC..0xFF) are not.
      {:ok, {ch, <<txd, _::binary>>}} when ch != s.channel and txd < 0xFC ->
        Line.count_ignored(s, "6PACK #{s.device}", ch)

      {:ok, {ch, _payload}} when ch != s.channel ->
        s

      # TXD 0xFC..0xFF: a TNC status/init record (e.g. the TXD 0xFF "statistics"
      # frame at init), never AX.25. FlexNet's 6PACK driver never delivers these; drop them
      # explicitly rather than relying on Frame.decode failing on a short frame.
      {:ok, {_ch, <<txd, _::binary>>}} when txd >= 0xFC ->
        s

      # payload = TXD :: AX.25; strip the TX-delay byte
      {:ok, {_ch, <<_txd, ax25::binary>>}} ->
        dispatch(ax25, %{s | rx_announced: max(s.rx_announced - 1, 0)})

      {:error, reason} ->
        drop(s, drop_reason(reason, wire))
    end
  end

  # A checksum sum of exactly 0xF7 is the unassigned-TNC signature (off by 8).
  defp drop_reason(:bad_checksum, wire),
    do: if(SixPack.wire_sum(wire) == 0xF7, do: :checksum_f7, else: :bad_checksum)

  defp drop_reason(reason, _wire), do: reason

  # Count per reason; warn at most once a minute with the counts since the last warning.
  defp drop(s, reason) do
    s = %{
      s
      | drops: Map.update(s.drops, reason, 1, &(&1 + 1)),
        drops_pending: Map.update(s.drops_pending, reason, 1, &(&1 + 1))
    }

    if s.drop_logged_at == nil or now() - s.drop_logged_at >= @drop_log_ms do
      log_drops(s)
      %{s | drops_pending: %{}, drop_logged_at: now()}
    else
      s
    end
  end

  defp log_drops(s) do
    counts = Enum.map_join(s.drops_pending, ", ", fn {r, n} -> "#{n}x #{r}" end)

    hint =
      if Map.has_key?(s.drops_pending, :checksum_f7),
        do:
          " The checksum is off by exactly 8 (sum 0xF7): the TNC has probably not been " <>
            "assigned an address yet (no answer to 0xE8)."

    Logger.warning(
      "6PACK #{s.device}: dropped undecodable frame(s): #{counts} " <>
        "(total #{s.drops |> Map.values() |> Enum.sum()}).#{hint}"
    )
  end

  defp dispatch(<<>>, s), do: s

  defp dispatch(ax25, s) do
    case FluxChannel.PortMode.decode(ax25) do
      {:ok, f} ->
        FluxChannel.PortMode.dispatch(f, ax25, s.routes)

        %{s | tq: TxQueue.heard(s.tq, f)}

      {:error, _} ->
        s
    end
  end

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()
end
