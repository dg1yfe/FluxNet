defmodule FluxCore.IP.IdenticalTest do
  @moduledoc "The original's behaviours FluxNet restores only with flexnet_identical (FD-14)."
  use ExUnit.Case, async: true
  alias FluxCore.IP.{Config, Fragment, Packet, VJEncode}

  defp tcp(o) do
    o =
      Map.merge(
        %{id: 1, seq: 1000, ack: 2000, flags: 0x10, win: 512, data: "", urp: 0, csum: 0},
        Map.new(o)
      )

    t =
      <<1024::16, 23::16, o.seq::32, o.ack::32, 5::4, 0::4, o.flags, o.win::16, o.csum::16,
        o.urp::16>>

    h = %{tos: 0, id: o.id, ttl: 64, protocol: 6, src: 0x2C000001, dst: 0x2C000002}
    Packet.build_header(h, <<>>, 40 + byte_size(o.data), true, false, 0) <> t <> o.data
  end

  @drop [drop_retransmissions: true]

  # Pass `first`, then return what the compressor makes of `d` at `now`.
  defp after_first(first, d, opts \\ @drop, now \\ 1_000, on? \\ true) do
    {_, _, tx} = VJEncode.compress(VJEncode.new(), first, on?, 0, [], opts)
    VJEncode.compress(tx, d, on?, now, [], opts)
  end

  describe "the retransmission drop" do
    test "a lower sequence number is dropped, whatever the flags" do
      assert {:drop, _} = after_first(tcp(seq: 1000), tcp(seq: 999, id: 2))
      assert {:drop, _} = after_first(tcp(seq: 1000), tcp(seq: 500, flags: 0x18, id: 2))
    end

    test "same flags, seq, ack and an IP length not above: dropped; window/ID/checksum/payload ignored" do
      first = tcp(data: "abcd")
      assert {:drop, _} = after_first(first, tcp(data: "wxyz", id: 9, win: 9, csum: 7))
      assert {:drop, _} = after_first(first, tcp(data: "ab"))
      # longer, another ack, other flags: passed on
      refute match?({:drop, _}, after_first(first, tcp(data: "abcdef")))
      refute match?({:drop, _}, after_first(first, tcp(ack: 2001, data: "abcd")))
      refute match?({:drop, _}, after_first(first, tcp(flags: 0x18, data: "abcd")))
    end

    test "the ack counts only with ACK, the urgent pointer only with URG" do
      # no ACK: a different ack number does not save it
      assert {:drop, _} = after_first(tcp(flags: 0x02), tcp(flags: 0x02, ack: 5))
      assert {:drop, _} = after_first(tcp(flags: 0x30, urp: 1), tcp(flags: 0x30, urp: 1))
      refute match?({:drop, _}, after_first(tcp(flags: 0x30, urp: 1), tcp(flags: 0x30, urp: 2)))
    end

    test "only within 45 s of the last segment passed on" do
      assert {:drop, _} = after_first(tcp([]), tcp(id: 2), @drop, 45_000)
      refute match?({:drop, _}, after_first(tcp([]), tcp(id: 2), @drop, 45_001))
    end

    test "with VJ off too; the slot is marked for re-sync, its header and window kept" do
      {:drop, tx} = after_first(tcp(seq: 1000), tcp(seq: 900), @drop, 1_000, false)
      [slot] = Map.values(tx.slots)
      assert slot.resync
      assert Packet.parse(slot.hdr) |> elem(2) |> binary_part(4, 4) == <<1000::32>>
      assert slot.fresh == 45_000
      # the next segment: 0x07 with VJ on, 0xCC with it off
      next = tcp(seq: 1001, id: 3, data: "x")
      assert {0x07, _, _} = VJEncode.compress(tx, next, true, 2_000, [], @drop)
      assert {0xCC, _, _} = VJEncode.compress(tx, next, false, 2_000, [], @drop)
    end

    test "a sequence wrap is taken for a retransmission (the 45 s stall)" do
      assert {:drop, _} = after_first(tcp(seq: 0xFFFFFFF0), tcp(seq: 0x10, id: 2))
    end

    test "FluxNet's default never drops" do
      refute match?({:drop, _}, after_first(tcp(seq: 1000), tcp(seq: 999, id: 2), []))
    end
  end

  test "DF cleared only on datagrams whose flags/fragment field is exactly DF" do
    h = %{tos: 0, id: 1, ttl: 64, protocol: 17, src: 1, dst: 2}
    df = Packet.build_header(h, <<>>, 28, true, false, 0) <> <<0::64>>
    {:ok, c, _} = Packet.parse(Packet.clear_df_only(df))
    refute c.df
    assert Packet.checksum(binary_part(Packet.clear_df_only(df), 0, 20)) == 0
    dfmf = Packet.build_header(h, <<>>, 28, true, true, 0) <> <<0::64>>
    assert Packet.clear_df_only(dfmf) == dfmf
    plain = Packet.build_header(h, <<>>, 28, false, false, 0) <> <<0::64>>
    assert Packet.clear_df_only(plain) == plain
  end

  test "copy_all_options: every fragment carries all IP options" do
    # a not-copied option (type 7, record route, 7 bytes) + EOL
    opts = <<7, 7, 4, 0, 0, 0, 0, 0>>
    h = %{tos: 0, id: 5, ttl: 64, protocol: 17, src: 1, dst: 2}
    d = Packet.build_header(h, opts, 28 + 400, false, false, 0) <> :binary.copy("x", 400)
    opts_of = fn f -> f |> Packet.parse() |> elem(1) |> Packet.options() end
    {:ok, [_, f2 | _]} = Fragment.fragment(d, 256)
    assert opts_of.(f2) == <<>>
    {:ok, [_, f2 | _]} = Fragment.fragment(d, 256, copy_all_options: true)
    assert opts_of.(f2) == opts
  end

  test "config: flexnet_identical defaults the MTU to 1500; vc_mode" do
    c = Config.parse(%{"flexnet_identical" => true})
    assert {c.flexnet_identical, c.mtu} == {true, 1500}
    assert Config.parse(%{"flexnet_identical" => true, "mtu" => 256}).mtu == 256
    assert Config.parse(%{}).flexnet_identical == false
    assert Config.parse(%{}).vc_mode == :tcp
    assert Config.parse(%{"vc_all" => true}).vc_mode == :all
    assert Config.parse(%{"vc_mode" => "all_but_udp"}).vc_mode == :all_but_udp
    assert [w] = Config.parse(%{"vc_mode" => "udp"}).warnings
    assert w =~ "vc_mode"
  end
end
