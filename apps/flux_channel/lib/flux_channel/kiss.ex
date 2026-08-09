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

  RX (`deframe/2`) is a pure Elixir de-escaper/splitter (a stream state machine
  lives in the channel process; this handles a whole buffer at once). When a `crc`
  mode is set it verifies and strips the CRC of matching frames and **drops**
  frames that fail the check; non-checksummed frames pass through.
  """
  import Bitwise

  @fend 0xC0
  @fesc 0xDB
  @tfend 0xDC
  @tfesc 0xDD

  @cmd %{none: 0x00, rmnc: 0x20, smack: 0x80}
  @mode %{none: 0, rmnc: 1, smack: 2}

  @doc """
  Wrap raw AX.25 bytes in a KISS data frame. `crc` is `:none` (default, plain
  KISS), `:rmnc`, or `:smack` — it selects both the command byte and the CRC.
  """
  @spec frame(binary(), :none | :rmnc | :smack) :: binary()
  def frame(ax25, crc \\ :none) when is_binary(ax25) do
    FluxNative.kiss_frame(Map.fetch!(@cmd, crc), ax25, Map.fetch!(@mode, crc))
  end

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

    frames =
      complete
      |> Enum.reject(&(&1 == <<>>))
      |> Enum.map(&unescape/1)
      |> Enum.flat_map(&decode_frame(&1, crc))

    {frames, remainder}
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
