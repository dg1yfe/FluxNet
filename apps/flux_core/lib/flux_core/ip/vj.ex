defmodule FluxCore.IP.VJ do
  @moduledoc """
  Van Jacobson TCP/IP header **decompression** (RFC 1144), per link, for
  frames with PID `0x06` (compressed TCP) and `0x07` (uncompressed TCP, whose
  IP protocol byte carries the slot number). Up to 16 slots.

  As RFC 1144: after an error, compressed packets are tossed until one names
  its connection explicitly (C bit) or an uncompressed one arrives. A
  compressor that leaves out the IP-ID delta (I bit clear) means "ID + 1",
  which also covers senders that omit it for their own host's datagrams.
  """
  import Bitwise
  alias FluxCore.IP.Packet

  @max_slots 16
  @c 0x40
  @i 0x20
  @p 0x10
  @s 0x08
  @a 0x04
  @w 0x02
  @u 0x01
  @special_mask @s ||| @a ||| @w ||| @u
  @special_i @s ||| @w ||| @u
  @special_d @s ||| @a ||| @w ||| @u

  defstruct slots: %{}, last: nil, toss: false
  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  PID `0x07`: the datagram with its protocol byte = slot. Stores the header
  and returns the datagram with protocol 6 (TCP) and a fresh header checksum.
  """
  @spec uncompressed(t(), binary()) :: {:ok, binary(), t()} | {:error, atom(), t()}
  def uncompressed(st, <<4::4, ihl::4, _::binary-8, slot, _::binary>> = dgram)
      when slot < @max_slots do
    hlen = ihl * 4

    with true <- byte_size(dgram) >= hlen + 20,
         <<_::binary-size(^hlen), _::binary-12, doff::4, _::bitstring>> <- dgram,
         thlen = doff * 4,
         true <- byte_size(dgram) >= hlen + thlen do
      ip = set_protocol(dgram, hlen, 6)
      hdr = binary_part(ip, 0, hlen + thlen)
      {:ok, ip, %{st | slots: Map.put(st.slots, slot, hdr), last: slot, toss: false}}
    else
      _ -> {:error, :bad_uncompressed, %{st | toss: true}}
    end
  end

  def uncompressed(st, _), do: {:error, :bad_uncompressed, %{st | toss: true}}

  @doc "PID `0x06`: rebuild the full datagram from a compressed packet."
  @spec compressed(t(), binary()) :: {:ok, binary(), t()} | {:error, atom(), t()}
  def compressed(st, <<changes, rest::binary>>) do
    {slot, rest, st} =
      if (changes &&& @c) != 0 do
        case rest do
          <<s, r::binary>> -> {s, r, %{st | toss: false}}
          _ -> {nil, rest, st}
        end
      else
        {st.last, rest, st}
      end

    cond do
      st.toss -> {:error, :tossing, st}
      slot == nil or not Map.has_key?(st.slots, slot) -> {:error, :no_state, %{st | toss: true}}
      true -> decode(st, slot, changes, rest)
    end
  end

  def compressed(st, _), do: {:error, :short, %{st | toss: true}}

  defp decode(st, slot, changes, rest) do
    hdr = Map.fetch!(st.slots, slot)

    <<4::4, ihl::4, tos, total::16, id::16, frag::16, ttl, proto, _csum::16, src::32, dst::32,
      _::binary>> = hdr

    hlen = ihl * 4

    <<_::binary-size(^hlen), sport::16, dport::16, seq::32, ack::32, doff::4, res::4, flags,
      win::16, _tcsum::16, urp::16, topts::binary>> = hdr

    last_len = total - hlen - doff * 4

    with <<tcsum::16, rest::binary>> <- rest,
         {:ok, {seq, ack, win, urp, flags}, rest} <-
           deltas(changes &&& @special_mask, changes, seq, ack, win, urp, flags, last_len, rest),
         {:ok, id, data} <- ip_id(changes, id, rest) do
      flags = if (changes &&& @p) != 0, do: flags ||| 0x08, else: flags &&& bnot(0x08)

      tcp =
        <<sport::16, dport::16, seq::32, ack::32, doff::4, res::4, flags, win::16, tcsum::16,
          urp::16>> <> topts

      new_total = hlen + byte_size(tcp) + byte_size(data)
      ipopts = binary_part(hdr, 20, hlen - 20)
      iph = %{tos: tos, id: id, ttl: ttl, protocol: proto, src: src, dst: dst}
      df = (frag &&& 0x4000) != 0
      ip = Packet.build_header(iph, ipopts, new_total, df, false, 0)
      dgram = ip <> tcp <> data
      {:ok, dgram, %{st | slots: Map.put(st.slots, slot, ip <> tcp), last: slot}}
    else
      _ -> {:error, :bad_compressed, %{st | toss: true}}
    end
  end

  defp deltas(@special_i, _c, seq, ack, win, urp, flags, n, rest),
    do: {:ok, {wrap(seq + n), wrap(ack + n), win, urp, flags}, rest}

  defp deltas(@special_d, _c, seq, ack, win, urp, flags, n, rest),
    do: {:ok, {wrap(seq + n), ack, win, urp, flags}, rest}

  defp deltas(_special, c, seq, ack, win, urp, flags, _n, rest) do
    with {:ok, urp, flags, rest} <- urgent(c, urp, flags, rest),
         {:ok, win, rest} <- opt(c, @w, win, rest, &wrap16(&1 + &2)),
         {:ok, ack, rest} <- opt(c, @a, ack, rest, &wrap(&1 + &2)),
         {:ok, seq, rest} <- opt(c, @s, seq, rest, &wrap(&1 + &2)) do
      {:ok, {seq, ack, win, urp, flags}, rest}
    end
  end

  defp urgent(c, urp, flags, rest) do
    if (c &&& @u) != 0 do
      with {:ok, v, rest} <- value(rest), do: {:ok, v, flags ||| 0x20, rest}
    else
      {:ok, urp, flags &&& bnot(0x20), rest}
    end
  end

  defp opt(c, bit, old, rest, f) do
    if (c &&& bit) != 0 do
      with {:ok, d, rest} <- value(rest), do: {:ok, f.(old, d), rest}
    else
      {:ok, old, rest}
    end
  end

  defp ip_id(c, id, rest) do
    if (c &&& @i) != 0 do
      with {:ok, d, rest} <- value(rest), do: {:ok, wrap16(id + d), rest}
    else
      {:ok, wrap16(id + 1), rest}
    end
  end

  # 1..255 in one byte; 0 introduces a 16-bit value.
  defp value(<<0, v::16, rest::binary>>), do: {:ok, v, rest}
  defp value(<<v, rest::binary>>) when v != 0, do: {:ok, v, rest}
  defp value(_), do: :error

  defp wrap(x), do: x &&& 0xFFFFFFFF
  defp wrap16(x), do: x &&& 0xFFFF

  defp set_protocol(dgram, hlen, proto) do
    <<pre::binary-9, _p, _c::16, post::binary>> = binary_part(dgram, 0, hlen)
    hdr = <<pre::binary, proto, 0::16, post::binary>>
    <<a::binary-10, _::16, b::binary>> = hdr
    a <> <<Packet.checksum(hdr)::16>> <> b <> binary_part(dgram, hlen, byte_size(dgram) - hlen)
  end
end
