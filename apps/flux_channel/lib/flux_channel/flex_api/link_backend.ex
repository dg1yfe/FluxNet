defmodule FluxChannel.FlexApi.LinkBackend do
  @moduledoc """
  The live FlexNet-API shim backend: it drives **real connected-mode AX.25** over
  a station channel. A `connect` action starts an `L2.Link`; the link's owner
  events (`{:l2, link, event}`) arrive at the gateway and are turned into pushes
  here via `handle_info/2` — so received data and link-state changes flow back to
  the client through the sidecar's mirror.

  Like the original kernel, it serves **every port** through the one API: the app
  selects a channel via the FRAME descriptor's port byte (+0x10), and a routed
  connect/UI egresses that port's channel.

  `init/1` opts:
    * `:channels` — the ports to serve: `[%{port_id, mod, channel}]`. (`:channel` —
      `{mod, server}` — is still accepted as the single-port form = port 0.)
    * `:local` — this station's callsign (SSID) the shim answers as
    * `:calls` — further callsigns of this station (e.g. the node call), optional
    * `:link_opts` — extra `L2.Link` opts (`:t1`/`:t3`/`:n2`), optional
    * `:node` — `%{call, ssid_lo, ssid_hi}` when the station's node is on: the
      node answers connects to those SSIDs itself, so they are not offered to
      FlexNet apps
    * `:neighbors` — `%{call => %{port: id, via: [digi]}}`, the node's routing
      neighbours, for the route table the apps read (see `export_routes/2`)

  QSO numbers are assigned by the sidecar and arrive in each action. A connect
  leaves from the app's own call/SSID (the FRAME descriptor's `+0x07`, e.g.
  Paxon's `N0PAX-3`), but only if its base callsign is one of this station's
  (`:local` or `:calls`, any SSID). Otherwise it is refused (logged, QSO reported
  disconnected), so the station never transmits as a call it isn't configured
  for. An empty `+0x07` (a client that fills the descriptor itself) falls back to
  `:local`.

  Link-state pushes carry FlexNet's link-state codes, what `l2_stat(0)` returns
  to an application (as the original kernel reports them): `2` = connecting
  (SABM sent), `5` = connected, `1` = disconnected after teardown.
  Paxon treats `< 2` as not connected. `send_ui` and monitor are minimal for now;
  connected mode is the priority path.

  ## Incoming connects (`l2_get_sabm`)
  A SABM heard on a port is offered to the sidecar's listen slots (an `INCOMING`
  push, with a `ref`) when: every digi has repeated it, its destination is one of
  this station's calls (the own-call rule above), the node does not serve that
  SSID (`:node`), and no link of ours answers that address. Nothing is sent
  yet. Repeats of the SABM come with the same `ref`. When the app accepts
  (`l2_bef` 2 → `ACCEPT`), an `L2.Link` is started for the QSO and fed the
  SABM, so it answers UA and reports connected (5). A refusal (`l2_bef` 3 →
  `REFUSE`) sends DM (F = the SABM's P) and reports the QSO disconnected (1).
  Connects nobody accepts are dropped when more than 64 are pending (oldest
  first).

  ## An application that stops reading
  Received I-frames wait in the sidecar until the application reads them
  (`RX_DONE` says it has). Each QSO's link counts them: with as many unread as
  `FluxCore.L2.BusyLimits` says for `:flexnet_app` it goes busy (RNR), and
  ready again when enough have been read. A link without a reader therefore
  stays busy until the QSO is released.
  """
  @behaviour FluxChannel.FlexApi.Backend

  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.{BusyLimits, Link}
  alias FluxCore.L3.Router
  require Logger

  # l2_stat(0) link states.
  @connecting 2
  @connected 5
  @disconnected 1

  # How often the ports' L1 state is looked at for ch_state changes.
  @ch_poll_ms 250

  @impl true
  def init(opts) do
    {:ok,
     %{
       ports: ports_from_opts(opts),
       idents: idents_from_opts(opts),
       paclens: paclens_from_opts(opts),
       local: Keyword.fetch!(opts, :local),
       calls: Keyword.get(opts, :calls, []),
       link_opts: Keyword.get(opts, :link_opts, []),
       router: Keyword.get(opts, :router),
       neighbors: Keyword.get(opts, :neighbors, %{}),
       qsos: %{},
       # {port, own, peer} per QSO with a link: SABMs to those go to the link
       link_keys: %{},
       # incoming connects offered to the sidecar: ref => %{port, own, peer, bytes, key, at}
       pending_in: %{},
       pending_keys: %{},
       next_ref: 0,
       node: Keyword.get(opts, :node),
       # l2_set_link partners: qso => qso whose link gets what this one receives
       splice: %{},
       # per QSO, a queue like the sidecar's (which stays with a QSO number
       # across connects): for each I-frame the app has not read, the link that
       # counts it, or nil if that one no longer does
       unread: %{},
       # l2_set_pid per QSO, for sends that name no PID (l2_puts, send_char)
       qso_pid: %{},
       links: %{},
       monitoring: false,
       # the last ch_state value pushed per port, frame counts, link stats
       ch_states: %{},
       ch_frames: %{},
       link_stats: %{}
     }
     |> start_taps()
     |> tap(fn _ -> Process.send_after(self(), :ch_poll, @ch_poll_ms) end)}
  end

  # A port's ch_state: the L1 bits its channel access reports (DCD, PTT, RX
  # pending, duplex); channels over UDP/IP (AXUDP, AXIP, the test bus) need no
  # CSMA (0x08), and so does a port in full duplex (mode d).
  defp ch_state(mod, ch) do
    no_csma =
      mod in [FluxChannel.AXUDP, FluxChannel.AXIP, FluxChannel.BusChannel] or
        FluxCore.PortMode.set?(FluxChannel.PortMode.get(ch), FluxCore.PortMode.duplex())

    Bitwise.bor(FluxChannel.PortMode.l1(ch), if(no_csma, do: 0x08, else: 0))
  end

  defp ch_state_pushes(state) do
    now = for {id, {mod, ch}} <- state.ports, into: %{}, do: {id, ch_state(mod, ch)}
    pushes = for {id, v} <- now, Map.get(state.ch_states, id) != v, do: {:ch_state, id, v}
    {pushes, %{state | ch_states: now}}
  end

  # `channels: [%{port_id, mod, channel}]` (multi-port), or the legacy single
  # `channel: {mod, ch}` (= port 0). Result: `%{port_id => {mod, channel}}`.
  defp ports_from_opts(opts) do
    case Keyword.get(opts, :channels) do
      [_ | _] = chans ->
        Map.new(chans, fn %{port_id: id, mod: mod, channel: ch} -> {id, {mod, ch}} end)

      _ ->
        {mod, ch} = Keyword.fetch!(opts, :channel)
        %{0 => {mod, ch}}
    end
  end

  # Per-port get_ident text (`ident:` in `channels:`), else the transport module.
  defp idents_from_opts(opts) do
    case Keyword.get(opts, :channels) do
      [_ | _] = chans -> Map.new(chans, fn c -> {c.port_id, c[:ident] || mod_ident(c.mod)} end)
      _ -> %{0 => opts |> Keyword.fetch!(:channel) |> elem(0) |> mod_ident()}
    end
  end

  defp mod_ident(mod), do: mod |> Module.split() |> List.last() |> String.upcase()

  # Per-port paclen (N1) from `paclen:` in `channels:`; ports without one use
  # L2.Link's default (256).
  defp paclens_from_opts(opts) do
    for %{port_id: id, paclen: n} <- Keyword.get(opts, :channels) || [],
        is_integer(n),
        into: %{},
        do: {id, n}
  end

  defp port_link_opts(state, port) do
    case state.paclens do
      %{^port => n} -> [paclen: n] ++ state.link_opts
      _ -> state.link_opts
    end
  end

  # The {mod, channel} for a port; fall back to port 0 / any port if unknown.
  defp channel_for(state, port),
    do: state.ports[port] || state.ports[0] || state.ports |> Map.values() |> hd()

  @impl true
  # ax_init: report every port up so the client's ch_state(N) reads "operational",
  # and give each its get_ident text.
  # INIT: sent by the Gateway when the shim starts, and by the sidecar if an
  # ax_init comes before that arrived. It changes nothing (the original's
  # ax_init resets nothing either); it only (re)sends the port states + idents.
  def handle_action(:init, state) do
    {up, state} = ch_state_pushes(%{state | ch_states: %{}})
    idents = for {id, text} <- state.idents, do: {:ident, id, text}

    modes =
      for {id, {_mod, ch}} <- state.ports, do: {:ch_mode, id, FluxChannel.PortMode.get(ch)}

    {up ++ idents ++ modes, state}
  end

  # set_chmode: the port mode word takes effect on the port's channel at once.
  def handle_action({:set_chmode, port, mode}, state) do
    case state.ports[port] do
      {_mod, ch} ->
        FluxChannel.PortMode.put(ch, mode)

      nil ->
        :ok
    end

    {[], state}
  end

  def handle_action({:connect, qso, port, path, meta}, state) do
    own = source_call(meta, state)

    if own_call?(own, state) do
      note_modes(qso, meta)
      start_link(qso, port, path, own, state)
    else
      Logger.warning(
        "[flexapi] connect from #{inspect(own)} refused: not a callsign of this station " <>
          "(#{Enum.join([state.local | state.calls], ", ")})"
      )

      {[{:link_state, qso, @disconnected}], state}
    end
  end

  # l2_send_frame / l2_puts: pid 0 = the QSO's PID (l2_set_pid, else the link's).
  def handle_action({:send, qso, pid, data}, state) do
    with %{^qso => link} <- state.qsos do
      case if(pid == 0, do: state.qso_pid[qso], else: pid) do
        nil -> Link.send_data(link, data)
        p -> Link.send_data(link, data, p)
      end
    end

    {[], state}
  end

  def handle_action({:set_pid, qso, pid}, state),
    do: {[], %{state | qso_pid: Map.put(state.qso_pid, qso, pid)}}

  # l2_resp_dm: a DM response to the descriptor's address (+0x00 peer, +0x07
  # own, digis, port). A transmission, so the own call is checked like a
  # connect's. F = 1: a DM usually answers a polled SABM/DISC (_inferred_).
  def handle_action({:resp_dm, port, own, path}, state) do
    own = source_call(%{own: own}, state)

    with true <- own_call?(own, state),
         [dest | digis] <- String.split(path) do
      {mod, ch} = channel_for(state, port)

      frame = %{
        Frame.dm(true)
        | dest: Address.parse(dest),
          src: Address.parse(own),
          digis: Enum.map(digis, &Address.parse/1)
      }

      mod.send_frame(ch, Frame.encode(frame))
    else
      _ ->
        Logger.warning("[flexapi] l2_resp_dm from #{inspect(own)} to #{inspect(path)} not sent")
    end

    {[], state}
  end

  def handle_action({:send_ui, port, path, pid, data}, state) do
    {mod, ch} = channel_for(state, port)
    [dest | digis] = String.split(path)

    frame = %{
      Frame.ui(data, pid)
      | dest: Address.parse(dest),
        src: Address.parse(state.local),
        digis: Enum.map(digis, &Address.parse/1)
    }

    mod.send_frame(ch, Frame.encode(frame))
    {[], state}
  end

  # l2_bef teardown, as both original kernels behave: func 4 -> :flush (DISC
  # once the queued data is acked), 5 -> :discard (drop it, DISC at once), 3 ->
  # :abort (DM), 6 -> :release (nothing sent, link state 0). The link-state push
  # follows from the link's :disconnected owner-event, except where the original
  # ends in state 0 at once: a release, and any teardown of a connect still in
  # progress (funcs 4/5 send nothing then; func 3 sends a DM).
  def handle_action({:disconnect, qso, kind}, state) do
    case state.qsos do
      %{^qso => link} -> teardown(state, qso, link, kind, Link.state(link))
      _ -> {[], state}
    end
  end

  # The port taps run from init/1 on (they also feed the listen slots); the flag
  # gates whether tapped frames become trace pushes, so flxtrace's set/clr map
  # straight onto it.
  def handle_action({:monitor_set, on?}, state), do: {[], %{state | monitoring: on?}}

  # l2_bef 2 on a pending incoming connect: answer it with a link of its own.
  def handle_action({:accept, qso, ref}, state) do
    case take_pending(state, ref) do
      {nil, state} ->
        {[{:link_state, qso, @disconnected}], state}

      {p, state} ->
        {mod, ch} = channel_for(state, p.port)
        tx = fn bytes -> mod.send_frame(ch, bytes) end

        opts =
          [local: p.own, remote: p.peer, tx: tx, owner: self(), data_pid: true, notify_tx: true] ++
            [rx_hold: BusyLimits.limits(:flexnet_app)] ++ port_link_opts(state, p.port)

        {:ok, link} = Link.start_link(opts)
        :ok = FluxChannel.Rejoin.attach(mod, ch, p.own, p.peer, link)
        # The link is disconnected: the SABM makes it answer UA (path reversed
        # from the SABM's digis) and report :connected -> link_state 5.
        Link.deliver(link, p.bytes)
        {[], state |> register_link(qso, link, p.key) |> release_spliced()}
    end
  end

  # l2_bef 3 (or a listen slot timing out) on a pending incoming connect: DM.
  def handle_action({:refuse, qso, ref}, state) do
    {p, state} = take_pending(state, ref)

    with %{port: port, bytes: bytes} <- p,
         {:ok, %Frame{} = sabm} <- Frame.decode(bytes) do
      {mod, ch} = channel_for(state, port)

      dm = %{
        Frame.dm(sabm.pf)
        | dest: sabm.src,
          src: sabm.dest,
          digis: sabm.digis |> Enum.reverse() |> Enum.map(&%{&1 | command: false, last: false})
      }

      mod.send_frame(ch, Frame.encode(dm))
    end

    {[{:link_state, qso, @disconnected}], state}
  end

  # l2_tx_frame: a frame the sidecar built from the app's descriptor (any type,
  # C-bits, P/F, N(R)/N(S) as given). It goes out as built, but only from one of
  # this station's calls; an empty source (a descriptor without +0x07) becomes
  # the station call.
  def handle_action({:tx_raw, port, raw}, state) do
    case Frame.decode(raw) do
      {:ok, %Frame{src: %Address{call: ""}} = f} ->
        tx_raw_if_own(port, Frame.encode(%{f | src: Address.parse(state.local)}), f, state)

      {:ok, f} ->
        tx_raw_if_own(port, raw, f, state)

      {:error, _} ->
        Logger.warning("[flexapi] l2_tx_frame: undecodable frame dropped")
    end

    {[], state}
  end

  # l2_set_link(a, b) (2002 kernel behaviour): QSO a's partner := b and QSO b's
  # := a, each only if it is a valid QSO number (1..1000); 0 unlinks. With a
  # partner, the kernel hands a QSO's received data to the partner's TX queue
  # instead of to the app. FluxNet forwards each received I-frame with its PID;
  # whether the original first assembles lines is _TODO: verify_.
  def handle_action({:set_link, a, b}, state) do
    splice = state.splice |> set_partner(a, b) |> set_partner(b, a)
    {[], release_spliced(%{state | splice: splice})}
  end

  def handle_action({:rx_done, qso}, state) do
    case state.unread do
      %{^qso => frames} ->
        {{:value, link}, rest} = :queue.out(frames)
        if link, do: Link.took(link)

        unread =
          if :queue.is_empty(rest),
            do: Map.delete(state.unread, qso),
            else: %{state.unread | qso => rest}

        {[], %{state | unread: unread}}

      _ ->
        {[], state}
    end
  end

  # l2_bef 4/5/6 on a pending incoming connect: forget it, no frame.
  def handle_action({:drop, _qso, ref}, state) do
    {_, state} = take_pending(state, ref)
    {[], state}
  end

  def handle_action({:unknown, _tag, _body}, state), do: {[], state}

  defp tx_raw_if_own(port, raw, %Frame{src: src}, state) do
    own = if src.call == "", do: state.local, else: Address.to_string(src)

    if own_call?(own, state) do
      {mod, ch} = channel_for(state, port)
      mod.send_frame(ch, raw)
    else
      Logger.warning(
        "[flexapi] l2_tx_frame from #{inspect(own)} not sent: not a callsign of this station"
      )
    end
  end

  defp set_partner(splice, q, _p) when q < 1 or q > 1000, do: splice
  defp set_partner(splice, q, 0), do: Map.delete(splice, q)
  defp set_partner(splice, q, p), do: Map.put(splice, q, p)

  # Received data: to the app, or (l2_set_link) on to the partner QSO's link.
  defp deliver(link, pid, info, state) do
    case Map.get(state.links, link) do
      nil ->
        Link.took(link)
        {[], state}

      qso ->
        case state.qsos[state.splice[qso]] do
          nil ->
            {[{:rx, qso, pid, info}], waiting(state, qso, link, info)}

          # a spliced QSO's data does not wait for the app
          plink ->
            Link.send_data(plink, info, pid)
            Link.took(link)
            {[], state}
        end
    end
  end

  # one more for the app to read (the sidecar keeps no empty frame)
  defp waiting(state, _qso, link, <<>>) do
    Link.took(link)
    state
  end

  defp waiting(state, qso, link, _info) do
    unread = Map.update(state.unread, qso, :queue.from_list([link]), &:queue.in(link, &1))
    %{state | unread: unread}
  end

  # A QSO with a partner no longer waits for the app: take what its link holds.
  # The frames stay queued for the app, counted by nobody.
  defp release_spliced(state) do
    Enum.reduce(state.splice, state, fn {qso, partner}, state ->
      with %{^qso => _} <- state.qsos,
           %{^partner => _} <- state.qsos,
           %{^qso => frames} <- state.unread do
        list = :queue.to_list(frames)
        Enum.each(list, &(&1 && Link.took(&1)))
        taken = :queue.from_list(Enum.map(list, fn _ -> nil end))
        %{state | unread: %{state.unread | qso => taken}}
      else
        _ -> state
      end
    end)
  end

  # released: the QSO number is not used again
  defp teardown(state, qso, link, :release, _ls),
    do: drop_link(%{state | unread: Map.delete(state.unread, qso)}, qso, link)

  defp teardown(state, qso, link, :abort, :awaiting_connection),
    do: abort_and_drop(state, qso, link)

  defp teardown(state, qso, link, _kind, :awaiting_connection), do: drop_link(state, qso, link)
  defp teardown(state, _qso, link, :flush, _ls), do: cast_ok(state, Link.disconnect(link, :flush))

  defp teardown(state, _qso, link, :discard, _ls),
    do: cast_ok(state, Link.disconnect(link, :discard))

  defp teardown(state, _qso, link, :abort, _ls), do: cast_ok(state, Link.abort(link))

  defp cast_ok(state, :ok), do: {[], state}

  defp abort_and_drop(state, qso, link) do
    Link.abort(link)
    drop_link(state, qso, link)
  end

  # Forget a QSO's link at once and report link state 0. Stopping the link (after
  # anything already cast to it) keeps it from answering for the address later.
  defp drop_link(state, qso, link) do
    {_, state} = forget_link(state, link)
    stop_link(link)
    {[{:link_state, qso, 0}], state}
  end

  defp forget_link(state, link) do
    case Map.get(state.links, link) do
      nil ->
        {nil, state}

      qso ->
        {qso,
         %{
           state
           | qsos: Map.delete(state.qsos, qso),
             links: Map.delete(state.links, link),
             link_keys: Map.delete(state.link_keys, qso),
             qso_pid: Map.delete(state.qso_pid, qso),
             splice: Map.delete(state.splice, qso)
         }}
    end
  end

  # A torn-down link stays attached to its channel; were it left running in
  # :disconnected, it would answer the next SABM to that address with UA by itself.
  defp stop_link(link) do
    Process.unlink(link)
    Link.release(link)
  catch
    :exit, _ -> :ok
  end

  defp take_pending(state, ref) do
    case Map.pop(state.pending_in, ref) do
      {nil, _} ->
        {nil, state}

      {p, rest} ->
        {p, %{state | pending_in: rest, pending_keys: Map.delete(state.pending_keys, p.key)}}
    end
  end

  defp register_link(state, qso, link, key) do
    %{
      state
      | qsos: Map.put(state.qsos, qso, link),
        links: Map.put(state.links, link, qso),
        link_keys: Map.put(state.link_keys, qso, key)
    }
  end

  defp link_key(port, own, peer), do: {port, norm(own), norm(peer)}
  defp norm(call), do: call |> Address.parse() |> Address.to_string() |> String.upcase()

  # A received SABM: offer it to the sidecar's listen slots, or not (moduledoc).
  defp maybe_incoming(port, %Frame{type: :sabm} = f, bytes, state) do
    key = link_key(port, Address.to_string(f.dest), Address.to_string(f.src))

    cond do
      not Enum.all?(f.digis, & &1.command) -> {[], state}
      not own_call?(Address.to_string(f.dest), state) -> {[], state}
      node_served?(f.dest, state) -> {[], state}
      key in Map.values(state.link_keys) -> {[], state}
      true -> offer_incoming(port, key, bytes, state)
    end
  end

  defp maybe_incoming(_port, _frame, _bytes, state), do: {[], state}

  @max_pending 64

  defp offer_incoming(port, {_, own, peer} = key, bytes, state) do
    {ref, state} =
      case state.pending_keys do
        %{^key => ref} -> {ref, state}
        _ -> new_ref(state |> evict_pending(), key)
      end

    entry = %{port: port, own: own, peer: peer, bytes: bytes, key: key, at: now_ms()}
    state = %{state | pending_in: Map.put(state.pending_in, ref, entry)}
    {[{:incoming, ref, port, bytes}], state}
  end

  defp new_ref(state, key) do
    ref = next_free_ref(state.next_ref, state.pending_in)

    {ref,
     %{
       state
       | next_ref: rem(ref + 1, 0x10000),
         pending_keys: Map.put(state.pending_keys, key, ref)
     }}
  end

  defp next_free_ref(ref, pending) do
    if Map.has_key?(pending, ref), do: next_free_ref(rem(ref + 1, 0x10000), pending), else: ref
  end

  defp evict_pending(%{pending_in: p} = state) when map_size(p) < @max_pending, do: state

  defp evict_pending(state) do
    {ref, _} = Enum.min_by(state.pending_in, fn {_r, e} -> e.at end)
    {_, state} = take_pending(state, ref)
    state
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp node_served?(%Address{} = dest, %{node: %{call: call, ssid_lo: lo, ssid_hi: hi}}),
    do: base_call(dest.call) == base_call(call) and dest.ssid >= lo and dest.ssid <= hi

  defp node_served?(_dest, _state), do: false

  defp start_link(qso, port, path, own, state) do
    {mod, ch} = channel_for(state, port)
    [dest | digis] = String.split(path)
    tx = fn bytes -> mod.send_frame(ch, bytes) end

    opts =
      [
        local: own,
        remote: dest,
        tx: tx,
        owner: self(),
        path: digis,
        data_pid: true,
        notify_tx: true,
        rx_hold: BusyLimits.limits(:flexnet_app)
      ] ++
        port_link_opts(state, port)

    {:ok, link} = Link.start_link(opts)
    :ok = FluxChannel.Rejoin.attach(mod, ch, own, dest, link)
    Link.connect(link)
    state = state |> register_link(qso, link, link_key(port, own, dest)) |> release_spliced()

    # Connecting now (SABM out); :connected follows from the link's owner-event.
    {[{:link_state, qso, @connecting}], state}
  end

  # The descriptor's own call, or the station call if the client left it empty.
  defp source_call(%{own: own}, state) when own in [nil, ""], do: state.local
  defp source_call(%{own: own}, _state), do: own

  defp own_call?(call, state) do
    base = base_call(call)
    Enum.any?([state.local | state.calls], &(base_call(&1) == base))
  end

  defp base_call(call), do: call |> String.split("-") |> hd() |> String.trim() |> String.upcase()

  # l2_init_qso's `mode` (1 = connect, from l2_fconnect) and the descriptor's
  # +0x11 (1 = default; 0 = "immediate teardown") are carried through, but what
  # the original does for other values is _TODO: verify_ (not in the RE yet).
  # Connect normally and say so, rather than guess.
  defp note_modes(_qso, %{mode: 1, desc_mode: 1}), do: :ok

  defp note_modes(qso, %{mode: mode, desc_mode: dm}) do
    Logger.info(
      "[flexapi] QSO #{qso}: l2_init_qso mode #{mode}, descriptor +0x11 = #{dm}; " <>
        "semantics not verified, connecting normally"
    )
  end

  # Tap every port's monitor, so the shim sees all traffic on all channels: the
  # trace (flxtrace/Paxon, while monitoring) and every received frame for the
  # sidecar's listen slots (RX_FRAME). A channel's monitor messages carry no
  # channel identity, so each port gets a small linked tap process that tags
  # frames with the port id and direction. The subscriptions are confirmed before
  # init/1 returns, so no frame sent right after is missed.
  defp start_taps(state) do
    owner = self()

    for {id, {mod, ch}} <- state.ports, function_exported?(mod, :monitor, 2) do
      tap = spawn_link(fn -> tap_init(owner, id, mod, ch) end)

      receive do
        {:flexapi_tap_ready, ^tap} -> :ok
      after
        5_000 -> Logger.warning("[flexapi] monitor tap for port #{id} did not start")
      end
    end

    state
  end

  defp tap_init(owner, port, mod, ch) do
    tap_subscribe(mod, ch)
    send(owner, {:flexapi_tap_ready, self()})
    tap_loop(owner, port, mod, ch)
  end

  # Subscribe to the channel's monitor and watch the channel process: the
  # subscription is keyed by its pid, so a restarted channel (same registered
  # name) needs a new one. Retried every second while the channel is down.
  defp tap_subscribe(mod, ch) do
    case GenServer.whereis(ch) do
      pid when is_pid(pid) ->
        mod.monitor(ch, self())
        Process.monitor(pid)

      _ ->
        Process.send_after(self(), :flexapi_tap_resubscribe, 1_000)
    end
  end

  defp tap_loop(owner, port, mod, ch) do
    receive do
      {:ax25_monitor, frame} ->
        send(owner, {:flexapi_monitor, port, :rx, frame})

      {:ax25_monitor_tx, frame} ->
        send(owner, {:flexapi_monitor, port, :tx, frame})

      {:DOWN, _ref, :process, _pid, _} ->
        Process.send_after(self(), :flexapi_tap_resubscribe, 1_000)

      :flexapi_tap_resubscribe ->
        tap_subscribe(mod, ch)

      _ ->
        :ok
    end

    tap_loop(owner, port, mod, ch)
  end

  @impl true
  # The station stops: DISC every connected QSO and wait briefly for the UAs
  # (a stopped station used to leave its peer polling).
  def shutdown(state) do
    state.links |> Map.keys() |> Link.disconnect_all(2_000)
    :ok
  end

  @impl true
  def handle_info({:l2, link, :connected}, state) do
    push_for(link, state, fn qso -> {:link_state, qso, @connected} end)
  end

  def handle_info({:l2, link, {:data, info}}, state), do: deliver(link, 0xF0, info, state)

  # Our links run with data_pid: true, so the I-frame's PID comes along.
  def handle_info({:l2, link, {:data, info, pid}}, state), do: deliver(link, pid, info, state)

  # The link's send backlog / REJ / peer-busy changed (L2.Link notify_tx).
  def handle_info({:l2, link, {:tx_status, n, flags}}, state) do
    push_for(link, state, fn qso -> {:tx_status, qso, n, flags} end)
  end

  def handle_info({:l2, link, {:disconnected, _reason}}, state) do
    case forget_link(state, link) do
      {nil, state} ->
        {[], state}

      {qso, state} ->
        stop_link(link)
        {[{:link_state, qso, @disconnected}], state}
    end
  end

  # A frame from a port tap: a trace push while monitoring (both directions:
  # FlexNet's Trace shows transmitted frames as well as received), and for every
  # received frame an RX_FRAME push, which the sidecar's listen slots match
  # (l2_get_ui). The original kernel sees every received frame in its RX parser.
  # A received SABM may also be an incoming connect for an app (INCOMING).
  def handle_info({:flexapi_monitor, port, dir, %Frame{} = frame}, state) do
    bytes = Frame.encode(frame)
    trace = if state.monitoring, do: [{:monitor, port, dir, bytes}], else: []

    if dir == :rx do
      {incoming, state} = maybe_incoming(port, frame, bytes, state)
      {trace ++ [{:rx_frame, port, bytes}] ++ incoming, state}
    else
      {trace, state}
    end
  end

  # Periodic route refresh → a ROUTES push feeding axroute's region.
  def handle_info(:refresh_routes, %{router: nil} = state), do: {[], state}

  def handle_info(:refresh_routes, %{router: router} = state) do
    routes = router |> Router.routes() |> export_routes(state.neighbors)
    {[{:routes, routes}], state}
  end

  def handle_info(:ch_poll, state) do
    Process.send_after(self(), :ch_poll, @ch_poll_ms)
    {a, state} = ch_state_pushes(state)
    {b, state} = ch_frame_pushes(state)
    {c, state} = link_stats_pushes(state)
    {a ++ b ++ c, state}
  end

  def handle_info(_msg, state), do: {[], state}

  # Each port's frame counts (get_stat), when they change.
  defp ch_frame_pushes(state) do
    now =
      for {id, {_mod, ch}} <- state.ports, into: %{}, do: {id, FluxChannel.PortMode.frames(ch)}

    pushes =
      for {id, {s, r}} <- now, Map.get(state.ch_frames, id) != {s, r}, do: {:ch_frames, id, s, r}

    {pushes, %{state | ch_frames: now}}
  end

  # Each linked QSO's retry count and SRTT (l2_stat 3/4/7), when they change.
  defp link_stats_pushes(state) do
    now =
      for {link, qso} <- state.links, into: %{} do
        stats =
          try do
            {retries, srtt_ms} = Link.stats(link)
            {retries, div(srtt_ms, 100)}
          catch
            :exit, _ -> nil
          end

        {qso, stats}
      end

    pushes =
      for {qso, {r, t} = v} <- now,
          Map.get(state.link_stats, qso) != v,
          do: {:link_stats, qso, r, t}

    {pushes, %{state | link_stats: now}}
  end

  # The route table as FlexNet applications read it: `{dest, via, metric, type}`,
  # where `via` is the station to go through, or "#N" for one reached from here
  # on port N. An application builds a path by looking up `via` in turn and
  # putting it in front, until it meets a port. So no record may name its own
  # destination (a routing neighbour is "#N", or its configured digipeaters),
  # every next hop needs a record of its own, and no chain may go in a circle.
  # What the sysop configured as the way to a neighbour goes before what was
  # learned about its digipeaters; whatever still goes in a circle is left out.
  # Type 2: our own call; 3: a route. The cost (RTT units) is clamped into the
  # metric byte.
  defp export_routes(routes, neighbors) do
    records =
      Map.new(routes, fn
        %{dest: dest, next_hop: :local, cost: cost} -> {dest, {"#0", cost, 2}}
        %{dest: dest, next_hop: dest, cost: cost} -> {dest, {nil, cost, 3}}
        %{dest: dest, next_hop: hop, cost: cost} -> {dest, {hop, cost, 3}}
      end)

    hops =
      for %{dest: dest, next_hop: hop, cost: cost} <- routes,
          hop != :local and hop != dest,
          reduce: %{} do
        acc -> Map.update(acc, hop, cost, &min(&1, cost))
      end

    # neighbours without digipeaters last: their own port beats a mention on
    # another one's path
    records =
      records
      |> Enum.filter(&match?({_, {nil, _, _}}, &1))
      |> Enum.sort_by(fn {dest, _} -> {neighbor(neighbors, dest).via == [], dest} end)
      |> Enum.reduce(records, fn {dest, {_, cost, _}}, acc ->
        direct(acc, dest, cost, neighbors)
      end)

    hops
    |> Enum.sort()
    |> Enum.reduce(records, fn {hop, cost}, acc ->
      # a next hop without a route of its own, or one that leads back to it
      if Map.has_key?(acc, hop) and ends?(acc, hop, MapSet.new()),
        do: acc,
        else: direct(acc, hop, cost, neighbors)
    end)
    |> without_circles()
    |> Enum.sort()
    |> Enum.map(fn {dest, {via, cost, type}} -> {dest, via, min(cost, 255), type} end)
  end

  # The records that take an application to a neighbour: its port, or the
  # digipeaters of its configured path, nearest last, each reached through the
  # one before it. Only our own calls keep their record. Writing a whole path
  # like this cannot close a circle unless the path names a call twice.
  defp direct(records, call, cost, neighbors) do
    %{port: port, via: via} = neighbor(neighbors, call)

    {records, last} =
      Enum.reduce(via, {records, "##{port}"}, fn digi, {acc, next} ->
        acc =
          Map.update(acc, digi, {next, cost, 3}, fn
            {_, _, 2} = own -> own
            {_, learned, type} -> {next, learned, type}
          end)

        {acc, digi}
      end)

    Map.put(records, call, {last, cost, 3})
  end

  defp neighbor(neighbors, call), do: Map.get(neighbors, call, %{port: 0, via: []})

  defp without_circles(records),
    do: Map.filter(records, fn {dest, _} -> ends?(records, dest, MapSet.new()) end)

  # Does the chain of records from `call` reach a port (or leave the table)?
  defp ends?(records, call, seen) do
    case Map.get(records, call) do
      nil ->
        true

      {"#" <> _, _, _} ->
        true

      {via, _, _} ->
        not MapSet.member?(seen, call) and ends?(records, via, MapSet.put(seen, call))
    end
  end

  # Look up the QSO a link belongs to and build a push for it (drop if unknown).
  defp push_for(link, state, build) do
    case Map.get(state.links, link) do
      nil -> {[], state}
      qso -> {[build.(qso)], state}
    end
  end
end
