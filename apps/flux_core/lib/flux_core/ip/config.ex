defmodule FluxCore.IP.Config do
  @moduledoc """
  The `[ip]` section of `station.toml` (IP over AX.25):

      [ip]
      enabled   = true
      address   = "44.130.63.47"        # the host side (TUN); or addresses = [...]
      call      = "N0CALL-10"           # IP callsign (default: mycall)
      port      = 0                     # default AX.25 port
      mtu       = 576                   # host side (RFC 791 minimum); 1500 with flexnet_identical
      tun       = "fluxnet0"            # the persistent TUN device (Linux); adapter name (Windows)
      host_routes = ["44.130.0.0/16"]   # Windows: prefixes routed to the adapter
      vc_all    = false                 # a "vc" route carries all protocols, not only TCP
      vc_mode   = "tcp"                 # what a "vc" route carries connected: "tcp" | "all" |
                                        #   "all_but_udp" (the older FlexNet/32); vc_all = "all"
      flexnet_identical = false         # the original's behaviour where FluxNet deviates (FD-14)
      vc_idle   = 180                   # s without I-frames either way: close the link
      vc_queue  = 59                    # s: datagrams waiting for a link expire
      vc_max    = 100                   # IP links at most
      vc_accept = true                  # accept incoming IP links
      vc_retry  = 0                     # FluxNet: s between connect attempts (0: every pass)
      vc_queue_max = 0                  # FluxNet: datagrams per destination queue (0: no cap)
      vj_auto   = false                 # compress toward a peer once its VJ decodes (FlexNet/32 does)
      forwarding = false                # forward radio -> radio inside [[ip.routed]]
      host_source_check = true          # only the host's own addresses go on air (identical: off)
      deliver_from_permanent = false    # not forwarded, but the sender has a configured
                                        #   route: hand it to the host (as FlexNet/32)
      icmp_rate  = 1                    # ICMP errors per second per destination (0: no limit;
      icmp_burst = 3                    #   flexnet_identical: 0)
      # executable = "/opt/fluxnet/flux_tun"

      [[ip.learn]]                      # where reverse-path learning may happen
      prefix = "44.0.0.0/9"
      note   = "AMPRNet"

      [[ip.routed]]                     # the forwarding scope: destinations forwarded radio <-> radio
      prefix = "44.130.0.0/16"

      [[ip.route]]
      dest  = "44.130.20.78"            # host, prefix, or "default"
      via   = "DB0BM-8"
      digis = ["DB0TTM"]
      port  = 0
      mode  = "ui"                      # "ui" | "vc"
      kind  = "permanent"               # or "manual": learning may replace it
      vj    = false                     # vc: VJ-compress TCP toward this station

  `[[ip.learn]]` absent: the built-in AMPRNet defaults (44.0.0.0/9,
  44.128.0.0/10). `learn = []`: learn nowhere. `[[ip.routed]]` has the same
  shape and the same defaults: the destinations that may be forwarded from
  the radio to the radio; `routed = []` forwards nowhere. Invalid entries are dropped and listed in
  `:warnings`.
  """
  alias FluxCore.AX25.Address
  alias FluxCore.Config.Checks
  alias FluxCore.IP.{Prefix, Routes}

  defstruct enabled: false,
            addresses: [],
            call: nil,
            port: 0,
            mtu: 576,
            forwarding: false,
            tun: "fluxnet0",
            vc_all: false,
            vc_mode: :tcp,
            flexnet_identical: false,
            vc_idle: 180,
            vc_retry: 0,
            vc_queue: 59,
            vc_max: 100,
            vc_queue_max: 0,
            vj_auto: false,
            vc_accept: true,
            executable: nil,
            host_routes: [],
            learn: nil,
            routed: [],
            deliver_from_permanent: false,
            host_source_check: true,
            icmp_rate: 1,
            icmp_burst: 3,
            routes: [],
            warnings: []

  @type t :: %__MODULE__{}

  @doc "Parse the `[ip]` map (`nil` = no section)."
  @spec parse(map() | nil) :: t() | nil
  def parse(nil), do: nil

  def parse(m) when is_map(m) do
    {addrs, w1} = addresses(m)
    {learn, w2} = prefix_table(m, "learn", Routes.default_learn())
    {routed, w3} = prefix_table(m, "routed", Routes.default_learn())
    {routes, w4} = routes(Map.get(m, "route", []))
    {host_routes, w5} = host_routes(Map.get(m, "host_routes", []))
    identical = m["flexnet_identical"] == true
    {vc_mode, w6} = vc_mode(m)
    enabled = Map.get(m, "enabled", true) == true

    %__MODULE__{
      enabled: enabled,
      addresses: addrs,
      call: own_call(m["call"], enabled),
      port: int(m["port"], 0),
      mtu: int(m["mtu"], if(identical, do: 1500, else: 576)),
      forwarding: m["forwarding"] == true,
      vc_all: vc_mode == :all,
      vc_mode: vc_mode,
      flexnet_identical: identical,
      vc_idle: int(m["vc_idle"], 180),
      vc_retry: int(m["vc_retry"], 0),
      vc_queue: int(m["vc_queue"], 59),
      vc_max: int(m["vc_max"], 100),
      vc_queue_max: int(m["vc_queue_max"], 0),
      vj_auto: m["vj_auto"] == true,
      vc_accept: m["vc_accept"] != false,
      tun: str(m["tun"]) || "fluxnet0",
      executable: str(m["executable"]),
      host_routes: host_routes,
      learn: learn,
      routed: routed,
      deliver_from_permanent: m["deliver_from_permanent"] == true,
      host_source_check: bool(m["host_source_check"], not identical),
      icmp_rate: num(m["icmp_rate"], if(identical, do: 0, else: 1)),
      icmp_burst: int(m["icmp_burst"], 3),
      routes: routes,
      warnings: w1 ++ w2 ++ w3 ++ w4 ++ w5 ++ w6
    }
  end

  # empty or absent: mycall
  defp own_call(call, _enabled) when call in [nil, ""], do: nil
  defp own_call(call, true), do: Checks.call!("[ip] call", call)
  defp own_call(call, false), do: Checks.call(call)

  defp vc_mode(m) do
    case {m["vc_mode"], m["vc_all"] == true} do
      {nil, true} ->
        {:all, []}

      {nil, false} ->
        {:tcp, []}

      {"tcp", _} ->
        {:tcp, []}

      {"all", _} ->
        {:all, []}

      {"all_but_udp", _} ->
        {:all_but_udp, []}

      {other, _} ->
        {:tcp, ["[ip] vc_mode #{inspect(other)}: expected \"tcp\", \"all\" or \"all_but_udp\""]}
    end
  end

  defp host_routes(list) when is_list(list) do
    Enum.reduce(list, {[], []}, fn p, {ok, w} ->
      case Prefix.parse(to_string(p)) do
        {:ok, pr} -> {ok ++ [pr], w}
        :error -> {ok, w ++ ["[ip] host_routes entry #{inspect(p)} is not an IPv4 prefix"]}
      end
    end)
  end

  defp host_routes(other), do: {[], ["[ip] host_routes must be a list, got #{inspect(other)}"]}

  defp addresses(m) do
    list = List.wrap(m["addresses"] || m["address"] || [])

    Enum.reduce(list, {[], []}, fn a, {ok, w} ->
      case Prefix.parse(to_string(a)) do
        {:ok, {ip, _len}} -> {ok ++ [ip], w}
        :error -> {ok, w ++ ["[ip] address #{inspect(a)} is not an IPv4 address"]}
      end
    end)
  end

  # An array of tables `[[ip.<key>]] prefix/note`; absent = `default`.
  defp prefix_table(m, key, default) do
    case Map.fetch(m, key) do
      :error ->
        {default, []}

      {:ok, list} when is_list(list) ->
        Enum.reduce(list, {[], []}, fn e, {ok, w} ->
          with %{} <- e, {:ok, p} <- Prefix.parse(to_string(e["prefix"])) do
            {ok ++ [%{prefix: p, note: str(e["note"])}], w}
          else
            _ -> {ok, w ++ ["[[ip.#{key}]] entry #{inspect(e)} has no valid prefix"]}
          end
        end)

      {:ok, other} ->
        {default, ["[ip] #{key} must be an array of tables, got #{inspect(other)}"]}
    end
  end

  defp routes(list) when is_list(list) do
    Enum.reduce(list, {[], []}, fn r, {ok, w} ->
      case route(r) do
        {:ok, e} -> {ok ++ [Map.delete(e, :warnings)], w ++ e.warnings}
        {:error, why} -> {ok, w ++ ["[[ip.route]] #{inspect(r)}: #{why}"]}
      end
    end)
  end

  defp routes(_), do: {[], ["[ip] route must be an array of tables"]}

  @doc """
  One `[[ip.route]]` table (string keys, as in the TOML) to a route, with the
  same validation as the config file: `{:ok, route}` (its `:warnings` list
  any defaults taken) or `{:error, why}`.
  """
  @spec parse_route(term()) :: {:ok, map()} | {:error, String.t()}
  def parse_route(r), do: route(r)

  @doc """
  A route back to its `[[ip.route]]` table (string keys), the inverse of
  `parse_route/1`: what the route store saves.
  """
  @spec route_to_map(map()) :: map()
  def route_to_map(r) do
    %{
      "dest" => dest_string(r.prefix),
      "via" => Address.to_string(r.via),
      "digis" => Enum.map(r.digis, &Address.to_string/1),
      "port" => r.port,
      "mode" => Atom.to_string(r.mode),
      "kind" => Atom.to_string(r.kind),
      "vj" => r.vj
    }
  end

  @doc "A destination as `[[ip.route]]` writes it: `default`, an address or a prefix."
  def dest_string({0, 0}), do: "default"
  def dest_string({n, 32}), do: Prefix.format({n, 32}) |> String.replace_suffix("/32", "")
  def dest_string(p), do: Prefix.format(p)

  @doc "Parse a destination as `[[ip.route]]` does (`default`, address, prefix)."
  def parse_dest(d), do: dest(d)

  defp route(%{} = r) do
    with {:ok, p} <- dest(r["dest"]),
         via when is_binary(via) and via != "" <- r["via"] || {:error, "no via"},
         {:ok, via} <- hop("via", via),
         {:ok, digis} <- digis(Map.get(r, "digis", [])),
         {:ok, mode} <- mode(r["mode"]) do
      {kind, w} = route_kind(r["kind"])

      {:ok,
       %{
         kind: kind,
         warnings: w,
         prefix: p,
         via: via,
         digis: digis,
         port: int(r["port"], 0),
         mode: mode,
         vj: r["vj"] == true
       }}
    else
      {:error, why} -> {:error, why}
      _ -> {:error, "no valid destination or via"}
    end
  end

  defp route(_), do: {:error, "not a table"}

  defp hop(what, text) do
    case Checks.call(text) do
      nil -> {:error, "#{what} #{inspect(text)} is not a callsign"}
      call -> {:ok, Address.parse(call)}
    end
  end

  defp digis(list) do
    found = Enum.map(List.wrap(list), &hop("digi", &1))

    Enum.find(found, {:ok, for({:ok, d} <- found, do: d)}, &match?({:error, _}, &1))
  end

  # "permanent" (the default): learning never replaces it; "manual": a starting
  # entry that learning may replace.
  defp route_kind(nil), do: {:permanent, []}
  defp route_kind("permanent"), do: {:permanent, []}
  defp route_kind("manual"), do: {:manual, []}

  defp route_kind(other),
    do:
      {:permanent,
       [
         "[[ip.route]] kind #{inspect(other)}: expected \"permanent\" or \"manual\"; using permanent"
       ]}

  defp dest("default"), do: {:ok, {0, 0}}
  defp dest(d) when is_binary(d), do: with(:error <- Prefix.parse(d), do: {:error, "bad dest"})
  defp dest(_), do: {:error, "no dest"}

  defp mode(nil), do: {:ok, :ui}
  defp mode("ui"), do: {:ok, :ui}
  defp mode("vc"), do: {:ok, :vc}
  defp mode(m), do: {:error, "mode #{inspect(m)} (expected \"ui\" or \"vc\")"}

  defp str(s) when is_binary(s) and s != "", do: s
  defp str(_), do: nil

  defp int(n, _d) when is_integer(n) and n >= 0, do: n
  defp int(_, d), do: d

  defp bool(b, _d) when is_boolean(b), do: b
  defp bool(_, d), do: d

  defp num(n, _d) when is_number(n) and n >= 0, do: n
  defp num(_, d), do: d
end
