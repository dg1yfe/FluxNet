defmodule FluxCore.IP.PacketTest do
  use ExUnit.Case, async: true
  alias FluxCore.IP.{Fragment, Packet, Prefix}
  import Bitwise

  # A textbook IPv4 header (UDP, 192.168.0.1 -> 192.168.0.199, checksum 0xB861).
  @hdr Base.decode16!("450000730000400040110000C0A80001C0A800C7")

  defp ip(src, dst, payload, opts \\ []) do
    df = Keyword.get(opts, :df, false)
    proto = Keyword.get(opts, :proto, 17)
    h = %{tos: 0, id: 0x1234, ttl: 64, protocol: proto, src: src, dst: dst}

    Packet.build_header(
      h,
      Keyword.get(opts, :options, <<>>),
      20 + byte_size(Keyword.get(opts, :options, <<>>)) + byte_size(payload),
      df,
      false,
      0
    ) <> payload
  end

  defp a(text), do: elem(Prefix.parse_addr(text), 1)

  test "RFC 1071 checksum of a textbook header" do
    assert Packet.checksum(@hdr) == 0xB861
    <<pre::binary-10, _::16, post::binary>> = @hdr
    assert Packet.checksum(pre <> <<0xB861::16>> <> post) == 0
    # odd length pads with a zero byte
    assert Packet.checksum(<<0x01>>) == (bnot(0x0100) &&& 0xFFFF)
  end

  test "parse validates version, length and checksum" do
    d = ip(a("44.0.0.1"), a("44.0.0.2"), "hello")
    assert {:ok, h, "hello"} = Packet.parse(d)
    assert {h.src, h.dst, h.protocol, h.total_length} == {a("44.0.0.1"), a("44.0.0.2"), 17, 25}
    # trailing bytes after the total length are ignored
    assert {:ok, _, "hello"} = Packet.parse(d <> <<0, 0>>)
    <<pre::binary-12, x, post::binary>> = d
    assert {:error, :bad_checksum} = Packet.parse(pre <> <<bxor(x, 1)>> <> post)
    assert {:error, :bad_length} = Packet.parse(binary_part(d, 0, 22))
    assert {:error, :not_ipv4} = Packet.parse(<<0x60, 0::size(39)-unit(8)>>)
    assert {:error, :truncated} = Packet.parse(<<0x45, 0>>)
  end

  describe "RFC 791 fragmentation to 256 bytes (UI mode)" do
    test "a datagram that fits is unchanged" do
      d = ip(1, 2, :binary.copy("x", 236))
      assert {:ok, [^d]} = Fragment.fragment(d)
    end

    test "1000 payload bytes: 232-byte pieces, MF on all but the last, offsets in 8-byte units" do
      payload = for i <- 1..1000, into: <<>>, do: <<rem(i, 256)>>
      d = ip(a("44.0.0.1"), a("44.0.0.2"), payload)
      {:ok, frags} = Fragment.fragment(d)
      assert length(frags) == 5

      parsed =
        for f <- frags do
          assert byte_size(f) <= 256
          {:ok, h, p} = Packet.parse(f)
          {h, p}
        end

      assert Enum.map(parsed, fn {h, _} -> {h.offset, h.mf} end) ==
               [{0, true}, {29, true}, {58, true}, {87, true}, {116, false}]

      assert Enum.map(parsed, fn {_, p} -> byte_size(p) end) == [232, 232, 232, 232, 72]
      assert Enum.map_join(parsed, fn {_, p} -> p end) == payload
      assert Enum.all?(parsed, fn {h, _} -> h.id == 0x1234 and not h.df end)
    end

    test "refragmenting a fragment keeps its MF on the last piece" do
      d = ip(1, 2, :binary.copy("y", 600))
      {:ok, [first | _]} = Fragment.fragment(d, 512)
      {:ok, pieces} = Fragment.fragment(first)
      {:ok, last, _} = Packet.parse(List.last(pieces))
      assert last.mf, "the original fragment had MF set"
    end

    test "DF set and too big: an error (the caller sends ICMP 3/4)" do
      assert {:error, :df} = Fragment.fragment(ip(1, 2, :binary.copy("z", 300), df: true))
    end

    test "only 'copied' options go into later fragments" do
      # 0x94 (router alert, copied) and 0x07 (record route, not copied), padded.
      opts = <<0x94, 4, 0, 0, 0x07, 3, 4, 0>>
      {:ok, [f1, f2 | _]} = Fragment.fragment(ip(1, 2, :binary.copy("o", 500), options: opts))
      {:ok, h1, _} = Packet.parse(f1)
      {:ok, h2, _} = Packet.parse(f2)
      assert Packet.options(h1) == opts
      assert Packet.options(h2) == <<0x94, 4, 0, 0>>
    end
  end

  describe "ICMP errors (RFC 792)" do
    test "3/4 with next-hop MTU, quoting the header + 8 bytes, to the original's source" do
      orig = ip(a("44.0.0.1"), a("44.0.0.2"), :binary.copy("q", 300), df: true)
      icmp = Packet.icmp_error(orig, 3, 4, a("44.0.0.9"), <<0::16, 256::16>>)
      assert {:ok, h, body} = Packet.parse(icmp)
      assert {h.src, h.dst, h.protocol} == {a("44.0.0.9"), a("44.0.0.1"), 1}
      assert <<3, 4, _::16, 0::16, 256::16, quoted::binary>> = body
      assert quoted == binary_part(orig, 0, 28)
      assert Packet.checksum(body) == 0
    end

    test "none for a non-first fragment, nor for an ICMP error" do
      {:ok, [_, second | _]} = Fragment.fragment(ip(1, 2, :binary.copy("f", 600)))
      assert Packet.icmp_error(second, 3, 4, 9) == nil
      err = ip(1, 2, <<3, 1, 0, 0, 0::32>>, proto: 1)
      assert Packet.icmp_error(err, 11, 0, 9) == nil
      echo = ip(1, 2, <<8, 0, 0, 0, 0::32>>, proto: 1)
      assert is_binary(Packet.icmp_error(echo, 11, 0, 9))
    end
  end
end
