defmodule FluxChannel.KISS do
  @moduledoc """
  KISS framing/deframing for the serial & TCP channels.

  TX reuses the `FluxNative.kiss_frame/3` primitive (FEND/FESC escaping). Standard
  KISS to a TNC uses data command `0x00` and **no** link checksum — the TNC/modem
  adds the AX.25 FCS. Two optional host↔TNC link CRCs are supported (`crc`):

    * `:rmnc` — the RMNC/FlexNet CRC (command byte `0x20`, appended hi-then-lo,
      RX residual `0x7070`; Jost DK7WJ, bit-identical to TheNetNode `rmnc_crc`).
    * `:smack` — SMACK = CRC-16/ARC (command byte MSB `0x80`, lo-then-hi, RX
      residual `0`; Schiefer DL5UE / Deyke DK5SG).

  ## Radio channels
  The command byte's high nibble is the TNC's radio channel (KISS "port"), its
  low nibble the command (`0` = data). The checksum marks sit in the same byte,
  so they limit the channels:

    * `:none` — channels 0..15, command byte `channel * 16`. Channel 12 gives
      `0xC0`, which is `FEND` and goes over the line escaped, like any such byte.
    * `:smack` — channels 0..7, command byte `0x80 + channel * 16`: the mark
      takes the top bit. Channel 4 thus gives `0xC0` too.
    * `:rmnc` — channel 0 only, command byte `0x20`. That value is also channel
      2's data byte, and how the mark combines with another channel is not
      established here.

  RX (`deframe/2`) is a pure Elixir de-escaper/splitter for a whole buffer at
  once; the channel processes read a stream with `stream/3`, which also limits
  what an unfinished packet may hold. When a `crc`
  mode is set it verifies and strips the CRC of matching frames and **drops**
  frames that fail the check; non-checksummed frames pass through.
  """
  import Bitwise

  @fend 0xC0
  @fesc 0xDB
  @tfend 0xDC
  @tfesc 0xDD

  @mode %{none: 0, rmnc: 1, smack: 2}

  # The longest packet taken from a stream: the bytes between two FENDs, still
  # escaped. A frame of 256 info bytes stays under 700 with every byte escaped.
  @max_packet 16_384

  @typedoc "A stream's unfinished packet, or `:skip` while an oversized one goes by."
  @type buffer :: binary() | :skip

  @doc """
  Wrap raw AX.25 bytes in a KISS data frame for radio channel `channel`. `crc` is
  `:none` (default, plain KISS), `:rmnc`, or `:smack` — it selects both the
  command byte and the CRC. A channel that `crc` cannot express raises.
  """
  @spec frame(binary(), :none | :rmnc | :smack, 0..15) :: binary()
  def frame(ax25, crc \\ :none, channel \\ 0) when is_binary(ax25) do
    FluxNative.kiss_frame(command(crc, channel), ax25, Map.fetch!(@mode, crc))
  end

  defp command(:none, ch) when ch in 0..15, do: ch <<< 4
  defp command(:smack, ch) when ch in 0..7, do: 0x80 ||| ch <<< 4
  defp command(:rmnc, 0), do: 0x20

  @doc """
  The radio channel of a received data frame, from its command byte and the
  line's CRC mode; `nil` for a KISS command frame (low nibble not 0).
  """
  @spec data_channel(byte(), :none | :rmnc | :smack) :: 0..15 | nil
  def data_channel(cmd, _crc) when (cmd &&& 0x0F) != 0, do: nil
  def data_channel(0x20, :rmnc), do: 0
  def data_channel(cmd, :smack), do: (cmd &&& 0x70) >>> 4
  def data_channel(cmd, _crc), do: cmd >>> 4

  @doc "The command byte of a frame as it came over the line, still escaped."
  @spec command_byte(binary()) :: byte()
  def command_byte(<<@fesc, @tfend, _::binary>>), do: @fend
  def command_byte(<<@fesc, @tfesc, _::binary>>), do: @fesc
  def command_byte(<<cmd, _::binary>>), do: cmd

  @doc """
  Split a buffer of KISS bytes into `{frames, remainder}` where each frame is
  `{cmd, payload}` (payload de-escaped, and CRC verified+stripped when `crc` is
  `:rmnc`/`:smack`). CRC-failed frames are dropped. `remainder` is any trailing
  bytes after the last FEND (an incomplete frame) to prepend to the next read.
  """
  @spec deframe(binary(), :none | :rmnc | :smack) :: {[{byte(), binary()}], binary()}
  def deframe(bin, crc \\ :none) when is_binary(bin) do
    parts = :binary.split(bin, <<@fend>>, [:global])
    {complete, [remainder]} = Enum.split(parts, -1)
    {decode(complete, crc), remainder}
  end

  @doc "`split/2`, then decode the packets as `deframe/2`: `{frames, buffer, dropped}`."
  @spec stream(buffer(), binary(), :none | :rmnc | :smack) ::
          {[{byte(), binary()}], buffer(), non_neg_integer()}
  def stream(buf, data, crc) do
    {packets, buf, dropped} = split(buf, data)
    {decode(packets, crc), buf, dropped}
  end

  @doc """
  Add `data` to a stream's buffer and cut it at the FENDs: `{packets, buffer,
  dropped}`, the packets still escaped. A packet longer than 16 KiB is dropped
  up to its FEND and counted in `dropped`, once.
  """
  @spec split(buffer(), binary()) :: {[binary()], buffer(), non_neg_integer()}
  def split(:skip, data) do
    case :binary.split(data, <<@fend>>) do
      [_] -> {[], :skip, 0}
      [_, rest] -> split(<<>>, rest)
    end
  end

  def split(buf, data) do
    {complete, [rest]} =
      (buf <> data) |> :binary.split(<<@fend>>, [:global]) |> Enum.split(-1)

    {long, packets} = Enum.split_with(complete, &(byte_size(&1) > @max_packet))

    if byte_size(rest) > @max_packet,
      do: {packets, :skip, length(long) + 1},
      # a copy, so as not to hold on to the whole read
      else: {packets, :binary.copy(rest), length(long)}
  end

  defp decode(packets, crc) do
    packets
    |> Enum.reject(&(&1 == <<>>))
    |> Enum.map(&unescape/1)
    |> Enum.flat_map(&decode_frame(&1, crc))
  end

  # Verify/strip the link CRC per the configured mode; drop frames that fail.
  # Frames not carrying the configured CRC flag pass through unchanged (SMACK
  # explicitly allows plain command frames alongside checksummed data frames).
  defp decode_frame(<<>>, _crc), do: []

  defp decode_frame(<<cmd, rest::binary>> = full, :smack) when (cmd &&& 0x80) != 0,
    do: check(full, cmd, rest, &FluxNative.smack_crc/1, 0x0000)

  defp decode_frame(<<0x20, rest::binary>> = full, :rmnc),
    do: check(full, 0x20, rest, &FluxNative.kiss_crc/1, 0x7070)

  defp decode_frame(<<cmd, payload::binary>>, _crc), do: [{cmd, payload}]

  defp check(full, cmd, data, crc_fun, residual) when byte_size(data) >= 2 do
    if crc_fun.(full) == residual do
      [{cmd, binary_part(data, 0, byte_size(data) - 2)}]
    else
      []
    end
  end

  defp check(_full, _cmd, _data, _fun, _res), do: []

  defp unescape(bin), do: unescape(bin, <<>>)
  defp unescape(<<@fesc, @tfend, rest::binary>>, acc), do: unescape(rest, acc <> <<@fend>>)
  defp unescape(<<@fesc, @tfesc, rest::binary>>, acc), do: unescape(rest, acc <> <<@fesc>>)
  defp unescape(<<b, rest::binary>>, acc), do: unescape(rest, acc <> <<b>>)
  defp unescape(<<>>, acc), do: acc

  @doc "The KISS reserved bytes, for callers that need them."
  def fend, do: @fend
end
