defmodule FluxCore.L3.RouteTable do
  @moduledoc """
  The distance-vector route table (pure). Keyed by destination callsign; each
  value is a `FluxCore.L3.Route`.

  Mirrors the FlexNet auto-router model (FD-10): learn destinations from
  neighbours' advertisements, adding the per-hop link cost; keep the lowest-cost
  next hop; refresh from the current next hop even if its cost rose; apply
  **split-horizon** when advertising; and **age out** stale learned routes.
  Locally-owned destinations have cost 0 and never expire or get overridden.

  All operations are pure functions over a plain map, so they are trivially
  unit- and property-testable; `FluxCore.L3.Router` wraps this in a process.
  """
  alias FluxCore.AX25.Address
  alias FluxCore.L3.Route

  @type t :: %{optional(String.t()) => Route.t()}

  # A route at/above this cost is considered unreachable (bounds count-to-infinity).
  @infinity 30_000

  @doc "An empty table."
  @spec new() :: t()
  def new, do: %{}

  @doc "The unreachable-cost threshold."
  def infinity, do: @infinity

  @doc "Insert/refresh a locally-owned destination (cost 0, never ages out)."
  @spec put_local(t(), String.t(), integer()) :: t()
  def put_local(table, dest, now) do
    d = norm(dest)
    Map.put(table, d, %Route{dest: d, next_hop: :local, cost: 0, updated_at: now})
  end

  @doc "Insert/refresh a direct route to a neighbour (`next_hop` = itself, `cost` = link cost)."
  @spec put_neighbor(t(), String.t(), non_neg_integer(), integer()) :: t()
  def put_neighbor(table, neighbor, link_cost, now) do
    n = norm(neighbor)
    accept(table, %Route{dest: n, next_hop: n, cost: link_cost, updated_at: now})
  end

  @doc """
  Distance-vector update from `neighbor`'s advertisement.

  `advertised` is a list of `{dest, adv_cost}`; `link_cost` is the base cost to
  reach `neighbor`. Each route is considered at `link_cost + adv_cost`. A `dest`
  that is no callsign is ignored.
  """
  @spec learn(
          t(),
          String.t(),
          [{String.t(), non_neg_integer()} | {String.t(), 0..15, non_neg_integer()}],
          non_neg_integer(),
          integer()
        ) :: t()
  def learn(table, neighbor, advertised, link_cost, now) do
    n = norm(neighbor)

    Enum.reduce(advertised, table, fn entry, acc ->
      {dest, max_ssid, adv_cost} = advert_entry(entry)
      cost = link_cost + adv_cost

      if cost >= @infinity or not Address.valid?(dest) do
        acc
      else
        accept(acc, %Route{
          dest: norm(dest),
          max_ssid: max_ssid,
          next_hop: n,
          cost: cost,
          updated_at: now
        })
      end
    end)
  end

  defp advert_entry({dest, max_ssid, cost}), do: {dest, max_ssid, cost}
  defp advert_entry({dest, cost}), do: {dest, nil, cost}

  @doc "The best route to `dest`, or `nil` (also if `dest` is no callsign)."
  @spec best(t(), String.t()) :: Route.t() | nil
  def best(table, dest) do
    if Address.valid?(dest) do
      Map.get(table, norm(dest)) || best_range(table, Address.parse(dest))
    end
  end

  defp best_range(table, address) do
    table
    |> Map.values()
    |> Enum.filter(fn route ->
      low = Address.parse(route.dest)

      is_integer(route.max_ssid) and low.call == address.call and address.ssid >= low.ssid and
        address.ssid <= route.max_ssid
    end)
    |> Enum.min_by(&{&1.cost, &1.dest}, fn -> nil end)
  end

  @doc """
  The advertisement to send to neighbour `to`, as `{dest, cost}` — with
  **split-horizon**: routes learned *via* `to` are omitted (we never tell a
  neighbour about routes we learned from it).
  """
  @spec advertise(t(), String.t(), boolean()) :: [
          {String.t(), non_neg_integer()} | {String.t(), 0..15, non_neg_integer()}
        ]
  def advertise(table, to, ranges? \\ false) do
    t = norm(to)

    for {_dest, %Route{} = r} <- table, r.next_hop != t do
      if ranges?,
        do: {r.dest, r.max_ssid || Address.parse(r.dest).ssid, r.cost},
        else: {r.dest, r.cost}
    end
  end

  @doc "Drop learned routes older than `ttl` ms (locals never age out)."
  @spec expire(t(), non_neg_integer(), integer()) :: t()
  def expire(table, ttl, now) do
    for {k, r} <- table, keep?(r, ttl, now), into: %{}, do: {k, r}
  end

  # ---- internals --------------------------------------------------------------
  # Accept a candidate route under distance-vector rules.
  defp accept(table, %Route{dest: dest} = cand) do
    case Map.get(table, dest) do
      # never override a locally-owned destination
      %Route{next_hop: :local} -> table
      # refresh from the current next hop (even if the cost rose), or take a cheaper path
      %Route{next_hop: nh} when nh == cand.next_hop -> Map.put(table, dest, cand)
      %Route{cost: cur} when cand.cost < cur -> Map.put(table, dest, cand)
      %Route{} -> table
      nil -> Map.put(table, dest, cand)
    end
  end

  defp keep?(%Route{next_hop: :local}, _ttl, _now), do: true
  defp keep?(%Route{updated_at: u}, ttl, now), do: now - u <= ttl

  defp norm(call), do: call |> Address.parse() |> Address.to_string()
end
