defmodule FluxChannel.SerialPortTest do
  @moduledoc """
  Serial-device resolution, the non-fatal down/retry behaviour of the serial
  channels, and the 6PACK address assignment, without hardware (a fake UART).
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  import Bitwise
  alias FluxChannel.{FakeUART, SerialPort, SixPack}
  alias FluxChannel.SixPack.Serial
  alias FluxCore.AX25.{Address, Frame}

  @moduletag :unix

  setup do
    d = Path.join("/tmp", "fn#{System.unique_integer([:positive])}")
    File.mkdir_p!(d)
    on_exit(fn -> File.rm_rf!(d) end)
    %{tmp_dir: d}
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  describe "identity/2" do
    test "Windows: neither case nor the device prefix counts" do
      for name <- ["COM3", "com3", "\\\\.\\Com3"],
          do: assert(SerialPort.identity(name, {:win32, :nt}) == "COM3")

      assert SerialPort.identity("COM13", {:win32, :nt}) != "COM3"
    end

    test "Linux and macOS: the path the driver opens, links followed", %{tmp_dir: d} do
      unix = {:unix, :linux}
      assert SerialPort.identity("ttyFNX0", unix) == "/dev/ttyFNX0"
      assert SerialPort.identity("/dev/ttyFNX0", unix) == "/dev/ttyFNX0"
      assert SerialPort.identity("/dev/ttyfnx0", unix) == "/dev/ttyfnx0"

      File.write!(Path.join(d, "real"), "")
      File.ln_s!("real", Path.join(d, "l"))
      assert SerialPort.identity(Path.join(d, "l"), unix) == Path.join(d, "real")
      relative = Path.relative_to_cwd(Path.expand("./ttyFNX0"))
      assert SerialPort.identity("./" <> relative, unix) == Path.expand("./ttyFNX0")
    end
  end

  describe "resolve/1" do
    test "Windows names and plain devices are untouched", %{tmp_dir: d} do
      assert {:ok, "COM3"} = SerialPort.resolve("COM3")
      File.write!(Path.join(d, "ttyX"), "")
      assert {:ok, p} = SerialPort.resolve(Path.join(d, "ttyX"))
      assert p == Path.join(d, "ttyX")
    end

    test "follows relative links and chains", %{tmp_dir: d} do
      File.write!(Path.join(d, "real"), "")
      File.ln_s!("real", Path.join(d, "l1"))
      File.mkdir_p!(Path.join(d, "sub"))
      File.ln_s!("../l1", Path.join(d, "sub/l2"))
      File.ln_s!(Path.join(d, "sub/l2"), Path.join(d, "l3"))
      assert {:ok, p} = SerialPort.resolve(Path.join(d, "l3"))
      assert p == Path.join(d, "real")
    end

    test "a link loop and a missing device give a message naming the configured path",
         %{tmp_dir: d} do
      File.ln_s!("b", Path.join(d, "a"))
      File.ln_s!("a", Path.join(d, "b"))
      assert {:error, msg} = SerialPort.resolve(Path.join(d, "a"))
      assert msg =~ Path.join(d, "a")
      assert {:error, msg} = SerialPort.resolve(Path.join(d, "nope"))
      assert msg =~ "does not exist" and msg =~ Path.join(d, "nope")
    end

    test "a name that is still too long is reported, not passed on", %{tmp_dir: d} do
      long = Path.join(d, String.duplicate("x", 70))
      File.write!(long, "")
      File.ln_s!(long, Path.join(d, "short"))
      assert {:error, msg} = SerialPort.resolve(Path.join(d, "short"))
      assert msg =~ "longer than 63" and msg =~ Path.join(d, "short")
    end
  end

  describe "a missing or unplugged port" do
    defp start(mod, extra \\ []) do
      {:ok, pid} =
        mod.start_link([device: "/dev/null", reopen_ms: 30, uart_mod: FakeUART] ++ extra)

      uart = :sys.get_state(pid).uart
      {pid, uart}
    end

    test "KISS: the channel stays up, retries, reconnects, and drops frames while down" do
      {pid, uart} = start(FluxChannel.KISS.Serial, [])
      # the fake is open from the start; take it down first
      FakeUART.set_result(uart, {:error, :enoent})
      send(pid, {:circuits_uart, "x", {:error, :eio}})
      wait_until(fn -> not :sys.get_state(pid).up end)
      GenServer.cast(pid, {:tx, "ignored while down"})
      assert FakeUART.written(uart) == []
      FakeUART.set_result(uart, :ok)
      wait_until(fn -> :sys.get_state(pid).up end)
      assert Process.alive?(pid)
    end

    # a port with channel access, its UART and the process that owns the device
    defp turn_port(mod, nil) do
      {pid, uart} = start(mod, txd: 0)
      {pid, uart, pid}
    end

    defp turn_port(mod, framing) do
      {line, uart} = start(FluxChannel.Line, framing: framing, channels: [0])
      {:ok, pid} = mod.start_link(device: "shared", line: line, txd: 0)
      {pid, uart, line}
    end

    # Port mode "s" unblocks a port whether or not its device is there: what
    # was queued goes nowhere, and the port sends again once it is back.
    for {name, mod, framing} <- [
          {"KISS", FluxChannel.KISS.Serial, nil},
          {"6PACK", Serial, nil},
          {"KISS on a shared line", FluxChannel.KISS.Serial, :kiss},
          {"6PACK on a shared line", Serial, :sixpack}
        ] do
      @tag :capture_log
      test "#{name}: a transmitter turn without the device does not stop TX for good" do
        mod = unquote(mod)

        {pid, uart, owner} = turn_port(mod, unquote(framing))

        frame =
          %{Frame.ui("hi", 0xF0) | dest: Address.parse("N0BBB"), src: Address.parse("N0CALL")}
          |> Frame.encode()

        sent = fn -> Enum.count(FakeUART.written(uart), &(byte_size(&1) > 1)) end

        wait_until(fn -> :sys.get_state(pid).up end)
        send(pid, {:turn_blocked, true})
        GenServer.cast(pid, {:tx, frame})
        assert sent.() == 0

        FakeUART.set_result(uart, {:error, :enoent})
        send(owner, {:circuits_uart, "x", {:error, :eio}})
        wait_until(fn -> not :sys.get_state(pid).up end)
        send(pid, {:turn_blocked, false})
        assert :sys.get_state(pid).tq.in_flight == nil

        FakeUART.set_result(uart, :ok)
        wait_until(fn -> :sys.get_state(pid).up end)
        before = sent.()
        GenServer.cast(pid, {:tx, frame})
        wait_until(fn -> sent.() > before end)
      end
    end

    test "the failure is logged once per state change, not per retry" do
      log =
        capture_log(fn ->
          {pid, uart} = start(FluxChannel.KISS.Serial, [])
          FakeUART.set_result(uart, {:error, :enoent})
          send(pid, {:circuits_uart, "x", {:error, :eio}})
          Process.sleep(300)
          GenServer.stop(pid)
        end)

      assert length(Regex.scan(~r/lost/, log)) == 1
      assert length(Regex.scan(~r/cannot open serial device/, log)) == 1
    end
  end

  describe "the serial helper ends (a service manager signalled it)" do
    defp kill_helper(uart) do
      %{port: port} = :sys.get_state(uart)
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      {"", 0} = System.cmd("kill", ["-TERM", Integer.to_string(os_pid)])
    end

    test "the UART process ends without an error" do
      Process.flag(:trap_exit, true)

      log =
        capture_log(fn ->
          {:ok, uart} = SerialPort.UART.start_link()
          kill_helper(uart)
          assert_receive {:EXIT, ^uart, {:shutdown, {:helper_exit, 143}}}, 2_000
        end)

      refute log =~ "FunctionClauseError"
      refute log =~ "terminating"
    end

    test "the port stays, and starts a new helper on its next try" do
      log =
        capture_log(fn ->
          # the real library, with a device that is not there
          {:ok, pid} =
            FluxChannel.KISS.Serial.start_link(device: "/dev/ttyFNXnone", reopen_ms: 30)

          uart = :sys.get_state(pid).uart
          kill_helper(uart)

          wait_until(fn ->
            case :sys.get_state(pid).uart do
              nil -> false
              new -> new != uart and Process.alive?(new)
            end
          end)

          GenServer.stop(pid)
        end)

      refute log =~ "FunctionClauseError"
    end

    for {name, opts} <- [
          {"KISS", quote(do: {FluxChannel.KISS.Serial, []})},
          {"6PACK", quote(do: {FluxChannel.SixPack.Serial, []})},
          {"a shared line", quote(do: {FluxChannel.Line, [channels: [0]]})}
        ] do
      test "#{name}: down without reopening at once, then up again" do
        {mod, extra} = unquote(opts)
        {pid, uart} = start(mod, extra)
        wait_until(fn -> :sys.get_state(pid).up end)

        log =
          capture_log(fn ->
            # a long retry: nothing is reopened while the station is stopping
            :sys.replace_state(pid, &%{&1 | reopen_ms: 400})
            Agent.stop(uart, {:shutdown, {:helper_exit, 143}})
            wait_until(fn -> not :sys.get_state(pid).up end)
            assert :sys.get_state(pid).uart == nil
            wait_until(fn -> :sys.get_state(pid).up end)
          end)

        assert Process.alive?(pid)
        assert :sys.get_state(pid).uart != uart
        assert length(Regex.scan(~r/the serial helper ended/, log)) == 1
        GenServer.stop(pid)
      end
    end
  end

  describe "6PACK address assignment" do
    test "0xE8 goes out at once and the reply is tracked" do
      log =
        capture_log(fn ->
          {pid, uart} = start(Serial)
          wait_until(fn -> FakeUART.written(uart) == [<<0xE8>>] end)
          send(pid, :ring_tick)
          wait_until(fn -> length(FakeUART.written(uart)) >= 2 end)
          assert :sys.get_state(pid).ring == :waiting
          send(pid, {:circuits_uart, "x", <<0xE9>>})
          wait_until(fn -> :sys.get_state(pid).ring == :answered end)
          assert :sys.get_state(pid).ring_tncs == 1
          GenServer.stop(pid)
        end)

      assert log =~ "answered the address assignment (1 on the ring)"
    end

    test "no answer for about 4 s warns once; an answer later logs the change" do
      log =
        capture_log(fn ->
          {pid, _uart} = start(Serial)

          :sys.replace_state(
            pid,
            &%{&1 | ring_since: System.monotonic_time(:millisecond) - 5_000}
          )

          send(pid, :ring_tick)
          send(pid, :ring_tick)
          wait_until(fn -> :sys.get_state(pid).ring == :silent end)
          send(pid, {:circuits_uart, "x", <<0xE9>>})
          wait_until(fn -> :sys.get_state(pid).ring == :answered end)
          GenServer.stop(pid)
        end)

      assert length(Regex.scan(~r/no answer to the address assignment/, log)) == 1
      assert log =~ "answered"
    end

    test "after a reconnect the assignment starts again" do
      {pid, uart} = start(Serial)
      wait_until(fn -> FakeUART.written(uart) == [<<0xE8>>] end)
      send(pid, {:circuits_uart, "x", {:error, :eio}})
      wait_until(fn -> FakeUART.written(uart) == [<<0xE8>>, <<0xE8>>] end)
      GenServer.stop(pid)
    end
  end

  describe "modem state is forgotten" do
    defp frames(uart), do: Enum.filter(FakeUART.written(uart), &(byte_size(&1) > 1))

    defp ui do
      %{Frame.ui("hi", 0xF0) | dest: Address.parse("N0BBB"), src: Address.parse("N0CALL")}
      |> Frame.encode()
    end

    defp tx(pid), do: GenServer.cast(pid, {:tx, ui()})

    test "TX works again after an unplug with DCD set" do
      {pid, uart} = start(Serial)
      wait_until(fn -> :sys.get_state(pid).up end)
      send(pid, {:circuits_uart, "x", <<0x88>>})
      tx(pid)
      assert :sys.get_state(pid).tq.ca.dcd
      assert frames(uart) == []
      send(pid, {:circuits_uart, "x", {:error, :eio}})
      wait_until(fn -> :sys.get_state(pid).up end)
      refute :sys.get_state(pid).tq.ca.dcd
      tx(pid)
      wait_until(fn -> frames(uart) != [] end)
      GenServer.stop(pid)
    end

    test "a power cycle with a pending TX resets it" do
      {pid, uart} = start(Serial)
      send(pid, {:circuits_uart, "x", <<0xE9>>})
      tx(pid)
      wait_until(fn -> :sys.get_state(pid).tx_pending == 1 end)
      :sys.replace_state(pid, &%{&1 | ring: :silent})
      send(pid, {:circuits_uart, "x", <<0xE9>>})
      s = :sys.get_state(pid)
      assert s.tx_pending == 0 and not s.tq.ca.ptt
      tx(pid)
      wait_until(fn -> length(frames(uart)) == 2 end)
      GenServer.stop(pid)
    end

    test "no TX done: the count is cleared after the timeout, with one warning" do
      log =
        capture_log(fn ->
          {pid, uart} = start(Serial, tx_timeout_ms: 50)
          tx(pid)
          tx(pid)
          wait_until(fn -> length(frames(uart)) == 2 end)
          wait_until(fn -> :sys.get_state(pid).tx_pending == 0 end)
          refute :sys.get_state(pid).tq.ca.ptt
          tx(pid)
          wait_until(fn -> length(frames(uart)) == 3 end)
          GenServer.stop(pid)
        end)

      assert log =~ "TX done"
    end
  end

  describe "deframer and 0xE9" do
    defp ax25(text) do
      %{Frame.ui(text, 0xF0) | dest: Address.parse("N0BBB"), src: Address.parse("N0CALL")}
      |> Frame.encode()
    end

    test "0xE9 and priority bytes between and inside frames do not disturb them" do
      one = SixPack.frame(ax25("first frame"), priority: false)
      two = SixPack.frame(ax25("second frame"), priority: false)
      mid = div(byte_size(one), 2)
      <<h::binary-size(^mid), t::binary>> = one
      stream = <<0xE9>> <> h <> <<0xE9, 0xA8, 0x88>> <> t <> <<0xE9>> <> two <> <<0xE9>>
      {frames, events, _} = SixPack.deframe_events(SixPack.new(), stream)
      assert length(frames) == 2
      assert Enum.all?(frames, &match?({:ok, _}, FluxNative.sixpack_decode(&1)))
      assert Enum.count(events, &(&1 == {:ring, 1})) == 4
    end
  end

  describe "dropped frames" do
    # 6-bit pack, the inverse of the TNC-side unpack, to build a wire frame with any sum
    defp pack(bytes) do
      n = byte_size(bytes)
      padded = bytes <> <<0, 0>>

      groups =
        for <<b0, b1, b2 <- padded>> do
          [
            b0 &&& 0x3F,
            (b0 >>> 6) <<< 4 ||| (b1 &&& 0x0F),
            (b1 >>> 4) <<< 2 ||| (b2 &&& 0x03),
            b2 >>> 2
          ]
        end

      take = div(n * 4 + 2, 3)
      groups |> List.flatten() |> Enum.take(take) |> :binary.list_to_bin()
    end

    # channel 0; payload TXD :: AX.25; the checksum byte makes the sum `sum`
    defp wire(payload, sum) do
      cs = sum - Enum.sum(:binary.bin_to_list(payload)) &&& 0xFF
      <<0x40>> <> pack(payload <> <<cs>>) <> <<0x40>>
    end

    defp state do
      {:ok, pid} = Serial.start_link(device: "/dev/null", uart_mod: FakeUART)
      s = :sys.get_state(pid)
      GenServer.stop(pid)
      s
    end

    test "the helper builds frames the decoder accepts and rejects as intended" do
      payload = <<5>> <> ax25("hello")
      assert {:ok, {0, ^payload}} = FluxNative.sixpack_decode(wire(payload, 0xFF))
      assert {:error, :bad_checksum} = FluxNative.sixpack_decode(wire(payload, 0xF7))
      assert SixPack.wire_sum(wire(payload, 0xF7)) == 0xF7
      assert SixPack.wire_sum(wire(payload, 0xFF)) == 0xFF
    end

    test "sum 0xF7 is rejected, counted and hinted; the same frame with a good sum is delivered" do
      payload = <<5>> <> ax25("hello")
      s = state()
      now = fn -> System.monotonic_time(:millisecond) end

      log =
        capture_log(fn ->
          s = Serial.on_bytes(s, wire(payload, 0xF7))
          assert s.drops == %{checksum_f7: 1}
          assert FluxChannel.ChannelAccess.heard_count(s.tq.ca, now.()) == 0
          # within a minute: counted, not logged again
          s = Serial.on_bytes(s, wire(payload, 0xF7))
          assert s.drops == %{checksum_f7: 2}
          send(self(), {:s, s})
        end)

      assert length(Regex.scan(~r/dropped undecodable/, log)) == 1
      assert log =~ "not been assigned an address"

      s = Serial.on_bytes(s, wire(payload, 0xFF))
      assert FluxChannel.ChannelAccess.heard_count(s.tq.ca, now.()) == 1
    end

    test "other checksum errors are counted separately, without the hint" do
      payload = <<5>> <> ax25("hello")

      log =
        capture_log(fn -> send(self(), {:s, Serial.on_bytes(state(), wire(payload, 0x10))}) end)

      assert_received {:s, s}
      assert s.drops == %{bad_checksum: 1}
      refute log =~ "address"
    end
  end
end
