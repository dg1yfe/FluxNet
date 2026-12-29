defmodule FluxChannel.SixPack do
  @moduledoc """
  6PACK framing/deframing for the serial channel (public 6PACK spec by DG2FEF).

  TX (`frame/2`) wraps an AX.25 frame in a 6PACK channel-data packet via
  `FluxNative.sixpack_encode/2` — a TX-delay (`TXD`) byte is prepended to the
  frame, the packet is 6-bit packed between `SOF`/`EOF` control bytes, and an
  additive checksum is appended. By default a **priority/PTT** control byte
  (`0xA0 | channel`) is emitted first, matching the spec's TX sequence (it keys
  the TNC's transmitter); the byte is inert to the deframer.

  RX (`deframe/2`) is a streaming state machine: 6-bit data bytes (`00xxxxxx`)
  are collected between `SOF`-class control bytes (`0x40..0x47`); any other
  control byte (priority, LED, overrun, TNC-address …) is skipped. A packet is
  emitted as a complete `SOF … EOF` wire frame the moment the next control byte
  closes it — ready for `FluxNative.sixpack_decode/1`. Partial packets are
  carried in the returned state across reads. The TNC's answer to the address
  assignment (`0xE8 | n`, n TNCs on the ring) comes back as a `{:ring, n}` event;
  it never disturbs a packet in progress. `deframe_events/2` also returns
  the TNC's **priority bytes** (`10xy zccc`: x = TX count +1, y = RX count +1,
  z = DCD; the priority class `0x80`–`0xBF`), which the host's channel access
  needs.

  A packet of more than 16 KiB of data bytes is dropped, reported once as an
  `:overrun` event, and framing starts again at the next `SOF`-class byte.
  """
  import Bitwise

  # the data bytes of one packet; a frame of 4000 bytes takes about 5400
  @max_packet 16_384

  @type state :: %{open: boolean(), sof: byte(), acc: binary()}

  @doc "Fresh deframer state."
  @spec new() :: state()
  def new, do: %{open: false, sof: 0x40, acc: <<>>}

  @doc """
  Wrap raw AX.25 bytes in an on-wire 6PACK packet.

  Options: `:channel` (0..7, default 0), `:txd` (TX-delay in 10 ms units,
  default 0), `:priority` (emit the leading PTT byte, default `true`).
  """
  @spec frame(binary(), keyword()) :: binary()
  def frame(ax25, opts \\ []) when is_binary(ax25) do
    channel = Keyword.get(opts, :channel, 0) &&& 0x07
    # TXD 0xFC..0xFF are reserved (0xFF marks the TNC's statistics frames);
    # FlexNet's 6PACK driver never sends more than 0xFB either.
    txd = min(Keyword.get(opts, :txd, 0), 0xFB)
    wire = FluxNative.sixpack_encode(channel, <<txd>> <> ax25)

    if Keyword.get(opts, :priority, true) do
      <<0xA0 ||| channel>> <> wire
    else
      wire
    end
  end

  @doc """
  Feed received serial bytes through the deframer. Returns `{frames, state}`
  where each `frame` is a complete `SOF … EOF` wire packet (pass to
  `FluxNative.sixpack_decode/1`) and `state` carries any partial packet.
  """
  @spec deframe(state(), binary()) :: {[binary()], state()}
  def deframe(state, bytes) when is_binary(bytes) do
    {frames, _events, state} = deframe_events(state, bytes)
    {frames, state}
  end

  @typedoc "A priority byte from the TNC: channel, TX-count+1, RX-count+1, DCD."
  @type priority :: {:priority, 0..7, tx :: boolean(), rx :: boolean(), dcd :: boolean()}

  @doc "As `deframe/2`, plus the priority bytes seen, in order: `{frames, events, state}`."
  @spec deframe_events(state(), binary()) ::
          {[binary()], [priority() | {:ring, 0..7} | :overrun], state()}
  def deframe_events(state, bytes) when is_binary(bytes) do
    {rev, evs, state} =
      for <<b <- bytes>>, reduce: {[], [], state} do
        {frames, evs, st} ->
          cond do
            (b &&& 0xC0) == 0x80 ->
              {frames, [priority(b) | evs], st}

            # 0xE8 | n: the TNC's answer to the address assignment (n TNCs on the ring)
            (b &&& 0xF8) == 0xE8 ->
              {frames, [{:ring, b &&& 0x07} | evs], st}

            true ->
              {frames, st} = step(b, frames, st)

              if byte_size(st.acc) > @max_packet,
                do: {frames, [:overrun | evs], %{st | open: false, acc: <<>>}},
                else: {frames, evs, st}
          end
      end

    {Enum.reverse(rev), Enum.reverse(evs), state}
  end

  @doc """
  The checksum sum of a wire packet (channel + all unpacked bytes, mod 256), or
  `nil` for a malformed one. A valid packet sums to `0xFF`; a TNC that has not been
  assigned an address answers with `0xF7`.
  """
  @spec wire_sum(binary()) :: 0..255 | nil
  def wire_sum(<<sof, rest::binary>>) when (sof &&& 0xF8) == 0x40 and byte_size(rest) >= 2 do
    packed = binary_part(rest, 0, byte_size(rest) - 1)

    {sum, _hold} =
      for <<g <- packed>>, reduce: {sof &&& 0x07, {0, 0}} do
        {sum, {i, hold}} ->
          case rem(i, 4) do
            0 -> {sum, {i + 1, g &&& 0x3F}}
            1 -> {sum + bor(hold, bsl(band(g, 0x30), 2)), {i + 1, band(g, 0x0F)}}
            2 -> {sum + bor(hold, bsl(band(g, 0x3C), 2)), {i + 1, band(g, 0x03)}}
            _ -> {sum + bor(hold, bsl(band(g, 0x3F), 2)), {i + 1, 0}}
          end
      end

    sum &&& 0xFF
  end

  def wire_sum(_), do: nil

  defp priority(b),
    do: {:priority, b &&& 0x07, (b &&& 0x20) != 0, (b &&& 0x10) != 0, (b &&& 0x08) != 0}

  # SOF/EOF control class (0100 0ccc): closes an open non-empty packet and starts
  # a new one (a shared delimiter also serves as the next SOF).
  defp step(b, frames, st) when (b &&& 0xF8) == 0x40 do
    if st.open and st.acc != <<>> do
      {[<<st.sof>> <> st.acc <> <<b>> | frames], %{open: true, sof: b, acc: <<>>}}
    else
      {frames, %{open: true, sof: b, acc: <<>>}}
    end
  end

  # Data byte (00xxxxxx): collected only inside an open packet.
  defp step(b, frames, st) when (b &&& 0xC0) == 0x00 do
    if st.open, do: {frames, %{st | acc: st.acc <> <<b>>}}, else: {frames, st}
  end

  # Any other control byte (priority/LED/overrun/TNC-address): inert to framing.
  defp step(_b, frames, st), do: {frames, st}
end
