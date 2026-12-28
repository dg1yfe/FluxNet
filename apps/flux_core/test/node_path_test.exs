defmodule FluxCore.NodePathTest do
  use ExUnit.Case, async: true

  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L3.Router
  alias FluxCore.{NodePath, PortHeard, Reach, StaticRoute}

  setup do
    {:ok, router} = Router.start_link(advertise_ms: 60_000)
    {:ok, heard} = PortHeard.start_link([])

    reach = %Reach{
      heard: heard,
      router: router,
      node: %{
        call: "N0NOD",
        lo: 0,
        hi: 3,
        ports: %{0 => 0, 1 => 1, 2 => 2, 3 => nil},
        direct: MapSet.new()
      },
      neighbor_port: %{"N0NBR" => 2}
    }

    %{reach: reach, router: router, heard: heard}
  end

  defp frame(src, dest, path) do
    %{
      Frame.ui(<<0, 255>>, 0xCC)
      | src: Address.parse(src),
        dest: Address.parse(dest),
        digis: addresses(path)
    }
  end

  defp addresses(path) do
    Enum.map(path, fn
      {call, repeated} -> %{Address.parse(call) | command: repeated}
      call -> Address.parse(call)
    end)
  end

  defp path(%Frame{digis: digis}), do: path(digis)

  defp path(digis), do: Enum.map(digis, &{Address.to_string(&1), Address.repeated?(&1)})

  defp routable(reach, destination, via \\ "N0NBR") do
    Router.add_neighbor(reach.router, via)
    Router.learn(reach.router, via, [destination])
  end

  test "only our next hop in the configured range selects node forwarding", %{reach: r} do
    for digis <- [[], ["WIDE1", "N0NOD"], ["N0NOD-4"], [{"N0NOD", true}]] do
      assert NodePath.forward(r, 1, frame("N0USR", "N0DST", digis)) == :ignore
    end

    assert NodePath.forward(%{r | node: nil}, 1, frame("N0USR", "N0DST", ["N0NOD"])) == :ignore
  end

  test "unheard stations use addressed SSID and rewrite our SSID to input port", %{reach: r} do
    input = frame("N0USR", "N0DST", ["N0NOD"])
    assert {:ok, 0, out} = NodePath.forward(r, 1, input)
    assert path(out) == [{"N0NOD-1", true}]
    assert %{out | digis: input.digis} == input

    assert {:ok, 1, out} = NodePath.forward(r, 1, frame("N0USR", "N0DST", ["N0NOD-1"]))
    assert path(out) == [{"N0NOD-1", true}]
    assert :drop = NodePath.forward(r, 1, frame("N0USR", "N0DST", ["N0NOD-3"]))

    duplicate_ssid = %{r | node: %{r.node | ports: Map.put(r.node.ports, 3, 0)}}
    assert {:ok, 0, _} = NodePath.forward(duplicate_ssid, 1, input)
  end

  test "input needs port SSID unless the transmitter is a neighbour or directly heard in mode y",
       %{reach: r} do
    input = frame("N0USR", "N0DST", ["N0NOD"])
    assert :drop = NodePath.forward(r, 3, input)
    direct = %{r | node: %{r.node | direct: MapSet.new([3])}}
    assert {:ok, 0, out} = NodePath.forward(direct, 3, input)
    assert path(out) == [{"N0NOD", true}]

    via = frame("N0USR", "N0DST", [{"N0DIG", true}, "N0NOD"])
    assert :drop = NodePath.forward(direct, 3, via)

    neighbor = %{r | neighbor_port: %{"N0NBR" => 3}}
    assert {:ok, 0, _} = NodePath.forward(neighbor, 3, frame("N0NBR", "N0DST", ["N0NOD"]))

    assert {:ok, 0, _} =
             NodePath.forward(neighbor, 3, frame("N0USR", "N0DST", [{"N0NBR", true}, "N0NOD"]))

    assert :ignore = NodePath.forward(neighbor, 3, frame("N0USR", "N0DST", ["N0NBR", "N0NOD"]))
  end

  test "a routed previous station cannot enter from a non-neighbour port", %{reach: r} do
    routable(r, {"N0RTE-1", 3, 1})
    assert :drop = NodePath.forward(r, 1, frame("N0RTE-2", "N0DST", ["N0NOD"]))
    assert :drop = NodePath.forward(r, 1, frame("N0USR", "N0DST", [{"N0RTE-3", true}, "N0NOD"]))
    assert :drop = NodePath.forward(r, 1, frame("N0NBR", "N0DST", ["N0NOD"]))
    assert {:ok, 0, _} = NodePath.forward(r, 2, frame("N0NBR", "N0DST", ["N0NOD"]))
  end

  test "route range wins over heard and inserts the next neighbour", %{reach: r, heard: heard} do
    routable(r, {"N0RTE-1", 3, 10})
    PortHeard.record(heard, 0, frame("N0RTE-2", "N0USR", []))
    input = frame("N0USR", "N0RTE-2", ["N0NOD"])
    assert {:ok, 2, out} = NodePath.forward(r, 1, input)
    assert path(out) == [{"N0NOD-1", true}, {"N0NBR", false}]
    assert {:ok, 2, out} = NodePath.forward(r, 1, frame("N0USR", "N0NBR", ["N0NOD"]))
    assert path(out) == [{"N0NOD-1", true}]

    full_path = ["N0NOD", "N0RTE-2"] ++ List.duplicate("N0DIG", 6)
    assert :drop = NodePath.forward(r, 1, frame("N0USR", "N0DST", full_path))
  end

  test "configured neighbour chain inserts all intermediate hops with range match", %{reach: r} do
    r = %{
      r
      | neighbor_paths: %{
          "N0NBR-1" => %{port: 2, via: ["N0MID"], hi: 3},
          "N0MID" => %{port: 2, via: ["N0UP"], hi: nil}
        }
    }

    assert {:ok, 2, out} = NodePath.forward(r, 1, frame("N0USR", "N0NBR-2", ["N0NOD"]))
    assert path(out) == [{"N0NOD-1", true}, {"N0UP", false}, {"N0MID", false}]

    cycle = %{
      r
      | neighbor_paths: Map.put(r.neighbor_paths, "N0UP", %{port: 2, via: ["N0MID"], hi: nil})
    }

    assert :drop = NodePath.forward(cycle, 1, frame("N0USR", "N0NBR-2", ["N0NOD"]))
  end

  test "numeric next digipeater selects its port even without SSID and is removed", %{reach: r} do
    assert {:ok, 3, out} =
             NodePath.forward(r, 1, frame("N0USR", "N0DST", ["N0NOD", "3", "N0DIG"]))

    assert path(out) == [{"N0NOD-1", true}, {"N0DIG", false}]
    assert :drop = NodePath.forward(r, 1, frame("N0USR", "N0DST", ["N0NOD", "15"]))
    assert {:ok, 0, _} = NodePath.forward(r, 1, frame("N0USR", "3", ["N0NOD"]))
  end

  test "heard lookup prefers exact SSID then most recent other, discarding unassigned ports", %{
    reach: r,
    heard: heard
  } do
    for {port, call} <- [{1, "N0DST-1"}, {2, "N0DST-2"}] do
      PortHeard.record(heard, port, frame(call, "N0USR", []))
    end

    assert {:ok, 1, _} = NodePath.forward(r, 0, frame("N0USR", "N0DST-1", ["N0NOD"]))
    assert {:ok, 2, _} = NodePath.forward(r, 0, frame("N0USR", "N0DST-3", ["N0NOD"]))
    PortHeard.record(heard, 3, frame("N0DST-1", "N0USR", []))
    assert {:ok, 0, _} = NodePath.forward(r, 1, frame("N0USR", "N0DST-1", ["N0NOD"]))
    assert {:ok, 0, _} = NodePath.forward(r, 1, frame("N0USR", "N0DST-3", ["N0NOD"]))
  end

  test "unassigned addressed SSID routes its own hop before pending heard hit", %{
    reach: r,
    heard: heard
  } do
    routable(r, {"N0NOD-2", 3, 1})
    PortHeard.record(heard, 1, frame("N0DST", "N0USR", []))
    assert {:ok, 2, out} = NodePath.forward(r, 0, frame("N0USR", "N0DST", ["N0NOD-3"]))
    assert path(out) == [{"N0NOD", true}, {"N0NBR", false}, {"N0NOD-3", false}]
    assert {:ok, 1, _} = NodePath.forward(r, 0, frame("N0USR", "N0DST", ["N0NOD-2"]))
  end

  test "search UI with poll and two digipeaters skips heard lookup", %{reach: r, heard: heard} do
    PortHeard.record(heard, 2, frame("N0DIG", "N0USR", []))
    f = %{frame("N0USR", "N0DST", ["N0NOD-1", "N0DIG"]) | pf: true, info: "FlexNet-Search"}
    assert {:ok, 1, _} = NodePath.forward(r, 0, f)
    assert {:ok, 2, _} = NodePath.forward(r, 0, %{f | pf: false})
  end

  test "locally generated FIND uses port zero SSID even when caller came from another port", %{
    reach: r
  } do
    input = %{
      frame("N0NOD-2", "N0DST", [{"N0USR", true}, "N0NOD-2", "N0NBR"])
      | pf: true,
        info: "FlexNet-Search",
        pid: 0xF0
    }

    assert {:ok, 2, out} = NodePath.search(r, input)
    assert path(out) == [{"N0USR", true}, {"N0NOD", true}, {"N0NBR", false}]
    no_zero_port = %{r | node: %{r.node | ports: Map.delete(r.node.ports, 0)}}
    assert {:ok, 2, out} = NodePath.search(no_zero_port, input)
    assert path(out) == [{"N0USR", true}, {"N0NOD", true}, {"N0NBR", false}]

    Router.add_local(r.router, "N0NOD")
    assert {:ok, 2, out} = NodePath.search(r, %{input | src: Address.parse("N0NOD")})
    assert path(out) == [{"N0USR", true}, {"N0NOD", true}, {"N0NBR", false}]
  end

  test "oversize information and noncontiguous repeated bits are dropped", %{reach: r} do
    input = frame("N0USR", "N0DST", ["N0NOD"])
    assert {:ok, 0, _} = NodePath.forward(r, 1, %{input | info: :binary.copy(<<0>>, 300)})
    assert :drop = NodePath.forward(r, 1, %{input | info: :binary.copy(<<0>>, 301)})
    assert :drop = NodePath.forward(r, 1, frame("N0USR", "N0DST", ["N0NOD", {"N0DIG", true}]))
  end

  test "only an own-destination DM with exactly two hops left is a local FIND reply", %{reach: r} do
    dm = %{frame("N0DST", "N0NOD-2", [{"N0NBR", true}, "N0NOD", "N0USR"]) | type: :dm}
    assert NodePath.find_reply?(r, dm)
    refute NodePath.find_reply?(r, %{dm | type: :ua})
    refute NodePath.find_reply?(r, %{dm | dest: Address.parse("N0XXX")})
    refute NodePath.find_reply?(r, %{dm | digis: dm.digis ++ addresses(["N0DIG"])})
  end

  test "remove repeated digipeaters only while predecessor is neighbour or routed", %{reach: r} do
    routable(r, {"N0RTE", 1})
    f = frame("N0USR", "N0DST", [{"N0RTE", true}, {"N0DIG", true}, {"N0NBR", true}, "N0NOD"])
    assert {:ok, 0, out} = NodePath.forward(r, 2, f)
    assert path(out) == [{"N0RTE", true}, {"N0DIG", true}, {"N0NBR", true}, {"N0NOD-2", true}]

    f = frame("N0USR", "N0DST", [{"N0RTE", true}, {"N0NBR", true}, "N0NOD"])
    assert {:ok, 0, out} = NodePath.forward(r, 2, f)
    assert path(out) == [{"N0RTE", true}, {"N0NOD-2", true}]
  end

  test "SABM to the same neighbour link is dropped, UI and ordinary same port sessions are allowed",
       %{reach: r} do
    routable(r, {"N0DST", 1})
    input = frame("N0NBR", "N0DST", ["N0NOD"])
    assert {:ok, 2, _} = NodePath.forward(r, 2, input)
    assert :drop = NodePath.forward(r, 2, %{input | type: :sabm})

    input = frame("N0USR", "N0XXX", ["N0NOD-2"])
    assert {:ok, 2, _} = NodePath.forward(r, 2, %{input | type: :sabm})
  end

  test "command session routes from caller and preserves repeated path", %{reach: r} do
    routable(r, {"N0RTE", 1})
    incoming = addresses([{"N0DIG", true}])
    assert {:ok, 2, digis} = NodePath.connect(r, 1, "N0USR", "N0NOD-2", incoming, "N0RTE")
    assert path(digis) == [{"N0DIG", true}, {"N0NOD-1", true}, {"N0NBR", false}]

    assert {:ok, 2, digis} = NodePath.connect(r, 1, "N0USR", "N0NOD-2", incoming, "N0DST")
    assert path(digis) == [{"N0DIG", true}, {"N0NOD-1", true}]

    no_ssid = %{r | node: %{r.node | ports: Map.put(r.node.ports, 2, nil)}}
    assert :drop = NodePath.connect(no_ssid, 1, "N0USR", "N0NOD-2", incoming, "N0DST")

    assert {:ok, 2, digis} =
             NodePath.connect(r, 1, "N0USR", "N0NOD", incoming, "N0DST", ["N0RTE"])

    assert path(digis) == [{"N0DIG", true}, {"N0NOD-1", true}, {"N0NBR", false}, {"N0RTE", false}]
  end

  test "explicit static routes retain priority over learned routes", %{reach: r} do
    routable(r, {"N0DST", 1})
    r = %{r | routes: [%StaticRoute{call: "N0DST", port: 0, via: ["N0DIG"]}]}
    assert {:ok, 0, out} = NodePath.forward(r, 1, frame("N0USR", "N0DST", ["N0NOD"]))
    assert path(out) == [{"N0NOD-1", true}, {"N0DIG", false}]
  end

  test "active discovered peer range has a physical port even without a configured neighbour", %{
    reach: r
  } do
    {:ok, router} = Router.start_link(mode: :connected, own: %{call: "N0NOD", lo: 0, hi: 3})
    r = %{r | router: router, neighbor_port: %{}}
    :ok = Router.peer_register(router, "N0NEW-1", 3)
    Router.peer_hello(router, "N0NEW-1", 3)
    :ok = Router.peer_metric(router, "N0NEW-1", 4)
    :ok = Router.peer_learn(router, "N0NEW-1", [{"N0DST", 0, 10}])

    assert {:ok, 3, out} = NodePath.forward(r, 1, frame("N0USR", "N0DST", ["N0NOD"]))
    assert path(out) == [{"N0NOD-1", true}, {"N0NEW-1", false}]
    assert {:ok, 3, out} = NodePath.forward(r, 1, frame("N0USR", "N0NEW-2", ["N0NOD"]))
    assert path(out) == [{"N0NOD-1", true}]
    assert {:ok, 0, _} = NodePath.forward(r, 3, frame("N0NEW-3", "N0OTH", ["N0NOD"]))
    :ok = Router.peer_reset(router, "N0NEW-1")
    assert :drop = NodePath.forward(r, 3, frame("N0NEW-3", "N0OTH", ["N0NOD"]))
  end
end
