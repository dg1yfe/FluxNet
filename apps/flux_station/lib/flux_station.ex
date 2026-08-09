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

  Start it directly with `start_link/1`, or let `FluxStation.Application` start it
  from `:flux_station, :station` app env (set by `config/runtime.exs` from
  `FLUXNET_CONFIG`).
  """
  use Supervisor
  alias FluxChannel.{AXIP, AXUDP, DigipeaterNode, KISS, SixPack}
  alias FluxCore.Config

  @channel FluxStation.Channel
  @digipeater FluxStation.Digipeater

  def start_link(%Config{} = config),
    do: Supervisor.start_link(__MODULE__, config, name: __MODULE__)

  @doc "Registered name of the station's channel process."
  def channel, do: @channel

  @impl true
  def init(%Config{} = config) do
    children = [channel_spec(config) | digipeater_spec(config)]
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

  defp transport_mod(:serial), do: KISS.Serial
  defp transport_mod(:axudp), do: AXUDP
  defp transport_mod(:axip), do: AXIP
  defp transport_mod(:sixpack), do: SixPack.Serial
  defp transport_mod(_), do: KISS.TCP
end
