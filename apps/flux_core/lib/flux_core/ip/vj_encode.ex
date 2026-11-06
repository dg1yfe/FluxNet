defmodule FluxCore.IP.VJEncode do
  @moduledoc """
  Van Jacobson TCP/IP header **compression** (RFC 1144), per link, the
  counterpart of `FluxCore.IP.VJ`, as FlexNet/32 compresses. It runs on every
  datagram sent on a link, whatever the VJ setting, so that the slots are
  current when compression is switched on. `compress/5` returns the PID and
  the bytes to send:

  1. Not TCP, shorter than 40 bytes, or a fragment: `0xCC`, no slot touched.
  2. The slot for the connection (both addresses, both ports), least recently
     used of 16 reused. Every lookup moves it to the head of the LRU list and
     sets its expiry to now + 300 s; an expired, new or reused slot counts as
     new.
  3. The header shape (IP word 0, TTL/protocol, TCP data offset, IP and TCP
     options; unlike RFC 1144 not the flags/fragment word) must match the
     slot's.
  4. Compressed (`0x06`) when the slot is not new, the shape matches, the
     flags are ACK-class (ACK set; SYN, FIN, RST clear), VJ is on and the slot
     is not marked for re-sync, and the deltas allow it.
  5. Otherwise the header is stored and: ACK-class
     with VJ on gives `0x07` (the IP protocol byte carries the slot) and
     clears the re-sync mark; anything else `0xCC`, marking the slot for
     re-sync. RFC 1144's own uncompressed cases (an urgent pointer change
     without URG, an ack or sequence delta over 65535, nothing changed
     without new data, a collision with SPECIAL_I `0x0B` / SPECIAL_D `0x0F`)
     go `0x07` too.

  With `drop_retransmissions: true` (FlexNet/32's behaviour, FluxNet's
  `flexnet_identical`; FD-14), a TCP segment of a live slot of the same shape
  is dropped (`:drop`), whatever the flags and the VJ setting, within 45 s of
  the last segment of that connection passed on, if its sequence number is
  lower than the stored one (unsigned), or if its flags, sequence number,
  acknowledgement number (with ACK) and urgent pointer (with URG) equal the
  stored ones and its IP length is not above the stored one. The slot is then
  marked for re-sync; its stored header and 45 s window stay as they were.

  Every segment passed on (0x06, 0x07 or a TCP 0xCC from step 5) stores its
  header and opens a 45 s window for that connection, used only by the
  retransmission drop.

  The compressed form: the change byte, the slot when it is not the one at
  the head of the LRU list on entry (the last one looked up), the TCP
  checksum, the deltas U W A S I (1..255 in one byte, else `0 hi lo`), the
  data. No IP-ID delta when the datagram's source is one of the host's own
  addresses (the decoder then assumes ID + 1). Slots live with their link.
  """
  import Bitwise

  @max_slots 16
  @slot_life_ms 300_000
  @fresh_ms 45_000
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

  # slots: id => %{key, hdr, resync, expires, fresh}; order: ids, most
  # recently looked up first
  defstruct slots: %{}, order: []
  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Compress `dgram` for a link; `on?` is the VJ gate for its peer, `now` a
  millisecond clock, `own` the host's own IPv4 addresses (integers).
  """
  @spec compress(t(), binary(), boolean(), integer(), [non_neg_integer()], keyword()) ::
          {0x06 | 0x07 | 0xCC, binary(), t()} | {:drop, t()}
  def compress(st, dgram, on?, now, own \\ [], opts \\ []) do
    case parts(dgram) do
      nil -> {0xCC, dgram, st}
      p -> tcp(st, p, dgram, on?, now, own, Keyword.get(opts, :drop_retransmissions, false))
    end
  end

  defp tcp(st, p, dgram, on?, now, own, drop?) do
    head = List.first(st.order)
    {id, old} = lookup(st, p.key, now)
    st = touch(st, id, p.key, old, now)

    if drop? and retransmission?(old, p, now),
      do: {:drop, put_in(st.slots[id].resync, true)},
      else: pass(st, id, head, old, p, dgram, on?, now, own)
  end

  # Within the 45 s window of a live slot of the same shape: a lower sequence
  # number, or the same flags/seq/ack (ACK)/urgent pointer (URG) with an IP
  # length not above the stored one.
  defp retransmission?(%{hdr: hdr, fresh: fresh}, p, now) when is_binary(hdr) do
    o = fields(hdr)

    now <= fresh and same_shape?(hdr, p) and
      (p.seq < o.seq or
         (p.flags == o.flags and p.seq == o.seq and
            ((p.flags &&& 0x10) == 0 or p.ack == o.ack) and
            ((p.flags &&& @tcp_urg) == 0 or p.urp == o.urp) and p.total <= o.total))
  end

  defp retransmission?(_old, _p, _now), do: false

  defp pass(st, id, head, old, p, dgram, on?, now, own) do
    ack_class? = (p.flags &&& 0x17) == 0x10

    attempt =
      with %{} <- old,
           true <- ack_class? and on? and not old.resync,
           true <- same_shape?(old.hdr, p),
           {:ok, changes, deltas} <- changes(old.hdr, p, p.src not in own) do
        {:ok, changes, deltas}
      end

    case attempt do
      {:ok, changes, deltas} -> compressed(st, id, head, p, changes, deltas, dgram, now)
      _ -> uncompressed(st, id, p, dgram, ack_class? and on?, now)
    end
  end

  # The slot for `key`: {id, its state} when live, {id, nil} when new
  # (unknown, expired or the reused least recently used one).
  defp lookup(st, key, now) do
    case Enum.find(st.slots, fn {_id, s} -> s.key == key end) do
      {id, s} -> if s.expires > now, do: {id, s}, else: {id, nil}
      nil -> {lru_slot(st), nil}
    end
  end

  defp touch(st, id, key, old, now) do
    slot =
      (old || %{key: key, hdr: nil, resync: false, fresh: 0})
      |> Map.put(:expires, now + @slot_life_ms)

    %{st | slots: Map.put(st.slots, id, slot), order: [id | List.delete(st.order, id)]}
  end

  # The uncompressed block: store the header; 0x07 for ACK-class with VJ on,
  # else 0xCC and a re-sync mark.
  defp uncompressed(st, id, p, dgram, send07?, now) do
    slot = %{Map.fetch!(st.slots, id) | hdr: p.hdr, fresh: now + @fresh_ms, resync: not send07?}
    st = put_in(st.slots[id], slot)

    if send07? do
      <<pre::binary-9, _proto, rest::binary>> = dgram
      {0x07, pre <> <<id>> <> rest, st}
    else
      {0xCC, dgram, st}
    end
  end

  defp compressed(st, id, head, p, changes, deltas, dgram, now) do
    changes = if (p.flags &&& @tcp_psh) != 0, do: changes ||| @p, else: changes
    {changes, cid} = if head == id, do: {changes, <<>>}, else: {changes ||| @c, <<id>>}
    data = binary_part(dgram, p.hlen, byte_size(dgram) - p.hlen)
    out = <<changes>> <> cid <> <<p.tcsum::16>> <> deltas <> data
    slot = %{Map.fetch!(st.slots, id) | hdr: p.hdr, fresh: now + @fresh_ms}
    {0x06, out, put_in(st.slots[id], slot)}
  end

  # The change mask and the encoded deltas, or :uncompressed.
  defp changes(old_hdr, p, id_delta?) do
    o = fields(old_hdr)

    with {:ok, c, d} <- urgent(o, p),
         {c, d} <- delta16(c, d, @w, p.win - o.win),
         {:ok, c, d} <- delta32(c, d, @a, p.ack - o.ack),
         {:ok, c, d} <- delta32(c, d, @s, p.seq - o.seq),
         {:ok, c, d} <- special(c, d, p, o) do
      did = p.id - o.id &&& 0xFFFF

      if did != 1 and id_delta?,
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

  # IP word 0, TTL/protocol, TCP data offset, options; not the flags word.
  defp same_shape?(old, p) do
    <<w0::16, _::binary-4, _ff::16, ttlp::16, _::binary>> = old
    o = fields(old)

    w0 == p.w0 and ttlp == p.ttlp and o.doff == p.doff and o.hlen == p.hlen and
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

  defp lru_slot(st) do
    if map_size(st.slots) < @max_slots,
      do: Enum.find(0..(@max_slots - 1), &(not Map.has_key?(st.slots, &1))),
      else: List.last(st.order)
  end
end
