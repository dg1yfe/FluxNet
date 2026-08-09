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
  carried in the returned state across reads.
  """
  import Bitwise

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
    txd = Keyword.get(opts, :txd, 0)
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
    {rev, state} =
      for <<b <- bytes>>, reduce: {[], state} do
        {frames, st} -> step(b, frames, st)
      end

    {Enum.reverse(rev), state}
  end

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
