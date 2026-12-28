defmodule FluxNode do
  @moduledoc """
  The node personality supervisor — the FluxNet analogue of loading `FLXNOD32.DLL`.

  Start it against a live channel and an L3 router and the station becomes a
  connectable command **node**: it answers connects to its callsign within a
  configured SSID range (`FluxNode.Listener`), runs a per-user command shell
  (`FluxNode.Session`), tracks heard stations (`FluxNode.MHeard`), and relays
  routed `CONNECT`s. **Don't** start it (or omit the whole `:flux_node`
  application from the release) and you have a plain station — exactly like a
  FlexNet install with or without `flxnod32.dll`.

  ## Options (`start_link/1`)
    * `:channels` — the ports to serve: `[%{port_id, mod, channel}]` (each channel
      needs `monitor/2`, `attach/4`, `send_frame/2`). The node runs one
      `FluxNode.Listener` per channel, so it accepts connects on **every** port.
    * `:neighbor_port` — `%{neighbour_call => port_id}`: a routed CONNECT is relayed
      out the port its next-hop neighbour is reachable on (cross-port routing).
      A station no route names is reached on the port it was heard on directly.
    * `:neighbors` — `[{port_id, neighbour_call}]`: connects from these to the node
      call are routing links, not users (default: from `:neighbor_port`)
    * `:routes` — static routes (`FluxCore.StaticRoute`), ahead of learned ones
    * `:heard` — the station's `FluxCore.PortHeard` (default: one of the node's own)
    * `:router` — the L3 router (resolve CONNECT targets)
    * `:node_call` — base callsign; `:ssid_lo`/`:ssid_hi` — served SSID range
    * `:search_neighbors` — neighbour callsigns to flood a `FIND`/`FlexNet-Search`
      toward when a destination isn't in the route table (the FlexNet "S" list;
      default `[]` = local-lookup only)
    * `:mheard_opts` — opts for `FluxNode.MHeard` (e.g. `[dir: …]`)
    * `:link_opts` — L2 link opts for sessions; `:name`
  """
  use Supervisor

  @mheard FluxNode.MHeard
  @heard FluxNode.PortHeard
  @session_sup FluxNode.SessionSup
  @seen FluxNode.Seen

  def start_link(opts),
    do: Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Currently connected users across all ports: `[{call, since_unix}]`."
  def users(node \\ __MODULE__) do
    for {_id, pid, _type, [FluxNode.Listener]} <- Supervisor.which_children(node),
        is_pid(pid),
        u <- FluxNode.Listener.users(pid),
        do: u
  end

  @doc "Registered name of the listener serving port `id`."
  def listener_name(id), do: Module.concat(FluxNode, "Listener#{id}")

  @impl true
  def init(opts) do
    channels = Keyword.fetch!(opts, :channels)
    router = Keyword.fetch!(opts, :router)
    node_call = Keyword.fetch!(opts, :node_call)
    ports = Map.new(channels, &{&1.port_id, &1})
    heard = Keyword.get(opts, :heard, @heard)

    reach =
      opts[:reach] ||
        %FluxCore.Reach{
          routes: Keyword.get(opts, :routes, []),
          router: router,
          neighbor_port: Keyword.get(opts, :neighbor_port, %{}),
          heard: heard
        }

    # a station hands in its own port-aware heard list; alone, the node keeps one
    own_heard =
      if heard == @heard,
        do: [{FluxCore.PortHeard, name: @heard, own: [node_call]}],
        else: []

    services =
      if reach.node do
        [
          FluxNode.Search,
          FluxNode.Convers,
          {FluxNode.Discovery,
           reach: reach, ports: ports, link_opts: Keyword.get(opts, :link_opts, [])}
        ]
      else
        []
      end

    shared =
      own_heard ++
        services ++
        [
          {FluxNode.MHeard, Keyword.get(opts, :mheard_opts, []) ++ [name: @mheard]},
          {DynamicSupervisor, name: @session_sup, strategy: :one_for_one},
          {FluxNode.Seen, name: @seen}
        ]

    neighbors =
      Keyword.get_lazy(opts, :neighbors, fn ->
        for {call, port} <- reach.neighbor_port, do: {port, call}
      end)

    listeners =
      for %{port_id: id, mod: mod, channel: ch} <- channels do
        Supervisor.child_spec(
          {
            FluxNode.Listener,
            # every port, for links that leave another one (each with its paclen)
            mod: mod,
            channel: ch,
            port_id: id,
            router: router,
            node_call: node_call,
            neighbors: neighbors,
            ssid_lo: Keyword.get(opts, :ssid_lo, 0),
            ssid_hi: Keyword.get(opts, :ssid_hi, 15),
            mheard: @mheard,
            session_sup: @session_sup,
            seen: @seen,
            link_opts: Keyword.get(opts, :link_opts, []),
            search_neighbors: Keyword.get(opts, :search_neighbors, []),
            search_paths: Keyword.get(opts, :search_paths, []),
            idle_minutes: Keyword.get(opts, :idle_minutes, 0),
            ports: ports,
            reach: reach,
            name: listener_name(id)
          },
          id: {FluxNode.Listener, id}
        )
      end

    Supervisor.init(shared ++ listeners, strategy: :one_for_one)
  end
end
