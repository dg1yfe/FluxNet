defmodule FluxChannel.RadioChannelTest do
  @moduledoc """
  A TNC with several radio channels on one serial line or TCP connection. `n` is
  a port's `channel`, default 0.

  Sent by a port:

    1. KISS without CRC, serial or TCP, n = 0..15: command byte `n * 16`
       (channel 0 = `0x00`, as for a single-radio TNC).
    2. Channel 12: that byte is `0xC0` = FEND, so it goes out as `DB DC`, and a
       frame received with `DB DC` there belongs to channel 12.
    3. KISS with SMACK, n = 0..7: command byte `0x80 + n * 16`, CRC over the
       command byte and the frame. Channel 4's byte is `0xC0`, escaped as in 2.
    4. KISS with the RMNC CRC, channel 0 only: command byte `0x20`.
    5. 6PACK, n = 0..7: priority byte `0xA0 + n`, packet start `0x40 + n`.

  Received:

    6. A data frame of channel n reaches the port with channel n and no other.
    7. A data frame of a channel no port uses: nothing happens; it is counted
       per channel.
    8. A KISS command frame (low nibble not 0): nothing, and not counted.
    9. A 6PACK priority byte of channel n changes DCD, "RX announced" and "TX
       done" of port n only.
   10. What a station heard on channel n is answered goes out on channel n
       (`FluxStation.SharedLineE2ETest`).

  Ports and lines (`FluxStation.LinesTest` has 11 to 14 and 19):

   11. Same serial device or TCP host and port, different channels: one open
       device or connection for all of them. A device is what the name opens
       (Linux, macOS: `ttyUSB0` = `/dev/ttyUSB0`, links followed; Windows: COM
       names in any case); `localhost` = `127.0.0.1`.
   12. Same channel twice on one line: the later port is skipped with a warning.
   13. Another type, speed or CRC on one line: the later port is skipped.
   14. A channel the type or CRC cannot express: the port is skipped with a
       warning, the station runs.
   15. One whole packet per write on a shared line.
   16. Line lost: all its ports go down; back: all come up.
   17. 6PACK: `0xE8` once per line and second, not once per port; a TNC that
       answers again resets the modem state of every port.
   18. A port that crashes attaches again, the others go on meanwhile; when the
       line process crashes, the ports attach to the new one.
   19. `type` in any case; an unknown `type`: the port is skipped with a warning,
       not taken for another type (`FluxStation.LinesTest`).
   20. A 6PACK line over TCP is not supported: starting one fails, no crash.
  """
  # not async: it logs lost lines, which `FluxChannel.SerialPortTest` counts
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias FluxChannel.{FakeUART, KISS, Line, Monitor, SixPack}
  alias FluxCore.AX25.{Address, Frame}

  @moduletag :unix
  @fend 0xC0

  defp ui(src, text) do
    %{Frame.ui(text, 0xF0) | dest: Address.parse("N0DEST"), src: Address.parse(src)}
    |> Frame.encode()
  end

  # a data frame as the TNC sends it for command byte `cmd`
  defp from_tnc(cmd, ax25), do: FluxNative.kiss_frame(cmd, ax25, 0)

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  # what a port hears arrives here as {:heard, tag, frame}
  defp listen_to(port, tag) do
    test = self()

    pid =
      spawn_link(fn ->
        :ok = Monitor.subscribe(port)
        send(test, {:tapped, tag})
        forward(test, tag)
      end)

    assert_receive {:tapped, ^tag}
    pid
  end

  defp forward(test, tag) do
    receive do
      {:ax25_monitor, f} -> send(test, {:heard, tag, f})
      _ -> :ok
    end

    forward(test, tag)
  end

  defp heard(tag) do
    assert_receive {:heard, ^tag, f}, 1_000
    {Address.to_string(f.src), f.info}
  end

  describe "KISS command byte" do
    test "1, 2: plain KISS carries the channel in the high nibble, 12 escaped" do
      for n <- 0..15, n != 12 do
        cmd = n * 16
        assert <<@fend, ^cmd, _::binary>> = KISS.frame("x", :none, n)
        assert KISS.data_channel(cmd, :none) == n
      end

      assert KISS.frame("x", :none, 12) == <<@fend, 0xDB, 0xDC, "x", @fend>>
      assert {[{0xC0, "x"}], <<>>} = KISS.deframe(<<@fend, 0xDB, 0xDC, "x", @fend>>)
      assert KISS.command_byte(<<0xDB, 0xDC, "x">>) == 0xC0
      assert KISS.command_byte(<<0xDB, 0xDD, "x">>) == 0xDB
      assert KISS.data_channel(0xC0, :none) == 12
      # channel 0 is what was always sent
      assert KISS.frame("x", :none, 0) == KISS.frame("x")
      assert KISS.frame("x") == <<@fend, 0x00, "x", @fend>>
    end

    test "3: SMACK marks the top bit, channels 0..7" do
      for n <- 0..7 do
        cmd = 0x80 + n * 16
        frame = KISS.frame("payload", :smack, n)
        on_wire = if cmd == @fend, do: <<0xDB, 0xDC>>, else: <<cmd>>
        assert String.starts_with?(frame, <<@fend>> <> on_wire)
        assert {[{^cmd, "payload"}], <<>>} = KISS.deframe(frame, :smack)
        assert KISS.data_channel(cmd, :smack) == n
        # a plain frame the TNC sends on the same channel
        assert KISS.data_channel(n * 16, :smack) == n
      end

      assert KISS.frame("x", :smack, 0) == KISS.frame("x", :smack)

      for n <- 8..15,
          do: assert_raise(FunctionClauseError, fn -> KISS.frame("x", :smack, n) end)
    end

    test "4: the RMNC CRC has channel 0 only" do
      assert <<@fend, 0x20, _::binary>> = KISS.frame("x", :rmnc, 0)
      assert KISS.frame("x", :rmnc, 0) == KISS.frame("x", :rmnc)
      assert KISS.data_channel(0x20, :rmnc) == 0
      assert KISS.data_channel(0x00, :rmnc) == 0
      # without RMNC the same byte is channel 2
      assert KISS.data_channel(0x20, :none) == 2

      for n <- 1..15,
          do: assert_raise(FunctionClauseError, fn -> KISS.frame("x", :rmnc, n) end)
    end

    test "8: command frames name no channel" do
      for cmd <- [0x01, 0x16, 0x0C, 0xFF], do: assert(KISS.data_channel(cmd, :none) == nil)
    end
  end

  describe "a port with a line of its own" do
    test "1, 6, 7, 8: serial KISS sends and receives its channel only" do
      {:ok, port} =
        KISS.Serial.start_link(
          device: "/dev/null",
          uart_mod: FakeUART,
          channel: 3,
          channel_access: false
        )

      listen_to(port, :three)
      uart = :sys.get_state(port).uart
      wait_until(fn -> :sys.get_state(port).up end)

      KISS.Serial.send_frame(port, ui("N0AAA", "out"))
      wait_until(fn -> FakeUART.written(uart) != [] end)
      assert FakeUART.written(uart) == [from_tnc(0x30, ui("N0AAA", "out"))]

      send(port, {
        :circuits_uart,
        "x",
        from_tnc(0x00, ui("N0ZERO", "no")) <>
          from_tnc(0x31, <<50>>) <> from_tnc(0x30, ui("N0THRE", "yes"))
      })

      assert heard(:three) == {"N0THRE", "yes"}
      refute_receive {:heard, _, _}, 100
      assert KISS.Serial.ignored(port) == %{0 => 1}
    end

    test "2: channel 12 over serial KISS, both ways" do
      {:ok, port} =
        KISS.Serial.start_link(
          device: "/dev/null",
          uart_mod: FakeUART,
          channel: 12,
          channel_access: false
        )

      listen_to(port, :twelve)
      uart = :sys.get_state(port).uart
      wait_until(fn -> :sys.get_state(port).up end)
      KISS.Serial.send_frame(port, ui("N0AAA", "out"))
      wait_until(fn -> FakeUART.written(uart) != [] end)
      assert [<<@fend, 0xDB, 0xDC, _::binary>> = wire] = FakeUART.written(uart)
      send(port, {:circuits_uart, "x", wire})
      assert heard(:twelve) == {"N0AAA", "out"}
    end

    test "1, 6, 7: KISS over TCP sends and receives its channel only" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, number} = :inet.port(listen)
      {:ok, port} = KISS.TCP.start_link(host: "127.0.0.1", port: number, channel: 2)
      {:ok, tnc} = :gen_tcp.accept(listen, 1_000)
      listen_to(port, :two)

      KISS.TCP.send_frame(port, ui("N0AAA", "out"))
      expected = from_tnc(0x20, ui("N0AAA", "out"))
      assert {:ok, ^expected} = :gen_tcp.recv(tnc, byte_size(expected), 1_000)

      :ok =
        :gen_tcp.send(
          tnc,
          from_tnc(0x00, ui("N0ZERO", "no")) <> from_tnc(0x20, ui("N0TWO", "yes"))
        )

      assert heard(:two) == {"N0TWO", "yes"}
      refute_receive {:heard, _, _}, 100
      assert KISS.TCP.ignored(port) == %{0 => 1}
    end

    test "7: 6PACK counts the data frames of other channels, not their status records" do
      {:ok, port} =
        SixPack.Serial.start_link(device: "/dev/null", uart_mod: FakeUART, channel: 1)

      wait_until(fn -> :sys.get_state(port).up end)
      listen_to(port, :one)

      send(port, {
        :circuits_uart,
        "x",
        SixPack.frame(ui("N0ZERO", "no"), channel: 0, priority: false) <>
          FluxNative.sixpack_encode(2, <<0xFF, 1, 2, 3>>) <>
          SixPack.frame(ui("N0ONE", "yes"), channel: 1, priority: false)
      })

      assert heard(:one) == {"N0ONE", "yes"}
      assert SixPack.Serial.ignored(port) == %{0 => 1}
    end
  end

  # ---- shared lines --------------------------------------------------------------

  defp unique(prefix), do: :"#{prefix}#{System.unique_integer([:positive])}"

  defp line(opts) do
    name = unique("line")

    spec =
      {Line, [name: name, device: "/dev/null", uart_mod: FakeUART, reopen_ms: 30] ++ opts}

    start_supervised!(Supervisor.child_spec(spec, id: name))
    wait_until(fn -> :sys.get_state(name).up end)
    name
  end

  # a port on the shared line, restarted like a station child
  defp port(mod, line, channel, opts \\ []) do
    name = unique("port")

    spec =
      {mod,
       [name: name, device: "/dev/null", line: line, channel: channel, reopen_ms: 30] ++ opts}

    start_supervised!(Supervisor.child_spec(spec, id: name, restart: :permanent))
    wait_until(fn -> :sys.get_state(name).up end)
    name
  end

  defp written(line), do: FakeUART.written(:sys.get_state(line).uart)
  defp feed(line, bytes), do: send(line, {:circuits_uart, "x", bytes})

  describe "a shared KISS line" do
    setup do
      line = line([])
      a = port(KISS.Serial, line, 0, channel_access: false)
      b = port(KISS.Serial, line, 1, channel_access: false)
      listen_to(a, :a)
      listen_to(b, :b)
      %{shared: line, a: a, b: b}
    end

    test "11: the line has the device, the ports open none", %{shared: line, a: a, b: b} do
      assert FakeUART.opened(:sys.get_state(line).uart) == "/dev/null"
      assert :sys.get_state(a).uart == nil
      assert :sys.get_state(b).uart == nil
    end

    test "1, 6, 7: each port its own channel, nothing crosses", %{shared: line, a: a, b: b} do
      KISS.Serial.send_frame(a, ui("N0AAA", "from a"))
      wait_until(fn -> length(written(line)) == 1 end)
      KISS.Serial.send_frame(b, ui("N0BBB", "from b"))
      wait_until(fn -> length(written(line)) == 2 end)

      assert written(line) == [
               from_tnc(0x00, ui("N0AAA", "from a")),
               from_tnc(0x10, ui("N0BBB", "from b"))
             ]

      stream =
        from_tnc(0x10, ui("N0STB", "for b")) <>
          from_tnc(0x20, ui("N0NONE", "for nobody")) <>
          from_tnc(0x11, <<1>>) <>
          from_tnc(0x00, ui("N0STA", "for a"))

      # split across reads, in the middle of packets
      for <<chunk::binary-size(7) <- stream>>, do: feed(line, chunk)
      rest = rem(byte_size(stream), 7)
      feed(line, binary_part(stream, byte_size(stream) - rest, rest))

      assert heard(:a) == {"N0STA", "for a"}
      assert heard(:b) == {"N0STB", "for b"}
      refute_receive {:heard, _, _}, 100
      assert Line.ignored(line) == %{2 => 1}
      assert KISS.Serial.ignored(a) == %{}
    end

    test "15: frames of two ports are written whole, one per write", %{shared: line, a: a, b: b} do
      big = String.duplicate(<<@fend, 0xDB>>, 100)

      for {port, src} <- [{a, "N0AAA"}, {b, "N0BBB"}] do
        spawn(fn ->
          for _ <- 1..50, do: KISS.Serial.send_frame(port, ui(src, big))
        end)
      end

      wait_until(fn -> length(written(line)) == 100 end)

      whole = [from_tnc(0x00, ui("N0AAA", big)), from_tnc(0x10, ui("N0BBB", big))]
      assert Enum.frequencies(written(line)) == Map.from_keys(whole, 50)
    end

    test "16: a lost line takes both ports down, and both come back",
         %{shared: line, a: a, b: b} do
      uart = :sys.get_state(line).uart
      FakeUART.set_result(uart, {:error, :enoent})
      send(line, {:circuits_uart, "x", {:error, :eio}})
      wait_until(fn -> not :sys.get_state(a).up and not :sys.get_state(b).up end)

      KISS.Serial.send_frame(a, ui("N0AAA", "lost"))
      KISS.Serial.send_frame(b, ui("N0BBB", "lost"))

      FakeUART.set_result(uart, :ok)
      wait_until(fn -> :sys.get_state(a).up and :sys.get_state(b).up end)
      assert written(line) == []
      feed(line, from_tnc(0x00, ui("N0STA", "1")) <> from_tnc(0x10, ui("N0STB", "2")))
      assert heard(:a) == {"N0STA", "1"}
      assert heard(:b) == {"N0STB", "2"}
    end

    test "18: a crashed port attaches again, the other goes on", %{shared: line, a: a} do
      old = Process.whereis(a)
      Process.exit(old, :kill)
      # its own frame in the gap is lost, but not reported as nobody's
      feed(
        line,
        from_tnc(0x00, ui("N0STA", "gap")) <> from_tnc(0x10, ui("N0STB", "meanwhile"))
      )

      assert heard(:b) == {"N0STB", "meanwhile"}
      assert Line.ignored(line) == %{}

      wait_until(fn ->
        new = Process.whereis(a)
        new not in [nil, old] and match?(%{0 => {^new, _}}, :sys.get_state(line).ports)
      end)

      wait_until(fn -> :sys.get_state(a).up end)
      listen_to(a, :a2)
      feed(line, from_tnc(0x00, ui("N0STA", "again")))
      assert heard(:a2) == {"N0STA", "again"}
      KISS.Serial.send_frame(a, ui("N0AAA", "out"))
      wait_until(fn -> written(line) == [from_tnc(0x00, ui("N0AAA", "out"))] end)
    end

    test "18: after a crash of the line the ports attach to the new one",
         %{shared: line, a: a, b: b} do
      old = Process.whereis(line)
      Process.exit(old, :kill)

      wait_until(fn ->
        new = Process.whereis(line)
        new not in [nil, old] and map_size(:sys.get_state(line).ports) == 2
      end)

      wait_until(fn -> :sys.get_state(a).up and :sys.get_state(b).up end)
      feed(line, from_tnc(0x00, ui("N0STA", "1")) <> from_tnc(0x10, ui("N0STB", "2")))
      assert heard(:a) == {"N0STA", "1"}
      assert heard(:b) == {"N0STB", "2"}
    end
  end

  test "11, 16: a shared TCP line has one connection, lost and regained for both ports" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, number} = :inet.port(listen)
    name = unique("line")

    start_supervised!({Line, name: name, host: "127.0.0.1", port: number, reopen_ms: 30})
    {:ok, tnc} = :gen_tcp.accept(listen, 1_000)
    ports = for n <- [0, 1], do: {n, unique("port")}

    for {n, port} <- ports do
      spec = {KISS.TCP, name: port, host: "127.0.0.1", port: number, line: name, channel: n}
      start_supervised!(Supervisor.child_spec(spec, id: port))
      wait_until(fn -> KISS.TCP.connected?(port) end)
    end

    # the ports made no connection of their own
    assert {:error, :timeout} = :gen_tcp.accept(listen, 200)

    for {n, port} <- ports do
      KISS.TCP.send_frame(port, ui("N0AAA", "#{n}"))
      expected = from_tnc(n * 16, ui("N0AAA", "#{n}"))
      assert {:ok, ^expected} = :gen_tcp.recv(tnc, byte_size(expected), 1_000)
    end

    :ok = :gen_tcp.close(tnc)
    {:ok, tnc} = :gen_tcp.accept(listen, 2_000)

    for {n, port} <- ports do
      wait_until(fn -> KISS.TCP.connected?(port) end)
      listen_to(port, n)
    end

    :ok =
      :gen_tcp.send(tnc, from_tnc(0x10, ui("N0ONE", "b")) <> from_tnc(0x00, ui("N0ZERO", "a")))

    assert heard(0) == {"N0ZERO", "a"}
    assert heard(1) == {"N0ONE", "b"}

    :gen_tcp.close(listen)
    :gen_tcp.close(tnc)
    wait_until(fn -> Enum.all?(ports, fn {_, p} -> not KISS.TCP.connected?(p) end) end)
  end

  test "20: a 6PACK line needs a serial device: over TCP it is refused" do
    log =
      capture_log(fn ->
        assert Line.start_link(framing: :sixpack, host: "127.0.0.1", port: 1, channels: [0, 1]) ==
                 {:error, :sixpack_needs_serial}
      end)

    assert log =~ "6PACK over TCP is not supported"
  end

  describe "a shared 6PACK line" do
    setup do
      line = line(framing: :sixpack)
      a = port(SixPack.Serial, line, 0)
      b = port(SixPack.Serial, line, 1)
      listen_to(a, :a)
      listen_to(b, :b)
      %{shared: line, a: a, b: b}
    end

    defp modem(port), do: :sys.get_state(port)

    test "17: one address assignment for the line, not one per port", %{shared: line} do
      assert written(line) == [<<0xE8>>]
      send(line, :ring_tick)
      wait_until(fn -> length(written(line)) >= 2 end)
      assert written(line) == [<<0xE8>>, <<0xE8>>]
    end

    test "5: each port sends on its channel and waits for its own TX done",
         %{shared: line, a: a, b: b} do
      SixPack.Serial.send_frame(b, ui("N0BBB", "from b"))
      wait_until(fn -> modem(b).tx_pending == 1 end)

      # no `txd` and no `baud`: 1200's TX delay
      assert List.last(written(line)) ==
               SixPack.frame(ui("N0BBB", "from b"), channel: 1, txd: 25)

      assert <<0xA1, 0x41, _::binary>> = List.last(written(line))
      assert modem(a).tx_pending == 0

      # "TX done" of channel 0 is not b's
      feed(line, <<0xA0>>)
      assert modem(b).tx_pending == 1
      feed(line, <<0xA1>>)
      wait_until(fn -> modem(b).tx_pending == 0 end)
    end

    test "6, 7, 9: packets and DCD go to the channel they name", %{shared: line, a: a, b: b} do
      feed(line, <<0x89>>)
      wait_until(fn -> modem(b).tq.ca.dcd end)
      refute modem(a).tq.ca.dcd

      feed(line, <<0x90>>)
      wait_until(fn -> modem(a).rx_announced == 1 end)
      assert modem(b).rx_announced == 0

      feed(line, SixPack.frame(ui("N0STB", "for b"), channel: 1, priority: false))
      assert heard(:b) == {"N0STB", "for b"}
      assert modem(a).rx_announced == 1

      feed(line, SixPack.frame(ui("N0STA", "for a"), channel: 0, priority: false))
      assert heard(:a) == {"N0STA", "for a"}
      refute_receive {:heard, _, _}, 100
      assert modem(a).rx_announced == 0

      feed(
        line,
        SixPack.frame(ui("N0NONE", "x"), channel: 5, priority: false) <>
          FluxNative.sixpack_encode(6, <<0xFF, 1, 2, 3>>)
      )

      wait_until(fn -> Line.ignored(line) == %{5 => 1} end)
    end

    test "17: a TNC that answers again resets every port", %{shared: line, a: a, b: b} do
      feed(line, <<0x88, 0x89>>)
      wait_until(fn -> modem(a).tq.ca.dcd and modem(b).tq.ca.dcd end)
      feed(line, <<0xE9>>)
      wait_until(fn -> not modem(a).tq.ca.dcd and not modem(b).tq.ca.dcd end)

      # answering all along changes nothing
      feed(line, <<0x88, 0xE9>>)
      wait_until(fn -> modem(a).tq.ca.dcd end)
      Process.sleep(50)
      assert modem(a).tq.ca.dcd
    end

    test "16: a lost line forgets DCD on every port and assigns the address again",
         %{shared: line, a: a, b: b} do
      feed(line, <<0x88, 0x89>>)
      wait_until(fn -> modem(a).tq.ca.dcd and modem(b).tq.ca.dcd end)
      send(line, {:circuits_uart, "x", {:error, :eio}})
      # the second address byte: the line has been down and is open again
      wait_until(fn -> written(line) == [<<0xE8>>, <<0xE8>>] end)

      for port <- [a, b] do
        wait_until(fn ->
          s = modem(port)
          s.up and not s.tq.ca.dcd
        end)
      end
    end
  end
end
