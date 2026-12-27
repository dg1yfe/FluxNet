defmodule FluxCore.AX25.Frame do
  @moduledoc """
  AX.25 (v2.0, modulo-8) frame encode/decode — the on-air frame *without* the
  FCS (the TNC/modem appends the CRC-16/X-25; see `FluxNative.fcs_append/1`).

  Supported control types: `:i` (information), `:rr`/`:rnr`/`:rej` (supervisory),
  and the unnumbered frames `:sabm`/`:disc`/`:ua`/`:dm`/`:ui`/`:frmr`. Only the
  no-layer-3 PID `0xF0` is used by the L2 engine; other PIDs round-trip verbatim.
  The codec also preserves SREJ and unrecognised unnumbered controls and their
  following bytes for digipeating.

  Command/response encoding follows AX.25 v2.2: in a *command* frame the
  destination C-bit is 1 and the source C-bit is 0; in a *response* it is
  reversed. `command:` on the struct drives both.
  """
  import Bitwise
  alias FluxCore.AX25.Address

  @pid_no_l3 0xF0

  # dest/src default to an empty address (the L2 engine fills them before TX);
  # non-nil defaults also give the type checker real field types.
  defstruct dest: %Address{},
            src: %Address{},
            digis: [],
            type: nil,
            command: false,
            pf: false,
            ns: 0,
            nr: 0,
            pid: @pid_no_l3,
            info: <<>>,
            # a received I/UI frame may be missing its PID byte
            missing_pid: false,
            # the source C-bit as received (decode/1); nil for frames built here
            src_c: nil,
            # the control byte as received (decode/1), for monitors and unknown U frames
            ctrl: nil,
            # DAMA-marked: bit 0x20 of the source SSID octet clear (FluxCore.Dama)
            dama: false

  @type t :: %__MODULE__{}

  @doc "Encode a frame to on-air bytes (no FCS). Requires `dest`/`src` addresses."
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{dest: %Address{} = d, src: %Address{} = s} = f) do
    digis = f.digis || []
    dest = Address.encode(%Address{d | command: f.command, last: false})
    # src is the last address only when there are no digipeaters.
    src = Address.encode(%Address{s | command: src_c(f), last: digis == []})
    src = if f.dama, do: dama_mark(src), else: src
    digi_bin = encode_digis(digis)
    ctrl = control_encode(f)

    dest <> src <> digi_bin <> <<ctrl>> <> encode_tail(f)
  end

  # Preserve an absent PID when repeating a received frame. If an editor adds
  # information or changes the PID, the edited frame gets its PID on air.
  defp encode_tail(%{type: t, missing_pid: true, pid: @pid_no_l3, info: <<>>})
       when t in [:i, :ui],
       do: <<>>

  defp encode_tail(%{type: t, pid: pid, info: info}) when t in [:i, :ui],
    do: <<pid || @pid_no_l3>> <> (info || <<>>)

  defp encode_tail(%{info: info}), do: info || <<>>

  # v2 frames have opposite C-bits (derived from :command). A received AX.25
  # v1 frame has equal ones; keep them so a decoded frame re-encodes byte for
  # byte (the FlexNet-API shim parses the re-encoded bytes: its monitor shows
  # v1 as address mode 0; vector monitor.rx_UI_v1).
  defp src_c(%{src_c: c, command: c}) when is_boolean(c), do: c
  defp src_c(%{command: cmd}), do: not cmd

  # The DAMA mark: bit 0x20 of the source SSID octet cleared.
  defp dama_mark(<<call::binary-6, octet>>), do: <<call::binary, Bitwise.band(octet, 0xDF)>>

  # Digipeaters follow src; the final address carries the last-address bit.
  defp encode_digis([]), do: <<>>

  defp encode_digis(digis) do
    last = length(digis)

    digis
    |> Enum.with_index(1)
    |> Enum.reduce(<<>>, fn {%Address{} = digi, i}, acc ->
      acc <> Address.encode(%Address{digi | last: i == last})
    end)
  end

  @doc """
  Decode on-air bytes into a frame struct. A frame with a "-" in one of its
  callsigns is `{:error, :bad_address}`: as text ("CALL-SSID") such a call
  cannot be told from another station's.
  """
  @spec decode(binary()) :: {:ok, t()} | {:error, atom()}
  def decode(bin) when is_binary(bin) do
    case decode_addresses(bin, []) do
      {:ok, [dest, src | digis] = all, <<ctrl, tail::binary>>} ->
        base = classify(ctrl, tail)

        frame = %__MODULE__{
          dest: dest,
          src: src,
          digis: digis,
          command: dest.command,
          type: base.type,
          pf: base.pf,
          ns: Map.get(base, :ns, 0),
          nr: Map.get(base, :nr, 0),
          pid: Map.get(base, :pid, @pid_no_l3),
          info: Map.get(base, :info, <<>>),
          missing_pid: base.type in [:i, :ui] and tail == <<>>,
          src_c: src.command,
          ctrl: ctrl,
          dama: FluxCore.Dama.marked?(bin)
        }

        if Enum.any?(all, &String.contains?(&1.call, "-")),
          do: {:error, :bad_address},
          else: {:ok, frame}

      _ ->
        {:error, :malformed}
    end
  end

  # ---- convenience constructors ------------------------------------------------
  def sabm(pf \\ true), do: %__MODULE__{type: :sabm, command: true, pf: pf}
  def disc(pf \\ true), do: %__MODULE__{type: :disc, command: true, pf: pf}
  def ua(pf \\ true), do: %__MODULE__{type: :ua, command: false, pf: pf}
  def dm(pf \\ true), do: %__MODULE__{type: :dm, command: false, pf: pf}
  def rr(nr, command, pf), do: %__MODULE__{type: :rr, command: command, pf: pf, nr: nr}
  def rnr(nr, command, pf), do: %__MODULE__{type: :rnr, command: command, pf: pf, nr: nr}
  def rej(nr, command, pf), do: %__MODULE__{type: :rej, command: command, pf: pf, nr: nr}

  def info(ns, nr, payload, pf \\ false, pid \\ @pid_no_l3),
    do: %__MODULE__{
      type: :i,
      command: true,
      pf: pf,
      ns: ns,
      nr: nr,
      pid: pid,
      info: payload
    }

  @doc "A UI (unnumbered information) frame — connectionless, e.g. a beacon."
  def ui(payload, pid \\ @pid_no_l3),
    do: %__MODULE__{type: :ui, command: true, pf: false, pid: pid, info: payload}

  # ---- control-byte encode -----------------------------------------------------
  defp control_encode(%{type: :i, ns: ns, nr: nr, pf: pf}),
    do: (nr &&& 7) <<< 5 ||| pfbit(pf) ||| (ns &&& 7) <<< 1

  defp control_encode(%{type: :rr, nr: nr, pf: pf}), do: (nr &&& 7) <<< 5 ||| pfbit(pf) ||| 0x01
  defp control_encode(%{type: :rnr, nr: nr, pf: pf}), do: (nr &&& 7) <<< 5 ||| pfbit(pf) ||| 0x05
  defp control_encode(%{type: :rej, nr: nr, pf: pf}), do: (nr &&& 7) <<< 5 ||| pfbit(pf) ||| 0x09
  defp control_encode(%{type: :srej, nr: nr, pf: pf}), do: (nr &&& 7) <<< 5 ||| pfbit(pf) ||| 0x0D

  defp control_encode(%{type: :sabm, pf: pf}), do: 0x2F ||| pfbit(pf)
  defp control_encode(%{type: :disc, pf: pf}), do: 0x43 ||| pfbit(pf)
  defp control_encode(%{type: :ua, pf: pf}), do: 0x63 ||| pfbit(pf)
  defp control_encode(%{type: :dm, pf: pf}), do: 0x0F ||| pfbit(pf)
  defp control_encode(%{type: :ui, pf: pf}), do: 0x03 ||| pfbit(pf)
  defp control_encode(%{type: :frmr, pf: pf}), do: 0x87 ||| pfbit(pf)
  defp control_encode(%{type: :unknown, ctrl: ctrl, pf: pf}), do: (ctrl &&& 0xEF) ||| pfbit(pf)

  defp pfbit(true), do: 0x10
  defp pfbit(false), do: 0x00

  # ---- decode helpers ----------------------------------------------------------
  defp decode_addresses(<<a::binary-size(7), rest::binary>>, acc) do
    addr = Address.decode(a)
    acc = acc ++ [addr]

    cond do
      addr.last -> {:ok, acc, rest}
      # safety bound (2 endpoints + up to 8 digipeaters)
      length(acc) >= 10 -> {:error, :too_many_addresses}
      true -> decode_addresses(rest, acc)
    end
  end

  defp decode_addresses(_, _), do: {:error, :short}

  defp classify(ctrl, tail) do
    cond do
      (ctrl &&& 1) == 0 ->
        {pid, info} = split_pid(tail)

        %{
          type: :i,
          pf: pf?(ctrl),
          ns: ctrl >>> 1 &&& 7,
          nr: ctrl >>> 5 &&& 7,
          pid: pid,
          info: info
        }

      (ctrl &&& 3) == 1 ->
        %{type: s_type(ctrl >>> 2 &&& 3), pf: pf?(ctrl), nr: ctrl >>> 5 &&& 7, info: tail}

      true ->
        case u_type(ctrl &&& 0xEF) do
          :ui ->
            {pid, info} = split_pid(tail)
            %{type: :ui, pf: pf?(ctrl), pid: pid, info: info}

          other ->
            %{type: other, pf: pf?(ctrl), info: tail}
        end
    end
  end

  defp pf?(ctrl), do: (ctrl &&& 0x10) != 0
  defp split_pid(<<pid, info::binary>>), do: {pid, info}
  defp split_pid(<<>>), do: {@pid_no_l3, <<>>}

  defp s_type(0), do: :rr
  defp s_type(1), do: :rnr
  defp s_type(2), do: :rej
  defp s_type(3), do: :srej

  defp u_type(0x2F), do: :sabm
  defp u_type(0x43), do: :disc
  defp u_type(0x63), do: :ua
  defp u_type(0x0F), do: :dm
  defp u_type(0x03), do: :ui
  defp u_type(0x87), do: :frmr
  defp u_type(_), do: :unknown
end
