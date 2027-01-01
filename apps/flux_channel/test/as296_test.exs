defmodule FluxChannel.AS296Test do
  @moduledoc """
  The AS296 channel. The protocol encoding is checked against the Rust side's
  wire layout. The end-to-end tests run the **real `flux_as296` binary** in its
  loopback mode (`FLUX_AS296_FAKE=loopback`: every output report comes back as
  an input report), so a frame goes Elixir KISS-RMNC framing -> Port -> sidecar
  chunking -> fake modem -> sidecar demux -> Port -> KISS deframing -> link.
  They are skipped when the binary is not built (`cargo build --manifest-path
  sidecar/flux_as296/Cargo.toml`; CI builds it first). No real hardware is used.
  """
  use ExUnit.Case
  alias FluxChannel.AS296
  alias FluxChannel.AS296.Protocol
  alias FluxCore.L2.Link

  @exe Path.expand(
         "../../../sidecar/flux_as296/target/debug/flux_as296" <>
           if(match?({:win32, _}, :os.type()), do: ".exe", else: ""),
         __DIR__
       )

  describe "protocol" do
    test "CONFIG has the Rust side's wire layout (msg.rs config_round_trips)" do
      b =
        Protocol.config(
          mode: 3,
          txd9600: 1,
          txd4800: 2,
          txd1200: 3,
          pid: 0x0296,
          own_shim: true
        )

      assert b == <<1, 3, 1, 2, 3, 0x73, 0x55, 0x02, 0x96, 1, 0, 0, 0>>

      assert <<1, _::binary-8, 0, 1, 4::16, "SN01">> =
               Protocol.config(
                 mode: 0,
                 txd9600: 12,
                 txd4800: 16,
                 txd1200: 25,
                 pid: 0x296,
                 usb_serial: "SN01"
               )

      assert <<1, _::binary-8, 2, 2, _::16, "/dev/hidraw0">> =
               Protocol.config(
                 mode: 0,
                 txd9600: 12,
                 txd4800: 16,
                 txd1200: 25,
                 pid: 0x296,
                 hid_path: "/dev/hidraw0",
                 refuse_on_flexnet: true
               )
    end

    test "sidecar messages decode" do
      assert Protocol.decode(<<0x81, 1, 2>>) == {:rx, <<1, 2>>}

      assert Protocol.decode(<<0x82, 5, 4, 0xC0, 0x21, 0, 5, 4, 0, 0, 0xC0>>) ==
               {:status, 5, 4, <<0xC0, 0x21, 0, 5, 4, 0, 0, 0xC0>>}

      assert Protocol.decode(<<0x83, 1, "x">>) == {:device, :up, "x"}
      assert Protocol.decode(<<0x84, 1>>) == {:tx_done, :busy}
      assert Protocol.decode(<<0x85, 1, "w">>) == {:log, :warning, "w"}
    end
  end

  # Port mode "s" unblocks a port whether or not its modem is there.
  describe "transmitter turns without a modem" do
    @tag :capture_log
    test "a frame queued while the helper is missing is not put in flight" do
      {:ok, ch} = AS296.start_link(executable: "/nonexistent/flux_as296", txd9600: 0)
      AS296.send_frame(ch, ui_frame())
      send(ch, {:turn_blocked, true})
      Process.sleep(300)
      send(ch, {:turn_blocked, false})
      assert %{queued: 1} = AS296.info(ch)
      assert :sys.get_state(ch).tq.in_flight == nil
    end
  end

  describe "end to end through the sidecar's loopback fake" do
    unless File.exists?(@exe), do: @describetag(skip: "flux_as296 not built (#{@exe})")

    defp start(opts \\ []) do
      {:ok, ch} =
        AS296.start_link(
          Keyword.merge([executable: @exe, env: [{"FLUX_AS296_FAKE", "loopback"}]], opts)
        )

      wait_until(fn -> AS296.info(ch).device == :up end)
      ch
    end

    defp wait_until(f, n \\ 100) do
      cond do
        f.() -> :ok
        n == 0 -> flunk("condition not met")
        true -> Process.sleep(20) && wait_until(f, n - 1)
      end
    end

    @tag :tmp_dir
    @tag :capture_log
    test "a frame queued while the helper is missing goes out once it is back", %{tmp_dir: dir} do
      exe = Path.join(dir, Path.basename(@exe))

      {:ok, ch} =
        AS296.start_link(
          executable: exe,
          env: [{"FLUX_AS296_FAKE", "loopback"}],
          duplex: true,
          txd9600: 0,
          retry: [first_ms: 500, max_ms: 500]
        )

      :ok = FluxChannel.Monitor.subscribe(ch)
      AS296.send_frame(ch, ui_frame())
      # past the retry timer of the failed start
      Process.sleep(100)
      send(ch, {:turn_blocked, false})
      assert %{queued: 1} = AS296.info(ch)
      # nothing went out: there is no modem yet
      refute_receive {:ax25_monitor_tx, _}, 50

      # put there in one step, so a half-copied program is never started
      File.cp!(@exe, exe <> ".new")
      File.chmod!(exe <> ".new", 0o755)
      File.rename!(exe <> ".new", exe)

      assert_receive {:ax25_monitor_tx, _}, 3_000
      wait_until(fn -> AS296.info(ch).queued == 0 end)
    end

    test "the device comes up and its status report arrives" do
      ch = start()
      wait_until(fn -> AS296.info(ch).fw_version == 0xFE end)
      assert %{device: :up, mode: 0, dcd: false, ptt: false, busy: false} = AS296.info(ch)
    end

    test "a connected-mode QSO over one looped-back modem" do
      # Both ends share one looped-back channel, so FlexNet's half-duplex
      # backoff (base wait ~1.4 s per burst at 9k6 once stations are heard)
      # would only slow the test: run it duplex with TX delay 0 (100 ms backoff).
      ch = start(duplex: true, txd9600: 0)
      me = self()

      link = fn local, remote ->
        {:ok, l} =
          Link.start_link(
            local: local,
            remote: remote,
            owner: me,
            tx: fn bytes -> AS296.send_frame(ch, bytes) end,
            t1: 3_000,
            n2: 6
          )

        :ok = AS296.attach(ch, local, remote, l)
        l
      end

      la = link.("AAA-1", "BBB-2")
      lb = link.("BBB-2", "AAA-1")

      Link.connect(la)
      assert_receive {:l2, ^la, :connected}, 3_000
      assert_receive {:l2, ^lb, :connected}, 3_000

      # Longer than one 8-byte report, with bytes that need KISS escaping.
      text = "CQ de AAA via AS296 " <> <<0xC0, 0xDB>> <> String.duplicate("x", 100)
      Link.send_data(la, text)
      assert_receive {:l2, ^lb, {:data, ^text}}, 3_000

      Link.disconnect(la)
      assert_receive {:l2, ^la, {:disconnected, _}}, 3_000
    end

    test "DCD holds TX until it clears; POCSAG modes do not transmit" do
      ch = start(txd9600: 0)
      :ok = FluxChannel.Monitor.subscribe(ch)
      %{port: port} = :sys.get_state(ch)
      raw = <<0xC0, 0x21, 0, 0xFE, 0x04, 0, 0, 0xC0>>
      send(ch, {port, {:data, <<0x82, 0xFE, 0x04>> <> raw}})
      wait_until(fn -> AS296.info(ch).dcd end)

      frame = ui_frame()
      AS296.send_frame(ch, frame)
      refute_receive {:ax25_monitor_tx, _}, 200
      assert AS296.info(ch).queued == 1

      send(ch, {port, {:data, <<0x82, 0xFE, 0x00, 0xC0, 0x21, 0, 0xFE, 0, 0, 0, 0xC0>>}})
      assert_receive {:ax25_monitor_tx, _}, 1_000
      # The loopback returns it: heard as well.
      assert_receive {:ax25_monitor, _}, 1_000

      pocsag = start(mode: 5)
      :ok = FluxChannel.Monitor.subscribe(pocsag)
      AS296.send_frame(pocsag, frame)
      refute_receive {:ax25_monitor_tx, _}, 200
    end

    defp status(ch, st) do
      %{port: port} = :sys.get_state(ch)
      raw = <<0xC0, 0x21, 0, 0xFE, st, 0, 0, 0xC0>>
      send(ch, {port, {:data, <<0x82, 0xFE, st>> <> raw}})
    end

    defp rx(ch, bytes) do
      %{port: port} = :sys.get_state(ch)
      send(ch, {port, {:data, <<0x81>> <> bytes}})
    end

    test "IN padding other than C0, and junk after a frame, are tolerated" do
      ch = start()
      :ok = FluxChannel.Monitor.subscribe(ch)
      kiss = FluxChannel.KISS.frame(ui_frame(), :rmnc)
      # Frame 1 padded with 00, frame 2 with FF, then junk before frame 3's
      # opening C0. Each frame starts with its own C0 20.
      rx(ch, kiss <> <<0, 0, 0>>)
      rx(ch, kiss <> <<0xFF, 0xFF>>)
      rx(ch, <<0x55, 0xAA>> <> kiss <> <<0xC0, 0xC0>>)
      for _ <- 1..3, do: assert_receive({:ax25_monitor, _}, 1_000)
      refute_receive {:ax25_monitor, _}, 100
    end

    test "a DCD that no status report confirms stops holding TX after status_stale_ms" do
      ch = start(txd9600: 0, status_stale_ms: 300, status_check_ms: 50)
      :ok = FluxChannel.Monitor.subscribe(ch)
      status(ch, 0x04)
      wait_until(fn -> AS296.info(ch).dcd end)
      AS296.send_frame(ch, ui_frame())
      refute_receive {:ax25_monitor_tx, _}, 150
      assert_receive {:ax25_monitor_tx, _}, 1_000
      refute AS296.info(ch).dcd
    end

    test "a not-ready bit holds TX at most busy_hold_ms, even with fresh status reports" do
      ch = start(txd9600: 0, busy_hold_ms: 300, status_check_ms: 50)
      :ok = FluxChannel.Monitor.subscribe(ch)
      status(ch, 0x02)
      wait_until(fn -> AS296.info(ch).busy end)
      AS296.send_frame(ch, ui_frame())
      status(ch, 0x02)
      refute_receive {:ax25_monitor_tx, _}, 150
      status(ch, 0x02)
      assert_receive {:ax25_monitor_tx, _}, 1_000
    end

    test "the status bits reach channel access as DCD and PTT (own carrier)" do
      ch = start(txd9600: 0)
      status(ch, 0x0C)
      wait_until(fn -> AS296.info(ch).ptt end)
      ca = :sys.get_state(ch).tq.ca
      # DCD with PTT during our burst is ours: the gate does not abandon it
      # (FluxChannel.ChannelAccessTest, "foreign carrier during our burst").
      assert ca.dcd and ca.ptt

      assert {:wait, _, ca2} =
               FluxChannel.ChannelAccess.permit(FluxChannel.ChannelAccess.sent(ca, 10), 0, 0)

      assert ca2.in_burst
    end

    test "the sidecar exits when the channel stops (stdin EOF)" do
      Process.flag(:trap_exit, true)
      ch = start()
      %{port: port} = :sys.get_state(ch)
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      GenServer.stop(ch)
      wait_until(fn -> not alive?(os_pid) end)
    end
  end

  defp ui_frame do
    alias FluxCore.AX25.{Address, Frame}

    %Frame{Frame.ui("hello") | dest: Address.parse("CQ"), src: Address.parse("AAA-1")}
    |> Frame.encode()
  end

  defp alive?(os_pid) do
    case :os.type() do
      {:win32, _} ->
        {out, _} = System.cmd("tasklist", ["/FI", "PID eq #{os_pid}"])
        String.contains?(out, "#{os_pid}")

      _ ->
        {_, rc} = System.cmd("kill", ["-0", "#{os_pid}"], stderr_to_stdout: true)
        rc == 0
    end
  end
end
