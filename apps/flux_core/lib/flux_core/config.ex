defmodule FluxCore.Config.Port do
  @moduledoc """
  One transport/port of a `FluxCore.Config` station — a single frequency's channel.

  A station can run several (the `[[port]]` TOML array); each carries its own
  transport and params, an optional digipeater, and its own inter-node neighbours.
  """
  defstruct id: 0,
            name: nil,
            # :unknown when `type` (kept in type_name) is none FluxNet has
            transport: :tcp,
            type_name: nil,
            # `crc` as written, for the warning
            crc_name: nil,
            host: "127.0.0.1",
            port: 8001,
            serial: nil,
            speed: 9600,
            kiss_crc: :none,
            peers: [],
            # axudp: how often peer names are looked up again (s)
            peer_refresh: 300,
            # the TNC's radio channel (KISS 0..15, 6PACK 0..7)
            channel: 0,
            # 6PACK TX delay, 10 ms units; nil = by the bit rate (default_txd/1)
            txd: nil,
            digipeat: false,
            node_ssid: nil,
            neighbors: [],
            neighbor_paths: %{},
            # max info bytes per I-frame on this port (N1)
            paclen: 256,
            # Channel access (FluxChannel.ChannelAccess): FlexNet's duplex port
            # mode, the radio's bit rate (6PACK scale), and on/off (nil = the
            # transport's default).
            duplex: false,
            baud: nil,
            channel_access: nil,
            # FlexNet's port mode word (FluxCore.PortMode), from `port_mode`
            # letters; `duplex` and `crc = "rmnc"` set its d and c bits too.
            port_mode: 0,
            warnings: [],
            # type = "as296": %{mode, txd9600, txd4800, txd1200, pid, usb_serial,
            # hid_path, executable, refuse_on_flexnet}
            as296: nil

  @type t :: %__MODULE__{}
end

