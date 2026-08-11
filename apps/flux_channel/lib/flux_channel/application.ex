defmodule FluxChannel.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # The channel-keyed monitor registry (see FluxChannel.Monitor). Duplicate
      # keys: many subscribers per channel; entries auto-clear when a subscriber
      # process dies.
      {Registry, keys: :duplicate, name: FluxChannel.MonitorRegistry}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: FluxChannel.Supervisor)
  end
end
