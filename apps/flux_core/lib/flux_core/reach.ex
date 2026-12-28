defmodule FluxCore.Reach do
  @moduledoc """
  Where is a station, and how is it reached? The lookup of the node (CONNECT,
  FIND); the cross-port digipeater asks only for direct reach (`direct_port/2`).
  `locate/2` goes in this order:

    1. the static routes (`:routes`, `FluxCore.StaticRoute`),
    2. the routing table (`:router`, with `:neighbor_port` giving each routing
       neighbour's port),
    3. the stations heard directly (`:heard`, a `FluxCore.PortHeard`).

  A result names the port (`nil`: no particular one, use the caller's own) and
  the digipeaters still needed on the way (`via`); one from the routing table
  also its next hop (`hop`, `:local` for our own destinations).
  """
  alias FluxCore.AX25.Address
  alias FluxCore.L3.Router
  alias FluxCore.{PortHeard, StaticRoute}

  defstruct routes: [],
            router: nil,
            neighbor_port: %{},
            heard: nil,
            node: nil,
            neighbor_paths: %{}

  @type t :: %__MODULE__{}
  @type hit :: %{
          required(:port) => non_neg_integer() | nil,
          required(:via) => [String.t()],
          required(:source) => :static | :route | :heard,
          optional(:hop) => String.t() | :local
        }

  @doc "Look `call` up."
  @spec locate(t(), String.t()) :: {:ok, hit()} | :unknown
  def locate(%__MODULE__{} = r, call) do
    call = call |> Address.parse() |> Address.to_string()

    with :unknown <- from_static(r, call),
         :unknown <- from_route(r, call),
         do: from_heard(r, call)
  end

  @doc """
  The port on which `call` is reached **without any digipeater**: that of a static
  route without `via`, else the one it was last heard on directly; `nil` if
  neither. The routing table does not count here.
  """
  @spec direct_port(t(), String.t()) :: non_neg_integer() | nil
  def direct_port(%__MODULE__{} = r, call) do
    call = call |> Address.parse() |> Address.to_string()

    case StaticRoute.find(r.routes, call) do
      %{via: [], port: port} ->
        port

      _ ->
        case from_heard(r, call) do
          {:ok, %{port: port}} -> port
          :unknown -> nil
        end
    end
  end

  @doc "Has `call` been heard directly on port `port`?"
  @spec heard_on?(t(), String.t(), non_neg_integer()) :: boolean()
  def heard_on?(%__MODULE__{heard: nil}, _call, _port), do: false

  def heard_on?(%__MODULE__{heard: heard}, call, port) do
    PortHeard.heard_on?(heard, call, port)
  catch
    :exit, _ -> false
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
        {:ok, %{port: nil, via: [], source: :route, hop: :local}}

      {:ok, %{next_hop: hop}} ->
        via = if hop == call, do: [], else: [hop]
        {:ok, %{port: Map.get(r.neighbor_port, hop), via: via, source: :route, hop: hop}}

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
