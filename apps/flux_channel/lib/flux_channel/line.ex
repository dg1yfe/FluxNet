defmodule FluxChannel.Line do
  @moduledoc """
  One serial line or TCP connection to a TNC with several radio channels, shared
  by the ports that use them. A port with a line of its own does not need this:
  `KISS.Serial`, `KISS.TCP` and `SixPack.Serial` then open it themselves.

  The line owner

    * opens the device or connects, and reopens it after a loss. Its ports go
      down and come up together;
    * is the only writer, one whole packet per write, so the packets of two
      channels are never mixed. A TCP TNC that takes no data for
      `:send_timeout_ms` counts as lost: FluxNet connects again;
    * hands each port the packets (and, with 6PACK, the priority bytes) of its
      own channel, as bytes the port reads as if from its own line. Data frames
      for a channel no port uses are dropped and counted (`ignored/1`). Those
      for a port that is just starting or restarting are only dropped;
    * with 6PACK, runs the address assignment (`SixPack.Ring`) once for the line.

  Everything that belongs to a radio channel stays in the port: routes, DCD, PTT,
  "TX done" and channel access. The port processes are separate children of the
  station: one that crashes attaches again when it restarts, and when the line
  restarts they attach to the new one.

  A port attaches with its `:channel` and then receives `{:line, :up}`,
  `{:line, :down}`, `{:line, {:data, bytes}}` and, with 6PACK,
  `{:line, :tnc_reset}` when the TNC answers again and has forgotten its state.

  ## Options (`start_link/1`)
    * `:framing` — `:kiss` (default) or `:sixpack`
    * `:crc` — the KISS link CRC of the line (default `:none`); it decides which
      bits of the command byte are the channel
    * `:device`, `:speed` — a serial line; or `:host`, `:port` — a TCP connection
      (KISS only: a 6PACK line without `:device` returns
      `{:error, :sixpack_needs_serial}`)
    * `:channels` — the channels the station has ports for (those that attach
      count too)
    * `:reopen_ms` — retry interval (default 5000)
    * `:send_timeout_ms` — the longest a TCP send may wait (default 3000);
      nothing else happens on the line meanwhile
    * `:name` — GenServer name, by which the ports find it
  """
  use GenServer
  require Logger
  import Bitwise
  alias Circuits.UART
  alias FluxChannel.{KISS, SerialPort, SixPack}
  alias FluxChannel.SixPack.Ring

  # A connect or a send must end well before a port's attach or write call gives up.
  @connect_ms 3_000
  @send_timeout_ms 3_000
  @rejoin_ms 100

  # ---- API ---------------------------------------------------------------------
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])

    # the address assignment is written to a serial port
    if opts[:framing] == :sixpack and not Keyword.has_key?(opts, :device) do
      Logger.error("6PACK over TCP is not supported: a 6PACK line needs a serial device")
      {:error, :sixpack_needs_serial}
    else
      GenServer.start_link(__MODULE__, opts, gen_opts)
    end
  end

  @doc "Write one whole packet; `:down` when the line cannot take it."
  @spec write(GenServer.server(), binary()) :: :ok | :down
  def write(line, bytes) do
    GenServer.call(line, {:write, bytes})
  catch
    :exit, _ -> :down
  end

  @doc false
  # The options of a TCP connection to a TNC, for a line and for a port with a
  # connection of its own. A send the TNC does not take in time fails and closes
  # the socket at once, without waiting for what is still queued.
  def tcp_opts(send_timeout_ms \\ @send_timeout_ms),
    do: [
      :binary,
      active: true,
      packet: :raw,
      send_timeout: send_timeout_ms,
      send_timeout_close: true
    ]

  @doc false
  def send_timeout_ms(opts), do: Keyword.get(opts, :send_timeout_ms, @send_timeout_ms)

  @doc "Packets dropped for want of a frame end: `%{too_long: count}`."
  def drops(line), do: GenServer.call(line, :drops)

  @doc "Data frames received for channels no port uses: `%{channel => count}`."
  def ignored(line), do: GenServer.call(line, :ignored)

  # ---- port side ----------------------------------------------------------------
  @doc false
  # For a port process with `:line` and `:channel`: attach to the line and take
  # over its up/down state. While there is no line (it is restarting) the port is
  # down and gets `:reopen` shortly, to call this again.
  def join(s) do
    if s.line_ref, do: Process.demonitor(s.line_ref, [:flush])

    try do
      {:ok, pid, up?} = GenServer.call(s.line, {:attach, s.channel})
      %{s | line_ref: Process.monitor(pid), up: up?}
    catch
      :exit, _ ->
        Process.send_after(self(), :reopen, @rejoin_ms)
        %{s | line_ref: nil, up: false}
    end
  end

  @doc false
  # The line process a port was attached to is gone: attach again.
  def rejoin(s) do
    Process.send_after(self(), :reopen, @rejoin_ms)
    %{s | line_ref: nil, up: false}
  end

  @doc false
  # Count an ignored frame for `channel` in `s.ignored`, and say so once per channel.
  def count_ignored(s, label, channel, cmd \\ 0) do
    unless Map.has_key?(s.ignored, channel) do
      hint =
        if cmd == 0x20 and Map.get(s, :crc) == :none,
          do:
            " (command byte 0x20 is also the RMNC checksum mark: if the TNC uses it, " <>
              "set crc = \"rmnc\")",
          else: ""

      Logger.info("#{label}: ignoring frames on channel #{channel}, which no port uses#{hint}")
    end

    %{s | ignored: Map.update(s.ignored, channel, 1, &(&1 + 1))}
  end

  @doc false
  # Count `n` packets thrown away for want of a frame end in `s.drops`, and say
  # so once.
  def count_overrun(s, _label, 0), do: s

  def count_overrun(s, label, n) do
    unless Map.has_key?(s.drops, :too_long) do
      Logger.warning(
        "#{label}: dropped input with no frame end within 16 KiB " <>
          "(noise, a wrong speed, or not the expected kind of TNC)"
      )
    end

    %{s | drops: Map.update(s.drops, :too_long, n, &(&1 + n))}
  end

  # ---- GenServer ---------------------------------------------------------------
  @impl GenServer
  def init(opts) do
    s =
      %{
        framing: Keyword.get(opts, :framing, :kiss),
        crc: Keyword.get(opts, :crc, :none),
        reopen_ms: Keyword.get(opts, :reopen_ms, 5_000),
        up: false,
        last_err: nil,
        ports: %{},
        used: MapSet.new(Keyword.get(opts, :channels, [])),
        ignored: %{},
        drops: %{},
        buf: <<>>,
        parser: SixPack.new()
      }
      |> Map.merge(Ring.fields())
      |> Map.merge(link(opts))

    {:ok, s, {:continue, :open}}
  end

  defp link(opts) do
    case Keyword.fetch(opts, :device) do
      {:ok, device} ->
        uart_mod = Keyword.get(opts, :uart_mod, SerialPort.UART)
        # the line sees its UART process end (SerialPort.helper_gone/2)
        Process.flag(:trap_exit, true)
        {:ok, uart} = uart_mod.start_link()

        %{
          kind: :serial,
          label_at: device,
          device: device,
          speed: Keyword.get(opts, :speed, 9600),
          uart_mod: uart_mod,
          uart: uart,
          uart_opts: [framing: UART.Framing.None]
        }

      :error ->
        host = Keyword.fetch!(opts, :host)
        port = Keyword.fetch!(opts, :port)

        %{
          kind: :tcp,
          label_at: "#{host}:#{port}",
          host: if(is_binary(host), do: String.to_charlist(host), else: host),
          port: port,
          sock: nil,
          send_timeout_ms: send_timeout_ms(opts)
        }
    end
  end

  @impl GenServer
  def handle_continue(:open, s), do: {:noreply, open(s)}

  @impl GenServer
  def handle_call({:attach, channel}, {pid, _tag}, s) do
    # A restarted port can attach before we heard that the old one is gone.
    with {_old, ref} <- s.ports[channel], do: Process.demonitor(ref, [:flush])
    ports = Map.put(s.ports, channel, {pid, Process.monitor(pid)})
    {:reply, {:ok, self(), s.up}, %{s | ports: ports, used: MapSet.put(s.used, channel)}}
  end

  def handle_call({:write, _bytes}, _from, %{up: false} = s), do: {:reply, :down, s}

  def handle_call({:write, bytes}, _from, %{kind: :serial} = s) do
    reply = if SerialPort.write(s, bytes) == :ok, do: :ok, else: :down
    {:reply, reply, s}
  end

  def handle_call({:write, bytes}, _from, s) do
    case :gen_tcp.send(s.sock, bytes) do
      :ok -> {:reply, :ok, s}
      {:error, reason} -> {:reply, :down, send_failed(s, reason)}
    end
  end

  def handle_call(:ignored, _from, s), do: {:reply, s.ignored, s}
  def handle_call(:drops, _from, s), do: {:reply, s.drops, s}

  @impl GenServer
  def handle_info({:circuits_uart, _dev, data}, %{up: true} = s) when is_binary(data),
    do: {:noreply, demux(s, data)}

  def handle_info({:circuits_uart, _dev, {:error, reason}}, %{up: true} = s),
    do: {:noreply, down(SerialPort.lost(s, reason))}

  def handle_info({:tcp, sock, data}, %{sock: sock} = s), do: {:noreply, demux(s, data)}

  def handle_info({:tcp_closed, sock}, %{sock: sock} = s), do: {:noreply, tcp_lost(s, :closed)}

  def handle_info({:tcp_error, sock, reason}, %{sock: sock} = s),
    do: {:noreply, tcp_lost(s, reason)}

  def handle_info(:reopen, %{up: false} = s), do: {:noreply, open(s)}

  def handle_info({:EXIT, uart, reason}, %{kind: :serial, uart: uart} = s) when is_pid(uart) do
    was_up = s.up
    s = SerialPort.helper_gone(s, reason)
    {:noreply, if(was_up, do: down(s), else: s)}
  end

  # any other linked process: as without trap_exit
  def handle_info({:EXIT, _pid, reason}, s) when reason != :normal, do: {:stop, reason, s}

  def handle_info(:ring_tick, %{up: true} = s), do: {:noreply, Ring.tick(s)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, s),
    do: {:noreply, %{s | ports: Map.reject(s.ports, fn {_ch, {_p, r}} -> r == ref end)}}

  # stale port or socket messages, or a timer that fired after a loss
  def handle_info(_msg, s), do: {:noreply, s}

  # ---- connection ----------------------------------------------------------------
  defp open(%{kind: :serial} = s) do
    s = SerialPort.connect(s)
    if s.up, do: opened(s), else: s
  end

  defp open(%{kind: :tcp} = s) do
    case :gen_tcp.connect(s.host, s.port, tcp_opts(s.send_timeout_ms), @connect_ms) do
      {:ok, sock} ->
        opened(%{s | sock: sock, up: true})

      {:error, reason} ->
        Logger.debug("TNC #{s.label_at}: connect failed (#{inspect(reason)}); retrying")
        Process.send_after(self(), :reopen, s.reopen_ms)
        s
    end
  end

  defp opened(s) do
    tell(s, :up)
    s = %{s | buf: <<>>, parser: SixPack.new()}
    if s.framing == :sixpack, do: Ring.start(s), else: s
  end

  # A failed send ends the connection. What arrived while it waited is still in
  # the mailbox: hand that on first.
  defp send_failed(%{sock: sock} = s, reason) do
    receive do
      {:tcp, ^sock, data} -> send_failed(demux(s, data), reason)
    after
      0 ->
        if reason == :timeout,
          do: Logger.warning("TNC #{s.label_at}: took no data for #{s.send_timeout_ms} ms")

        tcp_lost(s, reason)
    end
  end

  defp tcp_lost(s, reason) do
    :gen_tcp.close(s.sock)
    Logger.info("TNC #{s.label_at}: connection lost (#{inspect(reason)}); retrying")
    Process.send_after(self(), :reopen, s.reopen_ms)
    down(%{s | sock: nil, up: false})
  end

  defp down(s) do
    tell(s, :down)
    Ring.stop(%{s | buf: <<>>, parser: SixPack.new()})
  end

  defp tell(s, event), do: Enum.each(s.ports, fn {_ch, {pid, _}} -> send(pid, {:line, event}) end)

  # ---- receive: split by channel --------------------------------------------------
  defp demux(%{framing: :kiss} = s, data) do
    {packets, buf, dropped} = KISS.split(s.buf, data)
    s = count_overrun(%{s | buf: buf}, "KISS #{s.label_at}", dropped)
    {s, out} = Enum.reduce(packets, {s, %{}}, &kiss_packet/2)
    deliver(s, out)
  end

  defp demux(%{framing: :sixpack} = s, data) do
    {packets, events, parser} = SixPack.deframe_events(s.parser, data)

    s =
      Enum.reduce(events, %{s | parser: parser}, fn
        {:ring, n}, acc -> on_ring(acc, n)
        :overrun, acc -> count_overrun(acc, "6PACK #{acc.label_at}", 1)
        _priority, acc -> acc
      end)

    # the priority bytes go on as they came, to the channel each one names
    out =
      for <<b <- data>>, (b &&& 0xC0) == 0x80, reduce: %{} do
        out -> add(out, b &&& 0x07, <<b>>)
      end

    {s, out} = Enum.reduce(packets, {s, out}, &sixpack_packet/2)
    deliver(s, out)
  end

  defp kiss_packet(<<>>, acc), do: acc

  defp kiss_packet(packet, {s, out}) do
    cmd = KISS.command_byte(packet)

    case KISS.data_channel(cmd, s.crc) do
      nil ->
        {s, out}

      ch when is_map_key(s.ports, ch) ->
        fend = <<KISS.fend()>>
        {s, add(out, ch, fend <> packet <> fend)}

      ch ->
        if ch in s.used,
          do: {s, out},
          else: {count_ignored(s, "KISS #{s.label_at}", ch, cmd), out}
    end
  end

  defp sixpack_packet(<<sof, _::binary>> = packet, {s, out}) do
    ch = sof &&& 0x07

    cond do
      Map.has_key?(s.ports, ch) ->
        {s, add(out, ch, packet)}

      ch in s.used ->
        {s, out}

      true ->
        # only data frames count, not the TNC's status records (TXD 0xFC..0xFF)
        case FluxNative.sixpack_decode(packet) do
          {:ok, {_, <<txd, _::binary>>}} when txd < 0xFC ->
            {count_ignored(s, "6PACK #{s.label_at}", ch), out}

          _ ->
            {s, out}
        end
    end
  end

  defp add(out, ch, bytes), do: Map.update(out, ch, bytes, &(&1 <> bytes))

  defp deliver(s, out) do
    for {ch, bytes} <- out, {pid, _ref} <- List.wrap(s.ports[ch]) do
      send(pid, {:line, {:data, bytes}})
    end

    s
  end

  defp on_ring(s, n) do
    {fresh?, s} = Ring.answered(s, n)
    if fresh?, do: tell(s, :tnc_reset)
    s
  end
end
