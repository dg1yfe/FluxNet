defmodule FluxWeb.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Phoenix.PubSub, name: FluxWeb.PubSub},
      # Taps the station channel and fans heard frames out on PubSub for TraceLive.
      FluxWeb.Trace,
      FluxWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: FluxWeb.Supervisor)
    |> FluxCore.StartError.check()
  end

  @impl true
  def config_change(changed, _new, removed) do
    FluxWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
