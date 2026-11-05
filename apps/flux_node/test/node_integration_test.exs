defmodule FluxNode.IntegrationTest do
  @moduledoc """
  End-to-end node personality over a real channel: a user connects to the node's
  SSID, drives the command shell, and a routed `CONNECT` is relayed to a
  destination station.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.AX25.Frame
  alias FluxCore.L2.Link
  alias FluxCore.L3.Protocol.FlexNet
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

  # Drain monitored frames until a FlexNet-Search for `searched` appears.
  defp await_search(searched, timeout \\ 2_000) do
    receive do
      {:ax25_monitor, %Frame{} = f} ->
        if FlexNet.find_target(f) == {:ok, searched},
          do: :ok,
          else: await_search(searched, timeout)
    after
      timeout -> flunk("no FlexNet-Search for #{searched}")
    end
  end

  # Assert NO FlexNet-Search for `searched` arrives within `timeout` (deadline-bounded).
  defp refute_search(searched, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    refute_loop(searched, deadline)
  end

  defp refute_loop(searched, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      receive do
        {:ax25_monitor, %Frame{} = f} ->
          if FlexNet.find_target(f) == {:ok, searched},
            do: flunk("unexpected re-flood of #{searched}"),
            else: refute_loop(searched, deadline)
      after
        remaining -> :ok
      end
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
       channels: [%{port_id: 0, mod: BusChannel, channel: node_ch}],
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

  # Oracle stage 1, D2 (analysis qemu/test-reports/2026-11-05-win11-arm64-oracle-
  # stage1.md): a station that connects again after a disconnect got TWO UAs. The
  # first session's link outlived the session, stayed attached in the channel
  # and answered the new SABM itself; a zombie link was left that polled after
  # T3 and never saw the peer's DM.
  test "a reconnect after a disconnect gets exactly one UA, and no link is left over", %{
    dir: dir
  } do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, user_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(user_ch), BusChannel.ref(node_ch))
    {:ok, router} = Router.start_link(advertise_ms: 60_000)

    start_supervised!(
      {FluxNode,
       channels: [%{port_id: 0, mod: BusChannel, channel: node_ch}],
       router: router,
       node_call: "NODE",
       ssid_lo: 1,
       ssid_hi: 1,
       mheard_opts: [dir: dir],
       link_opts: [t1: 500, n2: 8]}
    )

    :ok = BusChannel.monitor(user_ch, self())

    {:ok, user} =
      Link.start_link(
        local: "USR-1",
        remote: "NODE-1",
        owner: self(),
        tx: fn b -> BusChannel.send_frame(user_ch, b) end,
        t1: 500,
        n2: 8
      )

    :ok = BusChannel.attach(user_ch, "USR-1", "NODE-1", user)

    for round <- 1..2 do
      Link.connect(user)
      assert_receive {:l2, ^user, :connected}, 2_000
      await_data(user, "FluxNet node NODE-1")
      Link.disconnect(user)
      assert_receive {:l2, ^user, {:disconnected, :local}}, 2_000
      # every UA the user's channel received in this round: one for the SABM,
      # one for the DISC
      uas = count_received(:ua, 300)
      assert uas == 2, "round #{round}: #{uas} UAs"
    end
  end

  # Oracle stage 1, D1: the HELP reply went out as one 364-byte I-frame, which
  # the original FlexNet kernel drops. Every I-frame must carry <= paclen (256).
  test "the HELP reply goes out in I-frames of at most 256 info bytes", %{dir: dir} do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, user_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(user_ch), BusChannel.ref(node_ch))
    {:ok, router} = Router.start_link(advertise_ms: 60_000)

    start_supervised!(
      {FluxNode,
       channels: [%{port_id: 0, mod: BusChannel, channel: node_ch, paclen: 256}],
       router: router,
       node_call: "NODE",
       ssid_lo: 1,
       ssid_hi: 1,
       mheard_opts: [dir: dir],
       link_opts: [t1: 500, n2: 8]}
    )

    {:ok, user} =
      Link.start_link(
        local: "USR-1",
        remote: "NODE-1",
        owner: self(),
        tx: fn b -> BusChannel.send_frame(user_ch, b) end,
        t1: 500,
        n2: 8
      )

    :ok = BusChannel.attach(user_ch, "USR-1", "NODE-1", user)
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 2_000
    await_data(user, "FluxNet node NODE-1")
    :ok = BusChannel.monitor(user_ch, self())
    Link.send_data(user, "HELP\r")
    await_data(user, "C(onnect)")
    {sizes, text} = i_frames(300)
    refute text =~ "\n", "the node's text ends lines with CR only (X3)"
    assert text =~ "\r"
    assert sizes != [] and Enum.all?(sizes, &(&1 <= 256)), inspect(sizes)
    assert Enum.sum(sizes) > 256, "the reply is longer than one frame"
  end

  # Sulu's x64 test, X2: a stopped station sent no DISC, the peer kept polling.
  test "stopping the node disconnects its users with DISC", %{dir: dir} do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, user_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(user_ch), BusChannel.ref(node_ch))
    {:ok, router} = Router.start_link(advertise_ms: 60_000)

    start_supervised!(
      {FluxNode,
       channels: [%{port_id: 0, mod: BusChannel, channel: node_ch}],
       router: router,
       node_call: "NODE",
       ssid_lo: 1,
       ssid_hi: 1,
       mheard_opts: [dir: dir],
       link_opts: [t1: 500, n2: 8]}
    )

    {:ok, user} =
      Link.start_link(
        local: "USR-1",
        remote: "NODE-1",
        owner: self(),
        tx: fn b -> BusChannel.send_frame(user_ch, b) end,
        t1: 500,
        n2: 8
      )

    :ok = BusChannel.attach(user_ch, "USR-1", "NODE-1", user)
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 2_000
    :ok = stop_supervised(FluxNode)
    assert_receive {:l2, ^user, {:disconnected, :remote}}, 2_000
  end

  # Oracle retest (analysis 4df5d19): t3 = 30000 configured, the node's idle
  # poll still came after 180 s. FluxNode's link_opts must reach session links.
  test "a session link polls an idle user after the configured t3", %{dir: dir} do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, user_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(user_ch), BusChannel.ref(node_ch))
    {:ok, router} = Router.start_link(advertise_ms: 60_000)

    start_supervised!(
      {FluxNode,
       channels: [%{port_id: 0, mod: BusChannel, channel: node_ch}],
       router: router,
       node_call: "NODE",
       ssid_lo: 1,
       ssid_hi: 1,
       mheard_opts: [dir: dir],
       link_opts: [t1: 500, t3: 300, n2: 8]}
    )

    {:ok, user} =
      Link.start_link(
        local: "USR-1",
        remote: "NODE-1",
        owner: self(),
        tx: fn b -> BusChannel.send_frame(user_ch, b) end,
        t1: 500,
        t3: 60_000,
        n2: 8
      )

    :ok = BusChannel.attach(user_ch, "USR-1", "NODE-1", user)
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 2_000
    await_data(user, "FluxNet node NODE-1")
    :ok = BusChannel.monitor(user_ch, self())
    # the node's T3 (300 ms) fires: an RR poll from NODE-1 (the user's is 60 s)
    assert_receive {:ax25_monitor, %Frame{type: :rr, pf: true, command: true} = f}, 2_000
    assert f.src.call == "NODE"
  end

  # the received I-frames' sizes and their text
  defp i_frames(quiet_ms, acc \\ []) do
    receive do
      {:ax25_monitor, %Frame{type: :i, info: info}} -> i_frames(quiet_ms, [info | acc])
      {:ax25_monitor, _} -> i_frames(quiet_ms, acc)
      {:ax25_monitor_tx, _} -> i_frames(quiet_ms, acc)
      {:l2, _, _} -> i_frames(quiet_ms, acc)
    after
      quiet_ms ->
        infos = Enum.reverse(acc)
        {Enum.map(infos, &byte_size/1), Enum.join(infos)}
    end
  end

  defp count_received(type, quiet_ms, n \\ 0) do
    receive do
      {:ax25_monitor, %Frame{type: ^type}} -> count_received(type, quiet_ms, n + 1)
      {:ax25_monitor, _} -> count_received(type, quiet_ms, n)
      {:ax25_monitor_tx, _} -> count_received(type, quiet_ms, n)
    after
      quiet_ms -> n
    end
  end

  test "cross-port routing: a CONNECT entering on one port is relayed out another", %{dir: dir} do
    # Two independent media = two ports. The user is on port 0's medium, DEST-1 on
    # port 1's — they share NO medium, so the only path is *through the node, across
    # ports*. A single-port node could never bridge this.
    {:ok, bus0} = SharedBus.start_link()
    {:ok, bus1} = SharedBus.start_link()

    {:ok, node_ch0} = BusChannel.start_link(bus: bus0)
    {:ok, user_ch} = BusChannel.start_link(bus: bus0)
    {:ok, node_ch1} = BusChannel.start_link(bus: bus1)
    {:ok, dest_ch} = BusChannel.start_link(bus: bus1)

    :ok = SharedBus.link(bus0, BusChannel.ref(user_ch), BusChannel.ref(node_ch0))
    :ok = SharedBus.link(bus1, BusChannel.ref(node_ch1), BusChannel.ref(dest_ch))

    # DEST-1 is reachable via port 1.
    {:ok, router} = Router.start_link(advertise_ms: 60_000)
    :ok = Router.add_neighbor(router, "DEST-1", cost: 1)

    start_supervised!(
      {FluxNode,
       channels: [
         %{port_id: 0, mod: BusChannel, channel: node_ch0},
         %{port_id: 1, mod: BusChannel, channel: node_ch1}
       ],
       neighbor_port: %{"DEST-1" => 1},
       router: router,
       node_call: "NODE",
       ssid_lo: 1,
       ssid_hi: 1,
       mheard_opts: [dir: dir],
       link_opts: [t1: 500, n2: 8]}
    )

    me = self()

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

    # User connects to the node on port 0.
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 2_000
    await_data(user, "FluxNet node NODE-1")

    # Routed CONNECT: the node MUST relay out port 1 to reach DEST-1. Were egress
    # wrong (out port 0), DEST-1 — sharing no medium with port 0 — never connects.
    Link.send_data(user, "C DEST-1\r")
    assert_receive {:l2, ^dest, :connected}, 2_000
    await_data(user, "connected to DEST-1")

    # Data bridges the two ports, both ways.
    Link.send_data(user, "hello across ports\r")
    await_data(dest, "hello across ports")
    Link.send_data(dest, "72 de DEST\r")
    await_data(user, "72 de DEST")
  end

  test "FIND: known route answers 'found via'; an unknown dest floods a FlexNet-Search", %{
    dir: dir
  } do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, user_ch} = BusChannel.start_link(bus: bus)
    {:ok, rel_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(user_ch), BusChannel.ref(node_ch))
    :ok = SharedBus.link(bus, BusChannel.ref(node_ch), BusChannel.ref(rel_ch))

    {:ok, router} = Router.start_link(advertise_ms: 60_000)
    :ok = Router.add_neighbor(router, "DEST-1", cost: 1)

    start_supervised!(
      {FluxNode,
       channels: [%{port_id: 0, mod: BusChannel, channel: node_ch}],
       router: router,
       node_call: "NODE",
       ssid_lo: 1,
       ssid_hi: 1,
       mheard_opts: [dir: dir],
       search_neighbors: ["REL-1"],
       link_opts: [t1: 500, n2: 8]}
    )

    # watch the neighbour channel for the flood
    :ok = BusChannel.monitor(rel_ch, self())

    me = self()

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

    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 2_000
    await_data(user, "FluxNet node NODE-1")

    # a destination in the route table resolves locally
    Link.send_data(user, "FIND DEST-1\r")
    await_data(user, "found via DEST-1")

    # an unknown destination floods a FlexNet-Search toward the neighbour
    Link.send_data(user, "FIND ZZ9ZZZ\r")
    await_data(user, "searching for ZZ9ZZZ")
    await_search("ZZ9ZZZ")
  end

  test "inbound FlexNet-Search is relayed once toward neighbours, then loop-prevented", %{
    dir: dir
  } do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, in_ch} = BusChannel.start_link(bus: bus)
    {:ok, out_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(in_ch), BusChannel.ref(node_ch))
    :ok = SharedBus.link(bus, BusChannel.ref(node_ch), BusChannel.ref(out_ch))

    # router has no route to FAR9 → the node must relay, not answer
    {:ok, router} = Router.start_link(advertise_ms: 60_000)

    start_supervised!(
      {FluxNode,
       channels: [%{port_id: 0, mod: BusChannel, channel: node_ch}],
       router: router,
       node_call: "NODE",
       ssid_lo: 1,
       ssid_hi: 1,
       mheard_opts: [dir: dir],
       search_neighbors: ["OUT-1"],
       seen_ttl_ms: 5_000}
    )

    :ok = BusChannel.monitor(out_ch, self())

    # a neighbour floods a search for FAR9 toward us
    frame = "FAR9-0" |> FlexNet.find_frame("IN-1", ["NODE-1"]) |> Frame.encode()
    :ok = BusChannel.send_frame(in_ch, frame)

    # unreachable here → relayed onward toward OUT-1
    await_search("FAR9", 2_000)

    # a second identical search is dropped by the seen set (no re-flood)
    :ok = BusChannel.send_frame(in_ch, frame)
    refute_search("FAR9", 800)
  end

  test "a connect to an SSID outside the node's range is ignored", %{dir: dir} do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, user_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(user_ch), BusChannel.ref(node_ch))

    {:ok, router} = Router.start_link(advertise_ms: 60_000)

    start_supervised!(
      {FluxNode,
       channels: [%{port_id: 0, mod: BusChannel, channel: node_ch}],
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
