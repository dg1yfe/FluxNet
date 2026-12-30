defmodule FluxCore.Config.Checks do
  @moduledoc """
  Warnings about settings that are accepted but do not do what was meant,
  above all around node port SSIDs.
  """
  alias FluxCore.AX25.Address

  @doc """
  The one test for a callsign written in the file: letters and digits, 1 to 6,
  optionally with an SSID 0..15. Returns it as written, but "-01" as "-1", or
  `nil`.
  """
  @spec call(term()) :: String.t() | nil
  def call(text) when is_binary(text) do
    call = String.replace(text, ~r/-0(?=\d\z)/, "-")
    if Address.valid?(call), do: call
  end

  def call(_), do: nil

  @doc "As `call/1` for a setting the station cannot start without: raises."
  @spec call!(String.t(), term()) :: String.t()
  def call!(key, value) do
    call(value) ||
      raise ArgumentError,
            "#{key} = #{inspect(value)} is not a callsign: write 1 to 6 letters or digits, " <>
              "optionally with an SSID 0 to 15, in quotes, like \"N0CALL-1\""
  end

  @doc """
  `map` is the decoded file, `config` what was made of it (ports and routes
  included). Returns one line per finding.
  """
  def warnings(map, config),
    do: misplaced(map) ++ misspelt(map) ++ silent_ports(config) ++ calls(config)

  # node_ssid (or a near miss) anywhere but in a [[port]]
  defp misplaced(map) do
    places =
      [{"at the top of the file", map}] ++
        for name <- ["node", "transport", "timing"], do: {"under [#{name}]", map[name]}

    for {place, %{} = table} <- places, key <- Map.keys(table), like_node_ssid?(key) do
      "#{inspect(key)} #{place} is ignored: node_ssid belongs inside a [[port]]"
    end
  end

  defp misspelt(%{"port" => [_ | _] = ports}) do
    for {%{} = port, i} <- Enum.with_index(ports),
        key <- Map.keys(port),
        key != "node_ssid" and (like_node_ssid?(key) or squeeze(key) == "ssid") do
      "[[port]] #{i}: unknown key #{inspect(key)} is ignored; did you mean node_ssid?"
    end
  end

  defp misspelt(_), do: []

  defp like_node_ssid?(key) do
    k = squeeze(key)
    k in ["portssid", "nodesid"] or String.jaro_distance(k, "nodessid") >= 0.9
  end

  defp squeeze(key), do: key |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")

  defp silent_ports(config) do
    for %{node_ssid: n, digipeat: digipeat, id: id} <- config.ports,
        n != nil and digipeat != true do
      "[[port]] #{id}: node_ssid without digipeat = true: nothing is repeated or " <>
        "split-connected through this port"
    end
  end

  defp calls(config) do
    call = config.node_call
    port_ssids? = Enum.any?(config.ports, &is_integer(&1.node_ssid))

    replaced =
      if port_ssids? and is_binary(call) and String.contains?(call, "-") and
           Address.valid?(call) and Address.parse(call).ssid != config.node_ssid_lo do
        base = Address.parse(call).call
        used = Address.to_string(%Address{call: base, ssid: config.node_ssid_lo})

        [
          "[node] call = #{inspect(call)}: with node_ssid the node links from #{used} " <>
            "(ssid_lo); neighbours must list #{used}"
        ]
      else
        []
      end

    replaced ++ looping_routes(config, port_ssids?)
  end

  # a route through this station itself
  defp looping_routes(config, port_ssids?) do
    own = Enum.filter([config.mycall, config.node_call], &(is_binary(&1) and Address.valid?(&1)))
    node = if config.node, do: Address.parse(config.node_call || config.mycall)

    for %{call: dest, via: via} <- config.routes,
        hop <- via,
        own_hop?(Address.parse(hop), own, node, config, port_ssids?) do
      "[[route]] #{dest}: via names #{hop}, this station itself; frames on it go round"
    end
  end

  defp own_hop?(hop, own, node, config, port_ssids?) do
    Enum.any?(own, &Address.same?(hop, Address.parse(&1))) or
      (port_ssids? and node != nil and hop.call == node.call and
         hop.ssid >= config.node_ssid_lo and hop.ssid <= config.node_ssid_hi)
  end
end
