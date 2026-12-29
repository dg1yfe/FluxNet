defmodule FluxChannel.NodeLoopTest do
  @moduledoc """
  Three nodes with port SSIDs whose routes for N0DST point in a circle
  (N0AAA -> N0BBB -> N0CCC -> N0AAA), one radio channel per pair and one for
  the users of N0AAA. Also two nodes routing to each other. One UI frame must
  not go round, and a repeated beacon must still be passed on each time.
  """
  use ExUnit.Case, async: true
  alias FluxChannel.{BusChannel, DigipeaterNode, LoopGuard, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L3.Router
  alias FluxCore.{Reach, StaticRoute}

  # a channel both ends of a pair are on: {end1, end2}, with a listener
  defp medium(test, name) do
    bus = start_supervised!({SharedBus, []}, id: {:bus, name})
    chs = for i <- 1..3, do: start_supervised!({BusChannel, bus: bus}, id: {name, i})
    [a, b, ear] = chs
    :ok = SharedBus.link(bus, BusChannel.ref(a), BusChannel.ref(b))
    :ok = SharedBus.link(bus, BusChannel.ref(a), BusChannel.ref(ear))
    :ok = SharedBus.link(bus, BusChannel.ref(b), BusChannel.ref(ear))

    spawn_link(fn ->
      :ok = BusChannel.monitor(ear, self())
      send(test, {:ready, name})
      monitor(test, name)
    end)

    assert_receive {:ready, ^name}
    {a, b}
  end

  defp monitor(test, name) do
    receive do
      {:ax25_monitor, f} -> send(test, {:wire, name, f})
    end

    monitor(test, name)
  end

  # `ports`: {channel, neighbour or nil}, the port id is the index
  defp start_node(call, ports, extra) do
    neighbors =
      for {{_, nbr}, id} <- Enum.with_index(ports), nbr != nil, into: %{}, do: {nbr, id}

    node = %{
      call: call,
      lo: 0,
      hi: 2,
      ports: Map.new(Enum.with_index(ports), fn {_, id} -> {id, id} end),
      direct: MapSet.new()
    }

    reach = struct!(%Reach{node: node, neighbor_port: neighbors}, extra)
    guard = start_supervised!({LoopGuard, []}, id: {:guard, call})

    all =
      for {{ch, _}, id} <- Enum.with_index(ports), into: %{} do
        {id, %{mod: BusChannel, channel: ch}}
      end

    for {{ch, _}, id} <- Enum.with_index(ports) do
      start_supervised!(
        {DigipeaterNode,
         mod: BusChannel, channel: ch, port_id: id, ports: all, reach: reach, loop_guard: guard},
        id: {:digi, call, id}
      )
    end
  end

  defp static(port, via), do: [routes: [%StaticRoute{call: "N0DST", port: port, via: [via]}]]

  # a learned route for N0DST through `nbr` on `port`
  defp learned(call, nbr, port) do
    router =
      start_supervised!({Router, mode: :connected, own: %{call: call, lo: 0, hi: 2}},
        id: {:router, call}
      )

    :ok = Router.peer_register(router, nbr, port)
    _ = Router.peer_hello(router, nbr, 0)
    :ok = Router.peer_metric(router, nbr, 2)
    :ok = Router.peer_learn(router, nbr, [{"N0DST", 0, 10}])
    assert {:ok, %{next_hop: ^nbr}} = Router.resolve(router, "N0DST")
    [router: router]
  end

  defp ring(routes) do
    test = self()
    {ab, ba} = medium(test, :ab)
    {bc, cb} = medium(test, :bc)
    {ca, ac} = medium(test, :ca)
    {user, au} = medium(test, :users)

    start_node("N0AAA", [{ab, "N0BBB"}, {ac, "N0CCC"}, {au, nil}], routes.("N0AAA", "N0BBB", 0))
    start_node("N0BBB", [{bc, "N0CCC"}, {ba, "N0AAA"}], routes.("N0BBB", "N0CCC", 0))
    start_node("N0CCC", [{ca, "N0AAA"}, {cb, "N0BBB"}], routes.("N0CCC", "N0AAA", 0))
    user
  end

  defp beacon(ch, info, path \\ ["N0AAA"]) do
    f = %{
      Frame.ui(info)
      | src: Address.parse("N0SRC"),
        dest: Address.parse("N0DST"),
        digis: Enum.map(path, &Address.parse/1)
    }

    BusChannel.send_frame(ch, Frame.encode(f))
  end

  # the channels on which copies with `info` went out until it was quiet
  defp copies(info, acc \\ []) do
    assert length(acc) < 100, "the frame is going round"

    receive do
      {:wire, name, %Frame{type: :ui, info: ^info}} when name != :users ->
        copies(info, [name | acc])
    after
      # one listener per channel: their reports can overtake each other
      700 -> Enum.sort(acc)
    end
  end

  for {label, kind} <- [static: :static, learned: :learned] do
    test "a circle of #{label} routes passes a UI frame round once" do
      routes =
        case unquote(kind) do
          :static -> fn _, nbr, port -> static(port, nbr) end
          :learned -> &learned/3
        end

      user = ring(routes)
      beacon(user, "one beacon")
      assert copies("one beacon") == [:ab, :bc, :ca]

      # the same beacon sent again by its source goes the same way again
      for _ <- 1..3 do
        beacon(user, "one beacon")
        assert copies("one beacon") == [:ab, :bc, :ca]
      end
    end
  end

  test "two nodes that route to each other stop after one round trip" do
    test = self()
    {ab, ba} = medium(test, :ab)
    {user, au} = medium(test, :users)
    start_node("N0AAA", [{ab, "N0BBB"}, {au, nil}], static(0, "N0BBB"))
    start_node("N0BBB", [{ba, "N0AAA"}], static(0, "N0AAA"))
    beacon(user, "one beacon")
    assert copies("one beacon") == [:ab, :ab]
    beacon(user, "one beacon")
    assert copies("one beacon") == [:ab, :ab]
  end

  # the first copy this node sees comes from the loop itself, so only its
  # having sent the frame gives it away
  test "a node's own frame handed back to it goes no further" do
    test = self()
    {ab, ba} = medium(test, :ab)
    start_node("N0BBB", [{ba, "N0AAA"}], static(0, "N0AAA"))

    sent = %{
      Frame.ui("own")
      | src: Address.parse("N0BBB-1"),
        dest: Address.parse("N0DST"),
        digis: [Address.parse("N0AAA"), Address.parse("N0BBB")]
    }

    # the node sends it; N0AAA's end hands it back. Nothing more is heard.
    BusChannel.send_frame(ba, Frame.encode(sent))
    assert copies("own") == [:ab]
    back = %{sent | digis: [Address.mark_repeated(hd(sent.digis)), List.last(sent.digis)]}
    BusChannel.send_frame(ab, Frame.encode(back))
    assert copies("own") == [:ab]
  end

  # a sysop on another SSID of the node's call, heard through a digipeater
  test "another SSID of the node's call, not sent by the node, is passed on" do
    test = self()
    {ab, ba} = medium(test, :ab)
    start_node("N0BBB", [{ba, "N0AAA"}], static(0, "N0AAA"))

    f = %{
      Frame.ui("sysop")
      | src: Address.parse("N0BBB-7"),
        dest: Address.parse("N0DST"),
        digis: [Address.mark_repeated(Address.parse("N0DIG")), Address.parse("N0BBB")]
    }

    BusChannel.send_frame(ab, Frame.encode(f))
    assert copies("sysop") == [:ab, :ab]
  end

  # one beacon on two bands, each addressed to the node's SSID for that band
  test "the same text going out on two ports is passed on each" do
    test = self()
    {ab, ba} = medium(test, :ab)
    {cd, dc} = medium(test, :cd)
    start_node("N0BBB", [{ba, nil}, {dc, nil}], [])

    for {ch, hop} <- [{ab, "N0BBB"}, {cd, "N0BBB-1"}] do
      f = %{
        Frame.ui("two bands")
        | src: Address.parse("N0SRC"),
          dest: Address.parse("N0APR"),
          digis: [Address.parse(hop)]
      }

      BusChannel.send_frame(ch, Frame.encode(f))
    end

    assert copies("two bands") == [:ab, :ab, :cd, :cd]
  end

  test "the guard: same way again up to 30 in a window, another way not" do
    guard = start_supervised!({LoopGuard, keep_ms: 400, window_ms: 200}, id: :unit)
    passed = for _ <- 1..40, do: LoopGuard.pass?(guard, :key, :here)
    assert Enum.count(passed, & &1) == 30
    refute LoopGuard.pass?(guard, :key, :there)
    assert LoopGuard.pass?(guard, :other, :there)
    Process.sleep(250)
    assert LoopGuard.pass?(guard, :key, :here)
    Process.sleep(450)
    assert LoopGuard.pass?(guard, :key, :there)
  end
end
