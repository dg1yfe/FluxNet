defmodule FluxStation do
  @moduledoc """
  The station supervision tree: brings up the KISS channel and, if enabled, a
  digipeater, from a `FluxCore.Config`. This is the always-on core that a
  `mix release` runs as a service.

  Children (all `:one_for_one`, started in order):
    * the channel (`KISS.TCP` with reconnect, or `KISS.Serial`), named
      `FluxStation.Channel`
    * (if `config.digipeat` and a callsign is set) `FluxChannel.DigipeaterNode`,
      named `FluxStation.Digipeater`

  Start it directly with `start_link/1`, or let `FluxStation.Application` start it
  from `:flux_station, :station` app env (set by `config/runtime.exs` from
  `FLUXNET_CONFIG`).
  """
  use Supervisor
  alias FluxChannel.{DigipeaterNode, KISS}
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
    do: {KISS.Serial, [device: c.serial, speed: c.speed, name: @channel]}

  defp channel_spec(%Config{} = c),
    do: {KISS.TCP, [host: c.host, port: c.port, reconnect: true, name: @channel]}

  defp digipeater_spec(%Config{digipeat: true, mycall: mycall} = c) when is_binary(mycall) do
    [
      {DigipeaterNode,
       [mod: transport_mod(c.transport), channel: @channel, mycall: mycall, name: @digipeater]}
    ]
  end

  defp digipeater_spec(_config), do: []

  defp transport_mod(:serial), do: KISS.Serial
  defp transport_mod(_), do: KISS.TCP
end
