defmodule FluxCore.L3.RouteTableTest do
  use ExUnit.Case, async: true
  alias FluxCore.L3.{Route, RouteTable}

  test "put_local: cost 0, next_hop :local" do
    t = RouteTable.new() |> RouteTable.put_local("N0AAA-1", 0)
    assert %Route{next_hop: :local, cost: 0} = RouteTable.best(t, "N0AAA-1")
  end

  test "learn adds link_cost + advertised cost, via the neighbour" do
    t = RouteTable.learn(RouteTable.new(), "BBB", [{"CCC", 2}], 3, 100)
    assert %Route{dest: "CCC", next_hop: "BBB", cost: 5} = RouteTable.best(t, "CCC")
  end

  test "cheaper path wins; a costlier alternative is ignored" do
    t =
      RouteTable.new()
      |> RouteTable.learn("BBB", [{"CCC", 1}], 1, 0)
      |> RouteTable.learn("DDD", [{"CCC", 1}], 5, 0)

    assert %Route{next_hop: "BBB", cost: 2} = RouteTable.best(t, "CCC")
  end

  test "update from the current next hop even if its cost rose" do
    t =
      RouteTable.new()
      |> RouteTable.learn("BBB", [{"CCC", 1}], 1, 0)
      |> RouteTable.learn("BBB", [{"CCC", 9}], 1, 1)

    assert %Route{next_hop: "BBB", cost: 10} = RouteTable.best(t, "CCC")
  end

  test "a local destination is never overridden by a learned route" do
    t =
      RouteTable.new()
      |> RouteTable.put_local("CCC", 0)
      |> RouteTable.learn("BBB", [{"CCC", 0}], 1, 5)

    assert %Route{next_hop: :local, cost: 0} = RouteTable.best(t, "CCC")
  end

  test "advertise applies split-horizon" do
    t =
      RouteTable.new()
      |> RouteTable.put_local("AAA", 0)
      |> RouteTable.learn("BBB", [{"CCC", 0}], 1, 0)

    adv = t |> RouteTable.advertise("BBB") |> Map.new()
    assert Map.has_key?(adv, "AAA")
    refute Map.has_key?(adv, "CCC")
  end

  test "expire drops stale learned routes but keeps locals" do
    t =
      RouteTable.new()
      |> RouteTable.put_local("AAA", 0)
      |> RouteTable.learn("BBB", [{"CCC", 0}], 1, 0)

    t2 = RouteTable.expire(t, 100, 1_000)
    assert RouteTable.best(t2, "AAA")
    refute RouteTable.best(t2, "CCC")
  end

  test "routes at/above the infinity threshold are unreachable" do
    t = RouteTable.learn(RouteTable.new(), "BBB", [{"CCC", RouteTable.infinity()}], 1, 0)
    refute RouteTable.best(t, "CCC")
  end

  test "exact destination wins over a range; otherwise select the best containing range" do
    t =
      RouteTable.new()
      |> RouteTable.learn("N0AAA", [{"N0DST-1", 4, 1}], 1, 0)
      |> RouteTable.learn("N0BBB", [{"N0DST-2", 100}], 1, 0)
      |> RouteTable.learn("N0CCC", [{"N0DST-3", 5, 0}], 1, 0)

    assert %Route{next_hop: "N0BBB"} = RouteTable.best(t, "N0DST-2")
    assert %Route{next_hop: "N0CCC"} = RouteTable.best(t, "N0DST-4")
    assert %Route{next_hop: "N0AAA"} = RouteTable.best(t, "N0DST-1")
    assert nil == RouteTable.best(t, "N0DST-6")
    assert nil == RouteTable.best(t, "N0DST")
  end

  test "range aware advertisements retain both SSIDs and split horizon" do
    t =
      RouteTable.new()
      |> RouteTable.put_local("N0ME", 0)
      |> RouteTable.learn("N0AAA", [{"N0DST-1", 4, 1}], 1, 0)

    assert Enum.sort(RouteTable.advertise(t, "N0BBB", true)) ==
             [{"N0DST-1", 4, 2}, {"N0ME", 0, 0}]

    assert RouteTable.advertise(t, "N0AAA", true) == [{"N0ME", 0, 0}]
    assert Enum.sort(RouteTable.advertise(t, "N0BBB")) == [{"N0DST-1", 2}, {"N0ME", 0}]
  end
end
