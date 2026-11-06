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

  @typedoc """
  IP over AX.25 (`FluxChannel.IP.Gateway.info/1`): `call`, `addresses`, `tun`,
  `tun_stats`, `stats`, `settings`, `routes`, `learn`, `routed`, `vcs`,
  `queues`; `nil` when the station runs no IP gateway.
  """
  @type ip :: map() | nil

  @callback ip() :: ip()
  @optional_callbacks ip: 0

  @doc "The configured source module (defaults to `FluxWeb.Source.Demo`)."
  def current, do: Application.get_env(:flux_web, :source, FluxWeb.Source.Demo)

  @doc "Take a snapshot from the configured source."
  @spec snapshot() :: snapshot()
  def snapshot, do: current().snapshot()

  @doc "The IP-over-AX.25 state from the configured source, `nil` if it has none."
  @spec ip() :: ip()
  def ip do
    mod = current()
    Code.ensure_loaded(mod)
    if function_exported?(mod, :ip, 0), do: mod.ip(), else: nil
  end
end
