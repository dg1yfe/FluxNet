defmodule FluxCore.Reach do
  @moduledoc """
  Where is a station, and how is it reached? The one lookup the node (CONNECT,
  FIND) and the cross-port digipeater share. In this order:

    1. the static routes (`:routes`, `FluxCore.StaticRoute`),
    2. the routing table (`:router`, with `:neighbor_port` giving each routing
       neighbour's port),
    3. the stations heard directly (`:heard`, a `FluxCore.PortHeard`).

  A result names the port (`nil`: no particular one, use the caller's own) and
  the digipeaters still needed on the way (`via`).
  """
  alias FluxCore.AX25.Address
  alias FluxCore.L3.Router
  alias FluxCore.{PortHeard, StaticRoute}

  defstruct routes: [], router: nil, neighbor_port: %{}, heard: nil

  @type t :: %__MODULE__{}
  @type hit :: %{
          port: non_neg_integer() | nil,
          via: [String.t()],
          source: :static | :route | :heard
        }

  @doc "Look `call` up."
  @spec locate(t(), String.t()) :: {:ok, hit()} | :unknown
  def locate(%__MODULE__{} = r, call) do
    call = call |> Address.parse() |> Address.to_string()

    with :unknown <- from_static(r, call),
         :unknown <- from_route(r, call),
         do: from_heard(r, call)
  end

  defp from_static(r, call) do
    case StaticRoute.find(r.routes, call) do
      nil -> :unknown
      s -> {:ok, %{port: s.port, via: s.via, source: :static}}
    end
  end

  defp from_route(%{router: nil}, _call), do: :unknown

  defp from_route(r, call) do
    case Router.resolve(r.router, call) do
      {:ok, %{next_hop: :local}} ->
        {:ok, %{port: nil, via: [], source: :route}}

      {:ok, %{next_hop: hop}} ->
        via = if hop == call, do: [], else: [hop]
        {:ok, %{port: Map.get(r.neighbor_port, hop), via: via, source: :route}}

      :no_route ->
        :unknown
    end
  catch
    # the router is not (yet, or any more) running
    :exit, _ -> :unknown
  end

  defp from_heard(%{heard: nil}, _call), do: :unknown

  defp from_heard(r, call) do
    case PortHeard.port_of(r.heard, call) do
      nil -> :unknown
      port -> {:ok, %{port: port, via: [], source: :heard}}
    end
  catch
    :exit, _ -> :unknown
  end
end
