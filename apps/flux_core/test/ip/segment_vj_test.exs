defmodule FluxCore.IP.SegmentVJTest do
  use ExUnit.Case, async: true
  alias FluxCore.IP.{Packet, Segment, VJ}

  describe "PID 0x08 segmentation (the original's even split)" do
    test "up to 256 bytes: one field under the datagram's own PID" do
      for l <- [1, 255, 256] do
        d = :binary.copy("a", l)
        assert Segment.segment(d, 0xCC) == [{0xCC, d}]
      end
    end

    test "sizes: n = L div 255 + 1, first floor(L/n), continuations ceil(left/r)" do
      shape = fn l ->
        Segment.segment(:binary.copy("b", l), 0xCC) |> Enum.map(fn {0x08, f} -> byte_size(f) end)
      end

      assert shape.(257) == [130, 130]
      assert shape.(510) == [172, 171, 171]
      assert shape.(1500) == [252, 251, 251, 251, 251, 251]
      assert Enum.all?(shape.(1515), &(&1 <= 256))
    end

    test "header bytes: 0x80|(n-1) + inner PID, then the count of segments still to come" do
      [{8, <<h1, pid, _::binary>>} | rest] = Segment.segment(:binary.copy("c", 510), 0x06)
      assert {h1, pid} == {0x82, 0x06}
      assert Enum.map(rest, fn {8, <<h, _::binary>>} -> h end) == [1, 0]
    end

    test "round trip through reassembly, for many lengths" do
      for l <- [257, 300, 509, 510, 511, 765, 1000, 1500, 1515] do
        d = for i <- 1..l, into: <<>>, do: <<rem(i * 7, 256)>>

        {result, _} =
          Segment.segment(d, 0xCC)
          |> Enum.reduce({nil, Segment.new_rx()}, fn {8, f}, {_, st} ->
            case Segment.rx(st, f, 0) do
              {:done, pid, data, st} -> {{pid, data}, st}
              {:more, st} -> {nil, st}
            end
          end)

        assert result == {0xCC, d}, "length #{l}"
      end
    end

    test "out of sequence or too long: dropped; a first segment restarts" do
      [{8, f1}, {8, _f2}, {8, f3}] = Segment.segment(:binary.copy("d", 600), 0xCC)
      {:more, st} = Segment.rx(Segment.new_rx(), f1, 0)
      assert {:drop, :out_of_sequence, _} = Segment.rx(st, f3, 0)
      assert {:drop, :unexpected, _} = Segment.rx(Segment.new_rx(), f3, 0)
      # 7 segments of 250 = 1750 bytes > 1515
      {:more, st} = Segment.rx(Segment.new_rx(), <<0x86, 0xCC>> <> :binary.copy("e", 250), 0)

      st =
        Enum.reduce(5..1//-1, st, fn r, st ->
          case Segment.rx(st, <<r>> <> :binary.copy("e", 250), 0) do
            {:more, st} -> st
            {:drop, :too_long, st} -> st
          end
        end)

      assert {:drop, _, _} = Segment.rx(st, <<0>> <> :binary.copy("e", 250), 0)
      assert Segment.stale?(%{remaining: 2, at: 5, buf: ""}, 10)
      refute Segment.stale?(Segment.new_rx(), 10)
    end
  end

  describe "VJ decompression (RFC 1144)" do
    # IP 44.0.0.1 -> 44.0.0.2, TCP 1024 -> 23
    defp tcp(id, seq, ack, flags, win, data, csum \\ 0) do
      tcp = <<1024::16, 23::16, seq::32, ack::32, 5::4, 0::4, flags, win::16, csum::16, 0::16>>
      h = %{tos: 0, id: id, ttl: 64, protocol: 6, src: 0x2C000001, dst: 0x2C000002}
      Packet.build_header(h, <<>>, 20 + 20 + byte_size(data), true, false, 0) <> tcp <> data
    end

    defp as_slot(dgram, slot) do
      <<pre::binary-9, _, _::16, post::binary>> = binary_part(dgram, 0, 20)
      pre <> <<slot, 0::16>> <> post <> binary_part(dgram, 20, byte_size(dgram) - 20)
    end

    test "uncompressed (0x07) stores the slot and restores protocol 6" do
      d1 = tcp(100, 1000, 2000, 0x10, 512, "0123456789")
      assert {:ok, ^d1, st} = VJ.uncompressed(VJ.new(), as_slot(d1, 3))
      assert st.last == 3
    end

    test "compressed (0x06): explicit slot, S delta, PUSH; then SPECIAL_D; ID + 1 each time" do
      d1 = tcp(100, 1000, 2000, 0x10, 512, "0123456789")
      {:ok, _, st} = VJ.uncompressed(VJ.new(), as_slot(d1, 3))

      # C|P|S, slot 3, TCP checksum BEEF, seq delta 10
      {:ok, d2, st} = VJ.compressed(st, <<0x58, 3, 0xBE, 0xEF, 10>> <> "abcde")
      assert d2 == tcp(101, 1010, 2000, 0x18, 512, "abcde", 0xBEEF)

      # SPECIAL_D (0x0F): seq += last data length (5); no slot byte (last one)
      {:ok, d3, st} = VJ.compressed(st, <<0x0F, 0x12, 0x34>> <> "xy")
      assert d3 == tcp(102, 1015, 2000, 0x10, 512, "xy", 0x1234)

      # SPECIAL_I (0x0B): seq and ack += last data length (2)
      {:ok, d4, st} = VJ.compressed(st, <<0x0B, 0, 1>> <> "z")
      assert d4 == tcp(103, 1017, 2002, 0x10, 512, "z", 1)

      # W delta, then A as a 16-bit delta (0, hi, lo), then I (RFC 1144 order: U W A S I)
      {:ok, d5, _} = VJ.compressed(st, <<0x26, 0, 2, 8, 0, 1, 44, 5>>)
      assert d5 == tcp(108, 1017, 2302, 0x10, 520, "", 2)
    end

    test "no state: error, then tossed until a packet names its slot" do
      {:error, :no_state, st} = VJ.compressed(VJ.new(), <<0x40, 9, 0, 0>>)
      assert {:error, :tossing, st} = VJ.compressed(st, <<0x08, 0, 0, 1>>)
      d1 = tcp(1, 1, 1, 0x10, 1, "x")
      {:ok, _, st} = VJ.uncompressed(st, as_slot(d1, 0))
      refute st.toss
      assert {:ok, _, _} = VJ.compressed(st, <<0x08, 0, 0, 1>>)
    end

    test "a malformed packet is an error, not a crash" do
      assert {:error, _, _} = VJ.uncompressed(VJ.new(), <<0x45, 0>>)
      assert {:error, _, _} = VJ.compressed(VJ.new(), <<>>)
    end
  end
end
