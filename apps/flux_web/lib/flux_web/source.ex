defmodule FluxWeb.Source do
  @moduledoc """
  A live snapshot of station state for the console. The configured source
  (`:flux_web, :source`) is polled by the dashboard; a `Demo` source ships canned
  data so the console runs standalone, and a `Station` source reads a running
  FluxNet station. Making the station push updates over `Phoenix.PubSub` (instead
  of polling) is a planned refinement.
  """

  @type snapshot :: %{
          station: %{up: boolean(), name: String.t()},
          channels: [map()],
          links: [map()],
          monitor: [map()],
          node: map()
        }

  @callback snapshot() :: snapshot()

  @doc "The configured source module (defaults to `FluxWeb.Source.Demo`)."
  def current, do: Application.get_env(:flux_web, :source, FluxWeb.Source.Demo)

  @doc "Take a snapshot from the configured source."
  @spec snapshot() :: snapshot()
  def snapshot, do: current().snapshot()
end
