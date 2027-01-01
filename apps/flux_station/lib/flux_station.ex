defmodule FluxStation do
  @moduledoc """
  The station supervision tree: brings up **one channel per configured port** (so a
  station can work several frequencies at once) and, if enabled, per-port
  digipeaters and a node that routes between the ports — all from a
  `FluxCore.Config`. This is the always-on core that a `mix release` runs as a
  service.

  Children (all `:one_for_one`):
    * **a channel per port** (`FluxCore.Config.ports/1`), named
      `FluxStation.Channel<id>`, each with the transport of its `[[port]]`
      (`KISS.TCP` reconnecting / `KISS.Serial` / `AXUDP` / `AXIP` /
      `SixPack.Serial`); plus a `FluxChannel.DigipeaterNode`
      (`FluxStation.Digipeater<id>`) for each port with `digipeat = true`;
      with a node it also repeats connected-mode frames naming the node call.
    * a `FluxChannel.Line` (`FluxStation.Line<id>`, the first port's id) for each
      serial device or TCP connection that several ports use, one radio channel
      each (`FluxStation.Lines`).
    * a `FluxCore.PortHeard` (`FluxStation.Heard`): the port each station was
      heard on, shared by the digipeaters (cross-port digipeating) and the node
    * (if `config.node`) an `FluxCore.L3.Router` (`FluxStation.Router`), one
      `FluxCore.L3.Neighbor` per **(port, neighbour)** bound to that port's channel,
      and the `FluxNode` personality — which **listens on every port** and relays a
      routed CONNECT out the port its next-hop is on (cross-port routing).
      `flux_node` is referenced only at runtime, so a release that omits that app
      just skips the node (with a warning) and stays a plain multi-port station.
    * (if `config.flexapi` names an existing executable) the `FlexApi.Gateway`
      (`FluxStation.FlexApi`) — the `flux_flexapi` sidecar, driving connected-mode
      AX.25 for unmodified FlexNet apps across **all ports** (the app picks the
      channel via the FRAME descriptor's port byte, like the original kernel).
      Skipped (with a warning) if the sidecar isn't present.

  The add-ons (the FlexNet API, IP over AX.25, host mode) run under a guard
  (`FluxCore.AddOn`): one that fails never stops the station.

  Start it directly with `start_link/1`, or let `FluxStation.Application` start it
  from `:flux_station, :station` app env (set by `config/runtime.exs` from
  `FLUXNET_CONFIG`).
  """
  use Supervisor
  require Logger
  alias FluxChannel.{AS296, AXIP, AXUDP, DigipeaterNode, FlexApi, KISS, Line, LoopGuard, SixPack}
  alias FluxCore.AddOn
  alias FluxCore.AX25.Address
  alias FluxCore.Config
  alias FluxCore.Config.Port
  alias FluxCore.{PortHeard, Reach, StartError}
  alias FluxCore.L3.{Neighbor, Peer, Protocol, Router}
  alias FluxStation.Lines

  @router FluxStation.Router
  @heard FluxStation.Heard
  @flexapi FluxStation.FlexApi
  @loop_guard FluxStation.LoopGuard

  def start_link(%Config{} = config),
    do: Supervisor.start_link(__MODULE__, config, name: __MODULE__)

  @doc "Registered name of port `id`'s channel process."
  def channel_name(id), do: Module.concat(FluxStation, "Channel#{id}")

  @doc "Registered name of the first station channel — compat for single-port callers."
  def channel, do: channel_name(0)

  @doc "Registered name of the node's L3 router (when the node is enabled)."
  def router, do: @router

  defp digipeater_name(id), do: Module.concat(FluxStation, "Digipeater#{id}")

  @impl true
  def init(%Config{} = config) do
    {config, lines, port_warnings} = Lines.plan(config)
    for w <- port_warnings ++ config.route_warnings, do: Logger.warning(w)

    line_of = for ports <- lines, p <- ports, into: %{}, do: {p.id, line_name(hd(ports).id)}
    ports = Config.ports(config)

    services =
      if ports == [] do
        Logger.error("no usable [[port]]: the station runs without a channel")
        []
      else
        node_specs(config) ++ Enum.map(flexapi_specs(config) ++ ip_specs(config), &add_on/1)
      end

    children =
      [info_spec(config), {PortHeard, heard_opts(config)}, {LoopGuard, name: @loop_guard}] ++
        line_specs(lines) ++
        Enum.flat_map(ports, &port_children(&1, config, line_of[&1.id])) ++
        services ++
        hostmode_specs(config)

    Supervisor.init(children, strategy: :one_for_one)
  end

  # ---- add-ons ------------------------------------------------------------------
  # Each under a guard: its failure is a warning, not the end of the station.
  defp add_on({FlexApi.Gateway, opts} = spec),
    do:
      AddOn.wrap(spec,
        what: "[flexapi] the FlexNet API (for FlexNet programs)",
        explain: &flexapi_failure(&1, opts[:profile])
      )

  defp add_on({FluxChannel.IP.Gateway, _} = spec),
    do:
      AddOn.wrap(spec,
        what: "[ip] IP over AX.25",
        explain: &{StartError.describe(&1), "See the [ip] section of station.toml."}
      )

  # Exit status 77: flux_flexapi was refused access to Windows.
  defp flexapi_failure({:shutdown, {:sidecar_exited, 77}}, "nt"),
    do:
      {"Windows denied access (the \"nt\" profile needs administrator rights)",
       "Run FluxNet as the Windows service, or start it as administrator, or set " <>
         "profile = \"legacy\" under [flexapi] in station.toml."}

  defp flexapi_failure({:shutdown, {:sidecar_exited, 77}}, _profile),
    do:
      {"Windows denied access to FlexNet's objects",
       "Another program holds them with more rights (a FluxNet service or a FlexNet " <>
         "kernel?): stop it."}

  defp flexapi_failure({:shutdown, {:sidecar_exited, status}}, _profile),
    do:
      {"flux_flexapi ended (#{inspect(status)})",
       "Check that the program named by [flexapi] executable is the one of this FluxNet."}

  defp flexapi_failure(reason, _profile),
    do: {StartError.describe(reason), "See the [flexapi] section of station.toml."}

  defp listener_failure({:shutdown, {:listen, reason}}, ip, port),
    do:
      {"TCP #{:inet.ntoa(ip)}:#{port} cannot be used (#{:inet.format_error(reason)})",
       "Stop the program that uses it, or change `tcp` in [[hostmode]]."}

  defp listener_failure(reason, _ip, _port),
    do: {StartError.describe(reason), "See [[hostmode]] in station.toml."}

  defp pty_failure(reason, path),
    do:
      {"the pty #{path} cannot be served (#{pty_cause(reason)})",
       "Check `pty` in [[hostmode]] (it must not name an existing file) and that flux_pty " <>
         "is installed."}

  defp pty_cause({:shutdown, {:sidecar_exit, status}}) when is_integer(status),
    do: "flux_pty ended with exit status #{status}"

  defp pty_cause({:shutdown, {:sidecar_exit, _}}), do: "flux_pty ended"
  defp pty_cause({:shutdown, {:no_sidecar, exe}}), do: "the helper #{exe} is missing"
  defp pty_cause(reason), do: StartError.describe(reason)

  # What this station was built from, for the web console (FluxWeb.Source.Station,
  # which knows no FluxStation modules): the Agent FluxStation.Info.
  defp info_spec(config) do
    info = console_info(config)

    %{
      id: FluxStation.Info,
      start: {Agent, :start_link, [fn -> info end, [name: FluxStation.Info]]}
    }
  end

  @doc false
  # Public for tests only.
  def console_info(%Config{} = c) do
    %{
      node_call: if(c.node, do: node_call(c)),
      neighbors: if(c.node, do: Enum.flat_map(Config.ports(c), & &1.neighbors), else: []),
      ports:
        Map.new(Config.ports(c), fn p ->
          {p.id, %{transport: port_ident(p), link: link_text(p)}}
        end)
    }
  end

  # who or what a port talks to
  defp link_text(%Port{transport: :axudp} = p),
    do: "#{peer_list(p, fn {host, port} -> "#{peer_host(host)}:#{port}" end)} (UDP #{p.port})"

  # AXIP is its own IP protocol: a peer is a host, there is no port number
  defp link_text(%Port{transport: :axip} = p),
    do: peer_list(p, fn {host, _} -> peer_host(host) end)

  defp link_text(%Port{transport: t} = p) when t in [:serial, :sixpack],
    do: "#{p.serial}, #{p.speed} baud"

  defp link_text(%Port{transport: :tcp} = p), do: "#{p.host}:#{p.port}"
  defp link_text(_port), do: ""

  defp peer_list(%Port{peers: []}, _text), do: "no peers"
  defp peer_list(%Port{peers: peers}, text), do: Enum.map_join(peers, ", ", text)

  defp peer_host(host) when is_tuple(host), do: host |> :inet.ntoa() |> to_string()
  defp peer_host(host), do: to_string(host)

  defp line_name(id), do: Module.concat(FluxStation, "Line#{id}")

  # The owner of a serial device or TCP connection that several ports use,
  # started before them.
  defp line_specs(lines) do
    for [%Port{} = first | _] = ports <- lines do
      link =
        case first.transport do
          :tcp -> [host: first.host, port: first.port]
          _ -> [device: first.serial, speed: first.speed]
        end

      framing = if first.transport == :sixpack, do: :sixpack, else: :kiss
      channels = Enum.map(ports, & &1.channel)

      opts =
        link ++
          [framing: framing, crc: first.kiss_crc, channels: channels, name: line_name(first.id)]

      Supervisor.child_spec({Line, opts}, id: {:line, first.id})
    end
  end

  # A channel and (optionally) a digipeater for one port. Child ids are per-port
  # so two ports of the same transport don't collide on the module id.
  defp port_children(%Port{} = p, %Config{} = config, line) do
    for w <- p.warnings, do: Logger.warning(w)
    {mod, opts} = channel_spec(p, config)
    opts = if line, do: [line: line] ++ opts, else: opts

    [
      # every transport applies the port mode word (FluxChannel.PortMode)
      Supervisor.child_spec({mod, opts ++ [port_mode: p.port_mode]}, id: {:channel, p.id})
      | digipeater_spec(p, config)
    ]
  end

  defp channel_spec(%Port{transport: :serial} = p, c),
    do:
      {KISS.Serial,
       [
         device: p.serial,
         speed: p.speed,
         crc: p.kiss_crc,
         channel: p.channel,
         channel_access: p.channel_access != false,
         duplex: p.duplex,
         own_calls: own_calls(c),
         name: channel_name(p.id)
       ]}

  defp channel_spec(%Port{transport: :as296} = p, c) do
    a = p.as296 || Config.parse_as296(%{})

    {AS296,
     [
       executable: a.executable || as296_executable(),
       mode: a.mode,
       txd9600: a.txd9600,
       txd4800: a.txd4800,
       txd1200: a.txd1200,
       pid: a.pid,
       usb_serial: a.usb_serial,
       hid_path: a.hid_path,
       refuse_on_flexnet: a.refuse_on_flexnet,
       # The FlexNet presence mutex is ours when this station runs the shim.
       own_shim: c.flexapi == true,
       duplex: p.duplex,
       own_calls: own_calls(c),
       name: channel_name(p.id)
     ]}
  end

  defp channel_spec(%Port{transport: :axudp} = p, _c),
    do:
      {AXUDP,
       [
         port: p.port,
         peers: p.peers,
         refresh_ms: p.peer_refresh * 1_000,
         name: channel_name(p.id)
       ]}

  defp channel_spec(%Port{transport: :axip} = p, _c),
    do: {AXIP, [peers: p.peers, name: channel_name(p.id), helper: rawfd_executable()]}

  defp channel_spec(%Port{transport: :sixpack} = p, c),
    do:
      {SixPack.Serial,
       [
         device: p.serial,
         speed: p.speed,
         channel: p.channel,
         txd: p.txd,
         # FluxNet's own default; FlexNet has none (SixPack.Serial :baud).
         baud: p.baud || 1200,
         duplex: p.duplex,
         own_calls: own_calls(c),
         name: channel_name(p.id)
       ]}

  defp channel_spec(%Port{} = p, _c),
    do:
      {KISS.TCP,
       [
         host: p.host,
         port: p.port,
         crc: p.kiss_crc,
         channel: p.channel,
         reconnect: true,
         name: channel_name(p.id)
       ]}

  # A running node listens on every port. Only ports with `digipeat = true`
  # get a digipeater for either the station or the node call.
  defp digipeater_spec(%Port{id: id, transport: t, digipeat: true}, %Config{} = c) do
    mycall = if is_binary(c.mycall), do: c.mycall
    node = if c.node and Code.ensure_loaded?(FluxNode), do: node_call(c)

    if mycall || node do
      [
        Supervisor.child_spec(
          {DigipeaterNode,
           [
             mod: transport_mod(t),
             channel: channel_name(id),
             mycall: mycall,
             node_call: node,
             port_id: id,
             ports: port_map(c),
             reach: reach(c),
             loop_guard: @loop_guard,
             name: digipeater_name(id)
           ]},
          id: {:digipeater, id}
        )
      ]
    else
      []
    end
  end

  defp digipeater_spec(_port, _config), do: []

  # where a cross-port digipeated frame may go
  defp port_map(c) do
    for p <- Config.ports(c), p.digipeat == true, into: %{} do
      {p.id,
       %{
         mod: transport_mod(p.transport),
         channel: channel_name(p.id),
         port_id: p.id,
         paclen: p.paclen,
         link_opts: link_timing(c)
       }}
    end
  end

  defp node_call(c), do: c.node_call || base_call(c.mycall)

  # the lookup the digipeaters share with the node (FluxCore.Reach)
  defp reach(c) do
    %Reach{
      routes: c.routes,
      router: if(c.node, do: @router),
      neighbor_port: neighbor_port(c),
      neighbor_paths: Enum.reduce(Config.ports(c), %{}, &Map.merge(&2, &1.neighbor_paths)),
      node: node_ports(c),
      heard: @heard
    }
  end

  defp node_ports(c) do
    ports = Config.ports(c)

    if c.node and Code.ensure_loaded?(FluxNode) and Enum.any?(ports, &is_integer(&1.node_ssid)) do
      %{
        call: base_call(node_call(c)),
        lo: c.node_ssid_lo,
        hi: c.node_ssid_hi,
        ports: Map.new(ports, &{&1.id, &1.node_ssid}),
        direct: MapSet.new()
      }
    end
  end

  # which port each routing neighbour is reachable on
  defp neighbor_port(c),
    do: for(p <- Config.ports(c), nb <- p.neighbors, into: %{}, do: {norm(nb), p.id})

  defp heard_opts(c) do
    opts = [name: @heard, own: heard_exclude(c)]

    case node_ports(c) do
      nil ->
        opts

      node ->
        opts ++
          [
            limit: 300,
            persist_ports: Map.keys(node.ports),
            dir: c.data_dir || FluxCore.Store.data_dir()
          ]
    end
  end

  # our own transmissions, heard on another port, are no station
  defp heard_exclude(c) do
    node =
      case node_ports(c) do
        nil -> if c.node, do: [node_call(c)], else: []
        %{call: call, lo: lo, hi: hi} -> for n <- lo..hi, do: "#{call}-#{n}"
      end

    own_calls(c) ++ node
  end

  # ---- node personality (auto-start from config) ------------------------------
  defp node_specs(%Config{node: false}), do: []

  defp node_specs(%Config{node: true} = c) do
    if Code.ensure_loaded?(FluxNode) do
      node = node_ports(c)

      node_call =
        if node,
          do: Address.to_string(%Address{call: node.call, ssid: node.lo}),
          else: node_call(c)

      router_opts = [locals: [node_call], name: @router]

      router_opts =
        if node,
          do: [mode: :connected, own: Map.take(node, [:call, :lo, :hi])] ++ router_opts,
          else: router_opts

      # One channel entry per port for the node's per-port listeners + egress.
      channels = node_channels(c)

      [{Router, router_opts}] ++
        neighbor_specs(c, node_call, node) ++
        [
          {
            FluxNode,
            # a routed CONNECT egresses the next-hop neighbour's port
            channels: channels,
            reach: reach(c),
            neighbors: for(p <- Config.ports(c), nb <- p.neighbors, do: {p.id, nb}),
            heard: @heard,
            router: @router,
            node_call: node_call,
            ssid_lo: c.node_ssid_lo,
            ssid_hi: c.node_ssid_hi,
            link_opts: link_timing(c),
            search_paths: c.node_search_paths,
            idle_minutes: c.node_idle_minutes,
            search_neighbors: search_list(c)
          }
        ]
    else
      Logger.warning(
        "[node] configured but the flux_node app is unavailable; running plain station"
      )

      []
    end
  end

  # A port-SSID node negotiates its links. Existing configurations keep
  # their simple route-list exchange and timing settings.
  defp neighbor_specs(%Config{} = c, node_call, node) do
    {mod, protocol} =
      if node,
        do: {Peer, [ssid_hi: node.hi]},
        else: {Neighbor, [protocol: Protocol.FlexNet, cost: :rtt]}

    for p <- Config.ports(c), nb <- p.neighbors do
      ch_mod = transport_mod(p.transport)
      ch = channel_name(p.id)
      via = Map.get(p.neighbor_paths, norm(nb), %{via: []}).via
      opts = if via == [], do: link_timing(c), else: [path: via] ++ link_timing(c)

      Supervisor.child_spec(
        {mod,
         protocol ++
           [
             router: @router,
             local: node_call,
             neighbor: nb,
             port_id: p.id,
             tx: fn b -> ch_mod.send_frame(ch, b) end,
             on_link: fn link -> FluxChannel.Rejoin.attach(ch_mod, ch, node_call, nb, link) end,
             link_opts: opts
           ]},
        id: {:node_neighbor, p.id, nb}
      )
    end
  end

  # One `%{port_id, mod, channel}` per port (for the node's listeners + the shim).
  defp node_channels(%Config{} = c),
    do:
      for(
        p <- Config.ports(c),
        do: %{
          port_id: p.id,
          mod: transport_mod(p.transport),
          channel: channel_name(p.id),
          ident: port_ident(p),
          port_mode: p.port_mode,
          # max info bytes per I-frame on this port (N1)
          paclen: p.paclen
        }
      )

  @doc false
  # The FlexNet get_ident (0x25) text for a port: ASCII, at most 19 chars (the
  # client reads <= 20 bytes incl. NUL). The original's is the channel driver's
  # own ident, a driver name without host or port: measured "AXIP UDP" for
  # axip.dll (oracle stage 1, analysis vector measured.get_ident_0). FluxNet's
  # follow that style: the transport's name. Public for tests.
  # The shim's channels; with identical_strings an AXUDP port is named as the
  # original's driver ("AXIP UDP").
  defp flexapi_channels(%Config{flexapi_identical_strings: true} = c) do
    for ch <- node_channels(c) do
      if ch.mod == AXUDP, do: %{ch | ident: "AXIP UDP"}, else: ch
    end
  end

  defp flexapi_channels(c), do: node_channels(c)

  defp flexapi_neighbors(c) do
    for p <- Config.ports(c), nb <- p.neighbors, into: %{} do
      via = Map.get(p.neighbor_paths, norm(nb), %{via: []}).via
      {norm(nb), %{port: p.id, via: via}}
    end
  end

  def port_ident(p) do
    text =
      case p.transport do
        :serial -> "KISS"
        :sixpack -> "6PACK"
        :as296 -> "AS296"
        :axudp -> "AXUDP"
        :axip -> "AXIP"
        _ -> "KISS TCP"
      end

    ascii = String.replace(text, ~r/[^\x20-\x7e]/u, "?")
    binary_part(ascii, 0, min(byte_size(ascii), 19))
  end

  defp norm(call), do: call |> Address.parse() |> Address.to_string()

  # This station's calls (mycall, the node call): channel access does not count
  # them as heard stations.
  defp own_calls(%Config{} = c), do: Enum.filter([c.mycall, c.node_call], &is_binary/1)

  @doc false
  # IP over AX.25 ([ip], FluxChannel.IP.Gateway). Public for tests.
  def ip_specs(%Config{ip: %FluxCore.IP.Config{enabled: true} = ip} = c) do
    for w <- ip.warnings, do: Logger.warning(w)
    call = ip.call || c.mycall

    Logger.info(
      "[ip] IP over AX.25 as #{call}, host #{Enum.map_join(ip.addresses, ", ", &FluxCore.IP.Prefix.to_string/1)}"
    )

    [
      {
        FluxChannel.IP.Gateway,
        # routes changed at runtime (console, API) are kept here
        ip: ip,
        call: call,
        channels: node_channels(c),
        link_opts: link_timing(c),
        node: flexapi_node(c),
        tun: {:port, ip.executable || sidecar_path("flux_tun")},
        route_store: FluxCore.Store.data_dir(),
        name: FluxStation.IP
      }
    ]
  end

  def ip_specs(_c), do: []

  @doc false
  # WA8DED host mode ([[hostmode]], flux_hostmode): a TCP listener and/or a pty
  # per entry, each giving its client a session on that entry's port. The pty
  # needs the flux_pty sidecar (macOS/Linux). Public for tests.
  def hostmode_specs(%Config{hostmode: entries} = c) do
    ports = Map.new(Config.ports(c), &{&1.id, &1})

    for h <- entries, w <- h.warnings, do: Logger.warning(w)

    for {h, i} <- Enum.with_index(entries),
        FluxCore.HostmodeConfig.usable?(h),
        spec <- hostmode_entry(h, i, Map.get(ports, h.port), c),
        do: spec
  end

  defp hostmode_entry(h, _i, nil, _c) do
    Logger.warning("[hostmode] no port #{h.port}; entry skipped")
    []
  end

  defp hostmode_entry(h, i, %Port{} = p, c) do
    session = [
      mod: transport_mod(p.transport),
      channel: channel_name(p.id),
      mycall: h.mycall,
      channels: h.channels,
      link_opts: link_timing(c),
      version: "FluxNet #{FluxCore.Version.display()}"
    ]

    tcp =
      case h.tcp do
        {ip, port} ->
          [
            AddOn.wrap(
              Supervisor.child_spec({FluxHostmode.Listener, [ip: ip, port: port] ++ session},
                id: {:hostmode_tcp, i}
              ),
              what: "[hostmode] host mode over TCP",
              explain: &listener_failure(&1, ip, port)
            )
          ]

        nil ->
          []
      end

    pty =
      cond do
        h.pty == nil ->
          []

        match?({:win32, _}, :os.type()) ->
          Logger.warning("[hostmode] pty is not available on Windows; use tcp")
          []

        true ->
          [
            AddOn.wrap(
              Supervisor.child_spec(
                {FluxHostmode.Pty, [path: h.pty, executable: pty_executable()] ++ session},
                id: {:hostmode_pty, i}
              ),
              what: "[hostmode] host mode over a pty",
              explain: &pty_failure(&1, h.pty)
            )
          ]
      end

    tcp ++ pty
  end

  # $FLUXNET_PTY, else next to the release.
  defp pty_executable, do: System.get_env("FLUXNET_PTY") || sidecar_path("flux_pty")

  defp sidecar_path(name) do
    exe = if match?({:win32, _}, :os.type()), do: name <> ".exe", else: name
    Path.join(Path.dirname(to_string(:code.root_dir())), exe)
  end

  @doc false
  # The AXIP raw-socket helper: $FLUXNET_RAWFD, else next to the release (the
  # bundle puts it there), else nil (FluxChannel.RawFd's own lookup: the app's
  # priv dir, where `mix flux.rawfd` builds it). Public for tests.
  def rawfd_executable do
    exe = if match?({:win32, _}, :os.type()), do: "flux_rawfd.exe", else: "flux_rawfd"
    bundled = Path.join(Path.dirname(to_string(:code.root_dir())), exe)

    cond do
      p = System.get_env("FLUXNET_RAWFD") -> p
      File.exists?(bundled) -> bundled
      true -> nil
    end
  end

  @doc false
  # Where the flux_as296 sidecar is when a port names none: $FLUXNET_AS296, else
  # next to the release (the bundle and the Windows installer put it in the
  # folder that holds fluxnet/). Public for tests.
  def as296_executable do
    exe = if match?({:win32, _}, :os.type()), do: "flux_as296.exe", else: "flux_as296"

    System.get_env("FLUXNET_AS296") ||
      Path.join(Path.dirname(to_string(:code.root_dir())), exe)
  end

  @doc false
  # The [timing] section for every L2 link the station opens (node sessions and
  # their relays, L3 neighbour links, FlexNet-API QSOs). They used to run on
  # L2.Link's defaults: a configured t3 = 30000 still polled after 180 s
  # (oracle retest, analysis 4df5d19). Public for tests.
  def link_timing(%Config{} = c), do: [t1: c.t1, t3: c.t3, t1_max: c.t1_max, n2: c.n2]

  defp search_list(%Config{node_search_neighbors: nil} = c), do: c.node_neighbors
  defp search_list(%Config{node_search_neighbors: list}), do: list

  defp base_call(call) when is_binary(call), do: call |> Address.parse() |> Map.fetch!(:call)
  defp base_call(_), do: "N0CALL"

  # ---- FlexNet-API compatibility shim (Windows; run unmodified FlexNet apps) ---
  # Spawns the flux_flexapi sidecar as a supervised Port and drives real
  # connected-mode AX.25 for it over the station channel (LinkBackend). Skipped
  # unless a `[flexapi]` section names an executable that exists (so a non-Windows
  # host, or one without the sidecar built, just runs a plain station).
  @flexapi_profiles ["legacy", "nt"]

  @doc false
  # Public for tests only.
  def flexapi_specs(%Config{flexapi: false}), do: []

  def flexapi_specs(%Config{flexapi_executable: exe} = c) when is_binary(exe) do
    if File.exists?(exe) do
      profile = flexapi_profile(c.flexapi_profile)
      Logger.info("[flexapi] FlexNet-API shim #{exe} (#{profile} profile)")

      # If the node/router is up, feed axroute's region from it (refresh every 5 s).
      router = if c.node, do: @router, else: nil

      [
        {
          FlexApi.Gateway,
          # Win32 object names: "legacy" = bare + FlexNet-Controller; "nt" =
          # Global\ + Global\FlexNet Kernel (sidecar/flux_flexapi/README.md).
          executable: exe,
          backend: FlexApi.LinkBackend,
          backend_opts: [
            # All ports: the shim routes each connect/UI to the channel the app
            # selected in the FRAME descriptor's port byte — like the original kernel.
            channels: flexapi_channels(c),
            local: c.mycall,
            # Further own calls a FlexNet app may connect as (any SSID).
            calls: Enum.reject([c.node_call], &is_nil/1),
            # The node answers connects to its SSID range itself.
            node: flexapi_node(c),
            link_opts: link_timing(c),
            router: router,
            # where each routing neighbour is, for the apps' route table
            neighbors: flexapi_neighbors(c)
          ],
          route_refresh_ms: if(router, do: 5_000, else: nil),
          profile: profile,
          identical_strings: c.flexapi_identical_strings,
          name: @flexapi
        }
      ]
    else
      message = "[flexapi] executable #{inspect(exe)} not found; skipping the FlexNet-API shim"
      Logger.warning(message)
      StartError.warn(message)
      []
    end
  end

  def flexapi_specs(_c) do
    Logger.warning(
      "[flexapi] enabled but no executable configured; skipping the FlexNet-API shim"
    )

    []
  end

  defp flexapi_node(%Config{node: true} = c),
    do: %{
      call: c.node_call || base_call(c.mycall),
      ssid_lo: c.node_ssid_lo,
      ssid_hi: c.node_ssid_hi
    }

  defp flexapi_node(_c), do: nil

  defp flexapi_profile(p) when is_binary(p) do
    case String.downcase(p) do
      p when p in @flexapi_profiles ->
        p

      _ ->
        Logger.warning(
          "[flexapi] unknown profile #{inspect(p)} (expected one of #{inspect(@flexapi_profiles)}); using \"legacy\""
        )

        "legacy"
    end
  end

  defp flexapi_profile(other), do: flexapi_profile(inspect(other))

  defp transport_mod(:serial), do: KISS.Serial
  defp transport_mod(:axudp), do: AXUDP
  defp transport_mod(:axip), do: AXIP
  defp transport_mod(:sixpack), do: SixPack.Serial
  defp transport_mod(:as296), do: AS296
  defp transport_mod(_), do: KISS.TCP
end
