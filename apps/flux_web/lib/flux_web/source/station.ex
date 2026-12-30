defmodule FluxWeb.Source.Station do
  @moduledoc """
  Best-effort snapshot of a *running* FluxNet station, read from its registered
  processes. The station's processes are referenced only by atom, so `flux_web`
  takes no dependency on `flux_station`/`flux_node`; what comes from the config
  (transports, the node call) is read from `FluxStation.Info`, links from
  `FluxCore.L2.Link.active/0`. The `Demo` source is the default, so that the
  console is populated without a station.
  """
  @behaviour FluxWeb.Source

  @impl true
  def snapshot do
    channels = station_channels()
    info = station_info()

    %{
      station: %{up: channels != [], name: "FluxNet station"},
      channels: channel_rows(channels, info),
      links: link_rows(),
      monitor: monitor_rows(),
      node: node_row(info)
    }
  end

  # FluxStation.Info: what the station was built from (ports, node).
  defp station_info do
    case Process.whereis(FluxStation.Info) do
      nil -> %{ports: %{}, node_call: nil, neighbors: []}
      pid -> Agent.get(pid, & &1)
    end
  catch
    :exit, _ -> %{ports: %{}, node_call: nil, neighbors: []}
  end

  # The node's L3 router is present only when the node personality is enabled.
  defp node_row(info) do
    case Process.whereis(FluxStation.Router) do
      nil ->
        %{enabled: false, call: "—", neighbors: 0, routes: 0}

      router ->
        %{
          enabled: true,
          call: info.node_call || "—",
          neighbors: length(info.neighbors),
          routes: Enum.count(FluxCore.L3.Router.routes(router), &(&1.next_hop != :local))
        }
    end
  catch
    :exit, _ -> %{enabled: true, call: info.node_call || "—", neighbors: 0, routes: 0}
  end

  defp link_rows do
    FluxCore.L2.Link.active()
    |> Enum.sort_by(&{&1.local, &1.remote})
    |> Enum.map(fn l ->
      via = if l.path == [], do: "", else: " via " <> Enum.join(l.path, " ")

      %{
        local: l.local,
        remote: l.remote <> via,
        state: state_name(l.state),
        # no time of an earlier connection while a new one is being set up
        since: since(if(l.state != :awaiting_connection, do: l.since))
      }
    end)
  end

  defp state_name(:connected), do: "connected"
  defp state_name(:timer_recovery), do: "connected, repeating"
  defp state_name(:awaiting_connection), do: "connecting"
  defp state_name(:awaiting_release), do: "disconnecting"

  # UTC, like the monitor
  defp since(nil), do: "—"

  defp since(unix),
    do: unix |> DateTime.from_unix!() |> Calendar.strftime("%H:%M:%S")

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

  defp channel_rows(channels, info) do
    for {id, pid} <- channels do
      row = channel_row(id, pid, Map.get(info.ports, id, %{transport: "—", link: "—"}))
      Map.put(row, :mode, mode_letters(pid))
    end
  end

  # FlexNet's port mode letters (x, s, u, d, ...), "" for none.
  defp mode_letters(pid) do
    FluxCore.PortMode.format(apply(FluxChannel.PortMode, :get, [pid]))
  rescue
    _ -> ""
  end

  # The process's initial call says which channel it is, so flux_web needs no
  # compile-time dependency on flux_channel. TNC ports know whether their line
  # is open; an AXUDP or AXIP port is up as long as it runs.
  @tncs [FluxChannel.KISS.TCP, FluxChannel.KISS.Serial, FluxChannel.SixPack.Serial]

  defp channel_row(id, pid, port) do
    case Process.info(pid, :dictionary) do
      {:dictionary, d} ->
        case Keyword.get(d, :"$initial_call") do
          {FluxChannel.AS296, :init, 1} -> as296_row(id, pid, port)
          {mod, :init, 1} when mod in @tncs -> plain_row(id, port, line_status(pid))
          _ -> plain_row(id, port, :up)
        end

      _ ->
        plain_row(id, port, :up)
    end
  end

  defp line_status(pid) do
    if GenServer.call(pid, :connected?, 500), do: :up, else: :down
  catch
    :exit, _ -> :down
  end

  defp plain_row(id, port, status),
    do: %{name: "Port #{id}", transport: port.transport, status: status, peer: port.link}

  defp as296_row(id, pid, port) do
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
    :exit, _ -> plain_row(id, port, :down)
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
