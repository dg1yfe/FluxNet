defmodule FluxCore.IP.Packet do
  @moduledoc """
  IPv4 datagrams (RFC 791) as binaries: header parsing and validation, the
  Internet checksum (RFC 1071), and ICMP error messages (RFC 792).
  """
  import Bitwise

  @type header :: %{
          ihl: 5..15,
          tos: byte(),
          total_length: 0..65535,
          id: 0..65535,
          df: boolean(),
          mf: boolean(),
          offset: 0..8191,
          ttl: byte(),
          protocol: byte(),
          src: FluxCore.IP.Prefix.addr(),
          dst: FluxCore.IP.Prefix.addr(),
          header_bytes: binary()
        }

  @proto_icmp 1

  @doc "The Internet checksum (RFC 1071) of `bin`: one's complement of the one's-complement sum."
  @spec checksum(binary()) :: 0..65535
  def checksum(bin), do: bnot(sum16(bin, 0)) &&& 0xFFFF

  defp sum16(<<w::16, rest::binary>>, acc), do: sum16(rest, acc + w)
  defp sum16(<<b>>, acc), do: sum16(<<>>, acc + (b <<< 8))
  defp sum16(<<>>, acc) when acc > 0xFFFF, do: sum16(<<>>, (acc &&& 0xFFFF) + (acc >>> 16))
  defp sum16(<<>>, acc), do: acc

  @doc """
  Parse and validate an IPv4 datagram: version 4, IHL ≥ 5, total length within
  the buffer and ≥ the header, header checksum. Bytes past the total length
  are ignored.
  """
  @spec parse(binary()) :: {:ok, header(), payload :: binary()} | {:error, atom()}
  def parse(<<4::4, ihl::4, _::binary>>) when ihl < 5, do: {:error, :bad_ihl}

  def parse(
        <<4::4, ihl::4, tos, total::16, id::16, _rf::1, df::1, mf::1, off::13, ttl, proto,
          _csum::16, src::32, dst::32, _::binary>> = bin
      )
      when byte_size(bin) >= ihl * 4 do
    hlen = ihl * 4

    cond do
      total < hlen or total > byte_size(bin) ->
        {:error, :bad_length}

      checksum(binary_part(bin, 0, hlen)) != 0 ->
        {:error, :bad_checksum}

      true ->
        {:ok,
         %{
           ihl: ihl,
           tos: tos,
           total_length: total,
           id: id,
           df: df == 1,
           mf: mf == 1,
           offset: off,
           ttl: ttl,
           protocol: proto,
           src: src,
           dst: dst,
           header_bytes: binary_part(bin, 0, hlen)
         }, binary_part(bin, hlen, total - hlen)}
    end
  end

  def parse(<<v::4, _::bitstring>>) when v != 4, do: {:error, :not_ipv4}
  def parse(_), do: {:error, :truncated}

  @doc "Is this binary an IPv4 datagram at all (version nibble 4)?"
  def ipv4?(<<4::4, _::bitstring>>), do: true
  def ipv4?(_), do: false

  @doc """
  A datagram whose flags/fragment field is exactly Don't-Fragment (no MF, no
  offset) with DF cleared and the header checksum redone; any other datagram
  as it is.
  """
  @spec clear_df_only(binary()) :: binary()
  def clear_df_only(
        <<4::4, ihl::4, a::binary-5, 0x4000::16, ttlp::binary-2, _sum::16, rest::binary>>
      )
      when ihl >= 5 do
    hl = ihl * 4
    <<tail::binary-size(^hl - 12), data::binary>> = rest
    hdr0 = <<4::4, ihl::4, a::binary, 0::16, ttlp::binary, 0::16, tail::binary>>
    <<pre::binary-10, 0::16, post::binary>> = hdr0
    pre <> <<checksum(hdr0)::16>> <> post <> data
  end

  def clear_df_only(dgram), do: dgram

  @doc """
  Build a header (`header_bytes` replaced) with new total length, flags/offset
  and a fresh checksum, from `h`'s other fields and its option bytes `opts`.
  """
  @spec build_header(
          header(),
          binary(),
          non_neg_integer(),
          boolean(),
          boolean(),
          non_neg_integer()
        ) ::
          binary()
  def build_header(h, opts, total, df, mf, offset) do
    ihl = div(20 + byte_size(opts), 4)
    flags = if(df, do: 2, else: 0) ||| if(mf, do: 1, else: 0)

    hdr =
      <<4::4, ihl::4, h.tos, total::16, h.id::16, flags::3, offset::13, h.ttl, h.protocol, 0::16,
        h.src::32, h.dst::32>> <> opts

    <<pre::binary-10, _::16, post::binary>> = hdr
    pre <> <<checksum(hdr)::16>> <> post
  end

  @doc "The option bytes of a header (after the fixed 20 bytes)."
  def options(%{header_bytes: <<_::binary-20, opts::binary>>}), do: opts

  @doc """
  An ICMP error (RFC 792) about the datagram `original` (its bytes): type,
  code, the 4 bytes after the checksum (`rest`, e.g. RFC 1191's next-hop MTU for
  3/4), and the first `quote` bytes of the original. From `src` to the
  original's source. `nil` where no error may be sent: the original is not a
  first fragment, is shorter than its header + 8 bytes, or is itself an ICMP
  error (only types 0, 8 and 13-16 may draw one).

  Options: `ttl:` (64), `copy_id:` / `copy_tos:` (take the original's IP ID /
  TOS; default 0), `rfc1812: true` also refuses errors about datagrams from a
  zero, loopback, multicast or broadcast source or to a multicast or
  broadcast destination.
  """
  @spec icmp_error(
          binary(),
          byte(),
          byte(),
          FluxCore.IP.Prefix.addr(),
          binary(),
          pos_integer(),
          keyword()
        ) :: binary() | nil
  def icmp_error(original, type, code, src, rest \\ <<0::32>>, quote \\ 28, opts \\ []) do
    with {:ok, h, payload} <- parse(original),
         true <- h.offset == 0,
         true <- byte_size(payload) >= 8,
         true <- not icmp_error?(h, payload),
         true <- not (Keyword.get(opts, :rfc1812, false) and odd_addresses?(h)) do
      quoted = binary_part(original, 0, min(byte_size(original), max(quote, h.ihl * 4 + 8)))
      body = <<type, code, 0::16>> <> rest <> quoted
      <<t, c, _::16, more::binary>> = body
      icmp = <<t, c, checksum(body)::16>> <> more

      hdr = %{
        h
        | tos: if(opts[:copy_tos], do: h.tos, else: 0),
          id: if(opts[:copy_id], do: h.id, else: 0),
          ttl: Keyword.get(opts, :ttl, 64),
          protocol: @proto_icmp,
          src: src,
          dst: h.src
      }

      build_header(hdr, <<>>, 20 + byte_size(icmp), false, false, 0) <> icmp
    else
      _ -> nil
    end
  end

  # ICMP errors (anything but echo, timestamp and information request/reply)
  # get no error back.
  defp icmp_error?(%{protocol: @proto_icmp}, <<type, _::binary>>),
    do: type not in [0, 8, 13, 14, 15, 16]

  defp icmp_error?(_, _), do: false

  defp odd_addresses?(%{src: s, dst: d}),
    do:
      s == 0 or s >>> 24 == 127 or multicast?(s) or s == 0xFFFFFFFF or multicast?(d) or
        d == 0xFFFFFFFF

  defp multicast?(a), do: a >>> 28 == 0xE

  @doc """
  The datagram with its TTL one lower and the header checksum redone, or
  `:expired` when the TTL is 1 or 0 (a router must not pass it on).
  """
  @spec decrement_ttl(binary()) :: {:ok, binary()} | :expired
  def decrement_ttl(<<4::4, ihl::4, a::binary-7, ttl, rest::binary>>) when ttl > 1 do
    hl = ihl * 4
    <<p, _sum::16, tail::binary-size(^hl - 12), data::binary>> = rest
    hdr0 = <<4::4, ihl::4, a::binary, ttl - 1, p, 0::16, tail::binary>>
    <<pre::binary-10, 0::16, post::binary>> = hdr0
    {:ok, pre <> <<checksum(hdr0)::16>> <> post <> data}
  end

  def decrement_ttl(_), do: :expired
end
