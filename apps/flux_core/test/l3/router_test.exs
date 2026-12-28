defmodule FluxCore.L3.RouterTest do
  use ExUnit.Case, async: true
  alias FluxCore.L3.Router

  # Advertise `n` rounds across all routers (deterministic — casts are FIFO, so a
  # peer processes queued `learn`s before its next synchronous `advertise_now`).
  defp rounds(routers, n),
    do: Enum.each(1..n, fn _ -> Enum.each(routers, &Router.advertise_now/1) end)

  defp line_topology do
    {:ok, a} = Router.start_link(locals: ["AAA"], advertise_ms: 60_000)
    {:ok, b} = Router.start_link(locals: ["BBB"], advertise_ms: 60_000)
    {:ok, c} = Router.start_link(locals: ["CCC"], advertise_ms: 60_000)

    # A <-> B <-> C  (A and C are NOT neighbours)
    Router.add_neighbor(a, "BBB", cost: 1, send: fn adv -> Router.learn(b, "AAA", adv) end)
    Router.add_neighbor(b, "AAA", cost: 1, send: fn adv -> Router.learn(a, "BBB", adv) end)
    Router.add_neighbor(b, "CCC", cost: 1, send: fn adv -> Router.learn(c, "BBB", adv) end)
    Router.add_neighbor(c, "BBB", cost: 1, send: fn adv -> Router.learn(b, "CCC", adv) end)
    {a, b, c}
  end

  test "converges on multi-hop routes with correct accumulated cost" do
    {a, b, c} = line_topology()
    rounds([c, b, a], 5)

    # A reaches C only via B, cost 2 (two hops of cost 1)
    assert {:ok, %{next_hop: "BBB", cost: 2}} = Router.resolve(a, "CCC")
    assert {:ok, %{next_hop: "BBB", cost: 2}} = Router.resolve(c, "AAA")
    # direct neighbour resolves directly
    assert {:ok, %{next_hop: "BBB", cost: 1}} = Router.resolve(a, "BBB")
    # our own local
    assert {:ok, %{next_hop: :local, cost: 0}} = Router.resolve(a, "AAA")
    # unknown destination
    assert :no_route = Router.resolve(a, "ZZZ")
  end

  test "split-horizon keeps the multi-hop cost stable (no count-to-infinity)" do
    {a, b, c} = line_topology()
    rounds([c, b, a], 20)
    assert {:ok, %{cost: 2}} = Router.resolve(a, "CCC")
  end

  test "routes age out when a neighbour goes silent; locals survive" do
    {:ok, a} = Router.start_link(locals: ["AAA"], ttl: 60, advertise_ms: 60_000)
    Router.add_neighbor(a, "BBB", cost: 1, send: fn _ -> :ok end)
    Router.learn(a, "BBB", [{"CCC", 0}])

    assert {:ok, _} = Router.resolve(a, "CCC")

    Process.sleep(120)
    Router.age_now(a)

    assert :no_route = Router.resolve(a, "CCC")
    assert {:ok, %{next_hop: :local}} = Router.resolve(a, "AAA")
  end

  test "advertisements from an unknown neighbour are ignored" do
    {:ok, a} = Router.start_link(locals: ["AAA"], advertise_ms: 60_000)
    Router.learn(a, "NOPE", [{"CCC", 0}])
    assert :no_route = Router.resolve(a, "CCC")
  end

  test "set_neighbor_cost re-costs the direct route; unknown neighbour reported" do
    {:ok, a} = Router.start_link(locals: ["AAA"], advertise_ms: 60_000)
    Router.add_neighbor(a, "BBB", cost: 1, send: fn _ -> :ok end)
    assert {:ok, %{cost: 1}} = Router.resolve(a, "BBB")

    assert :ok = Router.set_neighbor_cost(a, "BBB", 7)
    assert {:ok, %{next_hop: "BBB", cost: 7}} = Router.resolve(a, "BBB")

    assert :no_neighbor = Router.set_neighbor_cost(a, "ZZZ", 3)
  end

  test "connected router keeps peer alternatives and negotiated SSID ranges without aging" do
    {:ok, router} =
      Router.start_link(mode: :connected, own: %{call: "N0ME", lo: 0, hi: 3}, ttl: 0)

    :ok = Router.peer_register(router, "N0AAA", 0)
    :ok = Router.peer_register(router, "N0BBB", 1)
    assert nil == Router.peer_port(router, "N0AAA-2")
    assert 3000 == Router.peer_hello(router, "N0AAA", 2)
    assert 3000 == Router.peer_hello(router, "N0BBB", 1)
    :ok = Router.peer_metric(router, "N0AAA", 3)
    :ok = Router.peer_metric(router, "N0BBB", 4)
    :ok = Router.peer_learn(router, "N0AAA", [{"N0DST-1", 3, 10}])
    :ok = Router.peer_learn(router, "N0BBB", [{"N0DST-1", 3, 20}])
    assert Router.peer_port(router, "N0AAA-2") == 0
    assert Router.peer_address(router, "N0AAA-2") == "N0AAA"
    assert {:ok, %{next_hop: "N0AAA", cost: 10}} = Router.resolve(router, "N0DST-2")
    Router.age_now(router)
    assert {:ok, _} = Router.resolve(router, "N0DST-2")
    :ok = Router.peer_reset(router, "N0AAA")
    assert {:ok, %{next_hop: "N0BBB", cost: 20}} = Router.resolve(router, "N0DST-2")
    :ok = Router.peer_remove(router, "N0BBB")
    assert :no_route = Router.resolve(router, "N0DST-2")
    assert Router.destination?(router, "N0DST-2")
    assert Router.peer_port(router, "N0BBB-1") == nil
  end
end
