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

    test "opening a nonexistent device fails gracefully" do
      Process.flag(:trap_exit, true)

      assert {:error, {:uart_open, _reason}} =
               Serial.start_link(device: "/dev/tty.fluxnet-6pack-nope")
    end
  end
end
