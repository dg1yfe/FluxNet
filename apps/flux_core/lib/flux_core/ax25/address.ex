defmodule FluxCore.AX25.Address do
  @moduledoc """
  An AX.25 address (callsign + SSID) in **on-air** form.

  On the wire each of the 6 callsign characters is shifted left by one bit; the
  7th octet packs `C R R SSID E`: bit7 = command/response (C), bits6-5 reserved
  (set to 1), bits4-1 = SSID, bit0 = extension/last-address flag. Decode reverses
  the `<< 1` (i.e. `>> 1`). (Verified against the FlexNet on-air decode documented
  in the analysis; standard AX.25.)
  """
  import Bitwise

  defstruct call: "", ssid: 0, command: false, last: false

  @type t :: %__MODULE__{call: String.t(), ssid: 0..15, command: boolean(), last: boolean()}

  @doc "Parse `\"CALL[-SSID]\"` text into an address (SSID defaults to 0)."
  @spec parse(String.t()) :: t()
  def parse(str) when is_binary(str) do
    case String.split(str, "-", parts: 2) do
      [call] -> %__MODULE__{call: String.upcase(call), ssid: 0}
      [call, ssid] -> %__MODULE__{call: String.upcase(call), ssid: String.to_integer(ssid)}
    end
  end

  @doc "Render an address back to `\"CALL[-SSID]\"` text (SSID 0 omitted)."
  @spec to_string(t()) :: String.t()
  def to_string(%__MODULE__{call: call, ssid: 0}), do: call
  def to_string(%__MODULE__{call: call, ssid: ssid}), do: "#{call}-#{ssid}"

  @doc "Encode to the 7-byte on-air form."
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{call: call, ssid: ssid, command: cmd, last: last}) do
    padded = call |> String.upcase() |> String.slice(0, 6) |> String.pad_trailing(6)
    addr = for <<c <- padded>>, into: <<>>, do: <<c <<< 1 &&& 0xFF>>

    octet =
      0x60
      |> bor(if cmd, do: 0x80, else: 0)
      |> bor((ssid &&& 0x0F) <<< 1)
      |> bor(if last, do: 0x01, else: 0)

    addr <> <<octet>>
  end

  @doc "Decode a 7-byte on-air address."
  @spec decode(binary()) :: t()
  def decode(<<a::binary-size(6), octet>>) do
    call = for <<c <- a>>, into: "", do: <<c >>> 1>>

    %__MODULE__{
      call: String.trim_trailing(call),
      ssid: octet >>> 1 &&& 0x0F,
      command: (octet &&& 0x80) != 0,
      last: (octet &&& 0x01) == 1
    }
  end
end
