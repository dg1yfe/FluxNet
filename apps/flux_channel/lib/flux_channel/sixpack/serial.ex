defmodule FluxChannel.SixPack.Serial do
  @moduledoc """
  6PACK-over-serial channel: talks the **6PACK** host↔TNC protocol (an alternative
  to KISS) over `Circuits.UART` to a TNC running 6PACK firmware. Outbound AX.25
  frames are wrapped in 6PACK channel-data packets (`FluxChannel.SixPack.frame/2`)
  and written to the port; inbound bytes are deframed (`SixPack.deframe/2`, partial
  packets carried across reads), checksum-verified, the TX-delay byte stripped, and
  the AX.25 frame routed to the matching link — the same contract as `KISS.Serial`.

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
  The ring auto-config, LED, calibration and TNC-alive watchdog are not
  modelled.

  ## Options (`start_link/1`)
    * `:device` — port name, e.g. `"/dev/ttyUSB0"`, `"COM3"`, or a PTY (required)
    * `:speed` — baud (default 9600)
    * `:channel` — 6PACK channel / TNC address 0..7 (default 0)
    * `:txd` — TX-delay in 10 ms units sent with each packet (default 0;
      clamped to 0xFB)
    * `:baud` — the radio's (HF) bit rate, the only source of channel
      access's scale (`0x1800 / (baud / 100)`). The TNC does **not** report its
      rate; FlexNet takes it from the channel's `Baudrates` value, and a missing or 0 rate disables
      the channel there. **The default 1200 is FluxNet's own**: FlexNet has none.
    * `:duplex` — FlexNet's duplex port mode: no carrier sense (default false)
    * `:own_calls` — this station's calls, for the heard-station count
    * `:name` — optional GenServer name

  > Not yet exercised against physical 6PACK hardware — the datapath is
  > golden-vector tested (`FluxNative.sixpack_encode/decode`) and round-trips
  > through the deframer, but no real TNC has driven it.
  """
  @behaviour FluxChannel
  use GenServer
  alias Circuits.UART
  alias FluxChannel.{SixPack, TxQueue}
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

  # ---- GenServer ---------------------------------------------------------------
  @impl GenServer
  def init(opts) do
    FluxChannel.PortMode.put(self(), Keyword.get(opts, :port_mode, 0))
    FluxChannel.Turns.register(self())
    device = Keyword.fetch!(opts, :device)
    speed = Keyword.get(opts, :speed, 9600)
    channel = Keyword.get(opts, :channel, 0)
    txd = Keyword.get(opts, :txd, 0)

    tq =
      TxQueue.new(
        txd: txd,
        baud: Keyword.get(opts, :baud, 1200),
        duplex: Keyword.get(opts, :duplex, false),
        own_calls: Keyword.get(opts, :own_calls, [])
      )

    {:ok, uart} = UART.start_link()

    case UART.open(uart, device, speed: speed, active: true, framing: UART.Framing.None) do
      :ok ->
        {:ok,
         %{
           uart: uart,
           parser: SixPack.new(),
           channel: channel,
           txd: txd,
           routes: %{},
           tq: tq,
           dcd: false,
           tx_pending: 0,
           rx_announced: 0,
           rx_timer: nil
         }}

      {:error, reason} ->
        {:stop, {:uart_open, reason}}
    end
  end

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  @impl GenServer
  def handle_cast({:tx, ax25}, s), do: {:noreply, push(s, ax25)}

  @impl GenServer
  def handle_info({:circuits_uart, _device, data}, s) when is_binary(data),
    do: {:noreply, on_bytes(s, data)}

  def handle_info({:tx_queue, :tick}, s),
    do: {:noreply, with_tq(s, &TxQueue.tick(&1, sender(&2)))}

  def handle_info({:sixpack_tx_sent}, s),
    do: {:noreply, %{s | tx_pending: s.tx_pending + 1} |> sync_state()}

  # No RX followed an announcement within 20 s (FlexNet's 6PACK driver's timeout).
  def handle_info(:rx_announce_timeout, s),
    do: {:noreply, %{s | rx_announced: 0, rx_timer: nil} |> sync_state()}

  # port mode s: in or out of our transmitter turn
  def handle_info({:turn_blocked, b}, %{tq: tq} = s) when tq != nil,
    do: {:noreply, with_tq(s, &TxQueue.set_turn(&1, b, sender(&2)))}

  def handle_info({:turn_blocked, _}, s), do: {:noreply, s}

  def handle_info({:dama_now, on?}, s),
    do: {:noreply, with_tq(s, &TxQueue.dama_now(&1, on?, sender(&2)))}

  def handle_info({:circuits_uart, _device, {:error, reason}}, s),
    do: {:stop, {:uart_error, reason}, s}

  @doc false
  # The receive path, public for tests (no serial port needed): feed `bytes`
  # as if read from the TNC.
  def on_bytes(s, bytes) do
    {frames, events, parser} = SixPack.deframe_events(s.parser, bytes)
    s = Enum.reduce(events, %{s | parser: parser}, &on_priority/2)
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
      :ok = UART.write(s.uart, SixPack.frame(ax25, channel: s.channel, txd: s.txd))
      FluxChannel.Monitor.tx(ax25)
      # The priority byte 0xA0|ch announces one more TX: count it once sent.
      send(me, {:sixpack_tx_sent})
      :sent
    end
  end

  defp on_priority({:priority, ch, tx, rx, dcd}, %{channel: ch} = s) do
    s = %{s | dcd: dcd}
    s = if tx, do: %{s | tx_pending: max(s.tx_pending - 1, 0)}, else: s
    if rx, do: announce(s), else: s
  end

  defp on_priority(_other_channel, s), do: s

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
      # TXD 0xFC..0xFF: a TNC status/init record (e.g. the TXD 0xFF "statistics"
      # frame at init), never AX.25. FlexNet's 6PACK driver never delivers these; drop them
      # explicitly rather than relying on Frame.decode failing on a short frame.
      {:ok, {_ch, <<txd, _::binary>>}} when txd >= 0xFC ->
        s

      # payload = TXD :: AX.25; strip the TX-delay byte
      {:ok, {_ch, <<_txd, ax25::binary>>}} ->
        dispatch(ax25, %{s | rx_announced: max(s.rx_announced - 1, 0)})

      _ ->
        s
    end
  end

  defp dispatch(<<>>, s), do: s

  defp dispatch(ax25, s) do
    case FluxChannel.PortMode.decode(ax25) do
      {:ok, f} ->
        FluxChannel.Monitor.rx(f)

        case Map.get(s.routes, key(Address.to_string(f.dest), Address.to_string(f.src))) do
          nil -> :ok
          link -> FluxChannel.PortMode.deliver(link, ax25)
        end

        %{s | tq: TxQueue.heard(s.tq, f)}

      {:error, _} ->
        s
    end
  end

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()
end
