defmodule FluxChannel.Turns do
  @moduledoc """
  Shared transmitter turns for ports with mode `s` (`FluxCore.PortMode`): only
  one `s` port transmits at a time. On a 100 ms tick (`Machine.tick/3`):

    * when the holder's turn has ended and no active `s` port is busy (DCD, PTT
      or receiving), the next active `s` port after the last holder gets the
      turn and is unblocked at once for 10 ticks (1 s, counted from the grant
      tick); a scan that reaches the end of the port list grants nothing in
      that tick, and the next tick scans from the start;
    * every other `s` port gets a hold-off of 100 ticks and is blocked while it
      runs; the hold-offs are handed out one port per tick (a sweep);
    * when the holder's 1 s has expired and its channel is idle, it is blocked
      again and gives up the turn (the next turn starts on the next tick).

  One `s` port therefore cycles every 11 ticks: 9 free, 2 blocked (the
  release tick and the wrap tick), as measured on the original.

  "Blocked" is the channel-access gate denying TX; queued frames wait. Channels
  with channel access (KISS serial, 6PACK, AS296) take part: they `register/1`
  and report `busy/2`; the server sends them `{:turn_blocked, boolean}`.
  Membership follows the port mode word at each tick, so setting or clearing
  `s` (config or FlexNet-API) takes effect at once.
  """
  use GenServer
  alias FluxCore.PortMode, as: M

  @tick_ms 100

  defmodule Machine do
    @moduledoc "The pure turn machine (see `FluxChannel.Turns`)."
    @turn_ticks 10
    @holdoff_ticks 100

    defstruct holder: nil,
              left: 0,
              last: nil,
              holdoff: %{},
              gave_up: MapSet.new(),
              gave_up_now: false,
              sweep: []

    @doc """
    One tick for the active `s` ports `ports` (in round-robin order), of which
    `busy` are busy → `{machine, blocked ports}`.
    """
    def tick(%__MODULE__{} = m, ports, busy) do
      live = MapSet.new(ports)

      m = %{
        m
        | holder: if(m.holder in live, do: m.holder),
          holdoff: Map.filter(m.holdoff, fn {p, _} -> p in live end),
          gave_up: MapSet.intersection(m.gave_up, live),
          sweep: Enum.filter(m.sweep, &(&1 in live))
      }

      m = m |> count_down(busy) |> hand_over(ports, busy) |> sweep_one()
      blocked = m.holdoff |> Map.keys() |> MapSet.new() |> MapSet.union(m.gave_up)
      {m, MapSet.delete(blocked, m.holder)}
    end

    defp count_down(m, busy) do
      holdoff = for {p, t} <- m.holdoff, t > 1, into: %{}, do: {p, t - 1}
      m = %{m | holdoff: holdoff, left: max(m.left - 1, 0), gave_up_now: false}

      if m.holder != nil and m.left == 0 and not MapSet.member?(busy, m.holder),
        do: %{
          m
          | gave_up: MapSet.put(m.gave_up, m.holder),
            last: m.holder,
            holder: nil,
            gave_up_now: true
        },
        else: m
    end

    # A new turn when nobody holds one and every s port is quiet; a turn given
    # up on this tick is handed on at the next one.
    defp hand_over(%{holder: nil, gave_up_now: false} = m, [_ | _] = ports, busy) do
      if Enum.any?(ports, &MapSet.member?(busy, &1)), do: m, else: grant(m, ports)
    end

    defp hand_over(m, _ports, _busy), do: m

    # The scan starts just after the last holder; reaching the end of the port
    # list stops it for this tick (no grant), and the next tick scans from the
    # start.
    defp grant(m, ports) do
      at =
        case m.last && Enum.find_index(ports, &(&1 == m.last)) do
          nil -> 0
          i -> i + 1
        end

      if at >= length(ports) do
        %{m | last: nil}
      else
        next = Enum.at(ports, at)

        %{
          m
          | holder: next,
            # the turn timer counts down from the grant tick on
            left: @turn_ticks - 1,
            holdoff: Map.delete(m.holdoff, next),
            gave_up: MapSet.delete(m.gave_up, next),
            sweep: rotate_from(ports, next) |> tl()
        }
      end
    end

    defp sweep_one(%{sweep: [p | rest]} = m),
      do: %{m | holdoff: Map.put(m.holdoff, p, @holdoff_ticks), sweep: rest}

    defp sweep_one(m), do: m

    defp rotate_from(ports, p) do
      i = Enum.find_index(ports, &(&1 == p))
      Enum.drop(ports, i) ++ Enum.take(ports, i)
    end
  end

  # ---- the server -----------------------------------------------------------------
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, Keyword.get(opts, :tick_ms, @tick_ms), name: __MODULE__)
  end

  @doc "A channel with channel access takes part (it gets `{:turn_blocked, b}`)."
  def register(channel), do: GenServer.cast(__MODULE__, {:register, channel})

  @doc "The channel's busy state (DCD, PTT or receiving) changed."
  def busy(channel, busy?) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:busy, channel, busy?})
    :ok
  end

  @impl true
  def init(tick_ms) do
    Process.send_after(self(), :tick, tick_ms)
    {:ok, %{tick_ms: tick_ms, order: [], busy: MapSet.new(), blocked: %{}, m: %Machine{}}}
  end

  @impl true
  def handle_cast({:register, ch}, s) do
    if ch in s.order do
      {:noreply, s}
    else
      Process.monitor(ch)
      {:noreply, %{s | order: s.order ++ [ch]}}
    end
  end

  def handle_cast({:busy, ch, true}, s), do: {:noreply, %{s | busy: MapSet.put(s.busy, ch)}}
  def handle_cast({:busy, ch, false}, s), do: {:noreply, %{s | busy: MapSet.delete(s.busy, ch)}}

  @impl true
  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.tick_ms)
    active = Enum.filter(s.order, &M.set?(FluxChannel.PortMode.get(&1), M.shared()))
    {m, blocked} = Machine.tick(s.m, active, s.busy)

    states =
      Map.new(s.order, fn ch -> {ch, MapSet.member?(blocked, ch)} end)

    for {ch, b} <- states, Map.get(s.blocked, ch, false) != b, do: send(ch, {:turn_blocked, b})
    {:noreply, %{s | m: m, blocked: states}}
  end

  def handle_info({:DOWN, _, :process, ch, _}, s),
    do:
      {:noreply,
       %{
         s
         | order: List.delete(s.order, ch),
           busy: MapSet.delete(s.busy, ch),
           blocked: Map.delete(s.blocked, ch)
       }}
end
