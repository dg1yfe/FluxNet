defmodule FluxClient.CLI do
  @moduledoc """
  Interactive terminal for FluxNet — a modern flextalk / console TNC.

  Usually launched via `mix flux.client` (see `Mix.Tasks.Flux.Client`). Connects
  to a KISS channel (TCP to Direwolf/soundmodem, or a serial TNC), links to a
  remote station, sends typed lines and prints received data. Lines beginning
  with `/` are commands; everything else is sent to the connected station.

  Commands: `/connect` `/disconnect` `/monitor` `/help` `/quit` (each also by
  first letter, e.g. `/c`).
  """
  alias FluxChannel.KISS
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.Config
  alias FluxClient.Session

  @doc "Entry point. `opts` is a keyword list (see `Mix.Tasks.Flux.Client`)."
  def main(opts) when is_list(opts), do: main(resolve(opts))

  def main(%{} = cfg) do
    # the client sends plain KISS, so the channel's only limit is KISS's own
    if why = Config.channel_problem(:tcp, :none, cfg.channel) do
      IO.puts(:stderr, "config error: #{why}")
      System.halt(2)
    end

    {mod, ch} = start_transport(cfg)
    printer = spawn_link(fn -> printer_loop(cfg) end)

    {:ok, session} =
      Session.start_link(
        local: cfg.mycall,
        remote: cfg.call,
        notify: printer,
        tx: fn bytes -> mod.send_frame(ch, bytes) end,
        link_opts: [t1: cfg.t1, t3: cfg.t3, t1_max: cfg.t1_max, n2: cfg.n2, path: cfg.path]
      )

    mod.attach(ch, cfg.mycall, cfg.call, Session.link(session))
    if cfg.monitor, do: mod.monitor(ch, printer)

    banner(cfg)
    loop(%{session: session, mod: mod, ch: ch, cfg: cfg})
  end

  # ---- pure command parsing (testable) ----------------------------------------
  @doc "Interpret one input line into an action."
  @spec interpret(String.t()) ::
          :ignore
          | :connect
          | :disconnect
          | :quit
          | :help
          | :monitor
          | {:beacon, String.t()}
          | {:data, String.t()}
  def interpret(""), do: :ignore

  def interpret("/" <> rest) do
    case String.split(String.trim(rest), " ", parts: 2) do
      [cmd] -> command(String.downcase(cmd), "")
      [cmd, args] -> command(String.downcase(cmd), args)
    end
  end

  def interpret(text), do: {:data, text}

  defp command(c, _args) when c in ["c", "connect"], do: :connect
  defp command(c, _args) when c in ["d", "disconnect", "bye"], do: :disconnect
  defp command(c, _args) when c in ["q", "quit", "exit"], do: :quit
  defp command(c, _args) when c in ["m", "monitor"], do: :monitor
  defp command(c, args) when c in ["b", "beacon", "u", "unproto"], do: {:beacon, args}
  defp command(_c, _args), do: :help

  @doc false
  # Build an encoded UI (beacon) frame — pure, for testing and the loop.
  def beacon_frame(mycall, dest, text) do
    %{Frame.ui(text) | dest: Address.parse(dest), src: Address.parse(mycall)}
    |> Frame.encode()
  end

  @doc "Assemble the runtime config map from CLI opts only (defaults < CLI, no file)."
  def parse(opts), do: to_cfg(station(Config.defaults(), opts), opts)

  # Resolve config file (if any) then apply CLI overrides → runtime cfg map.
  defp resolve(opts) do
    base =
      case Keyword.get(opts, :config) do
        nil ->
          Config.defaults()

        path ->
          case Config.load(path) do
            {:ok, c} ->
              c

            {:error, reason} ->
              IO.puts(:stderr, "config error (#{path}): #{inspect(reason)}")
              System.halt(2)
          end
      end

    to_cfg(station(base, opts), opts)
  end

  defp station(base, opts) do
    base
    |> Config.merge(Keyword.take(opts, [:mycall, :host, :port, :serial, :speed, :monitor]))
    |> normalize_transport()
  end

  defp normalize_transport(%Config{serial: s} = c) when is_binary(s),
    do: %{c | transport: :serial}

  defp normalize_transport(%Config{} = c), do: %{c | transport: :tcp}

  defp to_cfg(%Config{} = station, opts) do
    %{
      mycall: station.mycall,
      call: Keyword.get(opts, :call, ""),
      transport: station.transport,
      host: station.host,
      port: station.port,
      serial: station.serial,
      speed: station.speed,
      channel: station.channel,
      monitor: Keyword.get(opts, :monitor, station.monitor),
      t1: station.t1,
      t3: station.t3,
      t1_max: station.t1_max,
      n2: station.n2,
      path: station.path
    }
  end

  # ---- interactive loop --------------------------------------------------------
  defp loop(ctx) do
    case IO.gets("") do
      :eof ->
        Session.disconnect(ctx.session)

      {:error, _} ->
        Session.disconnect(ctx.session)

      line ->
        case interpret(String.trim_trailing(line)) do
          :quit ->
            Session.disconnect(ctx.session)
            IO.puts("73!")

          :connect ->
            Session.connect(ctx.session)
            loop(ctx)

          :disconnect ->
            Session.disconnect(ctx.session)
            loop(ctx)

          :help ->
            print_help()
            loop(ctx)

          :monitor ->
            IO.puts("*** monitor is set at startup with --monitor")
            loop(ctx)

          {:beacon, text} ->
            send_beacon(ctx, text)
            loop(ctx)

          :ignore ->
            loop(ctx)

          {:data, text} ->
            # AX.25 text lines are conventionally CR-terminated.
            Session.send_text(ctx.session, text <> "\r")
            loop(ctx)
        end
    end
  end

  defp send_beacon(ctx, text) do
    dest = if ctx.cfg.call == "", do: "BEACON", else: ctx.cfg.call
    ctx.mod.send_frame(ctx.ch, beacon_frame(ctx.cfg.mycall, dest, text))
    IO.puts("*** UI beacon sent to #{dest}: #{inspect(text)}")
  end

  # ---- printer (async output) --------------------------------------------------
  defp printer_loop(cfg) do
    receive do
      {:flux, _session, :connected} ->
        IO.puts("\n*** Connected to #{cfg.call}")

      {:flux, _session, {:data, bin}} ->
        IO.write(bin)

      {:flux, _session, {:disconnected, reason}} ->
        IO.puts("\n*** Disconnected (#{inspect(reason)})")

      {:ax25_monitor, frame} ->
        IO.puts(format_monitor(frame))

      {:ax25_monitor_tx, frame} ->
        IO.puts(format_monitor_tx(frame))

      _ ->
        :ok
    end

    printer_loop(cfg)
  end

  @doc false
  def format_monitor(frame), do: "MON " <> monitor_body(frame)

  @doc false
  def format_monitor_tx(frame), do: "MON TX " <> monitor_body(frame)

  defp monitor_body(frame) do
    src = Address.to_string(frame.src)
    dst = Address.to_string(frame.dest)

    tail =
      if frame.type in [:i, :ui] and frame.info != <<>>, do: " " <> inspect(frame.info), else: ""

    "#{src}>#{dst} [#{frame.type}]#{tail}"
  end

  # ---- transport setup ---------------------------------------------------------
  defp start_transport(%{transport: :serial} = cfg) do
    opts = [device: cfg.serial, speed: cfg.speed, channel: cfg.channel]
    {:ok, ch} = KISS.Serial.start_link(opts)
    {KISS.Serial, ch}
  end

  defp start_transport(cfg) do
    {:ok, ch} = KISS.TCP.start_link(host: cfg.host, port: cfg.port, channel: cfg.channel)
    {KISS.TCP, ch}
  end

  defp banner(cfg) do
    where =
      if cfg.transport == :serial,
        do: "serial #{cfg.serial}@#{cfg.speed}",
        else: "#{cfg.host}:#{cfg.port}"

    IO.puts("FluxNet terminal — #{cfg.mycall} → #{cfg.call} via #{where}")
    IO.puts("Type /connect to call, /help for commands, /quit to exit.")
  end

  defp print_help do
    IO.puts("""
    Commands:
      /connect     (/c)   establish the link
      /disconnect  (/d)   release the link
      /beacon TEXT (/b)   send a connectionless UI beacon
      /monitor     (/m)   (monitor is enabled at startup with --monitor)
      /help        (/h ?) this help
      /quit        (/q)   disconnect and exit
    Any other line is sent to the connected station.
    """)
  end
end
