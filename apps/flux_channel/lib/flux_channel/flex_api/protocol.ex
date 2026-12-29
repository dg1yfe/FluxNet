defmodule FluxChannel.FlexApi.Protocol do
  @moduledoc """
  Body codec for the FlexNet-API shim bridge (the `flux_flexapi` sidecar ⇄ this
  core gateway). Message framing is the Erlang Port's `packet: 4`, so this module
  deals only with message **bodies**.

  Two one-way families (nothing blocks), matching the sidecar's `src/bridge.rs`:

    * **actions** (sidecar → core), first byte a tag — `INIT`, `CONNECT`,
      `SEND`, `SEND_UI`, `DISCONNECT`, `MONITOR_SET`. QSO numbers are assigned by
      the sidecar, so no reply is needed.
    * **pushes** (core → sidecar), first byte a tag — `RX`, `LINK_STATE`,
      `CH_STATE`, `MONITOR`, `RX_FRAME`, … — that keep the sidecar's read mirror
      fresh.
  """

  # Action tags (sidecar → core).
  @a_init 0x01
  @a_connect 0x10
  @a_send 0x11
  @a_send_ui 0x12
  @a_disconnect 0x14
  @a_set_pid 0x15
  @a_resp_dm 0x16
  @a_monitor_set 0x17
  @a_accept 0x18
  @a_refuse 0x19
  @a_drop 0x1A
  @a_set_link 0x1B
  @a_tx_raw 0x1C
  # SET_CHMODE = {u8 chan; u16 mode LE} (set_chmode): the port mode word
  @a_set_chmode 0x1D
  # RX_DONE = {u16 qso}: the app has read one received I-frame completely
  @a_rx_done 0x1E

  # Push tags (core → sidecar).
  @p_rx 0x80
  @p_link_state 0x81
  @p_ch_state 0x82
  @p_monitor 0x83
  @p_routes 0x84
  @p_ident 0x85
  @p_rx_frame 0x86
  @p_incoming 0x87
  @p_ready 0x88
  @p_tx_status 0x89
  # CH_MODE = {u8 chan; u16 mode LE}: the port mode word get_chmode answers
  @p_ch_mode 0x8A
  # CH_FRAMES = {u8 chan; u32 sent LE; u32 received LE}
  @p_ch_frames 0x8B
  # LINK_STATS = {u16 qso LE; u8 retries; u16 srtt_ticks LE}
  @p_link_stats 0x8C

  @typedoc "A decoded action from the sidecar."
  @type action ::
          :init
          | {:connect, qso :: non_neg_integer(), port :: byte(), path :: binary(),
             %{own: binary(), mode: byte(), desc_mode: byte()}}
          | {:send, qso :: non_neg_integer(), pid :: byte(), data :: binary()}
          | {:send_ui, port :: byte(), path :: binary(), pid :: byte(), data :: binary()}
          | {:disconnect, qso :: non_neg_integer(), :flush | :abort | :discard | :release}
          | {:monitor_set, on? :: boolean()}
          | {:set_pid, qso :: non_neg_integer(), pid :: byte()}
          | {:resp_dm, port :: byte(), own :: binary(), path :: binary()}
          | {:accept, qso :: non_neg_integer(), ref :: non_neg_integer()}
          | {:refuse, qso :: non_neg_integer(), ref :: non_neg_integer()}
          | {:drop, qso :: non_neg_integer(), ref :: non_neg_integer()}
          | {:set_link, a :: non_neg_integer(), b :: non_neg_integer()}
          | {:tx_raw, port :: byte(), ax25 :: binary()}
          | {:rx_done, qso :: non_neg_integer()}
          | {:unknown, tag :: byte(), body :: binary()}

  @typedoc "A push the core sends toward the sidecar's mirror."
  @type push ::
          {:rx, qso :: non_neg_integer(), pid :: byte(), data :: binary()}
          | {:link_state, qso :: non_neg_integer(), state :: byte()}
          | {:ch_state, chan :: byte(), state :: byte()}
          | {:monitor, port :: byte(), :rx | :tx, ax25 :: binary()}
          | {:ident, chan :: byte(), text :: binary()}
          | {:ch_mode, chan :: byte(), mode :: non_neg_integer()}
          | {:ch_frames, chan :: byte(), sent :: non_neg_integer(), recv :: non_neg_integer()}
          | {:link_stats, qso :: non_neg_integer(), retries :: non_neg_integer(),
             srtt_ticks :: non_neg_integer()}
          | {:rx_frame, port :: byte(), ax25 :: binary()}
          | {:incoming, ref :: non_neg_integer(), port :: byte(), ax25 :: binary()}
          | :ready
          | {:tx_status, qso :: non_neg_integer(), backlog :: non_neg_integer(), flags :: byte()}
          | {:routes,
             [{dest :: String.t(), neighbour :: String.t(), metric :: byte(), type :: byte()}]}

  @doc "Decode an action body from the sidecar."
  @spec decode_action(binary()) :: action()
  def decode_action(<<@a_init, _::binary>>), do: :init

  # CONNECT = {u16 qso; u8 port; u8 mode; u8 desc_mode; own NUL; path}. `own` is
  # the FRAME descriptor's +0x07 (the app's own call/SSID), `mode` the
  # l2_init_qso request byte (1 = connect), `desc_mode` the descriptor's +0x11.
  def decode_action(<<@a_connect, qso::little-16, port, mode, desc_mode, rest::binary>>) do
    {own, path} = split_cstr(rest)
    {:connect, qso, port, path, %{own: own, mode: mode, desc_mode: desc_mode}}
  end

  # SEND = {u16 qso; u8 pid; data}; pid 0 = the link's own PID (l2_puts).
  def decode_action(<<@a_send, qso::little-16, pid, data::binary>>),
    do: {:send, qso, pid, data}

  def decode_action(<<@a_send_ui, port, rest::binary>>) do
    {path, <<pid, data::binary>>} = split_cstr(rest)
    {:send_ui, port, path, pid, data}
  end

  # DISCONNECT = {u16 qso; u8 kind} from l2_bef (bridge.rs `disconnect`): kind 0
  # = func 4 (:flush: DISC once the queued data is acked), 1 = func 3 (:abort,
  # DM), 2 = func 5 (:discard the queued data, DISC at once), 3 = func 6
  # (:release locally, nothing sent). No kind byte = 0.
  def decode_action(<<@a_disconnect, qso::little-16, 1, _::binary>>),
    do: {:disconnect, qso, :abort}

  def decode_action(<<@a_disconnect, qso::little-16, 2, _::binary>>),
    do: {:disconnect, qso, :discard}

  def decode_action(<<@a_disconnect, qso::little-16, 3, _::binary>>),
    do: {:disconnect, qso, :release}

  def decode_action(<<@a_disconnect, qso::little-16, _::binary>>),
    do: {:disconnect, qso, :flush}

  def decode_action(<<@a_monitor_set, on, _::binary>>), do: {:monitor_set, on != 0}

  # SET_PID = {u16 qso; u8 pid} (l2_set_pid)
  def decode_action(<<@a_set_pid, qso::little-16, pid, _::binary>>), do: {:set_pid, qso, pid}

  # RESP_DM = {u8 port; own NUL; path} (l2_resp_dm)
  def decode_action(<<@a_resp_dm, port, rest::binary>>) do
    {own, path} = split_cstr(rest)
    {:resp_dm, port, own, path}
  end

  # ACCEPT / REFUSE = {u16 qso; u16 ref}: the app answered the pending incoming
  # connect `ref` (INCOMING push) with l2_bef func 2 (UA) or 3 (DM).
  def decode_action(<<@a_accept, qso::little-16, ref::little-16, _::binary>>),
    do: {:accept, qso, ref}

  def decode_action(<<@a_refuse, qso::little-16, ref::little-16, _::binary>>),
    do: {:refuse, qso, ref}

  # DROP = {u16 qso; u16 ref}: l2_bef 4/5/6 on a pending connect: forget it, no frame.
  def decode_action(<<@a_drop, qso::little-16, ref::little-16, _::binary>>),
    do: {:drop, qso, ref}

  # TX_RAW = {u8 port; raw AX.25 frame}: l2_tx_frame, built by the sidecar the
  # way the kernel's on-air builder does (bridge.rs on_air_frame).
  def decode_action(<<@a_tx_raw, port, raw::binary>>), do: {:tx_raw, port, raw}

  def decode_action(<<@a_set_chmode, chan, mode::little-16, _::binary>>),
    do: {:set_chmode, chan, mode}

  # SET_LINK = {u16 a; u16 b} (l2_set_link): cross-connect QSOs a and b.
  def decode_action(<<@a_set_link, a::little-16, b::little-16, _::binary>>),
    do: {:set_link, a, b}

  def decode_action(<<@a_rx_done, qso::little-16, _::binary>>), do: {:rx_done, qso}

  def decode_action(<<tag, body::binary>>), do: {:unknown, tag, body}

  @doc "Encode a push descriptor into a body for the sidecar."
  @spec encode_push(push()) :: binary()
  # RX = {u16 qso; u8 PID; info}: one received I-frame (l2_get_i serves one
  # frame per call, as {u16 len; u8 PID; info}).
  def encode_push({:rx, qso, pid, data}), do: <<@p_rx, qso::little-16, pid, data::binary>>
  def encode_push({:link_state, qso, st}), do: <<@p_link_state, qso::little-16, st>>
  def encode_push({:ch_state, chan, st}), do: <<@p_ch_state, chan, st>>
  # MONITOR = {u8 port; u8 dir (0 rx, 1 tx); raw AX.25 frame}. The sidecar turns
  # it into the l2_get_monitor record (FRAME descriptor + payload).
  # IDENT = {u8 chan; ascii text; NUL}: what get_ident (0x25) answers for chan.
  def encode_push({:ident, chan, text}), do: <<@p_ident, chan, text::binary, 0>>
  def encode_push({:ch_mode, chan, mode}), do: <<@p_ch_mode, chan, mode::little-16>>

  def encode_push({:ch_frames, chan, sent, recv}),
    do: <<@p_ch_frames, chan, sent::little-32, recv::little-32>>

  def encode_push({:link_stats, qso, retries, srtt_ticks}),
    do: <<@p_link_stats, qso::little-16, min(retries, 255), min(srtt_ticks, 0xFFFF)::little-16>>

  def encode_push({:monitor, port, dir, data}),
    do: <<@p_monitor, port, if(dir == :tx, do: 1, else: 0), data::binary>>

  # RX_FRAME = {u8 port; raw AX.25 frame}: every frame received on a port (not
  # gated by monitoring). The sidecar's listen slots match it (l2_get_ui).
  def encode_push({:rx_frame, port, data}), do: <<@p_rx_frame, port, data::binary>>

  # INCOMING = {u16 ref; u8 port; raw SABM}: a connect to one of the station's
  # calls that no link answers; the sidecar queues it in a listen slot.
  def encode_push({:incoming, ref, port, data}),
    do: <<@p_incoming, ref::little-16, port, data::binary>>

  # READY = {}: the port states and idents pushed before it are complete; the
  # sidecar's ax_init waits for it (Dispatch appends it to every INIT's pushes).
  def encode_push(:ready), do: <<@p_ready>>

  # TX_STATUS = {u16 qso; u8 backlog; u8 flags}: the QSO's I-frames queued or
  # unacknowledged (capped at 255) and 0x08 REJ outstanding | 0x10 peer busy;
  # the sidecar's l2_stat(1)/(0) and l2_ialloc flow check read them.
  def encode_push({:tx_status, qso, n, flags}),
    do: <<@p_tx_status, qso::little-16, min(n, 255), flags>>

  # Routes: repeated [dest\0][neighbour\0][metric][type]; a neighbour "#N" = port N.
  def encode_push({:routes, routes}) do
    Enum.reduce(routes, <<@p_routes>>, fn {dest, nb, metric, type}, acc ->
      acc <> dest <> <<0>> <> nb <> <<0>> <> <<metric, type>>
    end)
  end

  defp split_cstr(bin) do
    case :binary.split(bin, <<0>>) do
      [s, rest] -> {s, rest}
      [s] -> {s, <<>>}
    end
  end
end
