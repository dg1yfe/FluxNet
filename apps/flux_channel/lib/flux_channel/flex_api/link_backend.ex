defmodule FluxChannel.FlexApi.LinkBackend do
  @moduledoc """
  The live FlexNet-API shim backend: it drives **real connected-mode AX.25** over
  a station channel. A `connect` action starts an `L2.Link`; the link's owner
  events (`{:l2, link, event}`) arrive at the gateway and are turned into pushes
  here via `handle_info/2` — so received data and link-state changes flow back to
  the client through the sidecar's mirror.

  `init/1` opts:
    * `:channel` — `{mod, server}` (a `FluxChannel`), e.g. `{KISS.TCP, pid}`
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

  @connected 1
  @disconnected 0

  @impl true
  def init(opts) do
    {mod, ch} = Keyword.fetch!(opts, :channel)

    {:ok,
     %{
       mod: mod,
       ch: ch,
       local: Keyword.fetch!(opts, :local),
       link_opts: Keyword.get(opts, :link_opts, []),
       qsos: %{},
       links: %{}
     }}
  end

  @impl true
  # ax_init: report the port up so the client's ch_state(0) reads "operational".
  def handle_action(:init, state), do: {[{:ch_state, 0, @connected}], state}

  def handle_action({:connect, qso, path}, state) do
    [dest | digis] = String.split(path)
    tx = fn bytes -> state.mod.send_frame(state.ch, bytes) end

    opts =
      [local: state.local, remote: dest, tx: tx, owner: self(), path: digis] ++ state.link_opts

    {:ok, link} = Link.start_link(opts)
    :ok = state.mod.attach(state.ch, state.local, dest, link)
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

  def handle_action({:send_ui, path, pid, data}, state) do
    [dest | digis] = String.split(path)

    frame = %{
      Frame.ui(data, pid)
      | dest: Address.parse(dest),
        src: Address.parse(state.local),
        digis: Enum.map(digis, &Address.parse/1)
    }

    state.mod.send_frame(state.ch, Frame.encode(frame))
    {[], state}
  end

  def handle_action({:disconnect, qso}, state) do
    with %{^qso => link} <- state.qsos, do: Link.disconnect(link)
    {[], state}
  end

  def handle_action({:monitor_set, _on?}, state), do: {[], state}
  def handle_action({:unknown, _tag, _body}, state), do: {[], state}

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

  def handle_info(_msg, state), do: {[], state}

  # Look up the QSO a link belongs to and build a push for it (drop if unknown).
  defp push_for(link, state, build) do
    case Map.get(state.links, link) do
      nil -> {[], state}
      qso -> {[build.(qso)], state}
    end
  end
end
