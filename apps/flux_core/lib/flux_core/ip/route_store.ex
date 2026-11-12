defmodule FluxCore.IP.RouteStore do
  @moduledoc """
  IP routes changed at runtime (the console, the API), kept across restarts in
  the data directory (`FluxCore.Store`, `ip-routes.json`) as an overlay on the
  `[[ip.route]]` entries of `station.toml`:

      {"version": 1,
       "set":     [{"dest": "44.130.20.78", "via": "DB0BM-8", ...}],
       "deleted": ["44.130.0.0/16"]}

  `set` holds routes added or changed at runtime, in `[[ip.route]]` form;
  `deleted` the destinations of `station.toml` routes removed at runtime.

  **On start** the table is `station.toml`'s routes, then the `deleted`
  destinations are removed, then the `set` routes are put in. So a runtime
  change wins over `station.toml` for its destination until it is deleted or
  the overlay is reset; a destination only in `station.toml` (also one added
  there later) comes from the file. Learned entries are not stored.
  """
  alias FluxCore.IP.{Config, Prefix, Routes}

  @file_name "ip-routes.json"
  @empty %{set: %{}, deleted: MapSet.new()}

  @type t :: %{set: %{Prefix.t() => map()}, deleted: MapSet.t(Prefix.t())}

  @doc "An empty overlay."
  def empty, do: @empty

  @doc "The file name in the data directory."
  def file_name, do: @file_name

  @doc """
  Load the overlay from `dir` (`nil`: no store, empty). Returns
  `{overlay, warnings}`; unusable entries are dropped with a warning.
  """
  @spec load(String.t() | nil) :: {t(), [String.t()]}
  def load(nil), do: {@empty, []}

  def load(dir) do
    case FluxCore.Store.load(@file_name, nil, dir) do
      {:ok, nil} ->
        {@empty, []}

      {:ok, %{"set" => set, "deleted" => deleted}} when is_list(set) and is_list(deleted) ->
        {routes, w1} =
          Enum.reduce(set, {%{}, []}, fn r, {acc, w} ->
            case Config.parse_route(r) do
              {:ok, e} -> {Map.put(acc, e.prefix, Map.delete(e, :warnings)), w ++ e.warnings}
              {:error, why} -> {acc, w ++ ["#{@file_name}: route #{inspect(r)}: #{why}"]}
            end
          end)

        {dels, w2} =
          Enum.reduce(deleted, {MapSet.new(), []}, fn d, {acc, w} ->
            case Config.parse_dest(d) do
              {:ok, p} -> {MapSet.put(acc, p), w}
              _ -> {acc, w ++ ["#{@file_name}: deleted #{inspect(d)} is not a destination"]}
            end
          end)

        {%{set: routes, deleted: dels}, w1 ++ w2}

      {:ok, other} ->
        {@empty, ["#{@file_name}: unexpected content #{inspect(other)}; ignored"]}

      {:error, reason} ->
        {@empty, ["#{@file_name}: #{inspect(reason)}; ignored"]}
    end
  rescue
    e -> {@empty, ["#{@file_name}: #{Exception.message(e)}; ignored"]}
  end

  @doc "Save the overlay to `dir` (`nil`: nothing)."
  @spec save(t(), String.t() | nil) :: :ok | {:error, term()}
  def save(_overlay, nil), do: :ok

  def save(%{set: set, deleted: dels}, dir) do
    FluxCore.Store.save(
      @file_name,
      %{
        "version" => 1,
        "set" =>
          set |> Map.values() |> Enum.sort_by(& &1.prefix) |> Enum.map(&Config.route_to_map/1),
        "deleted" => dels |> Enum.sort() |> Enum.map(&Config.dest_string/1)
      },
      dir
    )
  end

  @doc "The route table: `station.toml`'s routes with the overlay applied."
  @spec apply_to(Routes.t(), t()) :: Routes.t()
  def apply_to(%Routes{} = t, %{set: set, deleted: dels}) do
    t = Enum.reduce(dels, t, &Routes.delete(&2, &1))
    Enum.reduce(Map.values(set), t, &Routes.put(&2, &1))
  end

  @doc "Record a route put at runtime."
  def put(%{set: set, deleted: dels}, route),
    do: %{set: Map.put(set, route.prefix, route), deleted: MapSet.delete(dels, route.prefix)}

  @doc "Record a destination deleted at runtime; `configured?`: it is in station.toml."
  def delete(%{set: set, deleted: dels}, prefix, configured?) do
    %{
      set: Map.delete(set, prefix),
      deleted: if(configured?, do: MapSet.put(dels, prefix), else: MapSet.delete(dels, prefix))
    }
  end
end
