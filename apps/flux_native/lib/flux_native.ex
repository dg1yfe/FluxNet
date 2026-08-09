defmodule FluxNative do
  @moduledoc """
  FluxNet native primitives (Rust NIFs) and thin Elixir helpers over them.

  These are the byte-exact building blocks of the AX.25 stack; they are held to
  the golden vectors in `test/vectors/` (the acceptance gate, FD-7).

  Currently implemented:

    * `crc16_x25/1` — AX.25 frame-check sequence (CRC-16/X-25): poly `0x8408`
      (reflected), init `0xFFFF`, xorout `0xFFFF`, residual `0xF0B8`.
    * `fcs_append/1` / `fcs_check/1` — append / verify the little-endian FCS.
    * `build_call/1` / `strcall/1` — text ⇄ FlexNet internal 7-byte callsign.
    * `kiss_crc/1` — RMNC KISS link checksum; `smack_crc/1` — SMACK (CRC-16/ARC).
    * `kiss_frame/3` — full KISS wire frame (FEND/FESC framing + optional CRC).
    * `sixpack_encode/2` / `sixpack_decode/1` — 6PACK serial-TNC packet codec
      (6-bit packing + additive checksum, per the public 6PACK spec by DG2FEF).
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

  @doc """
  Encode text `"CALL[-SSID]"` into the FlexNet internal 7-byte callsign form
  (`[0..5]` = 6 uppercase ASCII, space-padded; `[6]` = `0x30 | (ssid &&& 0x0F)`).
  """
  @spec build_call(String.t()) :: binary()
  def build_call(_text), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Decode a 7-byte internal callsign back to text `"CALL[-SSID]"` (control chars
  in caret notation; space/comma dropped; SSID 0 has no suffix).
  """
  @spec strcall(binary()) :: String.t()
  def strcall(_internal), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  **RMNC** KISS link checksum over `data` (cmd+payload). Non-standard CRC-16
  (poly `0x8408`, non-reflected update, init `0xFFFF`; RX residual `0x7070`) — a
  host↔TNC link-integrity CRC, not the AX.25 FCS. Bit-identical to TheNetNode's
  `rmnc_crc` (Jost DK7WJ, same lineage as FlexNet).
  """
  @spec kiss_crc(binary()) :: non_neg_integer()
  def kiss_crc(_data), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  **SMACK** KISS link checksum over `data` (cmd+payload) — **CRC-16/ARC**
  (reflected poly `0xA001`, init `0x0000`; RX residual `0x0000`). The other
  common KISS link CRC (Schiefer DL5UE / Deyke DK5SG, 1991).
  """
  @spec smack_crc(binary()) :: non_neg_integer()
  def smack_crc(_data), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Build a full KISS wire frame: leading `FEND`, `cmd` + `payload` with FEND/FESC
  escaping, an optional link CRC, trailing `FEND`. `crc_mode`: `0` = none, `1` =
  RMNC (CRC appended hi-then-lo), `2` = SMACK (lo-then-hi). The caller sets the
  CRC flag in `cmd` itself (`0x20` for RMNC, `0x80` for SMACK); the CRC covers
  `cmd`+`payload`.
  """
  @spec kiss_frame(byte(), binary(), 0..2) :: binary()
  def kiss_frame(_cmd, _payload, _crc_mode), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Encode a 6PACK channel-data packet for a serial TNC. `payload` is the packet
  body `TXD · DATA…` (TX-delay byte first); the returned binary is the full
  on-wire frame `SOF · <6-bit-packed payload+CS> · EOF` for the given `channel`
  (0..7). The additive checksum makes `channel + Σ(payload) + CS ≡ 0xFF`.
  """
  @spec sixpack_encode(byte(), binary()) :: binary()
  def sixpack_encode(_channel, _payload), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Decode one on-wire 6PACK frame (`SOF … EOF`). Returns `{:ok, {channel,
  payload}}` when the checksum validates (`payload` = `TXD · DATA…`), or
  `{:error, reason}` (`:bad_frame` | `:bad_sof` | `:bad_checksum`).
  """
  @spec sixpack_decode(binary()) :: {:ok, {byte(), binary()}} | {:error, atom()}
  def sixpack_decode(_wire), do: :erlang.nif_error(:nif_not_loaded)
end
