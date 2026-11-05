defmodule FluxChannel.AS296.Protocol do
  @moduledoc """
  Message bodies between the core and the `flux_as296` sidecar
  (`sidecar/flux_as296/README.md` "Port protocol"; the Rust side is
  `sidecar/flux_as296/src/msg.rs`). Framing is the Port's `packet: 4`; the first
  byte is the tag; integers are big-endian.

  core -> sidecar:
    * `0x01` CONFIG: `mode txd9600 txd4800 txd1200 vid:16 pid:16 flags sel_kind sel_len:16 sel`
      (flags: bit 0 = this station runs its own `flux_flexapi`, bit 1 = refuse
      to open while an original FlexNet kernel runs; sel_kind 0 first, 1 USB
      serial, 2 HID path)
    * `0x02` TX: one RMNC CRC-KISS frame
    * `0x03` SET_TXD: `txd9600 txd4800 txd1200`

  sidecar -> core:
    * `0x81` RX: KISS stream bytes
    * `0x82` STATUS: `version status raw[8]`
    * `0x83` DEVICE: `state info` (0 down, 1 up, 2 refused)
    * `0x84` TX_DONE: `result` (0 ok, 1 busy, 2 error, 3 receive-only, 4 no device)
    * `0x85` LOG: `level text` (0 info, 1 warning, 2 error)
  """

  import Bitwise

  @vid 0x7355

  @doc "Encode CONFIG from a keyword list (see `FluxChannel.AS296` options)."
  @spec config(keyword()) :: binary()
  def config(o) do
    {kind, sel} =
      cond do
        is_binary(o[:usb_serial]) -> {1, o[:usb_serial]}
        is_binary(o[:hid_path]) -> {2, o[:hid_path]}
        true -> {0, ""}
      end

    flags = if(o[:own_shim], do: 1, else: 0) ||| if(o[:refuse_on_flexnet], do: 2, else: 0)

    <<0x01, Keyword.fetch!(o, :mode), Keyword.fetch!(o, :txd9600), Keyword.fetch!(o, :txd4800),
      Keyword.fetch!(o, :txd1200), Keyword.get(o, :vid, @vid)::16, Keyword.fetch!(o, :pid)::16,
      flags, kind, byte_size(sel)::16, sel::binary>>
  end

  @spec tx(binary()) :: binary()
  def tx(kiss) when is_binary(kiss), do: <<0x02, kiss::binary>>

  @spec set_txd(byte(), byte(), byte()) :: binary()
  def set_txd(t9600, t4800, t1200), do: <<0x03, t9600, t4800, t1200>>

  @tx_results %{0 => :ok, 1 => :busy, 2 => :error, 3 => :receive_only, 4 => :no_device}
  @states %{0 => :down, 1 => :up, 2 => :refused}
  @levels %{0 => :info, 1 => :warning, 2 => :error}

  @doc "Decode a sidecar message."
  @spec decode(binary()) ::
          {:rx, binary()}
          | {:status, byte(), byte(), binary()}
          | {:device, atom(), String.t()}
          | {:tx_done, atom()}
          | {:log, atom(), String.t()}
          | {:unknown, binary()}
  def decode(<<0x81, bytes::binary>>), do: {:rx, bytes}
  def decode(<<0x82, v, s, raw::binary-8>>), do: {:status, v, s, raw}
  def decode(<<0x83, st, info::binary>>), do: {:device, Map.get(@states, st, :down), info}
  def decode(<<0x84, r>>), do: {:tx_done, Map.get(@tx_results, r, :error)}
  def decode(<<0x85, l, text::binary>>), do: {:log, Map.get(@levels, l, :info), text}
  def decode(other), do: {:unknown, other}
end
