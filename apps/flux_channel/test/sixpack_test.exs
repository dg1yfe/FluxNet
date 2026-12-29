defmodule FluxChannel.SixPackTest do
  @moduledoc """
  6PACK codec + deframer round-trips (the serial datapath without hardware), and
  a serial-transport smoke test. A full 6PACK loopback needs a real TNC or a PTY;
  here we prove the framing pipeline end to end and the open-failure path.
  """
  use ExUnit.Case, async: true
  alias FluxChannel.SixPack
  alias FluxChannel.SixPack.Serial
  alias FluxCore.AX25.{Address, Frame}

  defp ax25(dest, src, text) do
    %{Frame.ui(text, 0xF0) | dest: Address.parse(dest), src: Address.parse(src)}
    |> Frame.encode()
  end

  # Feed a byte stream to the deframer split at every possible size to prove
  # partial reads are handled; collect the decoded AX.25 payloads.
  defp deframe_in_chunks(stream, chunk) do
    {frames, _st} =
      stream
      |> chunk_binary(chunk)
      |> Enum.flat_map_reduce(SixPack.new(), fn bytes, st ->
        {fs, st} = SixPack.deframe(st, bytes)
        {fs, st}
      end)

    Enum.map(frames, fn wire ->
      {:ok, {ch, <<_txd, ax25::binary>>}} = FluxNative.sixpack_decode(wire)
      {ch, ax25}
    end)
  end

  defp chunk_binary(<<>>, _n), do: []
  defp chunk_binary(bin, n) when byte_size(bin) <= n, do: [bin]

  defp chunk_binary(bin, n) do
    <<head::binary-size(^n), rest::binary>> = bin
    [head | chunk_binary(rest, n)]
  end

  test "two packets round-trip through the deframer regardless of read boundaries" do
    f1 = ax25("DEST-1", "SRC-1", "hello over 6pack")
    f2 = ax25("DEST-2", "SRC-2", "second frame, longer payload to span groups")

    stream =
      SixPack.frame(f1, channel: 0, txd: 8) <> SixPack.frame(f2, channel: 3, txd: 8)

    for chunk <- 1..byte_size(stream) do
      assert deframe_in_chunks(stream, chunk) == [{0, f1}, {3, f2}]
    end
  end

  test "priority/control bytes between packets are skipped" do
    f = ax25("DEST-1", "SRC-1", "with priority byte")
    # frame/2 defaults to emitting the leading priority (PTT) byte
    stream = SixPack.frame(f, channel: 0)
    assert [{0, ^f}] = deframe_in_chunks(stream, byte_size(stream))

    # extra control noise (a stray LED 0x60 and overrun 0x50) is ignored
    noisy = <<0x60>> <> stream <> <<0x50>> <> SixPack.frame(f, channel: 0, priority: false)
    assert [{0, ^f}, {0, ^f}] = deframe_in_chunks(noisy, 7)
  end

  test "a corrupted packet is dropped, later packets still decode" do
    good = SixPack.frame(ax25("DEST-1", "SRC-1", "good"), channel: 0, priority: false)
    f2 = ax25("DEST-2", "SRC-2", "also good")
    good2 = SixPack.frame(f2, channel: 0, priority: false)

    # flip a data bit in the first packet's body -> checksum fails, it is dropped
    mid = div(byte_size(good), 2)
    <<a::binary-size(^mid), b, rest::binary>> = good
    bad = <<a::binary, Bitwise.bxor(b, 1), rest::binary>>

    {frames, _} = SixPack.deframe(SixPack.new(), bad <> good2)
    decoded = Enum.map(frames, &FluxNative.sixpack_decode/1)
    assert Enum.any?(decoded, &match?({:error, _}, &1))
    # txd defaults to 0, so the surviving packet's payload is <<0>> <> f2
    assert {:ok, {0, <<0, payload2::binary>>}} = List.last(decoded)
    assert payload2 == f2
  end

  describe "serial transport" do
    test "Circuits.UART.enumerate/0 is available" do
      assert is_map(Circuits.UART.enumerate())
    end

    test "a nonexistent device leaves the channel up and down, not crashed" do
      {:ok, pid} = Serial.start_link(device: "/dev/tty.fluxnet-6pack-nope")
      assert %{up: false} = :sys.get_state(pid)
      GenServer.stop(pid)
    end
  end

  describe "priority bytes and channel access" do
    test "deframe_events reports 10xy zccc priority bytes, and frames still decode" do
      f = ax25("N0BBB", "N0AAA", "hi")
      # z (DCD) + y (RX announced) on channel 0, then the packet, then x (TX done) on channel 2.
      stream = <<0x98>> <> SixPack.frame(f, priority: false) <> <<0xA2>>
      {[wire], events, _} = SixPack.deframe_events(SixPack.new(), stream)
      assert events == [{:priority, 0, false, true, true}, {:priority, 2, true, false, false}]
      assert {:ok, {0, <<0, ^f::binary>>}} = FluxNative.sixpack_decode(wire)
    end

    test "TXD above 0xFB is clamped (0xFC..0xFF are reserved)" do
      f = ax25("N0BBB", "N0AAA", "x")
      {[wire], _} = SixPack.deframe(SixPack.new(), SixPack.frame(f, txd: 0xFF, priority: false))
      assert {:ok, {0, <<0xFB, _::binary>>}} = FluxNative.sixpack_decode(wire)
    end

    defp rx_state do
      %{
        uart: nil,
        parser: SixPack.new(),
        channel: 0,
        txd: 5,
        routes: %{},
        tq: FluxChannel.TxQueue.new(txd: 5, baud: 1200),
        dcd: false,
        tx_pending: 0,
        rx_announced: 0,
        rx_timer: nil,
        tx_timer: nil,
        tx_timeout_ms: 20_000,
        device: "/dev/ttyTEST",
        ring: :waiting,
        ring_tncs: nil,
        ring_since: 0,
        ring_reply_at: nil,
        ring_timer: nil,
        line: nil,
        ignored: %{},
        drops: %{},
        drops_pending: %{},
        drop_logged_at: nil
      }
    end

    test "DCD and RX-announced from the TNC reach the gate; a received frame consumes the announcement" do
      s = Serial.on_bytes(rx_state(), <<0x88>>)
      assert s.tq.ca.dcd and not s.tq.ca.rx_announced
      s = Serial.on_bytes(s, <<0x90>>)
      refute s.tq.ca.dcd
      assert s.tq.ca.rx_announced and s.rx_announced == 1
      s = Serial.on_bytes(s, SixPack.frame(ax25("N0BBB", "N0AAA", "x"), priority: false))
      assert s.rx_announced == 0 and not s.tq.ca.rx_announced

      assert FluxChannel.ChannelAccess.heard_count(s.tq.ca, System.monotonic_time(:millisecond)) ==
               1

      # Other channels' priority bytes are ignored.
      assert Serial.on_bytes(rx_state(), <<0x8B>>).tq.ca.dcd == false
    end

    test "frames with TXD 0xFC..0xFF (TNC status/init records) are dropped, not decoded as AX.25" do
      f = ax25("N0BBB", "N0AAA", "a frame long enough to decode")
      now = fn -> System.monotonic_time(:millisecond) end
      status = FluxNative.sixpack_encode(0, <<0xFF>> <> f)
      s = Serial.on_bytes(rx_state(), status)
      assert FluxChannel.ChannelAccess.heard_count(s.tq.ca, now.()) == 0
      data = FluxNative.sixpack_encode(0, <<0xFB>> <> f)
      s = Serial.on_bytes(rx_state(), data)
      assert FluxChannel.ChannelAccess.heard_count(s.tq.ca, now.()) == 1
    end

    test "valid packets from another ring channel neither dispatch nor consume our RX announcement" do
      :ok = FluxChannel.Monitor.subscribe(self())
      f = ax25("N0BBB", "N0AAA", "selected radio")
      foreign = ax25("N0BBB", "N0CCC", "other radio")

      for selected <- [0, 1] do
        other = 1 - selected
        s = %{rx_state() | channel: selected}
        s = Serial.on_bytes(s, <<0x90 + selected>>)

        foreign_wire = SixPack.frame(foreign, channel: other, priority: false)
        s = Serial.on_bytes(s, <<0x90 + other>> <> foreign_wire)
        assert s.rx_announced == 1
        assert s.tq.ca.rx_announced
        assert s.drops == %{}
        refute_received {:ax25_monitor, _}

        status = FluxNative.sixpack_encode(other, <<0xFF>> <> foreign)
        s = Serial.on_bytes(s, status)
        assert s.rx_announced == 1
        assert s.drops == %{}
        refute_received {:ax25_monitor, _}

        <<sof, symbol, rest::binary>> = foreign_wire
        corrupt = <<sof, Bitwise.bxor(symbol, 1), rest::binary>>
        s = Serial.on_bytes(s, corrupt)
        assert s.drops == %{bad_checksum: 1}
        assert s.rx_announced == 1
        refute_received {:ax25_monitor, _}

        s = Serial.on_bytes(s, SixPack.frame(f, channel: selected, priority: false))
        assert s.rx_announced == 0
        refute s.tq.ca.rx_announced
        assert_received {:ax25_monitor, frame}
        assert Frame.encode(frame) == f
        refute_received {:ax25_monitor, _}
      end
    end

    test "a checksum-only packet is counted as a malformed frame" do
      wire = FluxNative.sixpack_encode(0, <<>>)
      s = Serial.on_bytes(rx_state(), wire)
      assert s.drops == %{bad_frame: 1}
    end

    test "the slot is the port's TX delay and the scale comes from the on-air baud" do
      ca = rx_state().tq.ca
      assert {ca.slot_ms, ca.scale} == {50, 512}
    end
  end
end
