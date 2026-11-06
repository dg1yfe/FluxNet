defmodule FluxCore.IP.VJEncodeTest do
  use ExUnit.Case, async: true
  alias FluxCore.IP.{Packet, VJ, VJEncode}

  # IP src -> dst, TCP sport -> 23, 20-byte headers unless opts given
  defp tcp(o) do
    o =
      Map.merge(
        %{
          id: 1,
          seq: 1000,
          ack: 2000,
          flags: 0x10,
          win: 512,
          data: "",
          urp: 0,
          csum: 0x1234,
          sport: 1024,
          src: 0x2C000001,
          topts: <<>>,
          ttl: 64
        },
        Map.new(o)
      )

    doff = 5 + div(byte_size(o.topts), 4)

    t =
      <<o.sport::16, 23::16, o.seq::32, o.ack::32, doff::4, 0::4, o.flags, o.win::16, o.csum::16,
        o.urp::16>> <> o.topts

    h = %{tos: 0, id: o.id, ttl: o.ttl, protocol: 6, src: o.src, dst: 0x2C000002}

    Packet.build_header(h, <<>>, 20 + byte_size(t) + byte_size(o.data), true, false, 0) <>
      t <> o.data
  end

  # Send each through the compressor and the decompressor; every one must come back.
  defp roundtrip(dgrams, on? \\ true) do
    {pids, _, _} =
      Enum.reduce(dgrams, {[], VJEncode.new(), VJ.new()}, fn d, {pids, tx, rx} ->
        {pid, bytes, tx} = VJEncode.compress(tx, d, on?)

        {got, rx} =
          case pid do
            0xCC -> {bytes, rx}
            0x07 -> ok(VJ.uncompressed(rx, bytes))
            0x06 -> ok(VJ.compressed(rx, bytes))
          end

        assert got == d, "pid #{pid}: #{inspect(bytes)}"
        {pids ++ [pid], tx, rx}
      end)

    pids
  end

  defp ok({:ok, d, rx}), do: {d, rx}

  test "the gate: not TCP, short, fragment, SYN/FIN/RST, or off: as plain IP" do
    udp =
      Packet.build_header(
        %{tos: 0, id: 1, ttl: 64, protocol: 17, src: 1, dst: 2},
        <<>>,
        28,
        false,
        false,
        0
      ) <> <<0::64>>

    assert {0xCC, ^udp, _} = VJEncode.compress(VJEncode.new(), udp, true)
    assert roundtrip([tcp(flags: 0x02), tcp(flags: 0x11), tcp(flags: 0x14)]) == [0xCC, 0xCC, 0xCC]
    assert roundtrip([tcp([]), tcp(seq: 1010, id: 2)], false) == [0xCC, 0xCC]
  end

  test "a new connection goes uncompressed, then deltas compress" do
    pids =
      roundtrip([
        tcp(data: "0123456789"),
        # seq + 10 = the last data length, nothing else: SPECIAL_D
        tcp(id: 2, seq: 1010, data: "abcde"),
        # seq and ack both + 5: SPECIAL_I
        tcp(id: 3, seq: 1015, ack: 2005, data: "xyz"),
        # window, ack, PUSH, an IP-ID jump
        tcp(id: 9, seq: 1018, ack: 2600, win: 1024, flags: 0x18, data: "p"),
        # urgent data
        tcp(id: 10, seq: 1019, ack: 2600, win: 1024, flags: 0x30, urp: 1, data: "u"),
        # big ack delta (> 255, < 65536); the urgent pointer stays (a change without URG
        # would go uncompressed)
        tcp(id: 11, seq: 1020, ack: 40_000, win: 1024, urp: 1, data: "v")
      ])

    assert pids == [0x07, 0x06, 0x06, 0x06, 0x06, 0x06]
  end

  test "RFC 1144's uncompressed cases: nothing changed, an ack jump over 65535, shape changes" do
    assert roundtrip([tcp(data: "a"), tcp(data: "a")]) == [0x07, 0x07]
    assert roundtrip([tcp([]), tcp(id: 2, ack: 2000 + 70_000)]) == [0x07, 0x07]
    assert roundtrip([tcp([]), tcp(id: 2, seq: 1001, ttl: 63)]) == [0x07, 0x07]
    assert roundtrip([tcp([]), tcp(id: 2, seq: 1001, topts: <<1, 1, 1, 1>>)]) == [0x07, 0x07]
    # an urgent pointer that changes without URG
    assert roundtrip([tcp([]), tcp(id: 2, seq: 1001, urp: 5)]) == [0x07, 0x07]
  end

  test "data after a pure ACK compresses; the slot is named only when it changes" do
    {0x07, _, tx} = VJEncode.compress(VJEncode.new(), tcp([]), true)
    {0x06, <<c, _::binary>>, tx} = VJEncode.compress(tx, tcp(id: 2, data: "hi"), true)
    # C clear: the same slot as the last one sent
    assert Bitwise.band(c, 0x40) == 0
    {0x07, _, tx} = VJEncode.compress(tx, tcp(sport: 2000), true)
    {0x06, <<c, 0, _::binary>>, _} = VJEncode.compress(tx, tcp(id: 3, seq: 1001, data: "x"), true)
    # back on slot 0 after slot 1: C set and the slot follows
    assert Bitwise.band(c, 0x40) != 0
  end

  test "a known connection sent as plain IP is re-synced with an uncompressed packet" do
    assert roundtrip([
             tcp([]),
             tcp(id: 2, seq: 1001, flags: 0x11),
             tcp(id: 3, seq: 1002, data: "x")
           ]) ==
             [0x07, 0xCC, 0x07]
  end

  test "16 slots; a 17th connection reuses the least recently used" do
    conns = for p <- 1..17, do: tcp(sport: p)

    {tx, slots} =
      Enum.reduce(conns, {VJEncode.new(), []}, fn d, {tx, acc} ->
        {0x07, <<_::binary-9, slot, _::binary>>, tx} = VJEncode.compress(tx, d, true)
        {tx, acc ++ [slot]}
      end)

    assert Enum.take(slots, 16) == Enum.to_list(0..15)
    assert List.last(slots) == 0
    # connection 1 lost its slot: uncompressed again
    {pid, _, _} = VJEncode.compress(tx, tcp(sport: 1, id: 2, seq: 1001, data: "z"), true)
    assert pid == 0x07
  end

  test "a long random stream of one connection round-trips" do
    :rand.seed(:exsss, {1, 2, 3})

    {dgrams, _} =
      Enum.map_reduce(1..300, %{id: 1, seq: 1000, ack: 2000, win: 512}, fn _, st ->
        data = :binary.copy("d", :rand.uniform(40) - 1)

        st = %{
          st
          | id: rem(st.id + Enum.random([1, 1, 1, 2, 300]), 65536),
            ack: rem(st.ack + Enum.random([0, 0, 1, 100, 1000]), 4_294_967_296),
            win: rem(st.win + Enum.random([0, 0, 0, 1, 7]), 65536)
        }

        flags = Enum.random([0x10, 0x10, 0x18])
        d = tcp(id: st.id, seq: st.seq, ack: st.ack, win: st.win, flags: flags, data: data)
        {d, %{st | seq: rem(st.seq + byte_size(data), 4_294_967_296)}}
      end)

    pids = roundtrip(dgrams)
    assert Enum.count(pids, &(&1 == 0x06)) > 200
  end
end
