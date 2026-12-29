defmodule FluxCore.Config.ChecksTest do
  use ExUnit.Case, async: true
  alias FluxCore.Config

  defp station(port, node \\ %{}, top \\ %{}) do
    Map.merge(
      %{
        "mycall" => "N0CALL",
        "node" => Map.merge(%{"call" => "N0CALL"}, node),
        "port" => [Map.merge(%{"type" => "axudp", "digipeat" => true}, port)]
      },
      top
    )
  end

  defp warnings(map) do
    config = Config.from_map(map)
    config.route_warnings ++ Enum.flat_map(config.ports, & &1.warnings)
  end

  test "a correct node_ssid station has nothing to say" do
    assert warnings(station(%{"node_ssid" => 0, "neighbors" => ["N0NBR"]})) == []
    assert warnings(station(%{})) == []
  end

  test "node_ssid without digipeat" do
    assert [w] = warnings(station(%{"node_ssid" => 0, "digipeat" => false}))
    assert w =~ "node_ssid without digipeat = true"
  end

  test "misspelt keys in a port" do
    for key <- ["nodessid", "node-ssid", "Node_SSID", "node_sid", "port_ssid", "ssid"] do
      assert [w] = warnings(station(%{key => 0})), key
      assert w =~ "did you mean node_ssid", key
    end
  end

  test "node_ssid outside a [[port]]" do
    assert [w] = warnings(station(%{}, %{"node_ssid" => 0}))
    assert w =~ "under [node] is ignored"
    assert [w] = warnings(station(%{}, %{}, %{"node_ssid" => 0}))
    assert w =~ "at the top of the file"

    single = %{
      "mycall" => "N0CALL",
      "node" => %{},
      "transport" => %{"type" => "axudp", "node_ssid" => 0}
    }

    assert [w] = warnings(single)
    assert w =~ "under [transport]"
  end

  test "an SSID in [node] call that the lowest served SSID replaces" do
    node = %{"call" => "N0CALL-5"}
    assert [w] = warnings(station(%{"node_ssid" => 0}, node))
    assert w =~ "links from N0CALL (ssid_lo)"
    # without port SSIDs the call is used as written
    assert warnings(station(%{}, node)) == []
    assert warnings(station(%{"node_ssid" => 5}, Map.put(node, "ssid_lo", 5))) == []
  end

  test "a static route through the station itself" do
    route = %{"route" => [%{"dest" => "N0DST", "port" => 0, "via" => ["N0CALL-1"]}]}
    assert [w] = warnings(station(%{"node_ssid" => 0}, %{}, route))
    assert w =~ "[[route]] N0DST: via names N0CALL-1, this station itself"
    other = %{"route" => [%{"dest" => "N0DST", "port" => 0, "via" => ["N0NBR"]}]}
    assert warnings(station(%{"node_ssid" => 0}, %{}, other)) == []
  end

  test "node_ssid without a [node] section says so" do
    map = %{"port" => [%{"type" => "axudp", "node_ssid" => 0}]}
    assert_raise ArgumentError, ~r/no \[node\] section/, fn -> Config.from_map(map) end
  end
end
