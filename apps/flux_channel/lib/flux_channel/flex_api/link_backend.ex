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

  QSO numbers are assigned by the sidecar and arrive in each action. A connect
  leaves from the app's own call/SSID (the FRAME descriptor's `+0x07`, e.g.
  Paxon's `N0PAX-3`), but only if its base callsign is one of this station's
  (`:local` or `:calls`, any SSID). Otherwise it is refused (logged, QSO reported
  disconnected), so the station never transmits as a call it isn't configured
  for. An empty `+0x07` (a client that fills the descriptor itself) falls back to
  `:local`.

  Link-state pushes carry FlexNet's `QSO[6]` codes, what `l2_stat(0)` returns
  (analysis repo `api-flxapi32-structs.md` §4, verified in `flexnet.dll`): `2` =
  connecting (SABM sent), `5` = connected, `1` = disconnected after teardown.
  Paxon treats `< 2` as not connected. `send_ui` and monitor are minimal for now;
  connected mode is the priority path.
  """
  @behaviour FluxChannel.FlexApi.Backend

  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Router
  require Logger

  # l2_stat(0) / QSO[6] link states.
  @connecting 2
  @connected 5
  @disconnected 1

  # ch_state "port up" for ax_init. The original's ch_state is per-driver L1
  # status & 0x78 (api-flxapi32-structs.md §4), so 1 is not an original value;
  # unchanged here, outside the connect-path fix.
  @ch_up 1

  @impl true
  def init(opts) do
    {:ok,
     %{
       ports: ports_from_opts(opts),
       idents: idents_from_opts(opts),
       local: Keyword.fetch!(opts, :local),
       calls: Keyword.get(opts, :calls, []),
       link_opts: Keyword.get(opts, :link_opts, []),
       router: Keyword.get(opts, :router),
       qsos: %{},
       # l2_set_pid per QSO, for sends that name no PID (l2_puts, send_char)
       qso_pid: %{},
       links: %{},
       monitoring: false
     }
     |> start_taps()}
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

  # The {mod, channel} for a port; fall back to port 0 / any port if unknown.
  defp channel_for(state, port),
    do: state.ports[port] || state.ports[0] || state.ports |> Map.values() |> hd()

  @impl true
  # ax_init: report every port up so the client's ch_state(N) reads "operational",
  # and give each its get_ident text.
  def handle_action(:init, state) do
    up = for {id, _} <- state.ports, do: {:ch_state, id, @ch_up}
    idents = for {id, text} <- state.idents, do: {:ident, id, text}
    {up ++ idents, state}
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

  # l2_bef func 5 -> :flush (queued data first, then DISC); func 3 -> :abort (DM).
  # The link-state push follows from the link's :disconnected owner-event.
  def handle_action({:disconnect, qso, kind}, state) do
    with %{^qso => link} <- state.qsos do
      case kind do
        :flush -> Link.disconnect(link, :flush)
        :abort -> Link.abort(link)
      end
    end

    {[], state}
  end

  # The port taps run from init/1 on (they also feed the listen slots); the flag
  # gates whether tapped frames become trace pushes, so flxtrace's set/clr map
  # straight onto it.
  def handle_action({:monitor_set, on?}, state), do: {[], %{state | monitoring: on?}}

  def handle_action({:unknown, _tag, _body}, state), do: {[], state}

  defp start_link(qso, port, path, own, state) do
    {mod, ch} = channel_for(state, port)
    [dest | digis] = String.split(path)
    tx = fn bytes -> mod.send_frame(ch, bytes) end

    opts =
      [local: own, remote: dest, tx: tx, owner: self(), path: digis, data_pid: true] ++
        state.link_opts

    {:ok, link} = Link.start_link(opts)
    :ok = mod.attach(ch, own, dest, link)
    Link.connect(link)

    state = %{
      state
      | qsos: Map.put(state.qsos, qso, link),
        links: Map.put(state.links, link, qso)
    }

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
  def handle_info({:l2, link, :connected}, state) do
    push_for(link, state, fn qso -> {:link_state, qso, @connected} end)
  end

  def handle_info({:l2, link, {:data, info}}, state) do
    push_for(link, state, fn qso -> {:rx, qso, 0xF0, info} end)
  end

  # Our links run with data_pid: true, so the I-frame's PID comes along.
  def handle_info({:l2, link, {:data, info, pid}}, state) do
    push_for(link, state, fn qso -> {:rx, qso, pid, info} end)
  end

  def handle_info({:l2, link, {:disconnected, _reason}}, state) do
    case Map.get(state.links, link) do
      nil ->
        {[], state}

      qso ->
        state = %{
          state
          | qsos: Map.delete(state.qsos, qso),
            links: Map.delete(state.links, link),
            qso_pid: Map.delete(state.qso_pid, qso)
        }

        {[{:link_state, qso, @disconnected}], state}
    end
  end

  # A frame from a port tap: a trace push while monitoring (both directions:
  # FlexNet's Trace shows transmitted frames as well as received), and for every
  # received frame an RX_FRAME push, which the sidecar's listen slots match
  # (l2_get_ui). The original kernel sees every received frame in its RX parser.
  def handle_info({:flexapi_monitor, port, dir, %Frame{} = frame}, state) do
    bytes = Frame.encode(frame)
    trace = if state.monitoring, do: [{:monitor, port, dir, bytes}], else: []
    rx = if dir == :rx, do: [{:rx_frame, port, bytes}], else: []
    {trace ++ rx, state}
  end

  # Periodic route refresh → a ROUTES push feeding axroute's region.
  def handle_info(:refresh_routes, %{router: nil} = state), do: {[], state}

  def handle_info(:refresh_routes, %{router: router} = state) do
    routes = router |> Router.routes() |> Enum.map(&to_axr/1)
    {[{:routes, routes}], state}
  end

  def handle_info(_msg, state), do: {[], state}

  # Map an L3 route to an axroute record tuple. `:local` next-hop → local port 0;
  # cost (RTT units) is clamped into the single metric byte.
  defp to_axr(%{dest: dest, next_hop: :local, cost: cost}), do: {dest, "#0", min(cost, 255), 2}
  defp to_axr(%{dest: dest, next_hop: nh, cost: cost}), do: {dest, nh, min(cost, 255), 3}

  # Look up the QSO a link belongs to and build a push for it (drop if unknown).
  defp push_for(link, state, build) do
    case Map.get(state.links, link) do
      nil -> {[], state}
      qso -> {[build.(qso)], state}
    end
  end
end
