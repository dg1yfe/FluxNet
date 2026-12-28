defmodule FluxCore.L3.PeerRoutesTest do
  use ExUnit.Case, async: true

  alias FluxCore.L3.PeerRoutes

  @own %{call: "N0AAA", lo: 0, hi: 2}

  defp setup_peers do
    PeerRoutes.new(@own, 0)
    |> PeerRoutes.register("N0BBB", 1)
    |> PeerRoutes.register("N0CCC", 2)
    |> PeerRoutes.hello("N0BBB", 2, 0)
    |> PeerRoutes.hello("N0CCC", 0, 0)
    |> PeerRoutes.metric("N0BBB", 8, 0)
    |> PeerRoutes.metric("N0CCC", 3, 0)
  end

  defp entry(state, peer, dest, tick, opts \\ []) do
    state
    |> PeerRoutes.updates(peer, tick, opts)
    |> Map.fetch!(:entries)
    |> Enum.find(fn {call, _, _} -> call == dest end)
  end

  test "raw costs and alternate candidates, tie by registration order, exact before range" do
    state =
      setup_peers()
      |> PeerRoutes.learn("N0CCC", [{"N0DST-1", 4, 20}, {"N0DST-2", 2, 40}], 0)
      |> PeerRoutes.learn("N0BBB", [{"N0DST-1", 3, 20}], 0)

    assert %{next_hop: "N0BBB", cost: 20, max_ssid: 3} = PeerRoutes.resolve(state, "N0DST-3")
    assert %{next_hop: "N0CCC", cost: 40} = PeerRoutes.resolve(state, "N0DST-2")
    refute PeerRoutes.resolve(state, "N0DST-4")

    state = PeerRoutes.learn(state, "N0CCC", [{"N0DST-2", 2, 0}], 1)
    assert %{next_hop: "N0BBB", cost: 20} = PeerRoutes.resolve(state, "N0DST-2")

    state = PeerRoutes.learn(state, "N0BBB", [{"N0DST-1", 3, 0}], 1)
    assert %{next_hop: "N0CCC", cost: 20, max_ssid: 4} = PeerRoutes.resolve(state, "N0DST-3")
    state = PeerRoutes.learn(state, "N0CCC", [{"N0DST-1", 4, 0}], 2)
    refute PeerRoutes.resolve(state, "N0DST-3")
    assert PeerRoutes.destination?(state, "N0DST-3")
  end

  test "reject invalid ranges/calls and own lowest call; out-of-ceiling and zero withdraw" do
    state =
      setup_peers()
      |> PeerRoutes.learn(
        "N0BBB",
        [{"N0AAA", 2, 10}, {"N0DST-2", 1, 10}, {"N0ERR", 16, 9}, {"N0-??", 4, 9}],
        1
      )

    refute PeerRoutes.resolve(state, "N0AAA")
    refute PeerRoutes.resolve(state, "N0DST-2")
    refute PeerRoutes.resolve(state, "N0ERR")

    state = PeerRoutes.learn(state, "N0BBB", [{"N0DST", 0, 3000}], 2)
    assert %{cost: 3000} = PeerRoutes.resolve(state, "N0DST")
    state = PeerRoutes.learn(state, "N0BBB", [{"N0DST", 0, 3001}], 3)
    refute PeerRoutes.resolve(state, "N0DST")
  end

  test "raw cost ceiling tested before one eighth overhead, never reflect to winning peer" do
    state =
      setup_peers()
      |> PeerRoutes.learn("N0BBB", [{"N0DST-1", 3, 20}], 0)
      |> PeerRoutes.set_ceiling("N0CCC", 24, false)

    assert entry(state, "N0CCC", "N0DST-1", 0) == {"N0DST-1", 3, 27}
    refute entry(state, "N0BBB", "N0DST-1", 0)

    state = PeerRoutes.set_ceiling(state, "N0CCC", 23, false)
    refute entry(state, "N0CCC", "N0DST-1", 0)

    state = PeerRoutes.sent(state, "N0CCC", [{"N0DST-1", 3, 27}], 1)
    assert entry(state, "N0CCC", "N0DST-1", 1) == {"N0DST-1", 3, 0}
    state = PeerRoutes.sent(state, "N0CCC", [{"N0DST-1", 3, 0}], 1)
    refute entry(state, "N0CCC", "N0DST-1", 1)
  end

  test "new entry needs usable direct route, no pause/hold and empty backlog" do
    state = setup_peers() |> PeerRoutes.learn("N0BBB", [{"N0DST", 0, 20}], 0)
    refute entry(state, "N0CCC", "N0DST", 0, allow_new: false)
    paused = PeerRoutes.pause(state, "N0CCC", true)
    refute entry(paused, "N0CCC", "N0DST", 0)
    assert entry(PeerRoutes.pause(paused, "N0CCC", false), "N0CCC", "N0DST", 0)

    indirect_peer = PeerRoutes.learn(state, "N0BBB", [{"N0CCC", 0, 2}], 0)
    refute entry(indirect_peer, "N0CCC", "N0DST", 0)

    # Own range is never offered, even if learned from a peer.
    state = PeerRoutes.learn(state, "N0BBB", [{"N0AAA-1", 2, 10}], 1)
    refute entry(state, "N0CCC", "N0AAA-1", 1)
  end

  test "peer's own candidate needs strictly better raw improvement before first offer" do
    state = setup_peers() |> PeerRoutes.learn("N0BBB", [{"N0DST", 0, 20}], 0)
    state = PeerRoutes.learn(state, "N0CCC", [{"N0DST", 0, 30}], 0)
    # raw = 24, floor(5 * raw / 4) = 30
    refute entry(state, "N0CCC", "N0DST", 0)
    state = PeerRoutes.learn(state, "N0CCC", [{"N0DST", 0, 31}], 1)
    assert entry(state, "N0CCC", "N0DST", 1) == {"N0DST", 0, 27}
  end

  test "offer only meaningful improvement; forced refresh, high change and increases can update" do
    state =
      setup_peers()
      |> PeerRoutes.learn("N0BBB", [{"N0DST", 3, 20}], 0)
      |> PeerRoutes.sent("N0CCC", [{"N0DST", 3, 27}], 0)

    refute entry(state, "N0CCC", "N0DST", 0)

    assert entry(PeerRoutes.set_ceiling(state, "N0CCC", 3000, true), "N0CCC", "N0DST", 0) ==
             {"N0DST", 3, 27}

    assert entry(PeerRoutes.learn(state, "N0BBB", [{"N0DST", 2, 20}], 0), "N0CCC", "N0DST", 0) ==
             {"N0DST", 2, 27}

    # floor(5 * raw / 4) == 27 is not enough for improvement.
    equal = PeerRoutes.learn(state, "N0BBB", [{"N0DST", 3, 18}], 1)
    refute entry(equal, "N0CCC", "N0DST", 1)
    improved = PeerRoutes.learn(state, "N0BBB", [{"N0DST", 3, 16}], 1)
    assert entry(improved, "N0CCC", "N0DST", 1) == {"N0DST", 3, 22}

    assert entry(PeerRoutes.learn(state, "N0BBB", [{"N0DST", 3, 24}], 1), "N0CCC", "N0DST", 1) ==
             {"N0DST", 3, 31}
  end

  test "nonzero increase holds new routes/improvements until after deadline; withdrawals can pass" do
    state = setup_peers() |> PeerRoutes.learn("N0BBB", [{"N0DST", 0, 20}], 0)
    state = PeerRoutes.learn(state, "N0BBB", [{"N0DST", 0, 25}], 10)
    refute entry(state, "N0CCC", "N0DST", 660)
    assert entry(state, "N0CCC", "N0DST", 661) == {"N0DST", 0, 32}

    state = PeerRoutes.sent(state, "N0CCC", [{"N0DST", 0, 32}], 661)
    state = PeerRoutes.learn(state, "N0BBB", [{"N0DST", 0, 0}], 700)
    assert entry(state, "N0CCC", "N0DST", 700) == {"N0DST", 0, 0}
    state = PeerRoutes.sent(state, "N0CCC", [{"N0DST", 0, 0}], 700)
    state = PeerRoutes.learn(state, "N0BBB", [{"N0DST", 0, 1}], 701)
    refute entry(state, "N0CCC", "N0DST", 2500)
    assert entry(state, "N0CCC", "N0DST", 2501) == {"N0DST", 0, 5}
  end

  test "reset and removal clear exactly one peer, preserve alternative and active range/port" do
    state =
      setup_peers()
      |> PeerRoutes.learn("N0BBB", [{"N0DST", 0, 20}], 0)
      |> PeerRoutes.learn("N0CCC", [{"N0DST", 0, 27}], 0)

    assert PeerRoutes.peer_port(state, "N0BBB-2") == 1
    assert %{next_hop: "N0BBB"} = PeerRoutes.resolve(state, "N0DST")
    state = PeerRoutes.reset(state, "N0BBB", 1)
    assert nil == PeerRoutes.peer_port(state, "N0BBB-2")
    assert %{next_hop: "N0CCC", cost: 27} = PeerRoutes.resolve(state, "N0DST")
    state = PeerRoutes.remove(state, "N0CCC", 2)
    refute PeerRoutes.resolve(state, "N0DST")
    refute PeerRoutes.resolve(state, "N0CCC")
  end

  test "local ceiling adjusts on nonempty scan, marks all peer notices, capacity refresh flag" do
    state = setup_peers() |> PeerRoutes.scan_done(1201)
    assert state.local_ceiling == 3000
    refute PeerRoutes.ceiling_offer(state, "N0BBB")

    entries =
      for n <- 0..2000, do: {"N0" <> String.pad_leading(Integer.to_string(n), 4, "0"), 0, 100}

    state = PeerRoutes.learn(state, "N0BBB", entries, 1202)
    assert length(PeerRoutes.routes(state)) == 2000
    state = PeerRoutes.scan_done(state, 1502)
    assert state.local_ceiling == 88
    assert PeerRoutes.ceiling_offer(state, "N0BBB") == {88, ?!}
    assert PeerRoutes.ceiling_offer(state, "N0CCC") == {88, ?!}
    state = PeerRoutes.ceiling_sent(state, "N0BBB", 88, ?!)
    refute PeerRoutes.ceiling_offer(state, "N0BBB")
    assert PeerRoutes.ceiling_offer(state, "N0CCC") == {88, ?!}
  end
end
