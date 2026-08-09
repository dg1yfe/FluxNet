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
  alias FluxCore.AX25.Address
  alias FluxClient.Session

  @default_host "127.0.0.1"
  # Direwolf's default KISS-over-TCP port.
  @default_port 8001

  @doc "Entry point. `opts` is a keyword list (see `Mix.Tasks.Flux.Client`)."
  def main(opts) when is_list(opts), do: main(parse(opts))

  def main(%{} = cfg) do
    {mod, ch} = start_transport(cfg)
    printer = spawn_link(fn -> printer_loop(cfg) end)

    {:ok, session} =
      Session.start_link(
        local: cfg.mycall,
        remote: cfg.call,
        notify: printer,
        tx: fn bytes -> mod.send_frame(ch, bytes) end
      )

    mod.attach(ch, cfg.mycall, cfg.call, Session.link(session))
    if cfg.monitor, do: mod.monitor(ch, printer)

    banner(cfg)
    loop(session)
  end

  # ---- pure command parsing (testable) ----------------------------------------
  @doc "Interpret one input line into an action."
  @spec interpret(String.t()) ::
          :ignore | :connect | :disconnect | :quit | :help | :monitor | {:data, String.t()}
  def interpret(""), do: :ignore

  def interpret("/" <> cmd) do
    case cmd |> String.trim() |> String.downcase() do
      c when c in ["c", "connect"] -> :connect
      c when c in ["d", "disconnect", "bye"] -> :disconnect
      c when c in ["q", "quit", "exit"] -> :quit
      c when c in ["m", "monitor"] -> :monitor
      c when c in ["h", "help", "?"] -> :help
      _ -> :help
    end
  end

  def interpret(text), do: {:data, text}

  @doc "Parse CLI opts (keyword list) into a config map with defaults."
  def parse(opts) do
    %{
      mycall: Keyword.get(opts, :mycall, "N0CALL"),
      call: Keyword.get(opts, :call, ""),
      host: Keyword.get(opts, :host, @default_host),
      port: Keyword.get(opts, :port, @default_port),
      serial: Keyword.get(opts, :serial),
      speed: Keyword.get(opts, :speed, 9600),
      monitor: Keyword.get(opts, :monitor, false)
    }
  end

  # ---- interactive loop --------------------------------------------------------
  defp loop(session) do
    case IO.gets("") do
      :eof ->
        Session.disconnect(session)

      {:error, _} ->
        Session.disconnect(session)

      line ->
        case interpret(String.trim_trailing(line)) do
          :quit ->
            Session.disconnect(session)
            IO.puts("73!")

          :connect ->
            Session.connect(session)
            loop(session)

          :disconnect ->
            Session.disconnect(session)
            loop(session)

          :help ->
            print_help()
            loop(session)

          :monitor ->
            IO.puts("*** monitor is set at startup with --monitor")
            loop(session)

          :ignore ->
            loop(session)

          {:data, text} ->
            # AX.25 text lines are conventionally CR-terminated.
            Session.send_text(session, text <> "\r")
            loop(session)
        end
    end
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

      _ ->
        :ok
    end

    printer_loop(cfg)
  end

  @doc false
  def format_monitor(frame) do
    src = Address.to_string(frame.src)
    dst = Address.to_string(frame.dest)

    tail =
      if frame.type in [:i, :ui] and frame.info != <<>>, do: " " <> inspect(frame.info), else: ""

    "MON #{src}>#{dst} [#{frame.type}]#{tail}"
  end

  # ---- transport setup ---------------------------------------------------------
  defp start_transport(%{serial: device} = cfg) when is_binary(device) do
    {:ok, ch} = KISS.Serial.start_link(device: device, speed: cfg.speed)
    {KISS.Serial, ch}
  end

  defp start_transport(cfg) do
    {:ok, ch} = KISS.TCP.start_link(host: cfg.host, port: cfg.port)
    {KISS.TCP, ch}
  end

  defp banner(cfg) do
    where =
      if cfg.serial, do: "serial #{cfg.serial}@#{cfg.speed}", else: "#{cfg.host}:#{cfg.port}"

    IO.puts("FluxNet terminal — #{cfg.mycall} → #{cfg.call} via #{where}")
    IO.puts("Type /connect to call, /help for commands, /quit to exit.")
  end

  defp print_help do
    IO.puts("""
    Commands:
      /connect     (/c)   establish the link
      /disconnect  (/d)   release the link
      /monitor     (/m)   (monitor is enabled at startup with --monitor)
      /help        (/h ?) this help
      /quit        (/q)   disconnect and exit
    Any other line is sent to the connected station.
    """)
  end
end
