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
    * `:mod` / `:channel` — the channel module + pid (needs `monitor/2`,
      `attach/4`, `send_frame/2`)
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
  @session_sup FluxNode.SessionSup
  @listener FluxNode.Listener

  def start_link(opts),
    do: Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Currently connected users: `[{call, since_unix}]`."
  def users, do: FluxNode.Listener.users(@listener)

  @impl true
  def init(opts) do
    children = [
      {FluxNode.MHeard, Keyword.get(opts, :mheard_opts, []) ++ [name: @mheard]},
      {DynamicSupervisor, name: @session_sup, strategy: :one_for_one},
      {FluxNode.Listener,
       mod: Keyword.fetch!(opts, :mod),
       channel: Keyword.fetch!(opts, :channel),
       router: Keyword.fetch!(opts, :router),
       node_call: Keyword.fetch!(opts, :node_call),
       ssid_lo: Keyword.get(opts, :ssid_lo, 0),
       ssid_hi: Keyword.get(opts, :ssid_hi, 15),
       mheard: @mheard,
       session_sup: @session_sup,
       link_opts: Keyword.get(opts, :link_opts, []),
       search_neighbors: Keyword.get(opts, :search_neighbors, []),
       name: @listener}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
