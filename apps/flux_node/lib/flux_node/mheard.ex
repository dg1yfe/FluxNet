defmodule FluxNode.MHeard do
  @moduledoc """
  The heard-stations (MHeard) list — the FlexNet node's `MH.FPR` equivalent. A
  small GenServer that records each callsign heard (with a count and last-heard
  time) and persists to `FluxCore.Store` (JSON), loading it back on start.

  ## Options
    * `:name` — optional process name
    * `:file` — store filename (default `"mheard.json"`)
    * `:dir` — data directory (default `FluxCore.Store.data_dir/0`)
    * `:limit` — max entries kept (most-recent wins; default 300, as FlexNet)
  """
  use GenServer
  alias FluxCore.AX25.Address
  alias FluxCore.Store

  @default_file "mheard.json"
  @default_limit 300

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Record that `call` was heard now."
  def record(server, call), do: GenServer.cast(server, {:record, norm(call), now()})

  @doc "Heard list, newest first: `[{call, count, last_unix}]`."
  def list(server), do: GenServer.call(server, :list)

  @impl true
  def init(opts) do
    file = Keyword.get(opts, :file, @default_file)
    dir = Keyword.get(opts, :dir, Store.data_dir())
    limit = Keyword.get(opts, :limit, @default_limit)
    {:ok, loaded} = Store.load(file, %{}, dir)
    {:ok, %{table: loaded, file: file, dir: dir, limit: limit}}
  end

  @impl true
  def handle_cast({:record, call, ts}, s) do
    entry =
      case Map.get(s.table, call) do
        %{"count" => c, "first" => f} -> %{"count" => c + 1, "first" => f, "last" => ts}
        _ -> %{"count" => 1, "first" => ts, "last" => ts}
      end

    table = s.table |> Map.put(call, entry) |> cap(s.limit)
    Store.save(s.file, table, s.dir)
    {:noreply, %{s | table: table}}
  end

  @impl true
  def handle_call(:list, _from, s) do
    list =
      s.table
      |> Enum.map(fn {call, e} -> {call, e["count"], e["last"]} end)
      |> Enum.sort_by(fn {_c, _n, last} -> last end, :desc)

    {:reply, list, s}
  end

  # Keep only the `limit` most-recently-heard entries.
  defp cap(table, limit) when map_size(table) <= limit, do: table

  defp cap(table, limit) do
    table
    |> Enum.sort_by(fn {_c, e} -> e["last"] end, :desc)
    |> Enum.take(limit)
    |> Map.new()
  end

  defp norm(call), do: call |> Address.parse() |> Address.to_string()
  defp now, do: System.system_time(:second)
end
