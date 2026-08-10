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
    channel = Process.whereis(FluxStation.Channel)
    node = Process.whereis(FluxNode.Listener)

    %{
      station: %{up: channel != nil, name: "FluxNet station"},
      channels: channel_rows(channel),
      # TODO: expose live L2.Links from the station.
      links: [],
      monitor: monitor_rows(),
      node: %{enabled: node != nil, call: "—", neighbors: 0, routes: 0}
    }
  end

  defp channel_rows(nil), do: []

  defp channel_rows(_pid),
    do: [%{name: "Channel", transport: "—", status: :up, peer: "—"}]

  # The last few heard frames, from the same tap that feeds the full trace view.
  defp monitor_rows do
    FluxWeb.Trace.recent(12)
    |> Enum.map(fn e ->
      dir = if e.dir == :tx, do: "»", else: "«"
      body = if e.info == "", do: e.type, else: "#{e.type}  #{e.info}"
      %{ts: e.at, from: e.from, to: e.to, text: "#{dir} #{body}"}
    end)
  end
end
