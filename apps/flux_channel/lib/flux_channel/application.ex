defmodule FluxChannel.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # The channel-keyed monitor registry (see FluxChannel.Monitor). Duplicate
      # keys: many subscribers per channel; entries auto-clear when a subscriber
      # process dies.
      {Registry, keys: :duplicate, name: FluxChannel.MonitorRegistry},
      # The running port mode words (FlexNet's x/u/s/- ...) and the shared
      # transmitter turns of mode-s ports.
      FluxChannel.PortMode,
      FluxChannel.Turns,
      # Re-attaches links to a channel that was restarted.
      FluxChannel.Rejoin,
      # The node's onward connections (our call as a passed digipeater).
      FluxChannel.Claims,
      {DynamicSupervisor, name: FluxChannel.Through.Supervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: FluxChannel.Supervisor)
  end
end
