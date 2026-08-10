defmodule FluxStation do
  @moduledoc """
  The station supervision tree: brings up the configured channel and, if enabled,
  a digipeater, from a `FluxCore.Config`. This is the always-on core that a
  `mix release` runs as a service.

  Children (all `:one_for_one`, started in order):
    * the channel, chosen by `config.transport`, named `FluxStation.Channel`:
      `KISS.TCP` (reconnecting), `KISS.Serial`, `AXUDP`, `AXIP`, or `SixPack.Serial`
    * (if `config.digipeat` and a callsign is set) `FluxChannel.DigipeaterNode`,
      named `FluxStation.Digipeater`
    * (if `config.node`) an `FluxCore.L3.Router` (`FluxStation.Router`), one
      `FluxCore.L3.Neighbor` per `config.node_neighbors` (FlexNet inter-node
      protocol, RTT cost), and the `FluxNode` personality — auto-starting the node
      from config. `flux_node` is referenced only at runtime, so a release that
      omits that app just skips the node (with a warning) and stays a plain station.
    * (if `config.flexapi` names an existing executable) the `FlexApi.Gateway`
      (`FluxStation.FlexApi`) — spawns the `flux_flexapi` sidecar as a supervised
      Port and drives real connected-mode AX.25 for unmodified FlexNet apps over the
      station channel. Skipped (with a warning) if the sidecar isn't present.

  Start it directly with `start_link/1`, or let `FluxStation.Application` start it
  from `:flux_station, :station` app env (set by `config/runtime.exs` from
  `FLUXNET_CONFIG`).
  """
  use Supervisor
  require Logger
  alias FluxChannel.{AXIP, AXUDP, DigipeaterNode, FlexApi, KISS, SixPack}
  alias FluxCore.AX25.Address
  alias FluxCore.Config
  alias FluxCore.L3.{Neighbor, Protocol, Router}

  @channel FluxStation.Channel
  @digipeater FluxStation.Digipeater
  @router FluxStation.Router
  @flexapi FluxStation.FlexApi

  def start_link(%Config{} = config),
    do: Supervisor.start_link(__MODULE__, config, name: __MODULE__)

  @doc "Registered name of the station's channel process."
  def channel, do: @channel

  @doc "Registered name of the node's L3 router (when the node is enabled)."
  def router, do: @router

  @impl true
  def init(%Config{} = config) do
    children =
      [channel_spec(config) | digipeater_spec(config)] ++
        node_specs(config) ++ flexapi_specs(config)

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp channel_spec(%Config{transport: :serial} = c),
    do: {KISS.Serial, [device: c.serial, speed: c.speed, crc: c.kiss_crc, name: @channel]}

  defp channel_spec(%Config{transport: :axudp} = c),
    do: {AXUDP, [port: c.port, peers: c.peers, name: @channel]}

  defp channel_spec(%Config{transport: :axip} = c),
    do: {AXIP, [peers: c.peers, name: @channel]}

  defp channel_spec(%Config{transport: :sixpack} = c),
    do:
      {SixPack.Serial,
       [device: c.serial, speed: c.speed, channel: c.sixpack_channel, txd: c.txd, name: @channel]}

  defp channel_spec(%Config{} = c),
    do: {KISS.TCP, [host: c.host, port: c.port, crc: c.kiss_crc, reconnect: true, name: @channel]}

  defp digipeater_spec(%Config{digipeat: true, mycall: mycall} = c) when is_binary(mycall) do
    [
      {DigipeaterNode,
       [mod: transport_mod(c.transport), channel: @channel, mycall: mycall, name: @digipeater]}
    ]
  end

  defp digipeater_spec(_config), do: []

  # ---- node personality (auto-start from config) ------------------------------
  defp node_specs(%Config{node: false}), do: []

  defp node_specs(%Config{node: true} = c) do
    if Code.ensure_loaded?(FluxNode) do
      node_call = c.node_call || base_call(c.mycall)
      ch_mod = transport_mod(c.transport)

      [{Router, locals: [node_call], name: @router}] ++
        neighbor_specs(c, node_call, ch_mod) ++
        [
          {FluxNode,
           mod: ch_mod,
           channel: @channel,
           router: @router,
           node_call: node_call,
           ssid_lo: c.node_ssid_lo,
           ssid_hi: c.node_ssid_hi,
           search_neighbors: search_list(c)}
        ]
    else
      Logger.warning(
        "[node] configured but the flux_node app is unavailable; running plain station"
      )

      []
    end
  end

  # One permanent inter-node routing link per neighbour (FlexNet wire format,
  # RTT-derived cost), over the station channel.
  defp neighbor_specs(c, node_call, ch_mod) do
    for nb <- c.node_neighbors do
      Supervisor.child_spec(
        {Neighbor,
         router: @router,
         local: node_call,
         neighbor: nb,
         protocol: Protocol.FlexNet,
         cost: :rtt,
         tx: fn b -> ch_mod.send_frame(@channel, b) end,
         on_link: fn link -> ch_mod.attach(@channel, node_call, nb, link) end},
        id: {:node_neighbor, nb}
      )
    end
  end

  defp search_list(%Config{node_search_neighbors: nil} = c), do: c.node_neighbors
  defp search_list(%Config{node_search_neighbors: list}), do: list

  defp base_call(call) when is_binary(call), do: call |> Address.parse() |> Map.fetch!(:call)
  defp base_call(_), do: "N0CALL"

  # ---- FlexNet-API compatibility shim (Windows; run unmodified FlexNet apps) ---
  # Spawns the flux_flexapi sidecar as a supervised Port and drives real
  # connected-mode AX.25 for it over the station channel (LinkBackend). Skipped
  # unless a `[flexapi]` section names an executable that exists (so a non-Windows
  # host, or one without the sidecar built, just runs a plain station).
  defp flexapi_specs(%Config{flexapi: false}), do: []

  defp flexapi_specs(%Config{flexapi_executable: exe} = c) when is_binary(exe) do
    if File.exists?(exe) do
      # If the node/router is up, feed axroute's region from it (refresh every 5 s).
      router = if c.node, do: @router, else: nil

      [
        {FlexApi.Gateway,
         executable: exe,
         backend: FlexApi.LinkBackend,
         backend_opts: [
           channel: {transport_mod(c.transport), @channel},
           local: c.mycall,
           router: router
         ],
         route_refresh_ms: if(router, do: 5_000, else: nil),
         name: @flexapi}
      ]
    else
      Logger.warning(
        "[flexapi] executable #{inspect(exe)} not found; skipping the FlexNet-API shim"
      )

      []
    end
  end

  defp flexapi_specs(_c) do
    Logger.warning(
      "[flexapi] enabled but no executable configured; skipping the FlexNet-API shim"
    )

    []
  end

  defp transport_mod(:serial), do: KISS.Serial
  defp transport_mod(:axudp), do: AXUDP
  defp transport_mod(:axip), do: AXIP
  defp transport_mod(:sixpack), do: SixPack.Serial
  defp transport_mod(_), do: KISS.TCP
end
