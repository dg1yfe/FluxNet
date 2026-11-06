defmodule FluxCore.IP.VJEncodeTest do
  use ExUnit.Case, async: true
  import Bitwise
  alias FluxCore.IP.{Packet, VJ, VJEncode}

  @host 0x2C000001

  # IP src -> 44.0.0.2, TCP sport -> 23, 20-byte headers unless options given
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
          src: @host,
          topts: <<>>,
          ttl: 64,
          df: true
        },
        Map.new(o)
      )

    doff = 5 + div(byte_size(o.topts), 4)

    t =
      <<o.sport::16, 23::16, o.seq::32, o.ack::32, doff::4, 0::4, o.flags, o.win::16, o.csum::16,
        o.urp::16>> <> o.topts

    h = %{tos: 0, id: o.id, ttl: o.ttl, protocol: 6, src: o.src, dst: 0x2C000002}

    Packet.build_header(h, <<>>, 20 + byte_size(t) + byte_size(o.data), o.df, false, 0) <>
      t <> o.data
  end

  defp cmp(tx, d, on? \\ true, now \\ 0, own \\ []), do: VJEncode.compress(tx, d, on?, now, own)

  # Each through the compressor and the decompressor; every one must come back.
  defp roundtrip(dgrams, on? \\ true) do
    {pids, _, _} =
      Enum.reduce(dgrams, {[], VJEncode.new(), VJ.new()}, fn d, {pids, tx, rx} ->
        {pid, bytes, tx} = cmp(tx, d, on?)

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

  # {datagram, VJ on?, now} steps through one compressor: the PIDs.
  defp pids(steps) do
    {ps, _} =
      Enum.map_reduce(steps, VJEncode.new(), fn {d, on, now}, tx ->
        {pid, _, tx} = cmp(tx, d, on, now)
        {pid, tx}
      end)

    ps
  end

  test "1: not TCP, shorter than 40 bytes or a fragment: 0xCC, no slot touched" do
    udp =
      Packet.build_header(
        %{tos: 0, id: 1, ttl: 64, protocol: 17, src: 1, dst: 2},
        <<>>,
        28,
        false,
        false,
        0
      ) <>
        <<0::64>>

    frag =
      Packet.build_header(
        %{tos: 0, id: 1, ttl: 64, protocol: 6, src: 1, dst: 2},
        <<>>,
        48,
        false,
        true,
        0
      ) <>
        <<0::224>>

    for d <- [udp, frag] do
      assert {0xCC, ^d, %VJEncode{slots: s}} = cmp(VJEncode.new(), d)
      assert s == %{}
    end
  end

  test "2: slots are kept with VJ off and for non-ACK-class segments; switching on re-syncs with 0x07" do
    {0xCC, _, tx} = cmp(VJEncode.new(), tcp(flags: 0x02), true)
    assert [%{resync: true, hdr: h}] = Map.values(tx.slots)
    assert is_binary(h)
    {0xCC, _, tx} = cmp(tx, tcp(id: 2, seq: 1001), false)
    {0xCC, _, tx} = cmp(tx, tcp(id: 3, seq: 1001, data: "x"), false)
    assert map_size(tx.slots) == 1
    # VJ on now: the marked slot goes uncompressed once, then compresses
    {0x07, _, tx} = cmp(tx, tcp(id: 4, seq: 1002, data: "y"), true)
    {0x06, _, _} = cmp(tx, tcp(id: 5, seq: 1003, data: "z"), true)
  end

  test "2: the gate as a whole: SYN/FIN/RST or VJ off go 0xCC" do
    assert roundtrip([tcp(flags: 0x02), tcp(flags: 0x11), tcp(flags: 0x14)]) == [0xCC, 0xCC, 0xCC]
    assert roundtrip([tcp([]), tcp(seq: 1010, id: 2)], false) == [0xCC, 0xCC]
  end

  test "lookup: every lookup refreshes the 300 s expiry; an expired slot counts as new" do
    a = tcp([])
    b = tcp(id: 2, seq: 1000, data: "1")
    c = tcp(id: 3, seq: 1001, data: "2")
    assert pids([{a, true, 0}, {b, true, 200_000}, {c, true, 400_000}]) == [0x07, 0x06, 0x06]
    assert pids([{a, true, 0}, {b, true, 300_001}]) == [0x07, 0x07]
  end

  test "3: header shape: a TTL or option change goes 0x07; a DF change alone does not" do
    assert roundtrip([tcp([]), tcp(id: 2, seq: 1001, ttl: 63)]) == [0x07, 0x07]
    assert roundtrip([tcp([]), tcp(id: 2, seq: 1001, topts: <<1, 1, 1, 1>>)]) == [0x07, 0x07]
    {0x07, _, tx} = cmp(VJEncode.new(), tcp(data: "a"))
    assert {0x06, _, _} = cmp(tx, tcp(id: 2, seq: 1001, data: "b", df: false))
  end

  test "deltas compress; SPECIAL_D is 0x0F (seq += last data) and SPECIAL_I is 0x0B (seq and ack)" do
    pids =
      roundtrip([
        tcp(data: "0123456789"),
        tcp(id: 2, seq: 1010, data: "abcde"),
        tcp(id: 3, seq: 1015, ack: 2005, data: "xyz"),
        # window, ack, PUSH, an IP-ID jump (the source is not the host's here)
        tcp(id: 9, seq: 1018, ack: 2600, win: 1024, flags: 0x18, data: "p"),
        tcp(id: 10, seq: 1019, ack: 2600, win: 1024, flags: 0x30, urp: 1, data: "u"),
        # big ack delta (> 255, < 65536); the urgent pointer stays
        tcp(id: 11, seq: 1020, ack: 40_000, win: 1024, urp: 1, data: "v")
      ])

    assert pids == [0x07, 0x06, 0x06, 0x06, 0x06, 0x06]

    {0x07, _, tx} = cmp(VJEncode.new(), tcp(data: "0123456789"))
    {0x06, <<0x0F, _::binary>>, tx} = cmp(tx, tcp(id: 2, seq: 1010, data: "abcde"))
    {0x06, <<0x0B, _::binary>>, _} = cmp(tx, tcp(id: 3, seq: 1015, ack: 2005, data: "xyz"))
  end

  test "5: the encoder's own uncompressed cases go 0x07 and clear the re-sync mark" do
    # nothing changed, an ack jump over 65535, an urgent pointer change without URG
    assert roundtrip([tcp(data: "a"), tcp(data: "a")]) == [0x07, 0x07]
    assert roundtrip([tcp([]), tcp(id: 2, ack: 2000 + 70_000)]) == [0x07, 0x07]
    assert roundtrip([tcp([]), tcp(id: 2, seq: 1001, urp: 5)]) == [0x07, 0x07]
    {0x07, _, tx} = cmp(VJEncode.new(), tcp(data: "a"))
    {0x07, _, tx} = cmp(tx, tcp(data: "a"))
    assert [%{resync: false}] = Map.values(tx.slots)
  end

  test "a known connection sent as 0xCC is re-synced with 0x07" do
    assert roundtrip([
             tcp([]),
             tcp(id: 2, seq: 1001, flags: 0x11),
             tcp(id: 3, seq: 1002, data: "x")
           ]) == [0x07, 0xCC, 0x07]
  end

  test "4: no IP-ID delta when the source is the host's own address" do
    {0x07, _, tx} = cmp(VJEncode.new(), tcp(data: "a"), true, 0, [@host])
    {0x06, <<c, _::binary>>, _} = cmp(tx, tcp(id: 50, seq: 1001, data: "b"), true, 0, [@host])
    assert (c &&& 0x20) == 0
    {0x06, <<c, _::binary>>, _} = cmp(tx, tcp(id: 50, seq: 1001, data: "b"), true, 0, [])
    assert (c &&& 0x20) != 0
  end

  test "C bit: set when the slot is not the last one looked up (also after a 0xCC of another)" do
    {0x07, _, tx} = cmp(VJEncode.new(), tcp(data: "a"))
    {0x06, <<c, _::binary>>, tx} = cmp(tx, tcp(id: 2, seq: 1001, data: "b"))
    assert (c &&& 0x40) == 0
    # connection B, sent as plain IP (a SYN): it is looked up all the same
    {0xCC, _, tx} = cmp(tx, tcp(sport: 2000, flags: 0x02))
    {0x06, <<c, 0, _::binary>>, _} = cmp(tx, tcp(id: 3, seq: 1002, data: "c"))
    assert (c &&& 0x40) != 0
  end

  test "16 slots; a 17th connection reuses the least recently used" do
    {tx, slots} =
      Enum.reduce(1..17, {VJEncode.new(), []}, fn p, {tx, acc} ->
        {0x07, <<_::binary-9, slot, _::binary>>, tx} = cmp(tx, tcp(sport: p))
        {tx, acc ++ [slot]}
      end)

    assert Enum.take(slots, 16) == Enum.to_list(0..15)
    assert List.last(slots) == 0
    {pid, _, _} = cmp(tx, tcp(sport: 1, id: 2, seq: 1001, data: "z"))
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
