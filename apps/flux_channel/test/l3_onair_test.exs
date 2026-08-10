defmodule FluxChannel.L3OnAirTest do
  @moduledoc """
  On-air binding of the L3 router: neighbours exchanging distance-vector tables
  over *real* connected L2 links through a channel, and a relayed CONNECT.
  """
  use ExUnit.Case
  alias FluxChannel.Loopback
  alias FluxCore.L2.Link
  alias FluxCore.L3.{Neighbor, Relay, Router}
  alias FluxCore.L3.Protocol.FlexNet

  defp eventually(_fun, remaining) when remaining <= 0, do: false

  defp eventually(fun, remaining) do
    if fun.() do
      true
    else
      Process.sleep(50)
      eventually(fun, remaining - 50)
    end
  end

  test "two nodes exchange routes over real L2 links and converge" do
    {:ok, ch} = Loopback.start_link()

    # Node A: owns AAA-1; neighbour of BBB-2.
    {:ok, ra} = Router.start_link(locals: ["AAA-1"], advertise_ms: 60_000)

    {:ok, _na} =
      Neighbor.start_link(
        router: ra,
        local: "AAA-1",
        neighbor: "BBB-2",
        cost: 1,
        tx: fn b -> Loopback.tx(ch, :a, b) end,
        on_link: fn link -> Loopback.attach(ch, :a, link) end,
        link_opts: [t1: 500, n2: 8]
      )

    # Node B: owns BBB-2 *and* a service call SVC-1 (not a direct neighbour of A).
    {:ok, rb} = Router.start_link(locals: ["BBB-2", "SVC-1"], advertise_ms: 60_000)

    {:ok, _nb} =
      Neighbor.start_link(
        router: rb,
        local: "BBB-2",
        neighbor: "AAA-1",
        cost: 1,
        tx: fn b -> Loopback.tx(ch, :b, b) end,
        on_link: fn link -> Loopback.attach(ch, :b, link) end,
        link_opts: [t1: 500, n2: 8]
      )

    # A must LEARN SVC-1 (behind B) purely from B's advertisement over the air.
    assert eventually(fn -> match?({:ok, _}, Router.resolve(ra, "SVC-1")) end, 4_000)
    assert {:ok, %{next_hop: "BBB-2", cost: 1}} = Router.resolve(ra, "SVC-1")
    # and B learns A's local
    assert {:ok, %{cost: 1}} = Router.resolve(rb, "AAA-1")
  end

  test "two nodes converge using the bit-exact FlexNet inter-node wire format" do
    {:ok, ch} = Loopback.start_link()

    {:ok, ra} = Router.start_link(locals: ["AAA-1"], advertise_ms: 60_000)

    {:ok, _na} =
      Neighbor.start_link(
        router: ra,
        local: "AAA-1",
        neighbor: "BBB-2",
        cost: 1,
        protocol: FlexNet,
        tx: fn b -> Loopback.tx(ch, :a, b) end,
        on_link: fn link -> Loopback.attach(ch, :a, link) end,
        link_opts: [t1: 500, n2: 8]
      )

    {:ok, rb} = Router.start_link(locals: ["BBB-2", "SVC-1"], advertise_ms: 60_000)

    {:ok, _nb} =
      Neighbor.start_link(
        router: rb,
        local: "BBB-2",
        neighbor: "AAA-1",
        cost: 1,
        protocol: FlexNet,
        tx: fn b -> Loopback.tx(ch, :b, b) end,
        on_link: fn link -> Loopback.attach(ch, :b, link) end,
        link_opts: [t1: 500, n2: 8]
      )

    # SVC-1 (behind B) is learned by A purely from B's FlexNet-format advertisement.
    assert eventually(fn -> match?({:ok, _}, Router.resolve(ra, "SVC-1")) end, 4_000)
    assert {:ok, %{next_hop: "BBB-2"}} = Router.resolve(ra, "SVC-1")
    assert {:ok, _} = Router.resolve(rb, "AAA-1")
  end

  test "cost: :rtt derives the neighbour cost from the link SRTT (100 ms units)" do
    {:ok, ch} = Loopback.start_link()
    {:ok, ra} = Router.start_link(locals: ["AAA-1"], advertise_ms: 60_000)

    {:ok, _na} =
      Neighbor.start_link(
        router: ra,
        local: "AAA-1",
        neighbor: "BBB-2",
        cost: :rtt,
        rtt_sample_ms: 20,
        tx: fn b -> Loopback.tx(ch, :a, b) end,
        on_link: fn link -> Loopback.attach(ch, :a, link) end,
        # no peer answers → SRTT stays at T1 (800 ms) → round(800/100) = 8, not the default 1
        link_opts: [t1: 800, n2: 20]
      )

    assert eventually(fn -> match?({:ok, %{cost: 8}}, Router.resolve(ra, "BBB-2")) end, 2_000)
  end

  test "relay splices two connected links (routed CONNECT)" do
    {:ok, cha} = Loopback.start_link()
    {:ok, chb} = Loopback.start_link()
    me = self()

    # The user, connecting in to the node.
    {:ok, user} =
      Link.start_link(
        local: "USR-1",
        remote: "NODE-1",
        owner: me,
        tx: fn b -> Loopback.tx(cha, :a, b) end,
        t1: 500,
        n2: 8
      )

    :ok = Loopback.attach(cha, :a, user)

    # The destination, reached beyond the node.
    {:ok, dst} =
      Link.start_link(
        local: "DST-1",
        remote: "NODE-1",
        owner: me,
        tx: fn b -> Loopback.tx(chb, :b, b) end,
        t1: 500,
        n2: 8
      )

    :ok = Loopback.attach(chb, :b, dst)

    # The relay owns both node-side links: inbound (from USR-1) + outbound (to DST-1).
    {:ok, _relay} =
      Relay.start_link(
        a: [
          local: "NODE-1",
          remote: "USR-1",
          tx: fn b -> Loopback.tx(cha, :b, b) end,
          on_link: fn l -> Loopback.attach(cha, :b, l) end,
          t1: 500,
          n2: 8
        ],
        b: [
          local: "NODE-1",
          remote: "DST-1",
          tx: fn b -> Loopback.tx(chb, :a, b) end,
          on_link: fn l -> Loopback.attach(chb, :a, l) end,
          t1: 500,
          n2: 8
        ]
      )

    # user connects to the node (inbound); relay connects the outbound at init
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 2_000
    assert_receive {:l2, ^dst, :connected}, 2_000

    # data user -> (relay) -> destination
    Link.send_data(user, "reach DST via the node")
    assert_receive {:l2, ^dst, {:data, "reach DST via the node"}}, 2_000

    # and back
    Link.send_data(dst, "ack from DST")
    assert_receive {:l2, ^user, {:data, "ack from DST"}}, 2_000

    # tearing down one side tears down the other
    Link.disconnect(user)
    assert_receive {:l2, ^dst, {:disconnected, _}}, 2_000
  end
end
