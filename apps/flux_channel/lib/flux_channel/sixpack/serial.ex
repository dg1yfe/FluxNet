defmodule FluxChannel.SixPack.Serial do
  @moduledoc """
  6PACK-over-serial channel: talks the **6PACK** host↔TNC protocol (an alternative
  to KISS) over `Circuits.UART` to a TNC running 6PACK firmware. Outbound AX.25
  frames are wrapped in 6PACK channel-data packets (`FluxChannel.SixPack.frame/2`)
  and written to the port; inbound bytes are deframed (`SixPack.deframe/2`, partial
  packets carried across reads), checksum-verified, the TX-delay byte stripped, and
  the AX.25 frame routed to the matching link — the same contract as `KISS.Serial`.

  Unlike KISS, 6PACK deliberately puts **no channel-access logic in the TNC**:
  DCD/PTT are conveyed in real time so the host's L2 does channel access. This
  driver emits the priority/PTT byte on TX; the fuller real-time handshake
  (priority counters, DCD, ring auto-config) is not yet modelled.

  ## Options (`start_link/1`)
    * `:device` — port name, e.g. `"/dev/ttyUSB0"`, `"COM3"`, or a PTY (required)
    * `:speed` — baud (default 9600)
    * `:channel` — 6PACK channel / TNC address 0..7 (default 0)
    * `:txd` — TX-delay in 10 ms units sent with each packet (default 0)
    * `:name` — optional GenServer name

  > Not yet exercised against physical 6PACK hardware — the datapath is
  > golden-vector tested (`FluxNative.sixpack_encode/decode`) and round-trips
  > through the deframer, but no real TNC has driven it.
  """
  @behaviour FluxChannel
  use GenServer
  alias Circuits.UART
  alias FluxChannel.SixPack
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  # ---- API ---------------------------------------------------------------------
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @impl FluxChannel
  def send_frame(channel, ax25) when is_binary(ax25),
    do: GenServer.cast(channel, {:tx, ax25})

  @impl FluxChannel
  def attach(channel, local, remote, link),
    do: GenServer.call(channel, {:attach, key(local, remote), link})

  @doc """
  Subscribe `pid` to this channel's frames: `{:ax25_monitor, frame}` for received,
  `{:ax25_monitor_tx, frame}` for transmitted.
  """
  def monitor(channel, pid), do: GenServer.call(channel, {:monitor, pid})

  # ---- GenServer ---------------------------------------------------------------
  @impl GenServer
  def init(opts) do
    device = Keyword.fetch!(opts, :device)
    speed = Keyword.get(opts, :speed, 9600)
    channel = Keyword.get(opts, :channel, 0)
    txd = Keyword.get(opts, :txd, 0)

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
           monitors: []
         }}

      {:error, reason} ->
        {:stop, {:uart_open, reason}}
    end
  end

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call({:monitor, pid}, _from, s),
    do: {:reply, :ok, %{s | monitors: [pid | s.monitors]}}

  @impl GenServer
  def handle_cast({:tx, ax25}, s) do
    :ok = UART.write(s.uart, SixPack.frame(ax25, channel: s.channel, txd: s.txd))
    FluxChannel.Monitor.tx(s.monitors, ax25)
    {:noreply, s}
  end

  @impl GenServer
  def handle_info({:circuits_uart, _device, data}, s) when is_binary(data) do
    {frames, parser} = SixPack.deframe(s.parser, data)
    Enum.each(frames, &handle_frame(&1, s))
    {:noreply, %{s | parser: parser}}
  end

  def handle_info({:circuits_uart, _device, {:error, reason}}, s),
    do: {:stop, {:uart_error, reason}, s}

  # ---- frame handling ----------------------------------------------------------
  defp handle_frame(wire, s) do
    case FluxNative.sixpack_decode(wire) do
      # payload = TXD :: AX.25; strip the TX-delay byte
      {:ok, {_ch, <<_txd, ax25::binary>>}} -> dispatch(ax25, s)
      _ -> :ok
    end
  end

  defp dispatch(<<>>, _s), do: :ok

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

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()
end