defmodule FluxCore.Config do
  @moduledoc """
  FluxNet station configuration, loaded from a user-editable **TOML** file.

  Holds station identity, the channel transport, timing, and a default digipeater
  path — so a station can run from a config file instead of long CLI invocations.
  Read-only (the user hand-edits it); machine-written state uses `FluxCore.Store`.

  Precedence when the client assembles its settings: struct defaults < TOML file
  < CLI flags (`merge/2`).

  ## Example (`station.toml`)
      mycall = "N0CALL-1"
      path   = ["DB0REL-1"]

      [transport]
      type = "tcp"        # "tcp" | "serial" | "axudp" | "axip" | "6pack"
      host = "127.0.0.1"
      port = 8001
      # crc = "rmnc"      # KISS link CRC (tcp/serial): "none" (default) | "rmnc" | "smack"

      [timing]
      t1 = 3000
      t3 = 180000
      n2 = 4

  ## Multiple ports (work several frequencies at once)

  Instead of a single `[transport]`, list a `[[port]]` per frequency/link — each an
  independent channel with its own transport, optional digipeater, and per-port
  inter-node neighbours. With a `[node]` section the node routes **between** ports.
  There is no fixed port limit. A lone `[transport]` is equivalent to one port.
      [[port]]                          # port 0
      type = "tcp"
      port = 8001
      digipeat  = true
      neighbors = ["DB0REL-1"]          # inter-node link on THIS port
      [[port]]                          # port 1
      type  = "axudp"
      port  = 93
      peers = ["44.0.0.1:93"]

  `[[route]]` entries (`FluxCore.StaticRoute`) name the port, and optionally the
  digipeaters, for a destination.

  A `[node]` section turns on the node personality (the station auto-starts a
  router + `flux_node`); omit it for a plain station. The node listens on every
  port and routes a CONNECT out the port its next-hop is on:
      [node]
      call     = "N0CALL"           # base callsign (default: mycall's call part)
      ssid_lo  = 0
      ssid_hi  = 15
      neighbors        = ["DB0REL-1"]   # single-port form; with [[port]] use per-port neighbours
      search_neighbors = ["DB0REL-1"]   # FlexNet-Search list (default: = neighbours)

  Other transports:
      [transport]                      [transport]
      type  = "axudp"                  type    = "6pack"
      port  = 93        # local bind   serial  = "/dev/ttyUSB0"
      peers = ["44.0.0.1:93"]          channel = 0     # ring address 0..7
                                       baud    = 1200  # radio bit rate
                                       # txd   = 25    # TX delay, 10 ms units;
                                       #               # unset: by baud

  A TNC with several radios on one serial line or TCP connection gets one
  `[[port]]` per radio, with the same `serial` or `host`/`port` and its own
  `channel` (KISS 0..15, 6PACK 0..7; default 0). The station then shares the one
  connection between them (`FluxStation.Lines`).

      [[port]]                         # AATiS AS296 USB modem
      type    = "as296"
      mode    = 0          # 0 9k6 | 1 TX 9k6/RX 1k2 | 2 TX 1k2/RX 9k6 | 3 1k2 | 4 4k8 | 5/6 POCSAG RX
      txd9600 = 12         # TX delays, 10 ms units (as296.dll defaults 12/16/25)
      txd4800 = 16
      txd1200 = 25
      # pid = 0x0607       # AS607 (untested); usb_serial / hid_path pick one modem
      # executable = "/path/to/flux_as296"   # default: next to the release
      # refuse_on_flexnet = true             # Windows: don't open while FlexNet runs

  Channel access (KISS serial, 6PACK, AS296; FlexNet's host-side model, see
  `FluxChannel.ChannelAccess`): `duplex = true` skips carrier sense;
  `channel_access = "none"` turns it off for the port.
  """
  import Bitwise, only: [|||: 2]

  alias FluxCore.Config.Port
  alias FluxCore.AX25.Address

  defstruct mycall: "N0CALL",
            ports: [],
            transport: :tcp,
            host: "127.0.0.1",
            port: 8001,
            serial: nil,
            speed: 9600,
            kiss_crc: :none,
            peers: [],
            peer_refresh: 300,
            channel: 0,
            txd: nil,
            baud: nil,
            t1: 3_000,
            t3: 180_000,
            t1_max: 30_000,
            n2: 4,
            path: [],
            monitor: false,
            digipeat: false,
            node: false,
            node_call: nil,
            node_ssid_lo: 0,
            node_ssid_hi: 15,
            node_neighbors: [],
            node_search_neighbors: nil,
            node_search_paths: [],
            node_idle_minutes: 0,
            flexapi: false,
            flexapi_executable: nil,
            # "legacy" | "nt" (validated by FluxStation; see sidecar/flux_flexapi README)
            flexapi_profile: "legacy",
            # [flexapi] identical_strings: the original's version/ident texts
            flexapi_identical_strings: false,
            paclen: 256,
            # [[route]] (FluxCore.StaticRoute) and what was wrong with entries
            routes: [],
            route_warnings: [],
            # [ip] (FluxCore.IP.Config), nil without the section
            ip: nil,
            # [[hostmode]] (FluxCore.HostmodeConfig)
            hostmode: [],
            # every configured port was skipped (FluxStation.Lines)
            portless: false,
            data_dir: nil

  @type t :: %__MODULE__{}

  @doc "A config with all defaults."
  @spec defaults() :: t()
  def defaults, do: %__MODULE__{}

  @doc """
  The station's ports, always at least one. Returns `config.ports` when populated
  (`from_map/1` fills it); otherwise synthesises a single port 0 from the top-level
  transport fields — so a `%Config{}` built directly (tests, `flux_client`) still
  yields one port.
  """
  @spec ports(t()) :: [Port.t()]
  def ports(%__MODULE__{portless: true}), do: []
  def ports(%__MODULE__{ports: [_ | _] = ports}), do: ports
  def ports(%__MODULE__{} = c), do: [legacy_port(c)]

  @doc """
  The TX delay (10 ms units) for a radio of `baud` bit/s when none is set: 25
  below 4800, 16 below 9600, 12 from 9600. For 1200, 4800 and 9600 these are
  `as296.dll`'s defaults, which AS296 ports use. Using them on 6PACK ports is
  FluxNet's choice, not a FlexNet 6PACK default.
  """
  @spec default_txd(pos_integer()) :: 12 | 16 | 25
  def default_txd(baud) when baud >= 9600, do: 12
  def default_txd(baud) when baud >= 4800, do: 16
  def default_txd(_baud), do: 25

  # `crc` in lower case
  @crcs %{"none" => :none, "rmnc" => :rmnc, "smack" => :smack}

  # `type` in lower case -> transport
  @types %{
    "tcp" => :tcp,
    "serial" => :serial,
    "axudp" => :axudp,
    "axip" => :axip,
    "6pack" => :sixpack,
    "sixpack" => :sixpack,
    "as296" => :as296
  }

  @doc "Why the `type` of `port` cannot be used, or `nil` when it can."
  @spec type_problem(Port.t()) :: String.t() | nil
  def type_problem(%Port{transport: :unknown, type_name: name}),
    do: "unknown type #{inspect(name)} (known: tcp, serial, axudp, axip, 6pack, as296)"

  def type_problem(%Port{}), do: nil

  @doc "Why the TNC settings of `port` cannot be used, or `nil` when they can."
  @spec tnc_problem(Port.t()) :: String.t() | nil
  def tnc_problem(%Port{transport: t, serial: s})
      when t in [:serial, :sixpack] and (not is_binary(s) or s == ""),
      do: "type #{inspect(type_word(t))} needs serial = \"<device>\""

  def tnc_problem(%Port{transport: t, kiss_crc: :unknown, crc_name: name})
      when t in [:tcp, :serial],
      do: "unknown crc #{inspect(name)} (known: none, rmnc, smack)"

  def tnc_problem(%Port{}), do: nil

  defp type_word(:sixpack), do: "6pack"
  defp type_word(:serial), do: "serial"

  @doc """
  Why radio channel `channel` cannot be used on a port of `transport` with KISS
  link CRC `crc`, or `nil` when it can. Transports without radio channels take
  any value.
  """
  @spec channel_problem(atom(), :none | :rmnc | :smack | :unknown, term()) :: String.t() | nil
  def channel_problem(:sixpack, _crc, ch),
    do: unless(ch in 0..7, do: "channel #{inspect(ch)} is not a 6PACK channel (0..7)")

  def channel_problem(t, crc, ch) when t in [:tcp, :serial] do
    cond do
      ch not in 0..15 ->
        "channel #{inspect(ch)} is not a KISS channel (0..15)"

      crc == :rmnc and ch != 0 ->
        "channel #{ch} is not possible with crc = \"rmnc\" (port mode c): the RMNC checksum " <>
          "mark, command byte 0x20, is also channel 2's data byte, so FluxNet uses it on " <>
          "channel 0 only"

      crc == :smack and ch > 7 ->
        "channel #{ch} is not possible with crc = \"smack\": SMACK marks its checksum with " <>
          "the top bit of the KISS command byte, which leaves channels 0..7"

      true ->
        nil
    end
  end

  def channel_problem(_transport, _crc, _ch), do: nil

  @doc "Load and parse a TOML config file into a `%Config{}`."
  @spec load(Path.t()) :: {:ok, t()} | {:error, term()}
  def load(path) do
    case Toml.decode_file(path) do
      {:ok, map} ->
        try do
          {:ok, from_map(map)}
        rescue
          e in ArgumentError -> {:error, Exception.message(e)}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The station config for this boot, from the OS environment (`config/runtime.exs`
  calls this). `env` is a map of environment variables (default: the real one).

    * `FLUXNET_CONFIG` unset -> `:none` (dev/test, the interactive client): no station.
    * the file loads -> `{:ok, config}`.
    * the file cannot be loaded -> **raises**, so a broken station config stops
      `start`, the Windows service and `mix` loudly ...
    * ... **except** for a release `eval` (`RELEASE_COMMAND=eval`, set by
      `bin/fluxnet[.bat]`): -> `{:skipped, path, reason}`. `eval` runs on a
      non-booted system and never starts the station, so the station config is
      irrelevant to it. And `eval` is how the installer runs the FlexNet import,
      which *creates* that file. Raising there aborted the import on every fresh
      install (:enoent, erl_crash.dump).
  """
  @spec from_env(%{optional(String.t()) => String.t()}) ::
          :none | {:ok, t()} | {:skipped, Path.t(), term()}
  def from_env(env \\ System.get_env()) do
    case Map.get(env, "FLUXNET_CONFIG") do
      nil ->
        :none

      path ->
        case load(path) do
          {:ok, config} ->
            {:ok, config}

          {:error, reason} ->
            if Map.get(env, "RELEASE_COMMAND") == "eval" do
              {:skipped, path, reason}
            else
              raise "FLUXNET_CONFIG (#{path}) could not be loaded: #{inspect(reason)}"
            end
        end
    end
  end

  @doc """
  Build a `%Config{}` from a decoded (string-keyed) map, flattening the optional
  `[transport]` and `[timing]` sections over the defaults. Unknown keys ignored.
  """
  @spec from_map(map()) :: t()
  def from_map(map) when is_map(map) do
    d = defaults()
    transport = section(map, "transport")
    timing = section(map, "timing")
    node = section(map, "node")
    flexapi = section(map, "flexapi")
    serial = get(transport, "serial", d.serial)

    # everything below takes these two for text
    text_call!("mycall", get(map, "mycall", d.mycall))
    if Map.has_key?(node, "call"), do: text_call!("[node] call", node["call"])

    base =
      %__MODULE__{
        mycall: get(map, "mycall", d.mycall),
        transport: transport_type(get(transport, "type", nil), serial),
        host: get(transport, "host", d.host),
        port: get(transport, "port", d.port),
        serial: serial,
        speed: get(transport, "speed", d.speed),
        kiss_crc: parse_crc(get(transport, "crc", nil), d.kiss_crc),
        peers: parse_peers(get(transport, "peers", d.peers)),
        peer_refresh: parse_pos_int(get(transport, "peer_refresh", nil)) || d.peer_refresh,
        channel: get(transport, "channel", d.channel),
        txd: get(transport, "txd", d.txd),
        baud: parse_pos_int(get(transport, "baud", d.baud)),
        paclen: parse_paclen(get(transport, "paclen", d.paclen)),
        t1: get(timing, "t1", d.t1),
        t3: get(timing, "t3", d.t3),
        t1_max: get(timing, "t1_max", d.t1_max),
        n2: get(timing, "n2", d.n2),
        path: get(map, "path", d.path),
        monitor: get(map, "monitor", d.monitor),
        digipeat: get(map, "digipeat", d.digipeat),
        node: Map.has_key?(map, "node"),
        node_call: get(node, "call", d.node_call),
        node_ssid_lo: get(node, "ssid_lo", d.node_ssid_lo),
        node_ssid_hi: get(node, "ssid_hi", d.node_ssid_hi),
        node_neighbors: get(node, "neighbors", d.node_neighbors),
        node_search_neighbors: get(node, "search_neighbors", d.node_search_neighbors),
        node_search_paths: search_paths(Map.get(node, "search_paths", [])),
        node_idle_minutes: idle_minutes(Map.get(node, "idle_minutes", 0)),
        flexapi: Map.has_key?(map, "flexapi"),
        flexapi_executable: get(flexapi, "executable", d.flexapi_executable),
        flexapi_profile: get(flexapi, "profile", d.flexapi_profile),
        flexapi_identical_strings: get(flexapi, "identical_strings", false) == true,
        ip: FluxCore.IP.Config.parse(Map.get(map, "ip")),
        hostmode:
          FluxCore.HostmodeConfig.parse(Map.get(map, "hostmode"), get(map, "mycall", d.mycall)),
        data_dir: get(map, "data_dir", d.data_dir)
      }

    # The multi-port list is authoritative; mirror port 0 into the top-level
    # transport fields (for CLI merge + single-port consumers like flux_client),
    # and default node_neighbors to the union across ports (search-list default).
    ports = map |> build_ports(base) |> Enum.map(&check_neighbors(&1, Map.has_key?(map, "port")))

    for %{node_ssid: n, id: id} <- ports, not is_nil(n) do
      unless base.node and base.node_ssid_lo in 0..15 and base.node_ssid_hi in 0..15 and
               n in 0..15 and base.node_ssid_lo <= n and n <= base.node_ssid_hi do
        raise ArgumentError,
              "[[port]] #{id}: node_ssid must be an integer in the [node] SSID range" <>
                if(base.node, do: "", else: " (there is no [node] section)")
      end
    end

    p0 = hd(ports)

    {search, search_warnings} =
      check_calls(base.node_search_neighbors, "[node] search_neighbors")

    {routes, route_warnings} =
      FluxCore.StaticRoute.parse(Map.get(map, "route"), Enum.map(ports, & &1.id))

    config = %{
      base
      | ports: ports,
        routes: routes,
        route_warnings: route_warnings ++ search_warnings,
        node_search_neighbors: search,
        transport: p0.transport,
        host: p0.host,
        port: p0.port,
        serial: p0.serial,
        speed: p0.speed,
        kiss_crc: p0.kiss_crc,
        peers: p0.peers,
        peer_refresh: p0.peer_refresh,
        channel: p0.channel,
        txd: p0.txd,
        baud: p0.baud,
        digipeat: p0.digipeat,
        paclen: p0.paclen,
        node_neighbors: Enum.flat_map(ports, & &1.neighbors)
    }

    %{
      config
      | route_warnings: config.route_warnings ++ FluxCore.Config.Checks.warnings(map, config)
    }
  end

  defp text_call!(_key, call) when is_binary(call), do: :ok

  defp text_call!(key, other) do
    raise ArgumentError,
          "#{key} = #{inspect(other)} is not a callsign: write it in quotes, like \"N0CALL-1\""
  end

  defp idle_minutes(n) when is_integer(n) and n >= 0, do: n

  defp idle_minutes(_),
    do: raise(ArgumentError, "[node] idle_minutes must be a nonnegative integer")

  defp search_paths(paths) do
    unless is_list(paths) and
             Enum.all?(paths, fn path ->
               is_list(path) and length(path) in 1..7 and Enum.all?(path, &Address.valid?/1)
             end),
           do:
             raise(
               ArgumentError,
               "[node] search_paths must contain paths of one to seven callsigns"
             )

    Enum.map(paths, fn path -> Enum.map(path, &normalize/1) end)
  end

  defp check_neighbors(%Port{} = p, multi?) do
    where = if multi?, do: "[[port]] #{p.id}: neighbors", else: "[node] neighbors"

    {entries, paths} =
      if is_list(p.neighbors) do
        Enum.map_reduce(p.neighbors, %{}, fn
          %{"call" => call} = entry, acc ->
            case neighbor_path(entry, p.id) do
              {:ok, path} -> {call, Map.put(acc, normalize(call), path)}
              :error -> {entry, acc}
            end

          other, acc ->
            {other, acc}
        end)
      else
        {p.neighbors, %{}}
      end

    {calls, warnings} = check_calls(entries, where)
    %{p | neighbors: calls, neighbor_paths: paths, warnings: p.warnings ++ warnings}
  end

  defp neighbor_path(%{"call" => call} = entry, port) do
    via = Map.get(entry, "via", [])
    hi = Map.get(entry, "ssid_hi")

    if Address.valid?(call) and is_list(via) and length(via) <= 7 and
         Enum.all?(via, &Address.valid?/1) and
         (is_nil(hi) or (hi in 0..15 and hi >= Address.parse(call).ssid)) do
      {:ok, %{port: port, via: Enum.map(via, &normalize/1), hi: hi}}
    else
      :error
    end
  end

  defp normalize(call) do
    call |> Address.parse() |> Address.to_string()
  end

  # an entry that is no callsign is skipped with a warning, like in other tables
  defp check_calls(nil, _where), do: {nil, []}

  defp check_calls(list, where) when is_list(list) do
    {good, bad} = Enum.split_with(list, &FluxCore.AX25.Address.valid?/1)
    {good, Enum.map(bad, &"#{where}: #{inspect(&1)} is not a callsign; skipped")}
  end

  defp check_calls(other, where),
    do: {[], ["#{where}: #{inspect(other)} is not a list of callsigns; ignored"]}

  # `[[port]]` array → [%Port{}]; a lone `[transport]` (no [[port]]) becomes a
  # single port 0 synthesised from the top-level transport + digipeat + neighbours.
  defp build_ports(map, base) do
    case Map.get(map, "port") do
      [_ | _] = list ->
        list |> Enum.with_index() |> Enum.map(fn {pm, i} -> port_from_map(pm, i) end)

      _ ->
        transport = section(map, "transport")

        [
          %{
            legacy_port(base)
            | type_name: get(transport, "type", nil),
              crc_name: get(transport, "crc", nil)
          }
        ]
    end
  end

  defp legacy_port(%__MODULE__{} = c) do
    %Port{
      id: 0,
      transport: c.transport,
      host: c.host,
      port: c.port,
      serial: c.serial,
      speed: c.speed,
      kiss_crc: c.kiss_crc,
      peers: c.peers,
      peer_refresh: c.peer_refresh,
      channel: c.channel,
      txd: c.txd,
      baud: c.baud,
      digipeat: c.digipeat,
      neighbors: c.node_neighbors,
      paclen: c.paclen
    }
  end

  defp port_from_map(pm, i) do
    d = %Port{}
    serial = get(pm, "serial", d.serial)

    pm
    |> port_fields(d, serial, i)
    |> with_port_mode(get(pm, "port_mode", nil))
  end

  # port_mode letters and the duplex / crc keys agree: either turns d / c on.
  defp with_port_mode(%Port{} = p, letters) do
    {word, warnings} = FluxCore.PortMode.parse(letters)
    word = if p.duplex, do: word ||| FluxCore.PortMode.duplex(), else: word
    word = if p.kiss_crc == :rmnc, do: word ||| FluxCore.PortMode.rmnc_crc(), else: word
    duplex = FluxCore.PortMode.set?(word, FluxCore.PortMode.duplex())

    crc =
      if FluxCore.PortMode.set?(word, FluxCore.PortMode.rmnc_crc()) and p.kiss_crc != :unknown,
        do: :rmnc,
        else: p.kiss_crc

    %{
      p
      | port_mode: word,
        duplex: duplex,
        kiss_crc: crc,
        warnings: Enum.map(warnings, &"[[port]] #{p.id}: #{&1}")
    }
  end

  defp port_fields(pm, d, serial, i) do
    type = get(pm, "type", nil)
    transport = transport_type(type, serial)

    %Port{
      id: get(pm, "id", i),
      name: get(pm, "name", d.name),
      transport: transport,
      type_name: type,
      host: get(pm, "host", d.host),
      port: get(pm, "port", d.port),
      serial: serial,
      speed: get(pm, "speed", d.speed),
      kiss_crc: parse_crc(get(pm, "crc", nil), d.kiss_crc),
      crc_name: get(pm, "crc", nil),
      peers: parse_peers(get(pm, "peers", d.peers)),
      peer_refresh: parse_pos_int(get(pm, "peer_refresh", nil)) || d.peer_refresh,
      channel: get(pm, "channel", d.channel),
      txd: get(pm, "txd", d.txd),
      digipeat: get(pm, "digipeat", d.digipeat),
      node_ssid: get(pm, "node_ssid", nil),
      neighbors: get(pm, "neighbors", d.neighbors),
      paclen: parse_paclen(get(pm, "paclen", d.paclen)),
      duplex: get(pm, "duplex", d.duplex) == true,
      baud: parse_pos_int(get(pm, "baud", d.baud)),
      channel_access: parse_ca(get(pm, "channel_access", nil)),
      as296: if(transport == :as296, do: parse_as296(pm), else: nil)
    }
  end

  defp parse_pos_int(n) when is_integer(n) and n > 0, do: n
  defp parse_pos_int(_), do: nil

  # "flexnet" (or true) = on, "none" (or false) = off, absent = the transport's default.
  defp parse_ca(v) when v in ["flexnet", true], do: true
  defp parse_ca(v) when v in ["none", "off", false], do: false
  defp parse_ca(_), do: nil

  # The as296.dll mode idents ("USB 9696" ...) and numbers 0..6.
  @as296_modes %{
    "9696" => 0,
    "9612" => 1,
    "1296" => 2,
    "1212" => 3,
    "4848" => 4,
    "pocs" => 5,
    "poci" => 6
  }

  @doc false
  # Public for tests.
  def parse_as296(pm) do
    %{
      mode: as296_mode(Map.get(pm, "mode", 0)),
      txd9600: byte_or(Map.get(pm, "txd9600"), default_txd(9600)),
      txd4800: byte_or(Map.get(pm, "txd4800"), default_txd(4800)),
      txd1200: byte_or(Map.get(pm, "txd1200"), default_txd(1200)),
      pid: as296_pid(Map.get(pm, "pid", 0x0296)),
      usb_serial: str_or_nil(Map.get(pm, "usb_serial")),
      hid_path: str_or_nil(Map.get(pm, "hid_path")),
      executable: str_or_nil(Map.get(pm, "executable")),
      refuse_on_flexnet: Map.get(pm, "refuse_on_flexnet", false) == true
    }
  end

  defp as296_mode(m) when is_integer(m) and m in 0..6, do: m

  defp as296_mode(m) when is_binary(m),
    do: Map.get(@as296_modes, m |> String.downcase() |> String.replace_prefix("usb ", ""), 0)

  defp as296_mode(_), do: 0

  defp as296_pid(p) when is_integer(p) and p in 0..0xFFFF, do: p

  defp as296_pid("0x" <> hex) do
    case Integer.parse(hex, 16) do
      {n, ""} when n in 0..0xFFFF -> n
      _ -> 0x0296
    end
  end

  defp as296_pid(_), do: 0x0296

  defp byte_or(n, _d) when is_integer(n) and n in 0..255, do: n
  defp byte_or(_, d), do: d

  defp str_or_nil(s) when is_binary(s) and s != "", do: s
  defp str_or_nil(_), do: nil

  # paclen: a positive integer of info bytes (N1); anything else -> 256.
  defp parse_paclen(n) when is_integer(n) and n > 0, do: n
  defp parse_paclen(_), do: 256

  @doc """
  Apply CLI keyword overrides onto a config (only present, non-nil keys that
  name a struct field). CLI flags win over the file.
  """
  @spec merge(t(), keyword()) :: t()
  def merge(%__MODULE__{} = config, overrides) do
    Enum.reduce(overrides, config, fn {k, v}, acc ->
      if not is_nil(v) and Map.has_key?(acc, k), do: Map.put(acc, k, v), else: acc
    end)
  end

  # ---- helpers ----------------------------------------------------------------
  defp section(map, key) do
    case Map.get(map, key) do
      m when is_map(m) -> m
      _ -> %{}
    end
  end

  defp get(map, key, default), do: Map.get(map, key, default)

  # No explicit type: infer serial if a device was given, else TCP.
  defp transport_type(nil, serial) when is_binary(serial), do: :serial
  defp transport_type(nil, _serial), do: :tcp

  defp transport_type(type, _serial) when is_binary(type),
    do: Map.get(@types, String.downcase(type), :unknown)

  defp transport_type(_type, _serial), do: :unknown

  # KISS link CRC: "none" | "rmnc" | "smack" in any case → atom; the default when
  # absent, :unknown for anything else (tnc_problem/1).
  defp parse_crc(nil, d), do: d

  defp parse_crc(name, _d) when is_binary(name),
    do: Map.get(@crcs, String.downcase(name), :unknown)

  defp parse_crc(_other, _d), do: :unknown

  # Parse AXUDP peers: a list of "host:port" strings → [{host_charlist, port}].
  defp parse_peers(peers) when is_list(peers), do: Enum.map(peers, &parse_peer/1)
  defp parse_peers(_), do: []

  defp parse_peer(peer) when is_binary(peer) do
    case String.split(peer, ":", parts: 2) do
      [host, port] -> {String.to_charlist(host), String.to_integer(port)}
      [host] -> {String.to_charlist(host), 93}
    end
  end

  defp parse_peer({host, port}) when is_integer(port),
    do: {to_charlist_host(host), port}

  defp to_charlist_host(h) when is_binary(h), do: String.to_charlist(h)
  defp to_charlist_host(h), do: h
end
