defmodule FluxNative do
  @moduledoc """
  FluxNet native primitives (Rust NIFs) and thin Elixir helpers over them.

  These are the byte-exact building blocks of the AX.25 stack; they are held to
  the golden vectors in `test/vectors/` (the acceptance gate, FD-7).

  Currently implemented:

    * `crc16_x25/1` — AX.25 frame-check sequence (CRC-16/X-25): poly `0x8408`
      (reflected), init `0xFFFF`, xorout `0xFFFF`, residual `0xF0B8`.
    * `fcs_append/1` / `fcs_check/1` — append / verify the little-endian FCS.
  """
  use Rustler, otp_app: :flux_native, crate: "flux_native"

  @doc """
  CRC-16/X-25 of `data`. Returns the 16-bit checksum as an integer.

  Replaced at load time by the Rust NIF; this body only runs if the NIF failed
  to load.
  """
  @spec crc16_x25(binary()) :: non_neg_integer()
  def crc16_x25(_data), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Append the AX.25 FCS to `data` (checksum in little-endian order), yielding a
  frame that `fcs_check/1` accepts.
  """
  @spec fcs_append(binary()) :: binary()
  def fcs_append(data) when is_binary(data) do
    crc = crc16_x25(data)
    data <> <<crc::little-16>>
  end

  @doc """
  Verify a frame whose last two bytes are a little-endian AX.25 FCS.
  """
  @spec fcs_check(binary()) :: boolean()
  def fcs_check(frame) when is_binary(frame) and byte_size(frame) >= 2 do
    len = byte_size(frame) - 2
    <<data::binary-size(^len), fcs::binary-2>> = frame
    fcs == <<crc16_x25(data)::little-16>>
  end

  def fcs_check(_frame), do: false
end
