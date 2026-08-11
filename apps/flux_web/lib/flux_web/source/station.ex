defmodule FluxWeb.Source.Station do
  @moduledoc """
  Best-effort snapshot of a *running* FluxNet station, read from its registered
  processes. Referenced only by atom, so `flux_web` takes no hard dependency on
  `flux_station`/`flux_node`. Links and the monitor tap need the station to expose
  live state (a small instrumentation step) — until then they read empty here; the
  `Demo` source is the default so the console is populated out of the box.
  """
  @behaviour FluxWeb.Source

  @impl true
  def snapshot do
    # The node's L3 router is present only when the node personality is enabled.
    node = Process.whereis(FluxStation.Router)

    channels = station_channels()

    %{
      station: %{up: channels != [], name: "FluxNet station"},
      channels: channel_rows(channels),
      # TODO: expose live L2.Links from the station.
      links: [],
      monitor: monitor_rows(),
      node: %{enabled: node != nil, call: "—", neighbors: 0, routes: 0}
    }
  end

  # Live station channels by port id (FluxStation.Channel0, Channel1, …).
  defp station_channels do
    for i <- 0..31,
        pid = Process.whereis(Module.concat(FluxStation, "Channel#{i}")),
        not is_nil(pid),
        do: {i, pid}
  end

  defp channel_rows(channels),
    do:
      for(
        {id, _pid} <- channels,
        do: %{name: "Port #{id}", transport: "—", status: :up, peer: "—"}
      )

  # The last few heard/sent frames, from the same taps that feed the full trace view.
  defp monitor_rows do
    FluxWeb.Trace.recent(12)
    |> Enum.map(fn e ->
      dir = if e.dir == :tx, do: "»", else: "«"
      body = if e.info == "", do: e.type, else: "#{e.type}  #{e.info}"
      %{ts: e.at, from: e.from, to: e.to, text: "p#{e.port} #{dir} #{body}"}
    end)
  end
end
