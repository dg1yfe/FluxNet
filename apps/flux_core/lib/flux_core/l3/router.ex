defmodule FluxCore.L3.Router do
  @moduledoc """
  The L3 router process: owns a `FluxCore.L3.RouteTable`, tracks neighbours, runs
  the periodic distance-vector advertisement and route aging, and resolves
  destinations to a next hop.

  Each **neighbour** is registered with a base link `:cost` and a `:send` function
  that delivers *our* advertisement to it (`send.([{dest, cost}, …])`). On a real
  station `:send` encodes via `FluxCore.L3.Protocol` and writes to that
  neighbour's connected L2 link (PID for inter-node routing); in tests it can call
  the peer router's `learn/3` directly. Advertisements use split-horizon.

  ## Options (`start_link/1`)
    * `:locals` — callsigns this node owns/reaches directly (cost 0) (default `[]`)
    * `:ttl` — ms after which an un-refreshed learned route ages out (default 180000)
    * `:advertise_ms` — advertisement/age interval (default 30000)
    * `:owner`, `:name`

  ## API
  `add_neighbor/3`, `add_local/2`, `learn/3` (from a neighbour), `resolve/2`,
  `find/2`, `routes/1`. `advertise_now/1` / `age_now/1` run a round synchronously
  (used by tests; the timers do the same on their interval).

  Reactive on-demand search (the FlexNet `FIND` UI flood) is the on-air binding
  layer and is not part of this process yet; `find/2` currently resolves against
  the learned table.
  """
  use GenServer
  require Logger
  alias FluxCore.AX25.Address
  alias FluxCore.L3.{PeerRoutes, Route, RouteTable}

  # ---- API ---------------------------------------------------------------------
  def start_link(opts) do
    {gen, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen)
  end

  @doc "Register a neighbour: `:cost` (base link cost, default 1) and `:send` (fun/1)."
  def add_neighbor(router, id, opts \\ []), do: GenServer.call(router, {:add_neighbor, id, opts})

  @doc """
  Update a neighbour's base link cost (e.g. re-seeded from a measured link SRTT)
  and re-cost its direct route. Learned routes via it pick up the new cost on the
  next advertisement, as distance-vector requires. `:no_neighbor` if unknown.
  """
  def set_neighbor_cost(router, id, cost) when is_integer(cost) and cost >= 0,
    do: GenServer.call(router, {:set_neighbor_cost, id, cost})

  @doc "Declare a locally-owned/reachable destination (cost 0)."
  def add_local(router, dest), do: GenServer.call(router, {:add_local, dest})

  @doc "Apply an advertisement received from `neighbor` (`[{dest, cost}, …]`)."
  def learn(router, neighbor, advertised),
    do: GenServer.cast(router, {:learn, neighbor, advertised})

  @doc "Resolve `dest` → `{:ok, %Route{}}` or `:no_route`."
  def resolve(router, dest), do: GenServer.call(router, {:resolve, dest})

  @doc "Find a route to `dest` (currently resolves the learned table)."
  def find(router, dest), do: resolve(router, dest)

  @doc "All current routes."
  def routes(router), do: GenServer.call(router, :routes)

  @doc "Does the destination table contain this address, even during withdrawal?"
  def destination?(router, dest), do: GenServer.call(router, {:destination?, dest})

  # Connected routing API. The peer owns link timing and queue/turn state; the
  # router owns candidates and the per-peer history of offered routes.
  def peer_register(router, id, port \\ nil),
    do: GenServer.call(router, {:peer_register, id, port})

  def peer_hello(router, id, hi), do: GenServer.call(router, {:peer_hello, id, hi})
  def peer_metric(router, id, cost), do: GenServer.call(router, {:peer_metric, id, cost})
  def peer_reset(router, id), do: GenServer.call(router, {:peer_reset, id})
  def peer_remove(router, id), do: GenServer.call(router, {:peer_remove, id})
  def peer_learn(router, id, entries), do: GenServer.call(router, {:peer_learn, id, entries})

  def peer_ceiling(router, id, ceiling, refresh?),
    do: GenServer.call(router, {:peer_ceiling, id, ceiling, refresh?})

  def peer_pause(router, id, paused?), do: GenServer.call(router, {:peer_pause, id, paused?})
  def peer_updates(router, id, opts \\ []), do: GenServer.call(router, {:peer_updates, id, opts})
  def peer_sent(router, id, entries), do: GenServer.call(router, {:peer_sent, id, entries})
  def peer_scan_done(router), do: GenServer.call(router, :peer_scan_done)
  def peer_ceiling_offer(router, id), do: GenServer.call(router, {:peer_ceiling_offer, id})

  def peer_ceiling_sent(router, id, ceiling, flag),
    do: GenServer.call(router, {:peer_ceiling_sent, id, ceiling, flag})

  def peer_port(router, id), do: GenServer.call(router, {:peer_port, id})
  def peer_address(router, id), do: GenServer.call(router, {:peer_address, id})

  @doc "Run one advertisement round now (synchronous)."
  def advertise_now(router), do: GenServer.call(router, :advertise_now)

  @doc "Age out stale routes now (synchronous)."
  def age_now(router), do: GenServer.call(router, :age_now)

  # ---- GenServer ---------------------------------------------------------------
  @impl true
  def init(opts) do
    now = now_ms()

    table =
      Enum.reduce(Keyword.get(opts, :locals, []), RouteTable.new(), fn c, t ->
        RouteTable.put_local(t, c, now)
      end)

    state = %{
      table: table,
      neighbors: %{},
      peer_routes:
        if(Keyword.get(opts, :mode) == :connected,
          do: PeerRoutes.new(own_range(opts), now_ticks())
        ),
      ttl: Keyword.get(opts, :ttl, 180_000),
      advertise_ms: Keyword.get(opts, :advertise_ms, 30_000),
      owner: Keyword.get(opts, :owner)
    }

    if is_nil(state.peer_routes) do
      schedule(:advertise, state.advertise_ms)
      schedule(:age, state.advertise_ms)
    end

    {:ok, state}
  end

  defp own_range(opts) do
    case {Keyword.get(opts, :own), Keyword.get(opts, :locals, [])} do
      {%{} = own, _} ->
        own

      {nil, [call | _]} ->
        a = Address.parse(call)
        %{call: a.call, lo: a.ssid, hi: a.ssid}

      _ ->
        nil
    end
  end

  @impl true
  def handle_call({:add_neighbor, id, opts}, _from, s) do
    n = norm(id)
    cost = Keyword.get(opts, :cost, 1)
    send_fun = Keyword.get(opts, :send, fn _adv -> :ok end)

    neighbors =
      Map.put(s.neighbors, n, %{
        cost: cost,
        send: send_fun,
        ranges: Keyword.get(opts, :ranges, false)
      })

    table = RouteTable.put_neighbor(s.table, n, cost, now_ms())
    {:reply, :ok, %{s | neighbors: neighbors, table: table}}
  end

  def handle_call({:set_neighbor_cost, id, cost}, _from, s) do
    n = norm(id)

    case Map.get(s.neighbors, n) do
      nil ->
        {:reply, :no_neighbor, s}

      nb ->
        neighbors = Map.put(s.neighbors, n, %{nb | cost: cost})
        table = RouteTable.put_neighbor(s.table, n, cost, now_ms())
        {:reply, :ok, %{s | neighbors: neighbors, table: table}}
    end
  end

  def handle_call({:add_local, dest}, _from, s),
    do: {:reply, :ok, %{s | table: RouteTable.put_local(s.table, dest, now_ms())}}

  def handle_call({:resolve, dest}, _from, s) do
    case resolve_route(s, dest) do
      %Route{} = r -> {:reply, {:ok, r}, s}
      nil -> {:reply, :no_route, s}
    end
  end

  def handle_call({:destination?, dest}, _from, s) do
    present =
      not is_nil(RouteTable.best(s.table, dest)) or
        (not is_nil(s.peer_routes) and PeerRoutes.destination?(s.peer_routes, dest))

    {:reply, present, s}
  end

  def handle_call(:routes, _from, s) do
    connected = if s.peer_routes, do: PeerRoutes.routes(s.peer_routes), else: []
    {:reply, Map.values(s.table) ++ connected, s}
  end

  def handle_call({:peer_register, id, port}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: peer_reply(s, PeerRoutes.register(routes, id, port))

  def handle_call({:peer_hello, id, hi}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: peer_reply(s, PeerRoutes.hello(routes, id, hi, now_ticks()), routes.local_ceiling)

  def handle_call({:peer_metric, id, cost}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: peer_reply(s, PeerRoutes.metric(routes, id, cost, now_ticks()))

  def handle_call({:peer_reset, id}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: peer_reply(s, PeerRoutes.reset(routes, id, now_ticks()))

  def handle_call({:peer_remove, id}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: peer_reply(s, PeerRoutes.remove(routes, id, now_ticks()))

  def handle_call({:peer_learn, id, entries}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: peer_reply(s, PeerRoutes.learn(routes, id, entries, now_ticks()))

  def handle_call(
        {:peer_ceiling, id, ceiling, refresh?},
        _from,
        %{peer_routes: %PeerRoutes{} = routes} = s
      ),
      do: peer_reply(s, PeerRoutes.set_ceiling(routes, id, ceiling, refresh?))

  def handle_call({:peer_pause, id, paused?}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: peer_reply(s, PeerRoutes.pause(routes, id, paused?))

  def handle_call({:peer_updates, id, opts}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: {:reply, PeerRoutes.updates(routes, id, now_ticks(), opts), s}

  def handle_call({:peer_sent, id, entries}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: peer_reply(s, PeerRoutes.sent(routes, id, entries, now_ticks()))

  def handle_call(:peer_scan_done, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: peer_reply(s, PeerRoutes.scan_done(routes, now_ticks()))

  def handle_call({:peer_ceiling_offer, id}, _from, %{peer_routes: %PeerRoutes{} = routes} = s),
    do: {:reply, PeerRoutes.ceiling_offer(routes, id), s}

  def handle_call(
        {:peer_ceiling_sent, id, ceiling, flag},
        _from,
        %{peer_routes: %PeerRoutes{} = routes} = s
      ),
      do: peer_reply(s, PeerRoutes.ceiling_sent(routes, id, ceiling, flag))

  def handle_call({:peer_port, id}, _from, s),
    do: {:reply, if(s.peer_routes, do: PeerRoutes.peer_port(s.peer_routes, id)), s}

  def handle_call({:peer_address, id}, _from, s),
    do: {:reply, if(s.peer_routes, do: PeerRoutes.peer_address(s.peer_routes, id)), s}

  def handle_call(:advertise_now, _from, s), do: {:reply, :ok, do_advertise(s)}
  def handle_call(:age_now, _from, s), do: {:reply, :ok, do_age(s)}

  @impl true
  def handle_cast({:learn, neighbor, advertised}, s) do
    n = norm(neighbor)

    case Map.get(s.neighbors, n) do
      nil ->
        Logger.debug("L3: ignoring advertisement from unknown neighbour #{n}")
        {:noreply, s}

      %{cost: link_cost} ->
        table = RouteTable.learn(s.table, n, advertised, link_cost, now_ms())
        {:noreply, %{s | table: table}}
    end
  end

  @impl true
  def handle_info(:advertise, s) do
    schedule(:advertise, s.advertise_ms)
    {:noreply, do_advertise(s)}
  end

  def handle_info(:age, s) do
    schedule(:age, s.advertise_ms)
    {:noreply, do_age(s)}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # ---- internals --------------------------------------------------------------
  defp resolve_route(s, dest) do
    RouteTable.best(s.table, dest) ||
      if(s.peer_routes, do: PeerRoutes.resolve(s.peer_routes, dest))
  end

  defp peer_reply(s, routes, reply \\ :ok), do: {:reply, reply, %{s | peer_routes: routes}}

  defp do_advertise(%{peer_routes: %PeerRoutes{}} = s), do: s

  defp do_advertise(s) do
    Enum.each(s.neighbors, fn {id, %{send: send_fun, ranges: ranges}} ->
      send_fun.(RouteTable.advertise(s.table, id, ranges))
    end)

    s
  end

  defp do_age(%{peer_routes: %PeerRoutes{}} = s), do: s
  defp do_age(s), do: %{s | table: RouteTable.expire(s.table, s.ttl, now_ms())}

  defp schedule(msg, ms), do: Process.send_after(self(), msg, ms)
  defp now_ms, do: System.monotonic_time(:millisecond)
  defp now_ticks, do: System.monotonic_time(:millisecond) |> Integer.floor_div(100)
  defp norm(call), do: call |> Address.parse() |> Address.to_string()
end
