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

  A `[node]` section turns on the node personality (the station auto-starts a
  router + `flux_node`); omit it for a plain station:
      [node]
      call     = "N0CALL"           # base callsign (default: mycall's call part)
      ssid_lo  = 0
      ssid_hi  = 15
      neighbors        = ["DB0REL-1"]   # inter-node routing links (PID 0xCE, FlexNet, RTT cost)
      search_neighbors = ["DB0REL-1"]   # FlexNet-Search list (default: = neighbors)

  Other transports:
      [transport]                      [transport]
      type  = "axudp"                  type    = "6pack"
      port  = 93        # local bind   serial  = "/dev/ttyUSB0"
      peers = ["44.0.0.1:93"]          channel = 0     # ring address 0..7
                                       txd     = 0     # TX delay, 10 ms units
  """

  defstruct mycall: "N0CALL",
            transport: :tcp,
            host: "127.0.0.1",
            port: 8001,
            serial: nil,
            speed: 9600,
            kiss_crc: :none,
            peers: [],
            sixpack_channel: 0,
            txd: 0,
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
            flexapi: false,
            flexapi_executable: nil,
            data_dir: nil

  @type t :: %__MODULE__{}

  @doc "A config with all defaults."
  @spec defaults() :: t()
  def defaults, do: %__MODULE__{}

  @doc "Load and parse a TOML config file into a `%Config{}`."
  @spec load(Path.t()) :: {:ok, t()} | {:error, term()}
  def load(path) do
    case Toml.decode_file(path) do
      {:ok, map} -> {:ok, from_map(map)}
      {:error, reason} -> {:error, reason}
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

    %__MODULE__{
      mycall: get(map, "mycall", d.mycall),
      transport: transport_type(get(transport, "type", nil), serial),
      host: get(transport, "host", d.host),
      port: get(transport, "port", d.port),
      serial: serial,
      speed: get(transport, "speed", d.speed),
      kiss_crc: parse_crc(get(transport, "crc", nil), d.kiss_crc),
      peers: parse_peers(get(transport, "peers", d.peers)),
      sixpack_channel: get(transport, "channel", d.sixpack_channel),
      txd: get(transport, "txd", d.txd),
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
      flexapi: Map.has_key?(map, "flexapi"),
      flexapi_executable: get(flexapi, "executable", d.flexapi_executable),
      data_dir: get(map, "data_dir", d.data_dir)
    }
  end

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

  defp transport_type("serial", _serial), do: :serial
  defp transport_type("tcp", _serial), do: :tcp
  defp transport_type("axudp", _serial), do: :axudp
  defp transport_type("axip", _serial), do: :axip
  defp transport_type("6pack", _serial), do: :sixpack
  defp transport_type("sixpack", _serial), do: :sixpack
  # No explicit type: infer serial if a device was given, else TCP.
  defp transport_type(_other, serial) when is_binary(serial), do: :serial
  defp transport_type(_other, _serial), do: :tcp

  # KISS link CRC: "none" | "rmnc" | "smack" → atom (default when absent/unknown).
  defp parse_crc("rmnc", _d), do: :rmnc
  defp parse_crc("smack", _d), do: :smack
  defp parse_crc("none", _d), do: :none
  defp parse_crc(_other, d), do: d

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
