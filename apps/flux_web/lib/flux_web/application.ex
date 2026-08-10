defmodule FluxWeb.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Phoenix.PubSub, name: FluxWeb.PubSub},
      FluxWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: FluxWeb.Supervisor)
  end

  @impl true
  def config_change(changed, _new, removed) do
    FluxWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
