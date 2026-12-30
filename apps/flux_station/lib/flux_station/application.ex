defmodule FluxStation.Application do
  @moduledoc """
  OTP application for the station daemon.

  If a `%FluxCore.Config{}` has been placed in `:flux_station, :station` app env
  (by `config/runtime.exs` from `FLUXNET_CONFIG`), the station tree is started
  automatically — this is what a `mix release` does as a service. Otherwise the
  root supervisor starts empty (so dev/test runs don't open a channel), and a
  station can be started explicitly via `FluxStation.start_link/1` or
  `mix flux.station`.
  """
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    children =
      case Application.get_env(:flux_station, :station) do
        %FluxCore.Config{} = config ->
          Logger.info("FluxNet station starting: #{config.mycall}")
          [{FluxStation, config}]

        _ ->
          []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: FluxStation.RootSupervisor)
    |> FluxCore.StartError.check()
  end
end
