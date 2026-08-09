defmodule FluxChannel.SharedBus do
  @moduledoc """
  An in-memory shared medium for dev/tests with a **reachability topology** —
  useful for digipeater and multi-node scenarios where not every station hears
  every other (e.g. A ↔ DIGI ↔ B, with A and B out of direct range).

  Members `join/2` (getting a ref) and declare who can hear whom with `link/3`.
  A `tx/3` is delivered only to members adjacent to the sender (never back to the
  sender). Carries raw AX.25 bytes (framing is exercised elsewhere).
  """
  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, %{}, opts)

  @doc "Join the bus with a `handler.(bytes)`; returns an opaque ref."
  def join(bus, handler) when is_function(handler, 1), do: GenServer.call(bus, {:join, handler})

  @doc "Declare that members `a` and `b` can hear each other (bidirectional)."
  def link(bus, a, b), do: GenServer.call(bus, {:link, a, b})

  @doc "Transmit `bytes` from member `ref` to everyone adjacent to it."
  def tx(bus, ref, bytes), do: GenServer.cast(bus, {:tx, ref, bytes})

  @impl true
  def init(_), do: {:ok, %{subs: %{}, adj: %{}, next: 0}}

  @impl true
  def handle_call({:join, handler}, _from, s) do
    ref = s.next

    {:reply, ref,
     %{
       s
       | subs: Map.put(s.subs, ref, handler),
         adj: Map.put(s.adj, ref, MapSet.new()),
         next: ref + 1
     }}
  end

  def handle_call({:link, a, b}, _from, s) do
    adj =
      s.adj
      |> Map.update(a, MapSet.new([b]), &MapSet.put(&1, b))
      |> Map.update(b, MapSet.new([a]), &MapSet.put(&1, a))

    {:reply, :ok, %{s | adj: adj}}
  end

  @impl true
  def handle_cast({:tx, from, bytes}, s) do
    for ref <- MapSet.to_list(Map.get(s.adj, from, MapSet.new())) do
      case Map.get(s.subs, ref) do
        nil -> :ok
        handler -> handler.(bytes)
      end
    end

    {:noreply, s}
  end
end
