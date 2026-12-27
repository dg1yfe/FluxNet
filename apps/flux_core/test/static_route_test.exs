defmodule FluxCore.StaticRouteTest do
  use ExUnit.Case, async: true
  alias FluxCore.{Config, Reach, StaticRoute}
  alias FluxCore.L3.Router

  test "station.toml entries: good ones kept, bad ones warned about and skipped" do
    config =
      Config.from_map(%{
        "port" => [%{}, %{"id" => 5}],
        "route" => [
          %{"dest" => "dl1xyz", "port" => 5, "via" => ["db0abc-0"]},
          %{"dest" => "DL2XYZ-3", "port" => 0},
          %{"dest" => "not a call", "port" => 0},
          %{"dest" => "DL3XYZ", "port" => 1},
          %{"dest" => "DL4XYZ", "port" => 0, "via" => "DB0ABC"},
          "junk"
        ]
      })

    assert [
             %StaticRoute{call: "DL1XYZ", ssid: nil, port: 5, via: ["DB0ABC"]},
             %StaticRoute{call: "DL2XYZ", ssid: 3, port: 0, via: []}
           ] = config.routes

    assert length(config.route_warnings) == 4
    assert {[], [_]} = StaticRoute.parse(%{"dest" => "DL1XYZ"}, [0])
  end

  test "lookup: all SSIDs or one, ahead of the routing table" do
    {routes, []} =
      StaticRoute.parse(
        [%{"dest" => "DL1XYZ", "port" => 1}, %{"dest" => "DL1XYZ-2", "port" => 2}],
        [1, 2]
      )

    {:ok, router} = Router.start_link(advertise_ms: 60_000)
    :ok = Router.add_neighbor(router, "DL1XYZ-7", cost: 1)
    :ok = Router.add_neighbor(router, "DL9ABC", cost: 1)
    reach = %Reach{routes: routes, router: router, neighbor_port: %{"DL9ABC" => 3}}

    assert {:ok, %{port: 1, source: :static}} = Reach.locate(reach, "DL1XYZ-7")
    assert {:ok, %{port: 2, source: :static}} = Reach.locate(reach, "DL1XYZ-2")
    assert {:ok, %{port: 3, via: [], source: :route}} = Reach.locate(reach, "DL9ABC")
    assert :unknown = Reach.locate(reach, "DL0NONE")
    # static routes are not in the routing table, so never advertised
    refute Enum.any?(Router.routes(router), &(&1.dest == "DL1XYZ"))
  end
end
