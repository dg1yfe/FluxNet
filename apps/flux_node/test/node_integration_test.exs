defmodule FluxNode.IntegrationTest do
  @moduledoc """
  End-to-end node personality over a real channel: a user connects to the node's
  SSID, drives the command shell, and a routed `CONNECT` is relayed to a
  destination station.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Router

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_node_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  # Drain {:data} frames for `link` until one contains `substr`.
  defp await_data(link, substr, timeout \\ 2_000) do
    receive do
      {:l2, ^link, {:data, d}} ->
        if d =~ substr, do: :ok, else: await_data(link, substr, timeout)
    after
      timeout -> flunk("no data on #{inspect(link)} matching #{inspect(substr)}")
    end
  end

  test "user connects to the node, runs commands, and CONNECT relays to a destination", %{
    dir: dir
  } do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, user_ch} = BusChannel.start_link(bus: bus)
    {:ok, dest_ch} = BusChannel.start_link(bus: bus)

    # Shared-medium reachability: user <-> node <-> dest (user and dest not direct).
    :ok = SharedBus.link(bus, BusChannel.ref(user_ch), BusChannel.ref(node_ch))
    :ok = SharedBus.link(bus, BusChannel.ref(node_ch), BusChannel.ref(dest_ch))

    # Router with a route to DEST-1 (so the node can resolve the CONNECT).
    {:ok, router} = Router.start_link(advertise_ms: 60_000)
    :ok = Router.add_neighbor(router, "DEST-1", cost: 1)

    # The node: answers NODE with SSID range 1..1 (i.e. NODE-1).
    start_supervised!(
      {FluxNode,
       mod: BusChannel,
       channel: node_ch,
       router: router,
       node_call: "NODE",
       ssid_lo: 1,
       ssid_hi: 1,
       mheard_opts: [dir: dir],
       link_opts: [t1: 500, n2: 8]}
    )

    me = self()

    # The user, and the destination station (answers NODE-1).
    {:ok, user} =
      Link.start_link(
        local: "USR-1",
        remote: "NODE-1",
        owner: me,
        tx: fn b -> BusChannel.send_frame(user_ch, b) end,
        t1: 500,
        n2: 8
      )

    :ok = BusChannel.attach(user_ch, "USR-1", "NODE-1", user)

    {:ok, dest} =
      Link.start_link(
        local: "DEST-1",
        remote: "NODE-1",
        owner: me,
        tx: fn b -> BusChannel.send_frame(dest_ch, b) end,
        t1: 500,
        n2: 8
      )

    :ok = BusChannel.attach(dest_ch, "DEST-1", "NODE-1", dest)

    # --- connect to the node ---
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 2_000
    await_data(user, "FluxNet node NODE-1")

    # --- command shell ---
    Link.send_data(user, "HELP\r")
    await_data(user, "C(onnect)")

    # --- routed CONNECT: node relays user <-> DEST-1 ---
    Link.send_data(user, "C DEST-1\r")
    assert_receive {:l2, ^dest, :connected}, 2_000
    await_data(user, "connected to DEST-1")

    # data flows through the relay, both ways
    Link.send_data(user, "hello dest\r")
    await_data(dest, "hello dest")
    Link.send_data(dest, "72 de DEST\r")
    await_data(user, "72 de DEST")
  end

  test "a connect to an SSID outside the node's range is ignored", %{dir: dir} do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, user_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(user_ch), BusChannel.ref(node_ch))

    {:ok, router} = Router.start_link(advertise_ms: 60_000)

    start_supervised!(
      {FluxNode,
       mod: BusChannel,
       channel: node_ch,
       router: router,
       node_call: "NODE",
       ssid_lo: 1,
       ssid_hi: 1,
       mheard_opts: [dir: dir]}
    )

    me = self()

    # user connects to NODE-7 — outside the served range [1,1]
    {:ok, user} =
      Link.start_link(
        local: "USR-1",
        remote: "NODE-7",
        owner: me,
        tx: fn b -> BusChannel.send_frame(user_ch, b) end,
        t1: 120,
        n2: 3
      )

    :ok = BusChannel.attach(user_ch, "USR-1", "NODE-7", user)

    Link.connect(user)
    # the node must NOT answer → no connect, link eventually times out
    refute_receive {:l2, ^user, :connected}, 500
  end
end
