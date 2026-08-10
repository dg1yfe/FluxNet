defmodule FluxChannel.KISS.Serial do
  @moduledoc """
  KISS-over-serial channel: drives a hardware KISS TNC (or a soundmodem exposing
  a serial/PTY) via `Circuits.UART`. Outbound AX.25 frames are KISS-framed and
  written to the port; inbound bytes are deframed (partial frames carried across
  reads) and routed to the matching link — the same contract as `KISS.TCP`.

  ## Options (`start_link/1`)
    * `:device` — port name, e.g. `"/dev/ttyUSB0"`, `"COM3"`, or a PTY (required)
    * `:speed` — baud (default 9600)
    * `:crc` — link CRC: `:none` (default), `:rmnc`, or `:smack`
    * `:name` — optional GenServer name

  Available serial ports can be listed with `Circuits.UART.enumerate/0`.
  """
  @behaviour FluxChannel
  use GenServer
  alias Circuits.UART
  alias FluxChannel.KISS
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
    crc = Keyword.get(opts, :crc, :none)

    {:ok, uart} = UART.start_link()

    # framing None: KISS framing is done here, not by the UART layer.
    case UART.open(uart, device, speed: speed, active: true, framing: UART.Framing.None) do
      :ok ->
        {:ok, %{uart: uart, buf: <<>>, routes: %{}, monitors: [], crc: crc}}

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
    :ok = UART.write(s.uart, KISS.frame(ax25, s.crc))
    FluxChannel.Monitor.tx(s.monitors, ax25)
    {:noreply, s}
  end

  @impl GenServer
  def handle_info({:circuits_uart, _device, data}, s) when is_binary(data) do
    {frames, rest} = KISS.deframe(s.buf <> data, s.crc)
    Enum.each(frames, fn {_cmd, payload} -> dispatch(payload, s) end)
    {:noreply, %{s | buf: rest}}
  end

  def handle_info({:circuits_uart, _device, {:error, reason}}, s),
    do: {:stop, {:uart_error, reason}, s}

  # ---- routing + monitor (same as KISS.TCP) -----------------------------------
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

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()
end
