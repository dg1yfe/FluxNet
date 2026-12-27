defmodule FluxNode.OnwardTest do
  @moduledoc """
  The node's onward connects: whose callsign they carry, how the answers find
  their way back, and which port a target is looked for on.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, DigipeaterNode, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Router
  alias FluxCore.StaticRoute

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_onward_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, router} = Router.start_link(advertise_ms: 60_000)
    %{dir: dir, router: router}
  end

  # One "port": its own medium with a node channel and a far-end channel.
  defp medium do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, far_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(node_ch), BusChannel.ref(far_ch))
    {node_ch, far_ch}
  end

  defp start_node(ctx, node_chs, extra \\ []) do
    channels =
      for {ch, id} <- Enum.with_index(node_chs),
          do: %{port_id: id, mod: BusChannel, channel: ch}

    opts =
      [
        channels: channels,
        router: ctx.router,
        node_call: "NODE",
        ssid_lo: 1,
        ssid_hi: 2,
        mheard_opts: [dir: ctx.dir],
        link_opts: [t1: 500, n2: 8]
      ] ++ extra

    start_supervised!({FluxNode, opts})
  end

  defp station(ch, local, remote) do
    {:ok, link} =
      Link.start_link(
        local: local,
        remote: remote,
        owner: self(),
        tx: fn b -> BusChannel.send_frame(ch, b) end,
        t1: 500,
        n2: 8
      )

    :ok = BusChannel.attach(ch, local, remote, link)
    link
  end

  # connect `call` to the node over `ch` and wait for the banner
  defp login(ch, call, node \\ "NODE-1") do
    user = station(ch, call, node)
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 2_000
    await_data(user, "FluxNet node")
    user
  end

  defp await_data(link, substr) do
    receive do
      {:l2, ^link, {:data, d}} ->
        if d =~ substr, do: d, else: await_data(link, substr)
    after
      2_000 -> flunk("no data on #{inspect(link)} matching #{inspect(substr)}")
    end
  end

  # every frame heard so far on the monitored channel
  defp heard(acc \\ []) do
    receive do
      {:ax25_monitor, %Frame{} = f} -> heard([f | acc])
    after
      300 -> Enum.reverse(acc)
    end
  end

  defp path(%Frame{digis: digis}),
    do: Enum.map(digis, &{Address.to_string(&1), Address.repeated?(&1)})

  test "the onward connect carries the user's call, via the node; data flows both ways", ctx do
    {node_ch, far_ch} = medium()
    :ok = Router.add_neighbor(ctx.router, "DEST-1", cost: 1)
    start_node(ctx, [node_ch])
    # a digipeater with the node's call on the same port must keep its hands off
    {:ok, _} = DigipeaterNode.start_link(mod: BusChannel, channel: node_ch, mycall: "NODE-1")

    user = login(far_ch, "USR-7")
    dest = station(far_ch, "DEST-1", "USR-7")
    :ok = BusChannel.monitor(far_ch, self())

    Link.send_data(user, "C DEST-1\r")
    assert_receive {:l2, ^dest, :connected}, 2_000
    await_data(user, "connected to DEST-1")
    Link.send_data(user, "hello\r")
    await_data(dest, "hello")
    Link.send_data(dest, "73 back\r")
    await_data(user, "73 back")

    frames = heard()
    onward = Enum.filter(frames, &(Address.to_string(&1.dest) == "DEST-1"))
    assert onward != []

    for f <- onward do
      assert Address.to_string(f.src) == "USR-7"
      assert path(f) == [{"NODE-1", true}]
    end

    # nothing from DEST-1 comes back out of the node's port
    assert Enum.all?(frames, &(Address.to_string(&1.src) != "DEST-1"))
  end

  test "a routing neighbour is named as the next digipeater", ctx do
    {node_ch, far_ch} = medium()
    :ok = Router.add_neighbor(ctx.router, "NBR-1", cost: 1)
    Router.learn(ctx.router, "NBR-1", [{"FAR-3", 5}])
    start_node(ctx, [node_ch])

    user = login(far_ch, "USR-7")
    :ok = BusChannel.monitor(far_ch, self())
    Link.send_data(user, "C FAR-3\r")
    await_data(user, "trying FAR-3")

    sabm = Enum.find(heard(), &(&1.type == :sabm))
    assert Address.to_string(sabm.src) == "USR-7"
    assert path(sabm) == [{"NODE-1", true}, {"NBR-1", false}]
  end

  test "two users may call the same target; the same user only once", ctx do
    {node0, far0} = medium()
    {node1, far1} = medium()
    {node2, far2} = medium()
    :ok = Router.add_neighbor(ctx.router, "DEST-1", cost: 1)
    start_node(ctx, [node0, node1, node2], neighbor_port: %{"DEST-1" => 2})

    a = login(far0, "USR-1")
    b = login(far0, "USR-2")
    # the same call again, on another port and another SSID of the node
    again = login(far1, "USR-1", "NODE-2")

    dest_a = station(far2, "DEST-1", "USR-1")
    dest_b = station(far2, "DEST-1", "USR-2")

    Link.send_data(a, "C DEST-1\r")
    assert_receive {:l2, ^dest_a, :connected}, 2_000
    await_data(a, "connected to DEST-1")
    Link.send_data(b, "C DEST-1\r")
    assert_receive {:l2, ^dest_b, :connected}, 2_000
    await_data(b, "connected to DEST-1")

    Link.send_data(again, "C DEST-1\r")
    await_data(again, "can't connect twice")

    # the first connection is untouched
    Link.send_data(dest_a, "still here\r")
    await_data(a, "still here")

    # once it is over, the same user may call again
    Link.disconnect(dest_a)
    await_data(a, "disconnected from DEST-1")
    Link.send_data(again, "C DEST-1\r")
    await_data(again, "trying DEST-1")
  end

  # a UI frame from `from`, as heard on the far side of a port
  defp beacon(ch, from, digis \\ []) do
    digis = Enum.map(digis, fn {call, passed} -> %{Address.parse(call) | command: passed} end)

    f = %{
      Frame.ui("beacon")
      | dest: Address.parse("BEACON"),
        src: Address.parse(from),
        digis: digis
    }

    :ok = BusChannel.send_frame(ch, Frame.encode(f))
    Process.sleep(50)
  end

  test "a station only heard is called on the port it was heard on", ctx do
    {node0, far0} = medium()
    {node1, far1} = medium()
    start_node(ctx, [node0, node1])
    user = login(far0, "USR-7")
    dest = station(far1, "HRD-2", "USR-7")
    beacon(far1, "HRD-2")

    Link.send_data(user, "C HRD-2\r")
    assert_receive {:l2, ^dest, :connected}, 2_000
    await_data(user, "connected to HRD-2")
  end

  test "heard through a digipeater only is not reachable; `via` finds the digi's port", ctx do
    {node0, far0} = medium()
    {node1, far1} = medium()
    start_node(ctx, [node0, node1])
    user = login(far0, "USR-7")
    beacon(far1, "HID-2", [{"DIGI-1", true}])

    Link.send_data(user, "C HID-2\r")
    await_data(user, "no route to HID-2")
    Link.send_data(user, "C HID-2 via NOONE\r")
    await_data(user, "no route to NOONE")

    :ok = BusChannel.monitor(far1, self())
    Link.send_data(user, "C HID-2 v DIGI-1\r")
    await_data(user, "trying HID-2")
    sabm = Enum.find(heard(), &(&1.type == :sabm))
    assert Address.to_string(sabm.src) == "USR-7"
    assert path(sabm) == [{"NODE-1", true}, {"DIGI-1", false}]
  end

  test "an invalid callsign is refused, not fatal", ctx do
    {node0, far0} = medium()
    start_node(ctx, [node0])
    user = login(far0, "USR-7")
    Link.send_data(user, "C FOO-99\r")
    await_data(user, "invalid callsign FOO-99")
    Link.send_data(user, "I\r")
    await_data(user, "uptime")
  end

  test "FIND asks each neighbour on that neighbour's own port", ctx do
    {node0, far0} = medium()
    {node1, far1} = medium()
    {node2, far2} = medium()
    :ok = Router.add_neighbor(ctx.router, "NBR-1", cost: 1)
    :ok = Router.add_neighbor(ctx.router, "NBR-2", cost: 1)

    start_node(ctx, [node0, node1, node2],
      neighbor_port: %{"NBR-1" => 1, "NBR-2" => 2},
      search_neighbors: ["NBR-1", "nbr-2"]
    )

    user = login(far0, "USR-7")
    for ch <- [far0, far1, far2], do: :ok = BusChannel.monitor(ch, self())
    Link.send_data(user, "FIND ZZ9ZZZ\r")
    await_data(user, "searching for ZZ9ZZZ")

    searches = Enum.filter(heard(), &(&1.type == :ui))
    asked = Enum.map(searches, &Address.to_string(hd(&1.digis)))
    assert Enum.sort(asked) == ["NBR-1", "NBR-2"]

    # one frame per medium, none on the asking user's
    :ok = FluxChannel.Monitor.unsubscribe(far1)
    :ok = FluxChannel.Monitor.unsubscribe(far2)
    Link.send_data(user, "FIND ZZ8ZZZ\r")
    await_data(user, "searching for ZZ8ZZZ")
    assert Enum.filter(heard(), &(&1.type == :ui)) == []
  end

  test "a static route wins over a learned one and is listed", ctx do
    {node0, far0} = medium()
    {node1, _far1} = medium()
    {node2, far2} = medium()
    :ok = Router.add_neighbor(ctx.router, "DL1XYZ-4", cost: 1)

    {routes, []} =
      StaticRoute.parse([%{"dest" => "dl1xyz", "port" => 2, "via" => ["db0abc"]}], [2])

    start_node(ctx, [node0, node1, node2], neighbor_port: %{"DL1XYZ-4" => 1}, routes: routes)

    user = login(far0, "USR-7")
    Link.send_data(user, "N\r")
    listing = await_data(user, "(static)")
    assert listing =~ "DL1XYZ port 2 via DB0ABC (static)"

    :ok = BusChannel.monitor(far2, self())
    Link.send_data(user, "C DL1XYZ-4\r")
    await_data(user, "trying DL1XYZ-4")
    sabm = Enum.find(heard(), &(&1.type == :sabm))
    assert path(sabm) == [{"NODE-1", true}, {"DB0ABC", false}]
  end
end
