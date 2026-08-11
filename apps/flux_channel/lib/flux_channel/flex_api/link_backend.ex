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
    * `:link_opts` — extra `L2.Link` opts (`:t1`/`:t3`/`:n2`), optional

  QSO numbers are assigned by the sidecar and arrive in each action. The
  link-state byte is `1` = connected, `0` = disconnected (the exact FlexNet
  state codes are a documented RE gap). `send_ui` and monitor are minimal for
  now; connected mode is the priority path.
  """
  @behaviour FluxChannel.FlexApi.Backend

  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Router

  @connected 1
  @disconnected 0

  @impl true
  def init(opts) do
    {:ok,
     %{
       ports: ports_from_opts(opts),
       local: Keyword.fetch!(opts, :local),
       link_opts: Keyword.get(opts, :link_opts, []),
       router: Keyword.get(opts, :router),
       qsos: %{},
       links: %{},
       monitoring: false,
       monitor_subscribed: false
     }}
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

  # The {mod, channel} for a port; fall back to port 0 / any port if unknown.
  defp channel_for(state, port),
    do: state.ports[port] || state.ports[0] || state.ports |> Map.values() |> hd()

  @impl true
  # ax_init: report every port up so the client's ch_state(N) reads "operational".
  def handle_action(:init, state),
    do: {for({id, _} <- state.ports, do: {:ch_state, id, @connected}), state}

  def handle_action({:connect, qso, port, path}, state) do
    {mod, ch} = channel_for(state, port)
    [dest | digis] = String.split(path)
    tx = fn bytes -> mod.send_frame(ch, bytes) end

    opts =
      [local: state.local, remote: dest, tx: tx, owner: self(), path: digis] ++ state.link_opts

    {:ok, link} = Link.start_link(opts)
    :ok = mod.attach(ch, state.local, dest, link)
    Link.connect(link)

    state = %{
      state
      | qsos: Map.put(state.qsos, qso, link),
        links: Map.put(state.links, link, qso)
    }

    # The :connected push follows from the link's :connected owner-event.
    {[], state}
  end

  def handle_action({:send, qso, data}, state) do
    with %{^qso => link} <- state.qsos, do: Link.send_data(link, data)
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

  def handle_action({:disconnect, qso}, state) do
    with %{^qso => link} <- state.qsos, do: Link.disconnect(link)
    {[], state}
  end

  def handle_action({:monitor_set, on?}, state) do
    # Tap the channel's frame monitor once (if it supports one); the flag gates
    # whether taps become trace pushes, so flxtrace's set/clr map straight onto it.
    state = subscribe_monitor(state, on?)
    {[], %{state | monitoring: on?}}
  end

  def handle_action({:unknown, _tag, _body}, state), do: {[], state}

  defp subscribe_monitor(%{monitor_subscribed: true} = state, _on?), do: state
  defp subscribe_monitor(state, false), do: state

  # Tap every port's monitor, so flxtrace sees traffic on all channels.
  defp subscribe_monitor(state, true) do
    for {_id, {mod, ch}} <- state.ports, function_exported?(mod, :monitor, 2) do
      mod.monitor(ch, self())
    end

    %{state | monitor_subscribed: true}
  end

  @impl true
  def handle_info({:l2, link, :connected}, state) do
    push_for(link, state, fn qso -> {:link_state, qso, @connected} end)
  end

  def handle_info({:l2, link, {:data, info}}, state) do
    push_for(link, state, fn qso -> {:rx, qso, info} end)
  end

  def handle_info({:l2, link, {:disconnected, _reason}}, state) do
    case Map.get(state.links, link) do
      nil ->
        {[], state}

      qso ->
        state = %{
          state
          | qsos: Map.delete(state.qsos, qso),
            links: Map.delete(state.links, link)
        }

        {[{:link_state, qso, @disconnected}], state}
    end
  end

  # A monitored frame from the channel tap → a trace push (only while monitoring).
  # Both directions: FlexNet's Trace shows transmitted frames as well as received.
  def handle_info({:ax25_monitor, %Frame{} = frame}, %{monitoring: true} = state) do
    {[{:monitor, Frame.encode(frame)}], state}
  end

  def handle_info({:ax25_monitor, _frame}, state), do: {[], state}

  def handle_info({:ax25_monitor_tx, %Frame{} = frame}, %{monitoring: true} = state) do
    {[{:monitor, Frame.encode(frame)}], state}
  end

  def handle_info({:ax25_monitor_tx, _frame}, state), do: {[], state}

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
