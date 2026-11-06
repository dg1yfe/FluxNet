defmodule FluxCore.IP.VJEncode do
  @moduledoc """
  Van Jacobson TCP/IP header **compression** (RFC 1144 `sl_compress_tcp`), per
  link, the counterpart of `FluxCore.IP.VJ`. `compress/3` returns the PID and
  the bytes to send:

  * `0xCC`, the datagram as it is: not TCP, shorter than 40 bytes, a
    fragment, flags other than a plain ACK (any of SYN, FIN, RST set, or ACK
    clear), or compression off for this peer. If that connection already has
    a slot, the slot is marked for re-sync, as FlexNet/32 does.
  * `0x07`, uncompressed TCP (the IP protocol byte carries the slot): a new
    connection, a changed header shape (IP version/IHL/TOS, flags/fragment
    field, TTL/protocol, IP or TCP options, TCP data offset), an urgent
    pointer change without URG, an ack or sequence jump over 65535, a
    re-sync, or a case RFC 1144 sends uncompressed (nothing changed and no
    new data; deltas that collide with SPECIAL_I/SPECIAL_D).
  * `0x06`, compressed: the change byte, the slot when it differs from the
    last one sent, the TCP checksum, the deltas in the order U W A S I
    (1..255 in one byte, else `0 hi lo`), then the data. SPECIAL_I and
    SPECIAL_D stand for the echoed-interactive and unidirectional-data cases.

  Up to 16 slots per link, the least recently used is reused, keyed by both
  addresses and both ports.
  """
  import Bitwise

  @max_slots 16
  @c 0x40
  @i 0x20
  @p 0x10
  @s 0x08
  @a 0x04
  @w 0x02
  @u 0x01
  @special_i @s ||| @w ||| @u
  @special_d @s ||| @a ||| @w ||| @u
  @tcp_urg 0x20
  @tcp_psh 0x08

  # slots: id => %{key, hdr, resync}; order: ids, most recently used first
  defstruct slots: %{}, order: [], last: nil
  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Compress `dgram` toward a peer for which compression is `on?`."
  @spec compress(t(), binary(), boolean()) :: {0x06 | 0x07 | 0xCC, binary(), t()}
  def compress(st, dgram, on?) do
    case parts(dgram) do
      nil ->
        {0xCC, dgram, st}

      p ->
        cond do
          (p.flags &&& 0x17) != 0x10 or not on? -> {0xCC, dgram, resync(st, p.key)}
          true -> tcp(st, p, dgram)
        end
    end
  end

  defp tcp(st, p, dgram) do
    case find(st, p.key) do
      nil ->
        uncompressed(st, lru_slot(st), p, dgram)

      id ->
        slot = Map.fetch!(st.slots, id)

        with false <- slot.resync,
             true <- same_shape?(slot.hdr, p),
             {:ok, changes, deltas} <- changes(slot.hdr, p) do
          compressed(st, id, p, changes, deltas, dgram)
        else
          _ -> uncompressed(st, id, p, dgram)
        end
    end
  end

  defp uncompressed(st, id, p, dgram) do
    <<pre::binary-9, _proto, rest::binary>> = dgram
    st = store(st, id, p)
    {0x07, pre <> <<id>> <> rest, %{st | last: id}}
  end

  defp compressed(st, id, p, changes, deltas, dgram) do
    changes = if (p.flags &&& @tcp_psh) != 0, do: changes ||| @p, else: changes
    {changes, cid} = if st.last == id, do: {changes, <<>>}, else: {changes ||| @c, <<id>>}
    data = binary_part(dgram, p.hlen, byte_size(dgram) - p.hlen)
    out = <<changes>> <> cid <> <<p.tcsum::16>> <> deltas <> data
    {0x06, out, %{store(st, id, p) | last: id}}
  end

  # The change mask and the encoded deltas, or :uncompressed.
  defp changes(old_hdr, p) do
    o = fields(old_hdr)

    with {:ok, c, d} <- urgent(o, p),
         {c, d} <- delta16(c, d, @w, p.win - o.win),
         {:ok, c, d} <- delta32(c, d, @a, p.ack - o.ack),
         {:ok, c, d} <- delta32(c, d, @s, p.seq - o.seq),
         {:ok, c, d} <- special(c, d, p, o) do
      did = p.id - o.id &&& 0xFFFF

      if did != 1,
        do: {:ok, c ||| @i, d <> encz(did)},
        else: {:ok, c, d}
    else
      _ -> :uncompressed
    end
  end

  defp urgent(o, p) do
    cond do
      (p.flags &&& @tcp_urg) != 0 -> {:ok, @u, encz(p.urp)}
      p.urp != o.urp -> :uncompressed
      true -> {:ok, 0, <<>>}
    end
  end

  defp delta16(c, d, bit, delta) do
    case delta &&& 0xFFFF do
      0 -> {c, d}
      v -> {c ||| bit, d <> enc(v)}
    end
  end

  defp delta32(c, d, bit, delta) do
    case delta &&& 0xFFFFFFFF do
      0 -> {:ok, c, d}
      v when v > 0xFFFF -> :uncompressed
      v -> {:ok, c ||| bit, d <> enc(v)}
    end
  end

  # RFC 1144's switch on the change mask.
  defp special(c, d, p, o) do
    last_data = o.total - o.hlen

    case c do
      0 ->
        # nothing changed: data after a pure ACK goes compressed, else (a
        # retransmission or a window probe) uncompressed
        if p.total != o.total and o.total == o.hlen, do: {:ok, 0, <<>>}, else: :uncompressed

      c when c in [@special_i, @special_d] ->
        :uncompressed

      c when c == (@s ||| @a) ->
        if p.seq_delta_eq?.(o) and (p.seq - o.seq &&& 0xFFFFFFFF) == last_data,
          do: {:ok, @special_i, <<>>},
          else: {:ok, c, d}

      @s ->
        if (p.seq - o.seq &&& 0xFFFFFFFF) == last_data,
          do: {:ok, @special_d, <<>>},
          else: {:ok, c, d}

      _ ->
        {:ok, c, d}
    end
  end

  # 1..255 in one byte, else 0 hi lo; encz also writes 0 as 0 hi lo.
  defp enc(v) when v > 0 and v < 256, do: <<v>>
  defp enc(v), do: <<0, v::16>>
  defp encz(0), do: <<0, 0::16>>
  defp encz(v), do: enc(v)

  defp same_shape?(old, p) do
    <<w0::16, _::binary-4, ff::16, ttlp::16, _::binary>> = old
    o = fields(old)

    w0 == p.w0 and ff == p.ff and ttlp == p.ttlp and o.doff == p.doff and o.hlen == p.hlen and
      binary_part(old, 20, o.iphl - 20) == binary_part(p.hdr, 20, p.iphl - 20) and
      binary_part(old, o.iphl + 20, o.doff * 4 - 20) ==
        binary_part(p.hdr, p.iphl + 20, p.doff * 4 - 20)
  end

  # A TCP datagram we may compress: its header fields, else nil.
  defp parts(
         <<4::4, ihl::4, _tos, total::16, _id::16, ff::16, _ttl, 6, _::16, _src::32, _dst::32,
           _::binary>> = d
       )
       when total >= 40 and (ff &&& 0x3FFF) == 0 and ihl >= 5 do
    iphl = ihl * 4

    with true <- byte_size(d) >= iphl + 20,
         <<_::binary-size(^iphl), _::binary-12, doff::4, _::bitstring>> <- d,
         true <- doff >= 5 and byte_size(d) >= iphl + doff * 4 do
      hdr = binary_part(d, 0, iphl + doff * 4)
      f = fields(hdr)
      <<w0::16, _::binary-4, _::16, ttlp::16, _::binary>> = hdr

      Map.merge(f, %{
        hdr: hdr,
        w0: w0,
        ff: ff,
        ttlp: ttlp,
        key: {f.src, f.dst, f.sport, f.dport},
        seq_delta_eq?: fn o ->
          (f.seq - o.seq &&& 0xFFFFFFFF) == (f.ack - o.ack &&& 0xFFFFFFFF)
        end
      })
    else
      _ -> nil
    end
  end

  defp parts(_), do: nil

  defp fields(hdr) do
    <<4::4, ihl::4, _tos, total::16, id::16, _::binary-6, src::32, dst::32, _::binary>> = hdr
    iphl = ihl * 4

    <<_::binary-size(^iphl), sport::16, dport::16, seq::32, ack::32, doff::4, _::4, flags,
      win::16, tcsum::16, urp::16, _::binary>> = hdr

    %{
      iphl: iphl,
      hlen: iphl + doff * 4,
      doff: doff,
      total: total,
      id: id,
      src: src,
      dst: dst,
      sport: sport,
      dport: dport,
      seq: seq,
      ack: ack,
      flags: flags,
      win: win,
      tcsum: tcsum,
      urp: urp
    }
  end

  defp find(st, key) do
    Enum.find_value(st.slots, fn {id, s} -> if s.key == key, do: id end)
  end

  defp lru_slot(st) do
    if map_size(st.slots) < @max_slots,
      do: Enum.find(0..(@max_slots - 1), &(not Map.has_key?(st.slots, &1))),
      else: List.last(st.order)
  end

  defp store(st, id, p) do
    %{
      st
      | slots: Map.put(st.slots, id, %{key: p.key, hdr: p.hdr, resync: false}),
        order: [id | List.delete(st.order, id)]
    }
  end

  defp resync(st, key) do
    case find(st, key) do
      nil -> st
      id -> put_in(st.slots[id].resync, true)
    end
  end
end
