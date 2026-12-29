defmodule FluxChannel.RxLimitTest do
  @moduledoc """
  Input without a frame end (noise, a wrong speed, a device that is no TNC) on
  KISS and 6PACK, on a port's own line and on a shared one:

    1. No more than 16 KiB of an unfinished packet is held.
    2. The oversized packet is dropped whole, whether or not its end has
       arrived, and counted once; what follows up to its end is no frame.
    3. The next packet is received.
    4. A frame of 4000 bytes with every byte escaped is under the limit.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias FluxChannel.{FakeUART, KISS, Line, Monitor, SixPack}
  alias FluxChannel.SixPack.Serial
  alias FluxCore.AX25.{Address, Frame}

  @moduletag :unix
  @held 16_384

  defp ui(src, info) do
    %{Frame.ui(info, 0xF0) | dest: Address.parse("N0DEST"), src: Address.parse(src)}
    |> Frame.encode()
  end

  defp heard do
    receive do
      {:ax25_monitor, f} -> [Address.to_string(f.src) | heard()]
    after
      300 -> []
    end
  end

  defp size(:skip), do: 0
  defp size(buf), do: byte_size(buf)

  # 4 MB without a frame end, in pieces, then the end of that "packet"
  defp kiss_noise(feed) do
    for _ <- 1..4, do: feed.(:binary.copy("x", 1_000_000))
  end

  defp kiss_cases(feed, held, drops) do
    log =
      capture_log(fn ->
        kiss_noise(feed)
        assert held.() <= @held
        assert drops.() == %{too_long: 1}

        # the noise ends in what would be a frame of its own: it is not one
        <<0xC0, tail::binary>> = KISS.frame(ui("N0TAIL", "tail"))
        feed.(tail)
        feed.(KISS.frame(ui("N0AAA", "next")))
        assert heard() == ["N0AAA"]

        # with its end in the same read
        feed.(KISS.frame(ui("N0LONG", :binary.copy("x", 20_000))))
        feed.(KISS.frame(ui("N0BIG", :binary.copy(<<0xC0>>, 4_000))))
        assert heard() == ["N0BIG"]
        assert drops.() == %{too_long: 2}
      end)

    assert log =~ "no frame end"
  end

  defp sixpack_cases(feed, held, drops) do
    log =
      capture_log(fn ->
        feed.(<<0x40>>)
        for _ <- 1..4, do: feed.(:binary.copy(<<0x01>>, 1_000_000))
        assert held.() <= @held
        assert drops.() == %{too_long: 1}

        feed.(:binary.copy(<<0x01>>, 100))
        feed.(SixPack.frame(ui("N0AAA", "next")))
        assert heard() == ["N0AAA"]

        feed.(SixPack.frame(ui("N0LONG", :binary.copy("x", 20_000))))
        feed.(SixPack.frame(ui("N0BIG", :binary.copy(<<0xC0>>, 4_000))))
        assert heard() == ["N0BIG"]
        assert drops.() == %{too_long: 2}
      end)

    assert log =~ "too_long" or log =~ "no frame end"
  end

  defp serial_port(mod, opts) do
    {:ok, port} =
      mod.start_link([device: "/dev/null", uart_mod: FakeUART] ++ opts)

    :ok = Monitor.subscribe(port)
    assert :sys.get_state(port).up
    port
  end

  defp server do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, number} = :inet.port(listen)
    {listen, number}
  end

  test "KISS over serial" do
    port = serial_port(KISS.Serial, channel_access: false)

    kiss_cases(
      &send(port, {:circuits_uart, "x", &1}),
      fn -> size(:sys.get_state(port).buf) end,
      fn -> KISS.Serial.drops(port) end
    )
  end

  test "KISS over TCP" do
    {listen, number} = server()
    {:ok, port} = KISS.TCP.start_link(host: "127.0.0.1", port: number)
    {:ok, _tnc} = :gen_tcp.accept(listen, 1_000)
    :ok = Monitor.subscribe(port)
    sock = :sys.get_state(port).sock

    kiss_cases(
      &send(port, {:tcp, sock, &1}),
      fn -> size(:sys.get_state(port).buf) end,
      fn -> KISS.TCP.drops(port) end
    )
  end

  test "KISS on a shared line" do
    {listen, number} = server()
    {:ok, line} = Line.start_link(host: "127.0.0.1", port: number, channels: [0])
    {:ok, _tnc} = :gen_tcp.accept(listen, 1_000)
    {:ok, port} = KISS.TCP.start_link(host: "127.0.0.1", port: number, line: line)
    wait_until(fn -> KISS.TCP.connected?(port) end)
    :ok = Monitor.subscribe(port)
    sock = :sys.get_state(line).sock

    kiss_cases(
      &send(line, {:tcp, sock, &1}),
      fn -> size(:sys.get_state(line).buf) end,
      fn -> Line.drops(line) end
    )
  end

  test "6PACK" do
    port = serial_port(Serial, [])

    sixpack_cases(
      &send(port, {:circuits_uart, "x", &1}),
      fn -> byte_size(:sys.get_state(port).parser.acc) end,
      fn -> Serial.drops(port) end
    )
  end

  test "6PACK on a shared line" do
    {:ok, line} =
      Line.start_link(framing: :sixpack, device: "/dev/null", uart_mod: FakeUART, channels: [0])

    {:ok, port} = Serial.start_link(device: "/dev/null", line: line)
    wait_until(fn -> :sys.get_state(port).up end)
    :ok = Monitor.subscribe(port)

    sixpack_cases(
      &send(line, {:circuits_uart, "x", &1}),
      fn -> byte_size(:sys.get_state(line).parser.acc) end,
      fn -> Line.drops(line) end
    )
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end
end
