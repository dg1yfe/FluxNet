defmodule FluxChannel.KISS do
  @moduledoc """
  KISS framing/deframing for the serial & TCP channels.

  TX reuses the `FluxNative.kiss_frame/3` primitive (FEND/FESC escaping; the
  FlexNet SMACK checksum is opt-in via `cmd 0x20`). Standard KISS to a TNC uses
  data command `0x00` and no link checksum — the TNC/modem adds the AX.25 FCS.

  RX (`deframe/1`) is a pure Elixir de-escaper/splitter (a stream state machine
  lives in the channel process; this handles a whole buffer at once).
  """

  @fend 0xC0
  @fesc 0xDB
  @tfend 0xDC
  @tfesc 0xDD

  @doc "Wrap raw AX.25 bytes in a KISS data frame (default: plain, cmd 0x00)."
  @spec frame(binary(), byte(), boolean()) :: binary()
  def frame(ax25, cmd \\ 0x00, checksum \\ false) when is_binary(ax25) do
    FluxNative.kiss_frame(cmd, ax25, checksum)
  end

  @doc """
  Split a buffer of KISS bytes into `{frames, remainder}` where each frame is
  `{cmd, payload}` (payload de-escaped). `remainder` is any trailing bytes after
  the last FEND (an incomplete frame) to be prepended to the next read.
  """
  @spec deframe(binary()) :: {[{byte(), binary()}], binary()}
  def deframe(bin) when is_binary(bin) do
    parts = :binary.split(bin, <<@fend>>, [:global])
    {complete, [remainder]} = Enum.split(parts, -1)

    frames =
      complete
      |> Enum.reject(&(&1 == <<>>))
      |> Enum.map(&unescape/1)
      |> Enum.map(fn
        <<cmd, payload::binary>> -> {cmd, payload}
        <<>> -> {nil, <<>>}
      end)

    {frames, remainder}
  end

  defp unescape(bin), do: unescape(bin, <<>>)
  defp unescape(<<@fesc, @tfend, rest::binary>>, acc), do: unescape(rest, acc <> <<@fend>>)
  defp unescape(<<@fesc, @tfesc, rest::binary>>, acc), do: unescape(rest, acc <> <<@fesc>>)
  defp unescape(<<b, rest::binary>>, acc), do: unescape(rest, acc <> <<b>>)
  defp unescape(<<>>, acc), do: acc

  @doc "The KISS reserved bytes, for callers that need them."
  def fend, do: @fend
end
