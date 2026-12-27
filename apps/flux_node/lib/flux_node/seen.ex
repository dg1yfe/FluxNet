defmodule FluxNode.Seen do
  @moduledoc """
  The FlexNet-Searches lately passed on, one list for the listeners of all
  ports: a search heard on two of them is relayed once. An entry lasts `ttl` ms.
  """
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, nil, Keyword.take(opts, [:name]))

  @doc "Note `key`: `true` if it was not already noted (check and note in one step)."
  @spec new?(GenServer.server(), String.t(), non_neg_integer()) :: boolean()
  def new?(seen, key, ttl), do: GenServer.call(seen, {:new?, key, ttl})

  @doc "Note `key` afresh."
  @spec mark(GenServer.server(), String.t(), non_neg_integer()) :: :ok
  def mark(seen, key, ttl), do: GenServer.call(seen, {:mark, key, ttl})

  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_call({:new?, key, ttl}, _from, seen) do
    now = now_ms()

    case seen do
      %{^key => expiry} when expiry > now -> {:reply, false, seen}
      _ -> {:reply, true, put(seen, key, now + ttl)}
    end
  end

  def handle_call({:mark, key, ttl}, _from, seen),
    do: {:reply, :ok, put(seen, key, now_ms() + ttl)}

  # entries that have run out go as new ones come
  defp put(seen, key, expiry) do
    now = now_ms()
    seen |> Map.filter(fn {_k, e} -> e > now end) |> Map.put(key, expiry)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
