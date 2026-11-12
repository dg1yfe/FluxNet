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

  @impl true
  def ip do
    case Process.whereis(FluxStation.IP) do
      nil -> nil
      pid -> apply(FluxChannel.IP.Gateway, :info, [pid])
    end
  catch
    :exit, _ -> nil
  end

  @impl true
  def put_route(route), do: gateway(:put_route, [route])

  @impl true
  def delete_route(dest), do: gateway(:delete_route, [dest])

  @impl true
  def reset_routes, do: gateway(:reset_routes, [])

  defp gateway(fun, args) do
    case Process.whereis(FluxStation.IP) do
      nil -> {:error, "no IP gateway"}
      pid -> apply(FluxChannel.IP.Gateway, fun, [pid | args])
    end
  catch
    :exit, reason -> {:error, "IP gateway: #{inspect(reason)}"}
  end

  # Live station channels by port id (FluxStation.Channel0, Channel1, …).
  defp station_channels do
    for i <- 0..31,
        pid = Process.whereis(Module.concat(FluxStation, "Channel#{i}")),
        not is_nil(pid),
        do: {i, pid}
  end

  defp channel_rows(channels),
    do: for({id, pid} <- channels, do: Map.put(channel_row(id, pid), :mode, mode_letters(pid)))

  # FlexNet's port mode letters (x, s, u, d, ...), "" for none.
  defp mode_letters(pid) do
    FluxCore.PortMode.format(apply(FluxChannel.PortMode, :get, [pid]))
  rescue
    _ -> ""
  end

  # Transports that expose live state get a richer row. Detected by the process's
  # initial call, so flux_web needs no compile-time dependency on flux_channel.
  defp channel_row(id, pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, d} ->
        case Keyword.get(d, :"$initial_call") do
          {FluxChannel.AS296, :init, 1} -> as296_row(id, pid)
          _ -> plain_row(id)
        end

      _ ->
        plain_row(id)
    end
  end

  defp plain_row(id), do: %{name: "Port #{id}", transport: "—", status: :up, peer: "—"}

  defp as296_row(id, pid) do
    i = apply(FluxChannel.AS296, :info, [pid])

    flags =
      [dcd: "DCD", ptt: "PTT", busy: "not ready"]
      |> Enum.filter(fn {k, _} -> Map.get(i, k) end)
      |> Enum.map_join(" ", &elem(&1, 1))

    fw = if i.fw_version, do: "fw #{i.fw_version}", else: "fw ?"

    %{
      name: "Port #{id}",
      transport: "AS296 (#{apply(FluxChannel.AS296, :mode_name, [i.mode])})",
      status: i.device,
      peer: Enum.join(Enum.reject([fw, flags, "queued #{i.queued}"], &(&1 == "")), " · ")
    }
  catch
    :exit, _ -> plain_row(id)
  end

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
