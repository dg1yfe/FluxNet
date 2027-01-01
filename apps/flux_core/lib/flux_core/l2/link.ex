defmodule FluxCore.L2.Link do
  @moduledoc """
  An AX.25 (v2.x, modulo-8) connected-mode Layer-2 link as an OTP `gen_statem` —
  one process per link (the isolated, supervised replacement for the original's
  fixed link table), with the connected-mode state machine of the AX.25
  specification and FlexNet's observable link behaviour.

  ## States
  `:disconnected` → `:awaiting_connection` → `:connected` ⇄ `:timer_recovery`,
  and `:connected`/`:timer_recovery` → `:awaiting_release` → `:disconnected`.

  ## Protocol coverage
    * Link setup/teardown: SABM/UA/DISC/DM.
    * Information transfer: I-frames with modulo-8 V(S)/V(R)/V(A), a `k`-frame
      send window, and RR acknowledgement.
    * **Error recovery: REJ** (both directions) and the **timer-recovery** state
      driven by T1 with polled RR(P=1) enquiry, up to N2 attempts. T1 starts
      with the first outstanding I-frame and is restarted or stopped only by a
      frame that acknowledges outstanding I-frames or answers the enquiry, so
      other traffic does not keep a lost frame from being made good. Recovery
      ends with the answer (F=1) or when a frame acknowledges everything.
    * **Flow control: RNR** in both directions. A busy peer gets no I-frames,
      new or repeated, until it sends RR or REJ, and is polled meanwhile (below).
      While the owner is busy, see "Own receiver busy" below.
    * **T3 idle keepalive** poll when the link is up but idle.
    * N(R) validity checking (out-of-window ⇒ DM + disconnect).
    * P/F: a received command with P=1 is answered by a response with F=1.

  Out of scope (documented, not yet built): SREJ, extended (modulo-128)
  sequencing, digipeater paths, segmentation.

  ## Lost frames
  A REJ is sent once; if it is lost, or a frame has nothing behind it to show
  the gap, a checkpoint recovers it. On an ordinary link a response with F=1
  whose N(R) leaves frames out has them sent again at once (after RNR, when the
  peer is ready), and T1 asks for such a response. A DAMA slave treats the
  master's poll (RR or REJ command with P) as the checkpoint, as a FlexNet
  slave does: behind its RR F it sends the oldest unacknowledged frame again,
  then one per poll or new acknowledgement until none is left, and nothing new
  meanwhile. It sends only when polled, also after a REJ.

  ## How long a silent peer is tolerated
  T1 follows the measured round trip, which on an Internet or cable link is a
  small fraction of `:t1`. That makes the retries quick, not the patience short:
  a link is given up after `:n2` tries *and* once `:patience` has passed since
  the peer was last heard (`:connect_n2` and `:connect_patience` for a call).
  Both default to what `:t1` and `:n2` describe (t1 + 2 t1 + 4 t1 ..., capped
  at `:t1_max`: 45 s as they come). Tries beyond `:n2` are spaced at most an
  eighth of the patience apart, so a peer that is back is soon noticed. On a
  link whose measured T1 is long, `:n2` tries take longer than that anyway and
  nothing changes. DAMA links keep their own T1.

  `routing_timing/1` raises the bound for a routing link with the default
  timing to what FlexNet allows: 80 s when up, 53 s for a call.

  ## Both ends calling, and a repeated SABM
  A SABM that crosses our own is answered with UA, and the link stays in setup
  until our own SABM is answered (AX.25 v2.2: collision of equal commands), so
  neither end sends anything under numbers the other then resets. Our SABM is
  repeated one T1 after the first such SABM if no UA has come.

  A SABM on a link that is up, before any I or supervisory frame has come from
  the peer, is the same setup again (our UA, or our acknowledgement of its
  crossed call, did not reach it): UA, and everything queued or unacknowledged
  is sent again from N(S)=0. The owner is told `:reset` as for any SABM on a
  link that is up (with `notify_role`, `:crossed` instead). Once the peer has
  been heard, a SABM is a reset: the counters start again and what was under
  way is dropped.

  ## Own receiver busy (`set_busy/2`)
  As AX.25 v2.0/v2.2 describe it (6.4.2.2, 6.4.10 and the v2.2 state diagrams):

    * Becoming busy sends RNR with the current N(R).
    * An I-frame that arrives while busy is discarded: not delivered, not kept,
      V(R) unchanged, no REJ. Its N(R) still acknowledges our own frames. With
      P set it is answered with RNR F. Without P, RNR is repeated only for the
      frame numbered V(R), that is once for each time the peer starts (again)
      from where we stopped, not once for each frame of a burst.
    * Supervisory frames are handled as usual; a poll gets RNR F. Our own
      I-frames still go out.
    * Becoming ready sends REJ if I-frames were discarded (or one is still
      missing), so the peer sends them again at once, else RR. On a link without
      DAMA this is a command with P, and T1 runs (timer recovery) until it is
      answered, so a lost frame is made good by our own enquiry. A DAMA master
      sends a response: its polls do that. A DAMA slave speaks only when polled:
      busy and ready again send nothing, and the answer to the next poll says
      RNR, RR or REJ.
    * If the peer resets the link (SABM) while we are busy, the owner still
      cannot take data: UA is followed by RNR. A new connection starts ready.

  A busy peer is polled (RR or RNR with P) every T1, at least, on a timer that
  other traffic does not restart: its RR may be lost while data keeps coming
  from it. DAMA links have the master's polls instead.

  ## DAMA (`FluxCore.Dama`)
  A channel that applies port modes hands frames over with `deliver/3` and a
  DAMA context `%{role, coord, scale}`. `role: :master` (port `m`): the link
  sends I-frames only when its port's poll scheduler (`coord`) polls it
  (`{:dama_poll, scale}`), or at once after an in-sequence I-frame from the
  station: a burst of at most window - outstanding frames, P on the last
  (also when the burst load would pass the DAMA value), else RR with P. The
  window starts at 2 and grows by 1, up to 7, whenever a received frame
  acknowledges everything outstanding. T1 (scale / 16 x 128 + 900 ticks)
  starts at a poll when it is not running and stops on any frame from the
  station; when it runs out the link is dropped silently (no DISC, no DM);
  there are no fast retries and no T3. `role: :auto` (no `m`, no `u`): a
  DAMA-marked frame makes it a slave link, an unmarked one ends that. A slave
  link has the same long T1, does not poll on its own (T3 off), sends
  I-frames only while its port is open (a marked poll), and an application
  disconnect drops it locally without DISC; later polls get DM with F
  (measured; provisional, the cause is not established). The port gate
  (`coord`) decides when a slave port transmits. The link tells `coord` `{:dama_join, link, kind, up?, hop}`,
  `{:dama_leave, link}`, `{:dama_up | :dama_down, link}` and, as master,
  `{:dama_credit, link, :queued | :i_rx | :empty_poll}`.

  ## Owner notifications
  `{:l2, link_pid, event}` where event is `:connected`, `{:data, binary}` (or
  `{:data, binary, pid}` with `data_pid: true`), `{:disconnected, reason}`
  (`:local`, `:remote`, `:refused`, `:timeout`, `:error`, `:abort`), with
  `notify_role: true` `{:connected, :outgoing | :incoming}` (`:incoming` also
  when both ends called) and `:crossed` (the peer sent SABM again before
  anything else was heard from it), and with
  `notify_tx: true` `{:tx_status, backlog, flags}` whenever the send backlog
  (queued + unacknowledged I-frames) or the REJ/peer-busy flags change, and
  with `notify_reset: true` `:reset` when the peer resets the link that is up
  (a new SABM, answered with UA; the counters start again).

  A link monitors its owner and stops when the owner ends, so no orphaned link
  keeps answering for its address; a link that is up sends DISC as it goes
  (`terminate/3`). `disconnect_all/2` lets an owner close its links in order
  before it stops.

  ## Config (`start_link/1` opts)
    * `:local` / `:remote` — `"CALL[-SSID]"` (required)
    * `:tx` — 1-arity fun sending on-air bytes to the channel (required)
    * `:owner` — pid for notifications (default: caller)
    * `:t1` ms (default 3000), `:t3` ms idle keepalive (default 180000),
      `:n2` max tries (default 4)
    * `:rx_hold` — `{high, low}`: the link goes busy when `high` delivered
      I-frames have not been taken (`took/1`), and ready again at `low`. An
      owner that hands them on to another link uses `FluxCore.L2.Relay`. To
      take nothing more at all it calls `set_busy/2` and no longer `took/1`
    * `:patience`, `:connect_patience` ms — how long a silent peer is
      tolerated at least (above)
    * `:connect_n2`, `:connect_t1` — max tries and T1 during connection setup
      (defaults to the normal link timers)
    * `:paclen` — max info bytes per I-frame (N1, default 256); longer sends are
      split into several I-frames. `:infinity` sends each payload as one frame.
  """
  @behaviour :gen_statem
  alias FluxCore.AX25.{Address, Frame}

  @default_t1 3_000
  @default_t3 180_000
  @default_t1_max 30_000
  @default_n2 4
  @window 4
  # Never retransmit faster than this, however small the measured RTT.
  @t1_floor 100
  # a FlexNet node polls a silent neighbour about 80 s, and calls about 53 s
  @routing_timing [patience: 80_000, connect_patience: 53_000]

  # Non-nil defaults give the type checker real field types (init/1 overwrites
  # local/remote/tx/owner/t1/t3/n2 with the caller's values).
  defstruct local: %Address{},
            remote: %Address{},
            tx: &Function.identity/1,
            owner: nil,
            # report received data as {:data, info, pid} instead of {:data, info}
            data_pid: false,
            t1: @default_t1,
            t3: @default_t3,
            t1_max: @default_t1_max,
            n2: @default_n2,
            connect_n2: @default_n2,
            connect_t1: nil,
            # how long a silent peer is tolerated at least (ms)
            patience: nil,
            connect_patience: nil,
            # since when the peer has left a poll or a call unanswered
            silent_since: nil,
            path: [],
            # our own call where it is one of the path's digipeaters
            own_digi: nil,
            pid: 0xF0,
            srtt: @default_t1,
            sent_at: nil,
            vs: 0,
            vr: 0,
            va: 0,
            retries: 0,
            unacked: [],
            sendq: :queue.new(),
            # I-frames ever put on sendq (relay/3, dequeued/1)
            queued_total: 0,
            peer_busy: false,
            # the owner cannot take more: answer RNR (set_busy/2, or rx_hold)
            local_busy: false,
            # nil | {high, low}: I-frames delivered and not yet taken (took/1) at
            # which the link goes busy by itself, and ready again
            rx_hold: nil,
            held: 0,
            # an I-frame was discarded since we became busy
            busy_discarded: false,
            reject_sent: false,
            # DAMA slave: repeating lost frames, one at a time
            resending: false,
            # frames are to be sent again once the busy peer is ready
            resend_ready: false,
            # in setup: the peer's SABM crossed ours and has had its UA
            crossed: false,
            # an I or supervisory frame has come from the peer since the setup
            heard: false,
            # disconnect(link, :flush) asked for: DISC once everything is sent+acked
            release_pending: false,
            # report {:tx_status, backlog, flags} to the owner (opt-in)
            notify_tx: false,
            notify_reset: false,
            notify_role: false,
            accept_incoming: true,
            last_tx: nil,
            # max info bytes per I-frame (N1); :infinity = no segmentation
            paclen: 256,
            # window k (outstanding I-frames)
            window: @window,
            # DAMA: nil | {:master | :slave, coord, scale} (FluxCore.Dama)
            dama: nil,
            # the adaptive send window (FluxCore.Dama.window_start/0) of a link
            # that is or was a DAMA master or slave link since it connected
            dama_window: 2,
            dama_adaptive: false,
            # master: a frame from the station arrived since our last poll
            dama_answered: true,
            # slave: the port is open (a marked poll arrived): I-frames may go
            dama_open: false

  # ---- public API --------------------------------------------------------------
  def start_link(opts), do: :gen_statem.start_link(__MODULE__, opts, [])
  def connect(link), do: :gen_statem.cast(link, :connect)
  def send_data(link, data) when is_binary(data), do: :gen_statem.cast(link, {:send, data, nil})

  @doc """
  Send `data` as I-frames with this `pid` (instead of the link's `:pid`), e.g.
  for a FlexNet `l2_send_frame` record that names its own PID.
  """
  def send_data(link, data, pid) when is_binary(data) and pid in 0..255,
    do: :gen_statem.cast(link, {:send, data, pid})

  @doc "Queue an I-frame synchronously; return `:not_connected` if the link is down."
  def queue_data(link, data, pid) when is_binary(data) and pid in 0..255,
    do: safe_call(link, {:queue_data, data, pid}, :not_connected)

  @doc "The number of queued and unacknowledged I-frames, or `:not_connected`."
  def queued(link), do: safe_call(link, :queued, :not_connected)

  @doc """
  Like `send_data` (with `pid` nil: the link's own), for data handed on from
  another link: `{:ok, mark}`, or `:not_connected` if the link is down. All of
  `data` has left the link once `dequeued/1` reaches `mark`.
  """
  def relay(link, data, pid) when is_binary(data) and (is_nil(pid) or pid in 0..255),
    do: safe_call(link, {:relay, data, pid}, :not_connected)

  @doc """
  How many I-frames have left the send queue since the link started, acknowledged
  or dropped; `:not_connected` if the link is down.
  """
  def dequeued(link), do: safe_call(link, :dequeued, :not_connected)

  @doc "Drop unsent payloads for a PID beginning with the given prefix."
  def drop_queued(link, pid, prefix) when is_binary(prefix),
    do: safe_call(link, {:drop_queued, pid, prefix}, :not_connected)

  @doc "Allow or refuse incoming SABMs when the link is disconnected."
  def accept_incoming(link, enabled) when is_boolean(enabled),
    do: safe_call(link, {:accept_incoming, enabled}, :not_connected)

  defp safe_call(link, request, fallback) do
    :gen_statem.call(link, request)
  catch
    :exit, _ -> fallback
  end

  @doc """
  Say that the owner cannot take data (`true`, RNR) or can again (`false`, RR or
  REJ). No `{:data, _}` is sent for I-frames that arrive in between; the peer
  sends them again afterwards (see "Own receiver busy"). Only for a link that is
  up; it has no effect on one that is not.
  """
  def set_busy(link, busy?) when is_boolean(busy?),
    do: :gen_statem.cast(link, {:set_busy, busy?})

  @doc """
  With `rx_hold`: the owner has taken one delivered I-frame off its hands. The
  link counts them, so that its limit holds however late the owner gets to its
  messages; such an owner calls `set_busy/2` only to stop for good.
  """
  def took(link), do: :gen_statem.cast(link, :took)

  def disconnect(link), do: :gen_statem.cast(link, :disconnect)

  @doc """
  Disconnect with a policy for the queued data. Before the link is up both act
  like `disconnect/1`.

    * `:flush`: queued and unacknowledged I-frames are delivered first, then DISC
      goes out (FlexNet `l2_bef` func 4: DISC once the queue is acknowledged).
    * `:discard`: queued and unacknowledged I-frames are dropped and DISC goes out
      at once (FlexNet `l2_bef` func 5: flush the TX queue, then DISC).
  """
  def disconnect(link, :flush), do: :gen_statem.cast(link, {:disconnect, :flush})

  def disconnect(link, :discard), do: :gen_statem.cast(link, {:disconnect, :discard})

  @doc """
  Abort: send DM and drop the link at once, discarding queued data (FlexNet
  `l2_bef` func 3, "refuse/abort": DM + disconnect). The owner gets
  `{:disconnected, :abort}`.
  """
  def abort(link), do: :gen_statem.cast(link, :abort)

  @doc """
  Refuse the peer (a connected link only): send `text` as one I-frame (PID
  0xF0) if our path has no digipeater, then DISC once everything queued is
  acknowledged. The owner sees only the disconnect. Port mode `u` uses it.
  """
  def refuse(link, text) when is_binary(text), do: :gen_statem.cast(link, {:refuse, text})

  @doc """
  Release the link locally and stop it: no frame is sent, the peer is not told
  (FlexNet `l2_bef` func 6). Returns once the link has stopped.
  """
  def release(link), do: :gen_statem.stop(link, {:shutdown, :release}, 5_000)
  @doc "Feed a received on-air AX.25 frame (called by the channel)."
  def deliver(link, bytes) when is_binary(bytes), do: :gen_statem.cast(link, {:rx, bytes})

  @doc "Feed a received frame with its port's DAMA context (see the moduledoc)."
  def deliver(link, bytes, %{} = dama) when is_binary(bytes),
    do: :gen_statem.cast(link, {:rx, bytes, dama})

  def state(link), do: :gen_statem.call(link, :state)

  @doc "The link's current smoothed round-trip time (SRTT) in milliseconds."
  def srtt(link), do: :gen_statem.call(link, :srtt)

  @doc "`{retries, srtt_ms}`: the link's current retry count and smoothed RTT."
  def stats(link), do: :gen_statem.call(link, :stats)

  @doc """
  The links that are not disconnected, for a display: `local`, `remote`, the
  digipeater `path` (all as strings), the `state`, and when it was last
  connected (`since`, Unix seconds; `nil` if it never was). A link that does not
  answer within 200 ms is left out.
  """
  def active do
    for {pid, since} <- registered(),
        link = summary(pid, since),
        link != nil,
        do: link
  end

  defp registered do
    if Process.whereis(FluxCore.Links),
      do: Registry.select(FluxCore.Links, [{{:_, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}]),
      else: []
  end

  defp summary(pid, since) do
    with state when state != :disconnected <- :gen_statem.call(pid, :state, 200),
         {local, remote, path} <- :gen_statem.call(pid, :addresses, 200) do
      %{local: local, remote: remote, path: path, state: state, since: since}
    else
      _ -> nil
    end
  catch
    # it ended in the meantime, or is busy
    :exit, _ -> nil
  end

  # ---- gen_statem --------------------------------------------------------------
  @impl true
  def callback_mode, do: :state_functions

  @impl true
  def init(opts) do
    data = %__MODULE__{
      local: Address.parse(Keyword.fetch!(opts, :local)),
      remote: Address.parse(Keyword.fetch!(opts, :remote)),
      tx: Keyword.fetch!(opts, :tx),
      owner: Keyword.get(opts, :owner, self()),
      t1: Keyword.get(opts, :t1, @default_t1),
      t3: Keyword.get(opts, :t3, @default_t3),
      t1_max: Keyword.get(opts, :t1_max, @default_t1_max),
      n2: Keyword.get(opts, :n2, @default_n2),
      connect_n2: Keyword.get(opts, :connect_n2, Keyword.get(opts, :n2, @default_n2)),
      connect_t1: Keyword.get(opts, :connect_t1),
      path: parse_path(Keyword.get(opts, :path, [])),
      own_digi: opts[:own_digi] && Address.parse(opts[:own_digi]),
      pid: Keyword.get(opts, :pid, 0xF0),
      data_pid: Keyword.get(opts, :data_pid, false),
      notify_tx: Keyword.get(opts, :notify_tx, false),
      notify_reset: Keyword.get(opts, :notify_reset, false),
      notify_role: Keyword.get(opts, :notify_role, false),
      paclen: Keyword.get(opts, :paclen, 256),
      rx_hold: Keyword.get(opts, :rx_hold),
      window: Keyword.get(opts, :window, @window),
      # SRTT starts at the configured T1 and adapts to the measured round trip.
      srtt: Keyword.get(opts, :t1, @default_t1)
    }

    data = %{
      data
      | patience: opts[:patience] || schedule_ms(data.t1, data.n2, data.t1_max),
        connect_patience:
          opts[:connect_patience] ||
            schedule_ms(data.connect_t1 || data.t1, data.connect_n2, data.t1_max)
    }

    # A link lives no longer than its owner (D2, oracle stage 1): left running
    # after its owner ended, a link stays attached in its channel and answers
    # the next SABM to its address with UA on its own.
    if data.owner != self(), do: Process.monitor(data.owner)
    # Trap exits so terminate/3 runs when the owner (the start_link parent)
    # shuts down: a link that is up then sends DISC instead of vanishing
    # silently (a stopped station used to leave its peer polling).
    Process.flag(:trap_exit, true)

    if Process.whereis(FluxCore.Links),
      do: {:ok, _} = Registry.register(FluxCore.Links, self(), nil)

    {:ok, :disconnected, data}
  end

  @doc """
  `opts` for a routing link: unless `:t1`, `:n2` or `:t1_max` were changed from
  their defaults, held no shorter than a FlexNet node holds one.
  """
  def routing_timing(opts) do
    if Keyword.get(opts, :t1, @default_t1) == @default_t1 and
         Keyword.get(opts, :n2, @default_n2) == @default_n2 and
         Keyword.get(opts, :t1_max, @default_t1_max) == @default_t1_max,
       do: Keyword.merge(@routing_timing, opts),
       else: opts
  end

  # the time `n2` tries take when T1 starts at `t1` and is doubled each time
  defp schedule_ms(t1, n2, t1_max),
    do: Enum.sum(for r <- 0..(n2 - 1)//1, do: rto(t1, r, t1_max))

  # Configured outbound digipeater path: callsign strings become un-repeated
  # addresses; %Address{} entries are taken as they are (H bit included).
  defp parse_path(calls) do
    Enum.map(calls, fn
      %Address{} = a -> a
      c -> %{Address.parse(c) | command: false}
    end)
  end

  # Reverse a received path for our replies (digis in reverse order, H bits clear;
  # our own hop, and any before it, stays passed).
  defp reverse_path(digis, own) do
    path =
      digis
      |> Enum.reverse()
      |> Enum.map(fn %Address{} = d -> %{d | command: false, last: false} end)

    index =
      own &&
        case Enum.find_index(digis, &(not Address.repeated?(&1) and Address.same?(&1, own))) do
          nil -> Enum.find_index(path, &Address.same?(&1, own))
          i -> length(path) - 1 - i
        end

    case index do
      nil ->
        path

      i ->
        {passed, ahead} = Enum.split(path, i + 1)
        Enum.map(passed, &Address.mark_repeated/1) ++ ahead
    end
  end

  # =============================== disconnected =================================
  def disconnected(:cast, :connect, data) do
    d = %{reset(data) | silent_since: now_ms()}
    tx(d, Frame.sabm(true))
    {:next_state, :awaiting_connection, d, [connect_t1_start(d), t3_stop()]}
  end

  def disconnected(:cast, {:rx, bytes}, data) do
    case Frame.decode(bytes) do
      {:ok, %Frame{type: :sabm} = f} when not data.accept_incoming ->
        tx(data, Frame.dm(f.pf))
        {:keep_state, data}

      {:ok, %Frame{type: :sabm} = f} ->
        d = %{reset(data) | path: reverse_path(f.digis, data.own_digi)}
        tx(d, Frame.ua(f.pf))
        notify_connected(d, :incoming)
        {:next_state, :connected, d, [t3_start(d)]}

      {:ok, %Frame{type: :disc} = f} ->
        tx(data, Frame.dm(f.pf))
        {:keep_state, data}

      # any other command with P: DM with F (AX.25; a DAMA master's polls to a
      # dropped slave link get this, measured)
      {:ok, %Frame{type: t, command: true, pf: true}} when t in [:i, :rr, :rnr, :rej] ->
        tx(data, Frame.dm(true))
        {:keep_state, data}

      _ ->
        {:keep_state, data}
    end
  end

  def disconnected({:call, from}, :state, data),
    do: {:keep_state, data, [{:reply, from, :disconnected}]}

  def disconnected({:call, from}, :srtt, data),
    do: {:keep_state, data, [{:reply, from, data.srtt}]}

  def disconnected({:call, from}, :stats, data),
    do: {:keep_state, data, [{:reply, from, {data.retries, data.srtt}}]}

  def disconnected({:call, from}, request, data), do: common_call(from, request, data)

  def disconnected(:info, {:DOWN, _, :process, owner, _}, %{owner: owner} = data),
    do: owner_gone(data, false)

  def disconnected(:cast, {:rx, bytes, ctx}, data), do: dama_rx(:disconnected, bytes, ctx, data)
  def disconnected(_type, _event, data), do: {:keep_state, data}

  # ============================ awaiting_connection ============================
  def awaiting_connection(:cast, {:rx, bytes}, data) do
    case Frame.decode(bytes) do
      {:ok, %Frame{type: :ua}} ->
        # after crossed calls neither end is the caller: both may speak first
        notify_connected(data, if(data.crossed, do: :incoming, else: :outgoing))
        {:next_state, :connected, data, [t1_stop(), t3_start(data)]}

      {:ok, %Frame{type: :dm}} ->
        notify(data, {:disconnected, :refused})
        {:next_state, :disconnected, data, [t1_stop(), t3_stop()]}

      # SABMs crossed: UA, and wait for the UA to ours
      {:ok, %Frame{type: :sabm} = f} ->
        d = %{data | path: reverse_path(f.digis, data.own_digi), crossed: true}
        tx(d, Frame.ua(f.pf))
        # The peer listens now. If it never heard our SABM, the next one must
        # not be a backed-off T1 away.
        if data.crossed,
          do: {:keep_state, d},
          else: {:keep_state, d, [connect_t1_start(%{d | retries: 0})]}

      # the peer is up already (it has our UA) and gives the link up again
      {:ok, %Frame{type: :disc} = f} when data.crossed ->
        tx(data, Frame.dm(f.pf))
        {:keep_state, data}

      _ ->
        {:keep_state, data}
    end
  end

  def awaiting_connection({:timeout, :t1}, :t1, data) do
    if data.retries + 1 >= data.connect_n2 and waited?(data, data.connect_patience) do
      # a peer whose call crossed ours takes the link for up: tell it
      if data.crossed, do: tx(data, Frame.dm(false))
      notify(data, {:disconnected, :timeout})
      {:next_state, :disconnected, data, [t1_stop(), t3_stop()]}
    else
      d = %{data | retries: data.retries + 1}
      tx(d, Frame.sabm(true))
      {:keep_state, d, [connect_retry_start(d)]}
    end
  end

  # a crossed call has had our UA: end it properly
  def awaiting_connection(:cast, :disconnect, %{crossed: true} = data) do
    d = %{data | retries: 0}
    tx(d, Frame.disc(true))
    {:next_state, :awaiting_release, d, [t1_start(d), t3_stop()]}
  end

  def awaiting_connection(:cast, :disconnect, data),
    do: {:next_state, :disconnected, data, [t1_stop(), t3_stop()]}

  def awaiting_connection(:cast, {:disconnect, _how}, data),
    do: awaiting_connection(:cast, :disconnect, data)

  def awaiting_connection(:cast, :abort, data), do: abort_link(data)

  def awaiting_connection({:call, from}, :state, data),
    do: {:keep_state, data, [{:reply, from, :awaiting_connection}]}

  def awaiting_connection({:call, from}, :srtt, data),
    do: {:keep_state, data, [{:reply, from, data.srtt}]}

  def awaiting_connection({:call, from}, :stats, data),
    do: {:keep_state, data, [{:reply, from, {data.retries, data.srtt}}]}

  def awaiting_connection({:call, from}, request, data), do: common_call(from, request, data)

  def awaiting_connection(:info, {:DOWN, _, :process, owner, _}, %{owner: owner} = data),
    do: owner_gone(data, false)

  def awaiting_connection(:cast, {:rx, bytes, ctx}, data),
    do: dama_rx(:awaiting_connection, bytes, ctx, data)

  def awaiting_connection(_type, _event, data), do: {:keep_state, data}

  # ================================ connected ==================================
  # sendq / unacked entries are {pid | nil, payload}; nil = the link's :pid.
  def connected(:cast, {:send, payload, pid}, data) do
    if not data.peer_busy, do: dama_credit(data, :queued)
    d = data |> enqueue(payload, pid) |> flush_sendq()
    report_tx({:keep_state, d, running_timers(data, d)})
  end

  # the slave port opened for another link's poll: send what is ready
  def connected(:cast, :dama_open, %{dama: {:slave, _, _}} = data) do
    d = flush_sendq(%{data | dama_open: true})
    report_tx({:keep_state, %{d | dama_open: false}, running_timers(data, d)})
  end

  def connected(:cast, :dama_closed, data), do: {:keep_state, %{data | dama_open: false}}

  def connected(:cast, {:dama_poll, scale}, %{dama: {:master, coord, _}} = data),
    do: data |> Map.put(:dama, {:master, coord, scale}) |> dama_poll() |> report_tx()

  # A master link's T1 (kept in ticks by its port's scheduler) ran out: no
  # frame since a poll that long ago. Dropped silently.
  def connected(:cast, :dama_t1, %{dama: {:master, _, _}} = data), do: dama_drop(data, :timeout)

  # A held slave link: an application disconnect drops it locally, no DISC (measured).
  def connected(:cast, :disconnect, %{dama: {:slave, _, _}} = data), do: dama_drop(data, :local)

  def connected(:cast, {:disconnect, _how}, %{dama: {:slave, _, _}} = data),
    do: dama_drop(data, :local)

  def connected(:cast, {:rx, bytes}, data) do
    case Frame.decode(bytes) do
      {:ok, frame} ->
        frame |> rx_connected(data) |> maybe_release() |> watch_peer_busy(data) |> report_tx()

      {:error, _} ->
        {:keep_state, data}
    end
  end

  def connected(:cast, :disconnect, data) do
    tx(data, Frame.disc(true))
    {:next_state, :awaiting_release, %{data | retries: 0}, [t1_start(data), t3_stop()]}
  end

  def connected(:cast, {:disconnect, :flush}, data),
    do: maybe_release({:keep_state, %{data | release_pending: true}, []})

  def connected(:cast, {:refuse, text}, data) do
    send_text = if data.path == [], do: [{:next_event, :cast, {:send, text, 0xF0}}], else: []
    {:keep_state, data, send_text ++ [{:next_event, :cast, {:disconnect, :flush}}]}
  end

  def connected(:cast, {:disconnect, :discard}, data),
    do: connected(:cast, :disconnect, discard_tx(data))

  def connected(:cast, :abort, data), do: abort_link(data)

  def connected(:cast, {:set_busy, true}, data),
    do: report_tx({:keep_state, become_busy(data)})

  def connected(:cast, :took, data), do: took_frame(data)

  # DAMA: the master polls, no enquiry of our own
  def connected(:cast, {:set_busy, false}, %{local_busy: true, dama: nil} = data) do
    d = become_ready(%{data | retries: 0}, true)
    report_tx({:next_state, :timer_recovery, d, [t1_start(d), t3_stop()]})
  end

  def connected(:cast, {:set_busy, false}, %{local_busy: true} = data),
    do: report_tx({:keep_state, become_ready(data, false)})

  # the busy peer's own timer: ask how it is
  def connected({:timeout, :peer_busy}, :poll, %{peer_busy: true, dama: nil} = data),
    do: data |> enter_recovery(0) |> add_action(peer_busy_start(data))

  def connected({:timeout, :peer_busy}, :poll, %{peer_busy: true} = data),
    do: {:keep_state, data, [peer_busy_start(data)]}

  # T1 expiry: begin timer-recovery with a polled enquiry.
  def connected({:timeout, :t1}, :t1, data), do: enter_recovery(data, 1)
  # T3 idle keepalive: poll to confirm the link is alive.
  def connected({:timeout, :t3}, :t3, data), do: enter_recovery(data, 0)

  def connected({:call, from}, :state, data),
    do: {:keep_state, data, [{:reply, from, :connected}]}

  def connected({:call, from}, :srtt, data),
    do: {:keep_state, data, [{:reply, from, data.srtt}]}

  def connected({:call, from}, :stats, data),
    do: {:keep_state, data, [{:reply, from, {data.retries, data.srtt}}]}

  def connected({:call, from}, {:queue_data, payload, pid}, data),
    do: connected(:cast, {:send, payload, pid}, data) |> queue_reply(from)

  def connected({:call, from}, :queued, data),
    do: {:keep_state, data, [{:reply, from, backlog(data)}]}

  def connected({:call, from}, {:relay, payload, pid}, data),
    do: connected(:cast, {:send, payload, pid}, data) |> relay_reply(from)

  def connected({:call, from}, :dequeued, data),
    do: {:keep_state, data, [{:reply, from, data.queued_total - backlog(data)}]}

  def connected({:call, from}, request, data), do: common_call(from, request, data)

  def connected(:info, {:DOWN, _, :process, owner, _}, %{owner: owner} = data),
    do: owner_gone(data, true)

  def connected(:cast, {:rx, bytes, ctx}, data), do: dama_rx(:connected, bytes, ctx, data)
  def connected(_type, _event, data), do: {:keep_state, data}

  # ============================== timer_recovery ===============================
  def timer_recovery(:cast, :disconnect, %{dama: {:slave, _, _}} = data),
    do: dama_drop(data, :local)

  def timer_recovery(:cast, :dama_closed, data), do: {:keep_state, %{data | dama_open: false}}

  def timer_recovery(:cast, {:disconnect, _how}, %{dama: {:slave, _, _}} = data),
    do: dama_drop(data, :local)

  def timer_recovery(:cast, {:send, payload, pid}, data) do
    if not data.peer_busy, do: dama_credit(data, :queued)
    report_tx({:keep_state, enqueue(data, payload, pid)})
  end

  def timer_recovery(:cast, {:rx, bytes}, data) do
    case Frame.decode(bytes) do
      {:ok, frame} ->
        frame |> rx_recovery(data) |> maybe_release() |> watch_peer_busy(data) |> report_tx()

      {:error, _} ->
        {:keep_state, data}
    end
  end

  # Still recovering: remember the request; the release happens once recovered
  # and drained.
  def timer_recovery(:cast, {:disconnect, :flush}, data),
    do: {:keep_state, %{data | release_pending: true}}

  def timer_recovery(:cast, :abort, data), do: abort_link(data)

  def timer_recovery(:cast, {:set_busy, true}, data),
    do: report_tx({:keep_state, become_busy(data)})

  def timer_recovery(:cast, :took, data), do: took_frame(data)

  # a poll is already outstanding, and its T1 covers this frame too
  def timer_recovery(:cast, {:set_busy, false}, %{local_busy: true} = data),
    do: report_tx({:keep_state, become_ready(data, false)})

  def timer_recovery(:cast, {:disconnect, :discard}, data),
    do: timer_recovery(:cast, :disconnect, discard_tx(data))

  def timer_recovery(:cast, :disconnect, data) do
    tx(data, Frame.disc(true))
    {:next_state, :awaiting_release, %{data | retries: 0}, [t1_start(data), t3_stop()]}
  end

  # a poll is outstanding already
  def timer_recovery({:timeout, :peer_busy}, :poll, %{peer_busy: true} = data),
    do: {:keep_state, data, [peer_busy_start(data)]}

  def timer_recovery({:timeout, :t1}, :t1, data) do
    data = silent_from_poll(data)

    if data.retries + 1 >= data.n2 and waited?(data, data.patience) do
      tx(data, Frame.dm(true))
      notify(data, {:disconnected, :timeout})
      {:next_state, :disconnected, reset(data), [t1_stop(), t3_stop()]}
    else
      d = %{data | retries: data.retries + 1}
      tx(d, supervisory(d, true, true))
      {:keep_state, d, [retry_start(d, d.n2, d.patience)]}
    end
  end

  def timer_recovery({:call, from}, :state, data),
    do: {:keep_state, data, [{:reply, from, :timer_recovery}]}

  def timer_recovery({:call, from}, :srtt, data),
    do: {:keep_state, data, [{:reply, from, data.srtt}]}

  def timer_recovery({:call, from}, :stats, data),
    do: {:keep_state, data, [{:reply, from, {data.retries, data.srtt}}]}

  def timer_recovery({:call, from}, {:queue_data, payload, pid}, data),
    do: timer_recovery(:cast, {:send, payload, pid}, data) |> queue_reply(from)

  def timer_recovery({:call, from}, :queued, data),
    do: {:keep_state, data, [{:reply, from, backlog(data)}]}

  def timer_recovery({:call, from}, {:relay, payload, pid}, data),
    do: timer_recovery(:cast, {:send, payload, pid}, data) |> relay_reply(from)

  def timer_recovery({:call, from}, :dequeued, data),
    do: {:keep_state, data, [{:reply, from, data.queued_total - backlog(data)}]}

  def timer_recovery({:call, from}, request, data), do: common_call(from, request, data)

  def timer_recovery(:info, {:DOWN, _, :process, owner, _}, %{owner: owner} = data),
    do: owner_gone(data, true)

  def timer_recovery(:cast, {:rx, bytes, ctx}, data),
    do: dama_rx(:timer_recovery, bytes, ctx, data)

  def timer_recovery(_type, _event, data), do: {:keep_state, data}

  # ============================= awaiting_release ==============================
  def awaiting_release(:cast, {:rx, bytes}, data) do
    case Frame.decode(bytes) do
      {:ok, %Frame{type: type}} when type in [:ua, :dm] ->
        notify(data, {:disconnected, :local})
        {:next_state, :disconnected, data, [t1_stop(), t3_stop()]}

      {:ok, %Frame{type: :disc} = f} ->
        tx(data, Frame.ua(f.pf))
        notify(data, {:disconnected, :local})
        {:next_state, :disconnected, data, [t1_stop(), t3_stop()]}

      _ ->
        {:keep_state, data}
    end
  end

  def awaiting_release(:cast, :abort, data), do: abort_link(data)

  def awaiting_release({:timeout, :t1}, :t1, data) do
    if data.retries + 1 >= data.n2 do
      notify(data, {:disconnected, :timeout})
      {:next_state, :disconnected, data, [t1_stop(), t3_stop()]}
    else
      d = %{data | retries: data.retries + 1}
      tx(d, Frame.disc(true))
      {:keep_state, d, [t1_start(d)]}
    end
  end

  def awaiting_release({:call, from}, :state, data),
    do: {:keep_state, data, [{:reply, from, :awaiting_release}]}

  def awaiting_release({:call, from}, :srtt, data),
    do: {:keep_state, data, [{:reply, from, data.srtt}]}

  def awaiting_release({:call, from}, :stats, data),
    do: {:keep_state, data, [{:reply, from, {data.retries, data.srtt}}]}

  def awaiting_release({:call, from}, request, data), do: common_call(from, request, data)

  def awaiting_release(:info, {:DOWN, _, :process, owner, _}, %{owner: owner} = data),
    do: owner_gone(data, false)

  def awaiting_release(:cast, {:rx, bytes, ctx}, data),
    do: dama_rx(:awaiting_release, bytes, ctx, data)

  def awaiting_release(_type, _event, data), do: {:keep_state, data}

  defp backlog(data), do: :queue.len(data.sendq) + length(data.unacked)

  defp queue_reply({:keep_state, data}, from), do: {:keep_state, data, [{:reply, from, :ok}]}

  defp queue_reply({:keep_state, data, actions}, from),
    do: {:keep_state, data, [{:reply, from, :ok} | actions]}

  defp relay_reply(result, from),
    do: add_action(result, {:reply, from, {:ok, state_data(result).queued_total}})

  defp common_call(from, {:accept_incoming, enabled}, data),
    do: {:keep_state, %{data | accept_incoming: enabled}, [{:reply, from, :ok}]}

  defp common_call(from, {:drop_queued, pid, prefix}, data) do
    queue =
      :queue.filter(
        fn {item_pid, bytes} ->
          not ((item_pid || data.pid) == pid and byte_size(bytes) >= byte_size(prefix) and
                 binary_part(bytes, 0, byte_size(prefix)) == prefix)
        end,
        data.sendq
      )

    report_tx({:keep_state, %{data | sendq: queue}, [{:reply, from, :ok}]})
  end

  defp common_call(from, :addresses, data) do
    path = Enum.map(data.path, &Address.to_string/1)
    reply = {Address.to_string(data.local), Address.to_string(data.remote), path}
    {:keep_state, data, [{:reply, from, reply}]}
  end

  defp common_call(from, _request, data),
    do: {:keep_state, data, [{:reply, from, :not_connected}]}

  # ---- connected-state receive handling ---------------------------------------
  defp rx_connected(%Frame{type: :sabm, pf: pf} = f, data) do
    d = %{data | path: reverse_path(f.digis, data.own_digi)}
    d = if d.heard, do: peer_reset(d, pf), else: setup_again(d, pf)
    {:keep_state, d, connected_timers(d)}
  end

  defp rx_connected(%Frame{type: :disc, pf: pf}, data) do
    tx(data, Frame.ua(pf))
    notify(data, {:disconnected, :remote})
    {:next_state, :disconnected, reset(data), [t1_stop(), t3_stop()]}
  end

  defp rx_connected(%Frame{type: :dm}, data) do
    notify(data, {:disconnected, :remote})
    {:next_state, :disconnected, reset(data), [t1_stop(), t3_stop()]}
  end

  defp rx_connected(%Frame{type: :i} = f, data) do
    case check_nr(data, f) do
      :error ->
        nr_error(data)

      {:ok, acked} ->
        d = acked |> accept_or_reject(f) |> catch_up(data.va, f) |> flush_sendq()
        {:keep_state, d, running_timers(data, d)}
    end
  end

  defp rx_connected(%Frame{type: type} = f, data) when type in [:rr, :rnr, :rej] do
    case check_nr(data, f) do
      :error ->
        nr_error(data)

      {:ok, acked} ->
        d =
          acked
          |> apply_super(f)
          |> respond_if_polled(f)
          |> resend_due(f)
          |> catch_up(data.va, f)
          |> flush_sendq()

        {:keep_state, d, running_timers(data, d)}
    end
  end

  defp rx_connected(_frame, data), do: {:keep_state, data}

  # ---- timer-recovery receive handling ----------------------------------------
  defp rx_recovery(%Frame{type: :disc, pf: pf}, data) do
    tx(data, Frame.ua(pf))
    notify(data, {:disconnected, :remote})
    {:next_state, :disconnected, reset(data), [t1_stop(), t3_stop()]}
  end

  defp rx_recovery(%Frame{type: :dm}, data) do
    notify(data, {:disconnected, :remote})
    {:next_state, :disconnected, reset(data), [t1_stop(), t3_stop()]}
  end

  defp rx_recovery(%Frame{type: :sabm, pf: pf}, data) do
    d = if data.heard, do: peer_reset(data, pf), else: setup_again(data, pf)
    {:next_state, :connected, d, connected_timers(d)}
  end

  defp rx_recovery(%Frame{type: :i} = f, data),
    do: recover_common(f, data, &accept_or_reject(&1, f))

  defp rx_recovery(%Frame{type: type} = f, data) when type in [:rr, :rnr, :rej],
    do: recover_common(f, data, &apply_super(&1, f))

  defp rx_recovery(_frame, data), do: {:keep_state, data}

  defp recover_common(f, data, fun) do
    case check_nr(data, f) do
      :error ->
        nr_error(data)

      {:ok, acked} ->
        acked_from = data.va
        all_acked? = acked.unacked == [] and acked.va != acked_from
        data = fun.(acked)

        # a discarded I-frame with P has had its RNR F already
        data =
          if f.type == :i and data.local_busy, do: data, else: respond_if_polled(data, f)

        data = catch_up(data, acked_from, f)

        answered? = f.command == false and f.pf

        cond do
          # the answer to our enquiry: resync and recover
          answered? and data.unacked != [] ->
            recovered(retransmit(data))

          # answered with nothing left out, or all that was out is acknowledged
          answered? or all_acked? ->
            recovered(flush_sendq(data))

          true ->
            {:keep_state, data}
        end
    end
  end

  defp recovered(data),
    do: {:next_state, :connected, %{data | retries: 0}, connected_timers(data)}

  # ---- frame-processing helpers -----------------------------------------------
  # Validate an incoming N(R) and acknowledge up to it.
  defp check_nr(data, %Frame{nr: nr}) do
    if nr_valid?(data, nr), do: {:ok, ack(data, nr)}, else: :error
  end

  defp nr_valid?(%{vs: vs, va: va}, nr), do: rem(nr - va + 8, 8) <= rem(vs - va + 8, 8)

  # one delivered I-frame taken by the owner
  defp took_frame(%{rx_hold: {_, low}} = data) do
    d = %{data | held: max(data.held - 1, 0)}

    if d.local_busy and d.held <= low,
      do: {:keep_state, d, [{:next_event, :cast, {:set_busy, false}}]},
      else: {:keep_state, d}
  end

  defp took_frame(data), do: {:keep_state, data}

  # count a delivered I-frame; at the limit, say busy
  defp hold(%{rx_hold: {high, _}} = data) do
    d = %{data | held: data.held + 1}
    if d.held >= high, do: %{d | local_busy: true, busy_discarded: false}, else: d
  end

  defp hold(data), do: data

  # The peer reset the link. AX.25 clears every condition; the owner's busy one
  # still holds, so it is announced again.
  defp peer_reset(data, pf) do
    d = %{reset(data) | local_busy: data.local_busy, held: data.held}
    tx(d, Frame.ua(pf))
    if d.local_busy and not slave?(d), do: tx(d, supervisory(d, false, false))
    notify_reset(d)
    d
  end

  # A SABM again before anything was heard from the peer: it is still setting
  # up and has taken nothing from us, so nothing is dropped.
  defp setup_again(data, pf) do
    again = :queue.from_list(Enum.map(data.unacked, &elem(&1, 1)))

    d = %{
      data
      | vs: 0,
        retries: 0,
        unacked: [],
        resending: false,
        resend_ready: false,
        sendq: :queue.join(again, data.sendq),
        silent_since: nil,
        sent_at: nil
    }

    tx(d, Frame.ua(pf))
    if d.local_busy and not slave?(d), do: tx(d, supervisory(d, false, false))
    # a routing peer must not greet twice; anybody else hears of a reset
    if d.notify_role, do: notify(d, :crossed), else: notify_reset(d)
    flush_sendq(d)
  end

  # An I-frame while our owner is busy: discarded. N(R) was handled before. RNR F
  # to a poll; else RNR again only for the frame numbered V(R), so that a peer
  # that lost our RNR hears it once per burst. A DAMA slave only answers polls.
  defp accept_or_reject(%{local_busy: true} = data, %Frame{ns: ns, command: cmd, pf: pf}) do
    final = cmd and pf

    if final or (ns == data.vr and not slave?(data)),
      do: tx(data, supervisory(data, false, final))

    %{data | busy_discarded: true}
  end

  # An I-frame: deliver if in sequence, else send REJ once.
  defp accept_or_reject(data, %Frame{ns: ns, info: info, command: cmd, pf: pf} = f) do
    final = cmd and pf

    if ns == data.vr do
      dama_credit(data, :i_rx)
      notify(data, data_event(data, info, f.pid))
      d = hold(%{data | vr: rem(data.vr + 1, 8), reject_sent: false, busy_discarded: false})

      # a master acknowledges with its queued I-frames at once when it can
      # (measured: the remaining I-frame, with P, 3-79 ms after the station's)
      cond do
        # this frame filled rx_hold: RNR, and a slave only when polled
        d.local_busy ->
          if final or not slave?(d), do: tx(d, supervisory(d, false, final))
          d

        not final and dama_can_burst?(d) ->
          dama_burst(d, 0, 0)

        true ->
          tx(d, supervisory(d, false, final))
          d
      end
    else
      cond do
        # a DAMA slave ready again, polled: the REJ it owes
        data.busy_discarded and final ->
          answer_poll(data)

        data.reject_sent ->
          data

        true ->
          tx(data, Frame.rej(data.vr, false, final))
          %{data | reject_sent: true, busy_discarded: false}
      end
    end
  end

  # A supervisory frame: peer-busy tracking; REJ triggers retransmission.
  defp apply_super(data, %Frame{type: :rr}), do: %{data | peer_busy: false}
  defp apply_super(data, %Frame{type: :rnr}), do: %{data | peer_busy: true}

  defp apply_super(data, %Frame{type: :rej}) do
    data = %{data | peer_busy: false}
    retransmit(data)
  end

  # An ordinary link: what an F response leaves out was lost, send it now, or
  # once the peer that answered RNR is ready. (REJ has sent it already.)
  defp resend_due(%{dama: nil, unacked: [_ | _]} = data, %Frame{type: type} = f)
       when type != :rej do
    if (f.pf and not f.command) or (data.resend_ready and not data.peer_busy),
      do: retransmit(data),
      else: data
  end

  defp resend_due(data, _frame), do: data

  # A DAMA slave with its port open: polled (RR or REJ command with P) with
  # frames unacknowledged, or repeating and one more acknowledged, it sends the
  # oldest again.
  defp catch_up(
         %{
           dama: {:slave, _, _},
           dama_open: true,
           peer_busy: false,
           unacked: [{ns, {pid, info}} | _]
         } = data,
         va,
         %Frame{} = f
       ) do
    polled? = f.command and f.pf and f.type in [:rr, :rej]

    if polled? or (data.resending and data.va != va) do
      tx(data, Frame.info(ns, data.vr, info, false, pid || data.pid))
      %{data | resending: true, sent_at: nil}
    else
      data
    end
  end

  defp catch_up(data, _va, _frame), do: data

  # our receive state: RR, or RNR while the owner is busy
  defp supervisory(%{local_busy: true, vr: vr}, command, pf), do: Frame.rnr(vr, command, pf)
  defp supervisory(%{vr: vr}, command, pf), do: Frame.rr(vr, command, pf)

  defp become_busy(%{local_busy: true} = data), do: data

  defp become_busy(data) do
    d = %{data | local_busy: true, busy_discarded: false}
    unless slave?(d), do: tx(d, supervisory(d, false, false))
    d
  end

  # REJ if the peer has something to send again, else RR; with `poll?` a command
  # with P, which asks for the peer's state (AX.25 4.3.2). A DAMA slave waits for
  # the poll; what it discarded stays noted until it has answered with REJ.
  defp become_ready(%{dama: {:slave, _, _}} = data, _poll?), do: %{data | local_busy: false}

  defp become_ready(data, poll?) do
    reject? = data.busy_discarded or data.reject_sent
    d = %{data | local_busy: false, busy_discarded: false, reject_sent: reject?}

    frame =
      if reject?,
        do: Frame.rej(d.vr, poll?, poll?),
        else: Frame.rr(d.vr, poll?, poll?)

    tx(d, frame)
    d
  end

  # Answer a command poll (P=1) with a response final (F=1).
  defp respond_if_polled(data, %Frame{command: true, pf: true}), do: answer_poll(data)
  defp respond_if_polled(data, _frame), do: data

  # ready again with a REJ still owed (DAMA slave): say it now
  defp answer_poll(%{local_busy: false, busy_discarded: true} = data) do
    tx(data, Frame.rej(data.vr, false, true))
    %{data | busy_discarded: false, reject_sent: true}
  end

  defp answer_poll(data) do
    tx(data, supervisory(data, false, true))
    data
  end

  defp slave?(%{dama: {:slave, _, _}}), do: true
  defp slave?(_data), do: false

  defp enter_recovery(data, retries) do
    d = %{data | retries: retries}

    d =
      if retries > 0,
        do: silent_from_poll(d),
        else: %{d | silent_since: d.silent_since || now_ms()}

    tx(d, supervisory(d, true, true))
    {:next_state, :timer_recovery, d, [t1_start(d), t3_stop()]}
  end

  # No time noted: the peer has been silent for the wait that just ran out.
  defp silent_from_poll(%{silent_since: nil} = d),
    do: %{d | silent_since: now_ms() - rto(d.srtt, 0, d.t1_max)}

  defp silent_from_poll(d), do: d

  defp waited?(%{dama: nil, silent_since: since}, patience) when is_integer(since),
    do: now_ms() - since >= patience - 5

  defp waited?(_data, _patience), do: true

  # T1 for another try: as measured and doubled for the first `n2`; after that,
  # up to the end of the patience, not so far apart
  defp retry_start(%{dama: nil, retries: retries, silent_since: since} = d, n2, patience)
       when retries >= n2 and is_integer(since) do
    first = rto(d.srtt, 0, d.t1_max)
    left = patience - (now_ms() - since)

    ms =
      rto(d.srtt, retries, d.t1_max)
      |> min(max(first, div(patience, 8)))
      |> min(max(first, left))

    {{:timeout, :t1}, ms, :t1}
  end

  defp retry_start(d, _n2, _patience), do: t1_start(d)

  defp connect_retry_start(%{connect_t1: n, dama: nil} = d) when is_integer(n),
    do: retry_start(%{d | srtt: n}, d.connect_n2, d.connect_patience)

  defp connect_retry_start(d), do: retry_start(d, d.connect_n2, d.connect_patience)

  # A pending flush-disconnect fires once the send queue is empty and every
  # I-frame is acknowledged, from the connected state (recovery hands back to
  # :connected first).
  defp maybe_release({:keep_state, d, actions}), do: release_if_drained(:connected, d, actions)

  defp maybe_release({:keep_state, d}), do: release_if_drained(:connected, d, [])

  defp maybe_release({:next_state, :connected, d, actions}),
    do: release_if_drained(:recovered, d, actions)

  defp maybe_release(other), do: other

  defp release_if_drained(how, %{release_pending: true, unacked: []} = d, actions) do
    if :queue.is_empty(d.sendq) do
      tx(d, Frame.disc(true))
      d = %{d | retries: 0, release_pending: false}
      {:next_state, :awaiting_release, d, [t1_start(d), t3_stop()]}
    else
      unchanged(how, d, actions)
    end
  end

  defp release_if_drained(how, d, actions), do: unchanged(how, d, actions)

  defp unchanged(:connected, d, actions), do: {:keep_state, d, actions}
  defp unchanged(:recovered, d, actions), do: {:next_state, :connected, d, actions}

  # The peer became busy: start the timer that polls it (AX.25 6.4.9).
  defp watch_peer_busy(result, %{peer_busy: false}) do
    d = state_data(result)
    if d.peer_busy, do: add_action(result, peer_busy_start(d)), else: result
  end

  defp watch_peer_busy(result, _was_busy), do: result

  defp peer_busy_start(d),
    do: {{:timeout, :peer_busy}, max(d.t1, rto(d.srtt, 0, d.t1_max)), :poll}

  defp add_action({:keep_state, d}, action), do: {:keep_state, d, [action]}
  defp add_action({:keep_state, d, actions}, action), do: {:keep_state, d, actions ++ [action]}
  defp add_action({:next_state, s, d}, action), do: {:next_state, s, d, [action]}

  defp add_action({:next_state, s, d, actions}, action),
    do: {:next_state, s, d, actions ++ [action]}

  # With notify_tx: true, tell the owner {:tx_status, backlog, flags} whenever
  # it changes: backlog = I-frames queued or sent and not yet acknowledged,
  # flags = 0x08 (a REJ of ours is outstanding) | 0x10 (the peer is busy, RNR).
  # These are what FlexNet's l2_stat funcs 1 and 0 (bits 0x18) report.
  defp report_tx(result) do
    d = state_data(result)

    if d.notify_tx do
      status =
        {:queue.len(d.sendq) + length(d.unacked),
         if(d.reject_sent, do: 0x08, else: 0) + if(d.peer_busy, do: 0x10, else: 0)}

      if status == d.last_tx do
        result
      else
        {n, flags} = status
        notify(d, {:tx_status, n, flags})
        put_state_data(result, %{d | last_tx: status})
      end
    else
      result
    end
  end

  defp state_data({:keep_state, d}), do: d
  defp state_data({:keep_state, d, _}), do: d
  defp state_data({:next_state, _, d}), do: d
  defp state_data({:next_state, _, d, _}), do: d

  defp put_state_data({:keep_state, _}, d), do: {:keep_state, d}
  defp put_state_data({:keep_state, _, a}, d), do: {:keep_state, d, a}
  defp put_state_data({:next_state, s, _}, d), do: {:next_state, s, d}
  defp put_state_data({:next_state, s, _, a}, d), do: {:next_state, s, d, a}

  # The owner ended: stop. A link that is up first tells the peer with DM.
  defp owner_gone(data, _up?), do: {:stop, :normal, data}

  @impl true
  # Ending while up (the owner ended or shut down, a supervisor stopped us):
  # tell the peer with one DISC. No wait for its UA here; an orderly owner
  # waits with disconnect_all/2 first.
  def terminate({:shutdown, :release}, _state, _data), do: :ok

  def terminate(_reason, state, data) when state in [:connected, :timer_recovery] do
    tx(data, Frame.disc(true))
    :ok
  end

  def terminate(_reason, _state, _data), do: :ok

  @doc """
  For an owner that is shutting down: disconnect every given link that is up
  and wait (at most `timeout_ms` in all) for their `{:disconnected, _}`
  notifications, so the peers get DISC and can answer UA. Links that are not
  up, or already gone, are skipped. Call it from the owner (it receives the
  notifications).
  """
  def disconnect_all(links, timeout_ms \\ 2_000) do
    up =
      for link <- links, is_pid(link), up?(link) do
        disconnect(link)
        link
      end

    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_disconnected(up, deadline)
  end

  defp up?(link) do
    state(link) in [:connected, :timer_recovery]
  catch
    :exit, _ -> false
  end

  defp await_disconnected([], _deadline), do: :ok

  defp await_disconnected(links, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:l2, link, {:disconnected, _}} -> await_disconnected(List.delete(links, link), deadline)
    after
      left -> :timeout
    end
  end

  # Queue a payload as I-frames of at most :paclen info bytes each (N1). The
  # original FlexNet silently drops a 364-byte I-frame (oracle stage 1, D1:
  # it answers RR with N(R) unchanged, no REJ, no FRMR, and the link stalls),
  # so nothing larger than the port's paclen may go out. The original's exact
  # limit is only bracketed (53 < N1 < 364 bytes, measured); the default 256 is
  # the AX.25 N1 default (_inferred_, configurable per port).
  defp enqueue(data, payload, pid) do
    payload
    |> segments(data.paclen)
    |> Enum.reduce(data, fn seg, d ->
      %{d | sendq: :queue.in({pid, seg}, d.sendq), queued_total: d.queued_total + 1}
    end)
  end

  defp segments(payload, :infinity), do: [payload]
  defp segments(payload, n) when byte_size(payload) <= n, do: [payload]

  defp segments(payload, n) do
    <<seg::binary-size(^n), rest::binary>> = payload
    [seg | segments(rest, n)]
  end

  # Drop everything not yet sent or not yet acknowledged.
  defp discard_tx(data),
    do: %{data | sendq: :queue.new(), unacked: [], release_pending: false, sent_at: nil}

  defp abort_link(data) do
    tx(data, Frame.dm(true))
    notify(data, {:disconnected, :abort})
    {:next_state, :disconnected, reset(data), [t1_stop(), t3_stop()]}
  end

  defp nr_error(data) do
    tx(data, Frame.dm(true))
    notify(data, {:disconnected, :error})
    {:next_state, :disconnected, reset(data), [t1_stop(), t3_stop()]}
  end

  # Send queued I-frames while the window allows and the peer is not busy. A
  # DAMA master link sends them only when polled (dama_poll/1).
  defp flush_sendq(%{peer_busy: true} = data), do: data
  # new frames wait until the lost ones are through
  defp flush_sendq(%{resending: true} = data), do: data
  defp flush_sendq(%{dama: {:master, _, _}} = data), do: data
  # a slave link sends I-frames only while its port is open (a marked poll)
  defp flush_sendq(%{dama: {:slave, _, _}, dama_open: false} = data), do: data

  defp flush_sendq(data) do
    if outstanding(data) < window(data) and not :queue.is_empty(data.sendq) do
      {{:value, {pid, payload} = item}, q} = :queue.out(data.sendq)
      ns = data.vs
      tx(data, Frame.info(ns, data.vr, payload, false, pid || data.pid))

      %{data | sendq: q, vs: rem(data.vs + 1, 8), unacked: data.unacked ++ [{ns, item}]}
      |> mark_sent()
      |> flush_sendq()
    else
      data
    end
  end

  # Record the start of an RTT sample when the first outstanding frame goes out.
  defp mark_sent(%{sent_at: nil} = data), do: %{data | sent_at: now_ms()}
  defp mark_sent(data), do: data

  # A DAMA master link retransmits only when polled (dama_poll/1).
  defp retransmit(%{dama: {:master, _, _}} = data), do: data

  # a slave repeats one frame at a time, when polled (catch_up/3)
  defp retransmit(%{dama: {:slave, _, _}} = data),
    do: %{data | resending: data.unacked != [], sent_at: nil}

  # A busy peer gets no I-frames (AX.25 6.4.9). The unacknowledged ones go when
  # it is ready again, or asks with REJ.
  defp retransmit(%{peer_busy: true} = data),
    do: %{data | sent_at: nil, resend_ready: data.unacked != []}

  defp retransmit(data) do
    Enum.each(data.unacked, fn {ns, {pid, info}} ->
      tx(data, Frame.info(ns, data.vr, info, false, pid || data.pid))
    end)

    # Karn's algorithm: a retransmitted frame's ack is ambiguous — don't measure it.
    %{data | sent_at: nil, resend_ready: false}
  end

  # Drop acknowledged frames and advance V(A); sample the RTT when the window empties.
  defp ack(data, nr) do
    n = rem(nr - data.va + 8, 8)
    {_dropped, rest} = Enum.split(data.unacked, n)
    data = %{data | va: nr, unacked: rest, retries: 0, heard: true, silent_since: nil}

    # an adaptive window grows when everything outstanding is acknowledged
    data =
      if data.dama_adaptive and n > 0 and rest == [],
        do: %{data | dama_window: min(data.dama_window + 1, FluxCore.Dama.window_max())},
        else: data

    if rest == [],
      do: measure_rtt(%{data | resending: false, resend_ready: false}),
      else: data
  end

  defp measure_rtt(%{sent_at: nil} = data), do: data

  defp measure_rtt(%{sent_at: t} = data),
    do: %{data | srtt: update_srtt(data.srtt, now_ms() - t), sent_at: nil}

  defp outstanding(%{vs: vs, va: va}), do: rem(vs - va + 8, 8)

  # FlexNet's DAMA links (master and slave, measured) use an adaptive window:
  # 2 at first, +1 up to 7 whenever everything outstanding is acknowledged.
  defp window(%{dama_adaptive: true, dama_window: w}), do: w
  defp window(%{window: w}), do: w

  defp reset(data) do
    %{
      data
      | vs: 0,
        vr: 0,
        va: 0,
        retries: 0,
        unacked: [],
        sendq: :queue.new(),
        peer_busy: false,
        local_busy: false,
        busy_discarded: false,
        reject_sent: false,
        resending: false,
        resend_ready: false,
        crossed: false,
        heard: false,
        release_pending: false,
        sent_at: nil,
        silent_since: nil,
        held: 0,
        dama_window: FluxCore.Dama.window_start(),
        dama_adaptive: data.dama != nil,
        dama_answered: true
    }
  end

  # ---- adaptive timing (SRTT + exponential backoff) ---------------------------
  @doc false
  # RFC-793-style smoothing (α = 7/8): srtt' = 7/8·srtt + 1/8·rtt.
  def update_srtt(srtt, rtt) when is_integer(rtt) and rtt >= 0, do: div(srtt * 7 + rtt, 8)

  @doc false
  # Retransmit timeout: SRTT (floored/capped) doubled per retry, bounded by t1_max.
  def rto(srtt, retries, t1_max) do
    base = srtt |> max(@t1_floor) |> min(t1_max)
    min(base * Integer.pow(2, retries), t1_max)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # ---- timers (named generic timeouts; not auto-cancelled on state change) -----
  defp t1_start(%{dama: {_, _, scale}}), do: {{:timeout, :t1}, FluxCore.Dama.t1_ms(scale), :t1}
  defp t1_start(d), do: {{:timeout, :t1}, rto(d.srtt, d.retries, d.t1_max), :t1}

  defp connect_t1_start(%{connect_t1: n, dama: nil} = d) when is_integer(n),
    do: t1_start(%{d | srtt: n})

  defp connect_t1_start(d), do: t1_start(d)
  defp t1_stop, do: {{:timeout, :t1}, :cancel}
  defp t3_start(d), do: {{:timeout, :t3}, d.t3, :t3}
  defp t3_stop, do: {{:timeout, :t3}, :cancel}

  # While connected: T1 is left running when nothing new was acknowledged; it
  # is started when the first frame goes out and restarted by progress.
  defp running_timers(%{unacked: [_ | _], va: va}, %{unacked: [_ | _], va: va, dama: dama})
       when not is_tuple(dama) or elem(dama, 0) != :master,
       do: [t3_stop()]

  defp running_timers(_before, data), do: connected_timers(data)

  # Entering connected, or the enquiry answered: run T1 while frames are
  # outstanding, else idle T3.
  # DAMA: a master link's T1 is started by a poll and stopped by a frame from
  # the station (dama_poll/1, dama_rx/4), nothing else touches it; a slave
  # link runs it only while frames are outstanding; neither polls on its own
  # when idle (T3 off).
  defp connected_timers(%{dama: {:master, _, _}}), do: [t1_stop(), t3_stop()]

  defp connected_timers(%{dama: {:slave, _, _}} = data) do
    if data.unacked == [], do: [t1_stop(), t3_stop()], else: [t1_start(data), t3_stop()]
  end

  defp connected_timers(data) do
    if data.unacked == [], do: [t1_stop(), t3_start(data)], else: [t1_start(data), t3_stop()]
  end

  defp tx(%__MODULE__{tx: send_fun} = data, %Frame{} = f) when is_function(send_fun, 1) do
    bytes = Frame.encode(%{f | dest: data.remote, src: data.local, digis: data.path})
    send_fun.(bytes)
    :ok
  end

  defp notify(data, msg) do
    dama_state(data, msg)
    send(data.owner, {:l2, self(), msg})
  end

  # a connection has begun: the time goes with the link's registration (active/0)
  defp notify_connected(data, role) do
    if Process.whereis(FluxCore.Links) do
      Registry.update_value(FluxCore.Links, self(), fn _ -> System.system_time(:second) end)
    end

    notify(data, if(data.notify_role, do: {:connected, role}, else: :connected))
  end

  # ---- DAMA ---------------------------------------------------------------------
  # The port's DAMA context arrives with each received frame: take the role,
  # tell the port's scheduler about changes, then handle the frame as usual.
  defp dama_rx(state, bytes, %{role: role, coord: coord} = ctx, data) do
    scale = Map.get(ctx, :scale, 0)

    new =
      case role do
        :master -> {:master, coord, scale}
        :auto -> if FluxCore.Dama.marked?(bytes), do: {:slave, coord, scale}, else: nil
        _ -> nil
      end

    up? = state in [:connected, :timer_recovery]

    changed? =
      case {data.dama, new} do
        {nil, nil} ->
          false

        {{kind, c, _}, {kind, c, _}} ->
          false

        {old, nil} ->
          send(elem(old, 1), {:dama_leave, self()})
          true

        {old, {kind, c, _}} ->
          if old, do: send(elem(old, 1), {:dama_leave, self()})
          send(c, {:dama_join, self(), kind, up?, next_hop(data)})
          true
      end

    master? = match?({:master, _, _}, new)

    d = %{
      data
      | dama: new,
        dama_adaptive: data.dama_adaptive or new != nil,
        dama_open: match?({:slave, _, _}, new) and marked_poll?(bytes),
        dama_answered: true
    }

    # an enquiry of the old role is over: a master link does not wait for one
    next = if changed? and state == :timer_recovery, do: :connected, else: state

    # on a role change the timers follow it at once. A master link's T1 is kept
    # by its port's scheduler only while it is connected: a call, a disconnect
    # and an enquiry keep their own.
    actions = if changed? and up?, do: connected_timers(d), else: []
    actions = if master? and next == :connected, do: [t1_stop() | actions], else: actions

    # a slave link sends I-frames only while it handles the poll itself
    actions =
      actions ++ [{:next_event, :cast, {:rx, bytes}}, {:next_event, :cast, :dama_closed}]

    if next == state,
      do: {:keep_state, d, actions},
      else: {:next_state, next, d, actions}
  end

  defp dama_rx(_state, bytes, _ctx, data),
    do: {:keep_state, data, [{:next_event, :cast, {:rx, bytes}}]}

  defp marked_poll?(bytes) do
    case Frame.decode(bytes) do
      {:ok, %Frame{command: true, pf: true}} -> FluxCore.Dama.marked?(bytes)
      _ -> false
    end
  end

  # the first station still to pass: a digipeater, else the peer
  defp next_hop(%{path: path, remote: r}),
    do: Address.to_string(Enum.find(path, r, &(not Address.repeated?(&1))))

  defp dama_state(%{dama: {_, coord, _}}, :connected), do: send(coord, {:dama_up, self()})
  defp dama_state(%{dama: {_, coord, _}}, {:connected, _}), do: send(coord, {:dama_up, self()})

  defp dama_state(%{dama: {_, coord, _}}, {:disconnected, _}),
    do: send(coord, {:dama_down, self()})

  defp dama_state(_data, _msg), do: :ok

  defp dama_credit(%{dama: {:master, coord, _}}, event),
    do: send(coord, {:dama_credit, self(), event})

  defp dama_credit(_data, _event), do: :ok

  # Polled by the master's scheduler: what the station left unacknowledged
  # after answering, else new I-frames (at most window - outstanding), else
  # RR; P on the last frame. T1 starts if it is not running.
  defp dama_poll(data) do
    d =
      cond do
        data.unacked != [] and data.dama_answered and not data.peer_busy ->
          last = length(data.unacked)

          data.unacked
          |> Enum.with_index(1)
          |> Enum.each(fn {{ns, {pid, info}}, i} ->
            tx(data, Frame.info(ns, data.vr, info, i == last, pid || data.pid))
          end)

          %{data | sent_at: nil}

        dama_can_burst?(data) ->
          dama_burst(data, 0, 0)

        true ->
          dama_credit(data, :empty_poll)
          tx(data, supervisory(data, true, true))
          data
      end

    {:keep_state, %{d | dama_answered: false}, connected_timers(d)}
  end

  defp dama_can_burst?(%{dama: {:master, _, _}} = d),
    do:
      not d.peer_busy and not :queue.is_empty(d.sendq) and
        outstanding(d) < window(d)

  defp dama_can_burst?(_d), do: false

  # One I-frame of the burst; it is the last (P) when nothing more is queued,
  # it fills the window, or the next frame would take the burst load past the
  # DAMA value: (info bytes sent + the next frame's) x (scale / 16) / 480 > 30.
  defp dama_burst(data, sent, bytes) do
    {{:value, {pid, payload} = item}, q} = :queue.out(data.sendq)
    ns = data.vs
    {_, _, scale} = data.dama
    bytes = bytes + byte_size(payload)
    sent = sent + 1

    last? =
      case :queue.peek(q) do
        :empty ->
          true

        {:value, {_, next}} ->
          outstanding(data) + 1 >= window(data) or
            div((bytes + byte_size(next)) * div(scale, 16), 480) > FluxCore.Dama.value()
      end

    tx(data, Frame.info(ns, data.vr, payload, last?, pid || data.pid))

    d =
      %{data | sendq: q, vs: rem(data.vs + 1, 8), unacked: data.unacked ++ [{ns, item}]}
      |> mark_sent()

    if last?, do: d, else: dama_burst(d, sent, bytes)
  end

  # Dropped without a frame on air: a master link whose T1 ran out, a held
  # slave link the application disconnects (both measured).
  defp dama_drop(data, reason) do
    notify(data, {:disconnected, reason})
    {:next_state, :disconnected, reset(data), [t1_stop(), t3_stop()]}
  end

  defp notify_reset(%{notify_reset: true} = d), do: notify(d, :reset)
  defp notify_reset(_d), do: :ok

  # `data_pid: true` owners (the FlexNet-API shim, whose l2_get_i record carries
  # the PID) also get the I-frame's PID.
  defp data_event(%{data_pid: true}, info, pid), do: {:data, info, pid || 0xF0}
  defp data_event(_data, info, _pid), do: {:data, info}
end
