defmodule FluxChannel.LoopGuard do
  @moduledoc """
  Stops UI frames that go round between nodes. A node with port SSIDs shortens
  the digipeater path as it passes a frame on, so routes that point in a circle
  (static ones set by mistake, or learned ones still settling) would carry one
  frame for ever. A station has one guard for all its ports.

  A frame the station itself sent under one of the node's calls (`sent/2`) and
  that another station hands back within 60 s is dropped by the digipeater
  before it gets here. Other SSIDs' traffic under the same call is not touched.

  A frame is known by its source, destination, PID and information, and by the
  port it is to go out on. The first copy sets where it came from: the port and
  the station that transmitted it.

    * A copy from there again is a repeated beacon and is passed on.
    * A copy from elsewhere within 60 s is one that came round (or a second copy
      over another way) and is dropped.
    * Whatever its way, at most 30 copies are passed on within 30 s. That ends
      a loop whose first copy this node never saw from outside.
  """
  use GenServer

  @keep_ms 60_000
  @window_ms 30_000
  @per_window 30
  @max_entries 2_000

  def start_link(opts) do
    {gen, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen)
  end

  @doc "Note that the station sent the frame `key` itself."
  @spec sent(GenServer.server(), term()) :: :ok
  def sent(guard, key), do: GenServer.cast(guard, {:sent, key})

  @doc "Did the station send the frame `key` itself within the last 60 s?"
  @spec sent?(GenServer.server(), term()) :: boolean()
  def sent?(guard, key), do: GenServer.call(guard, {:sent?, key})

  @doc "May the frame `key` that came from `origin` be passed on? Records it."
  @spec pass?(GenServer.server(), term(), term()) :: boolean()
  def pass?(guard, key, origin), do: GenServer.call(guard, {:pass, key, origin})

  @impl true
  def init(opts) do
    {:ok,
     %{
       seen: %{},
       keep_ms: Keyword.get(opts, :keep_ms, @keep_ms),
       window_ms: Keyword.get(opts, :window_ms, @window_ms)
     }}
  end

  @impl true
  def handle_cast({:sent, key}, s) do
    now = System.monotonic_time(:millisecond)
    {:noreply, put_in(room(s, now).seen[{:sent, key}], %{until: now + s.keep_ms})}
  end

  @impl true
  def handle_call({:sent?, key}, _from, s) do
    now = System.monotonic_time(:millisecond)
    sent? = match?(%{until: until} when until > now, s.seen[{:sent, key}])
    {:reply, sent?, s}
  end

  def handle_call({:pass, key, origin}, _from, s) do
    now = System.monotonic_time(:millisecond)

    case s.seen[key] do
      %{until: until, origin: first} = entry when until > now ->
        if first == origin, do: again(s, key, entry, now), else: {:reply, false, s}

      _ ->
        entry = %{origin: origin, until: now + s.keep_ms, window: now, count: 1}
        {:reply, true, put_in(room(s, now).seen[key], entry)}
    end
  end

  # a copy over the known way: within the limit of its time window
  defp again(s, key, entry, now) do
    entry =
      if now - entry.window >= s.window_ms,
        do: %{entry | window: now, count: 0},
        else: entry

    pass? = entry.count < @per_window
    entry = %{entry | until: now + s.keep_ms, count: entry.count + 1}
    {:reply, pass?, put_in(s.seen[key], entry)}
  end

  # forget what has expired when the table is full; all of it if that is not enough
  defp room(%{seen: seen} = s, _now) when map_size(seen) < @max_entries, do: s

  defp room(s, now) do
    live = Map.filter(s.seen, fn {_, entry} -> entry.until > now end)
    %{s | seen: if(map_size(live) < @max_entries, do: live, else: %{})}
  end
end
