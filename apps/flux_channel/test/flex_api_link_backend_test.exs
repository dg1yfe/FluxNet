defmodule FluxChannel.FlexApi.LinkBackendTest do
  @moduledoc """
  The live shim backend drives real connected-mode AX.25. This exercises it over
  an in-memory `SharedBus`: the backend connects a QSO to a peer station, and we
  verify a genuine SABM/UA + I-frame exchange produces the right pushes and that
  data actually crosses the (simulated) air both ways.
  """
  use ExUnit.Case, async: false

  alias FluxChannel.BusChannel
  alias FluxChannel.FlexApi.LinkBackend
  alias FluxChannel.SharedBus
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Router

  setup do
    {:ok, bus} = SharedBus.start_link()
    {:ok, cha} = BusChannel.start_link(bus: bus)
    {:ok, chb} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(cha), BusChannel.ref(chb))

    # A peer station on chB that auto-accepts the shim's connect and can reply.
    peer_tx = fn bytes -> BusChannel.send_frame(chb, bytes) end
    {:ok, peer} = Link.start_link(local: "DB0PR", remote: "DB0ME", tx: peer_tx, owner: self())
    :ok = BusChannel.attach(chb, "DB0PR", "DB0ME", peer)

    {:ok, bstate} = LinkBackend.init(channel: {BusChannel, cha}, local: "DB0ME")
    %{bstate: bstate, peer: peer, chb: chb}
  end

  test "ax_init reports the port state (a bus channel needs no CSMA: 8) and its get_ident text",
       %{
         bstate: bstate
       } do
    # single-port form: the ident falls back to the transport module name
    assert {[{:ch_state, 0, 8}, {:ident, 0, "BUSCHANNEL"}, {:ch_mode, 0, 0}], _} =
             LinkBackend.handle_action(:init, bstate)
  end

  test "connect / send / receive over real AX.25 on the bus", %{bstate: bstate, peer: peer} do
    # Connect QSO 1 to DB0PR — starts an L2.Link, SABM goes out, peer accepts.
    # The connect itself reports "connecting" (link state 2, SABM out).
    assert {[{:link_state, 1, 2}], bstate} =
             LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

    # The shim link reaches :connected → link_state 5 for the QSO.
    {pushes, bstate} = feed_backend(bstate, peer)
    assert pushes == [{:link_state, 1, 5}]

    # Sending on the QSO really delivers an I-frame to the peer over AX.25.
    # Paxon's l2_send_frame record (PID F0) arrives as {:send, qso, pid, info}:
    # only the info goes on air.
    {[], bstate} = LinkBackend.handle_action({:send, 1, 0xF0, "HELP\r"}, bstate)
    assert_receive {:l2, ^peer, {:data, "HELP\r"}}, 2000
    {[], bstate} = LinkBackend.handle_action({:send, 1, 0, "hello"}, bstate)
    assert_receive {:l2, ^peer, {:data, "hello"}}, 2000

    # The peer replies → the shim link delivers it → an :rx push for the QSO.
    Link.send_data(peer, "world")
    {pushes, _bstate} = feed_backend(bstate, peer)
    assert pushes == [{:rx, 1, 0xF0, "world"}], "PID from the I-frame"
  end

  test "the link's TX backlog and peer-busy state reach the sidecar (TX_STATUS)", %{
    bstate: bstate,
    peer: peer
  } do
    {[{:link_state, 1, 2}], bstate} =
      LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

    {[{:link_state, 1, 5}], bstate} = feed_backend(bstate, peer)
    {[], bstate} = LinkBackend.handle_action({:send, 1, 0xF0, "x"}, bstate)
    assert_receive {:l2, link, {:tx_status, 1, 0}} = m, 2000
    assert {[{:tx_status, 1, 1, 0}], _} = LinkBackend.handle_info(m, bstate)
    # the peer's RR acknowledges it: backlog 0
    assert_receive {:l2, ^link, {:tx_status, 0, 0}} = m, 2000
    assert {[{:tx_status, 1, 0, 0}], _} = LinkBackend.handle_info(m, bstate)
  end

  test "disconnect tears the QSO down and pushes link_state 1", %{bstate: bstate, peer: peer} do
    {[{:link_state, 1, 2}], bstate} =
      LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

    {[{:link_state, 1, 5}], bstate} = feed_backend(bstate, peer)

    {[], bstate} = LinkBackend.handle_action({:disconnect, 1, :flush}, bstate)
    {pushes, _bstate} = feed_backend(bstate, peer)
    assert pushes == [{:link_state, 1, 1}], "link state 1: disconnected after teardown"
  end

  test "monitoring turns received frames into trace pushes tagged with port + dir", %{
    bstate: bstate,
    chb: chb
  } do
    # enable monitoring — the port-0 tap (running since init) forwards cha's frames
    {[], bstate} = LinkBackend.handle_action({:monitor_set, true}, bstate)

    # a UI frame crosses the bus; cha receives it and the tap tags it
    ui = %{Frame.ui("beacon") | dest: Address.parse("CQ"), src: Address.parse("DB0PR")}
    BusChannel.send_frame(chb, Frame.encode(ui))

    assert_receive {:flexapi_monitor, 0, :rx, %Frame{} = frame} = msg, 2000
    {pushes, _bstate} = LinkBackend.handle_info(msg, bstate)
    assert [{:monitor, 0, :rx, bytes}, {:rx_frame, 0, bytes}] = pushes
    assert {:ok, %Frame{info: "beacon"}} = Frame.decode(bytes)
    assert frame.info == "beacon"
  end

  test "transmitted frames are traced as :tx", %{bstate: bstate} do
    {[], bstate} = LinkBackend.handle_action({:monitor_set, true}, bstate)
    {mod, cha} = bstate.ports[0]
    ui = %{Frame.ui("out") | dest: Address.parse("CQ"), src: Address.parse("DB0ME")}
    mod.send_frame(cha, Frame.encode(ui))

    assert_receive {:flexapi_monitor, 0, :tx, %Frame{info: "out"}} = msg, 2000
    assert {[{:monitor, 0, :tx, _}], _} = LinkBackend.handle_info(msg, bstate)
  end

  test "every received frame becomes an RX_FRAME push, monitoring or not (l2_get_ui)", %{
    bstate: bstate,
    chb: chb
  } do
    ui = %{Frame.ui("unproto", 0xCF) | dest: Address.parse("CQ"), src: Address.parse("DB0PR")}
    BusChannel.send_frame(chb, Frame.encode(ui))

    assert_receive {:flexapi_monitor, 0, :rx, %Frame{}} = msg, 2000
    assert {[{:rx_frame, 0, bytes}], _} = LinkBackend.handle_info(msg, bstate)
    assert bytes == Frame.encode(ui), "the frame as received, for the sidecar's RX parser"
    # the exact body the sidecar's reader folds into its listen slots
    assert <<0x86, 0, ^bytes::binary>> =
             FluxChannel.FlexApi.Protocol.encode_push({:rx_frame, 0, bytes})

    # transmitted frames are not "received"
    {mod, cha} = bstate.ports[0]
    mod.send_frame(cha, Frame.encode(%{ui | src: Address.parse("DB0ME")}))
    assert_receive {:flexapi_monitor, 0, :tx, _} = tx, 2000
    assert {[], _} = LinkBackend.handle_info(tx, bstate)
  end

  test "a restarted channel gets its tap re-subscribed" do
    {:ok, bus} = SharedBus.start_link()
    name = :"flexapi_tap_test_#{System.unique_integer([:positive])}"
    {:ok, ch} = BusChannel.start_link(bus: bus, name: name)
    {:ok, peer} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(ch), BusChannel.ref(peer))
    {:ok, _bstate} = LinkBackend.init(channel: {BusChannel, name}, local: "DB0ME")

    # the channel dies and comes back under the same name
    Process.unlink(ch)
    ref = Process.monitor(ch)
    Process.exit(ch, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
    {:ok, ch2} = BusChannel.start_link(bus: bus, name: name)
    :ok = SharedBus.link(bus, BusChannel.ref(ch2), BusChannel.ref(peer))

    ui = %{Frame.ui("again") | dest: Address.parse("CQ"), src: Address.parse("DB0PR")}
    # the tap retries once a second; keep sending until it sees one
    assert Enum.any?(1..30, fn _ ->
             BusChannel.send_frame(peer, Frame.encode(ui))

             receive do
               {:flexapi_monitor, 0, :rx, %Frame{info: "again"}} -> true
             after
               200 -> false
             end
           end)
  end

  test "route refresh emits a ROUTES push from the L3 router", %{bstate: bstate} do
    {:ok, router} = Router.start_link(locals: ["DB0ME"])
    bstate = %{bstate | router: router}

    {pushes, _bstate} = LinkBackend.handle_info(:refresh_routes, bstate)

    assert [{:routes, routes}] = pushes
    # the local station shows up as a route via local port 0, type 2
    assert Enum.any?(routes, fn {d, nb, _m, t} -> d =~ "DB0ME" and nb == "#0" and t == 2 end)
  end

  test "route refresh with no router yields nothing", %{bstate: bstate} do
    assert {[], _} = LinkBackend.handle_info(:refresh_routes, %{bstate | router: nil})
  end

  describe "the route table as an application follows it" do
    # What an application does with the table: look up the first station of
    # the path and put its `via` in front, until it meets a port (8 digis at most).
    defp app_path(routes, dest) do
      table = Map.new(routes, fn {d, via, _, _} -> {d, via} end)
      follow(table, dest, [])
    end

    defp follow(table, first, digis) do
      case table[first] do
        "#" <> port ->
          {digis, String.to_integer(port)}

        nil ->
          {digis, nil}

        via ->
          if length(digis) == 8, do: :loop, else: follow(table, via, [via | digis])
      end
    end

    defp connected_router(peers) do
      {:ok, router} =
        Router.start_link(
          mode: :connected,
          own: %{call: "DB0ME", lo: 0, hi: 0},
          locals: ["DB0ME"]
        )

      for {call, cost, advertised} <- peers do
        :ok = Router.peer_register(router, call, 1)
        Router.peer_hello(router, call, 0)
        if cost, do: Router.peer_metric(router, call, cost)
        Router.peer_learn(router, call, advertised)
      end

      router
    end

    defp refresh(bstate, router, neighbors) do
      bstate = %{bstate | router: router, neighbors: neighbors}
      {[{:routes, routes}], _} = LinkBackend.handle_info(:refresh_routes, bstate)
      routes
    end

    test "a neighbour is reached on its port, what is behind it through it", %{bstate: bstate} do
      router = connected_router([{"DB0PR", 10, [{"DB0FAR", 0, 20}]}])
      routes = refresh(bstate, router, %{"DB0PR" => %{port: 1, via: []}})

      assert app_path(routes, "DB0PR") == {[], 1}
      assert app_path(routes, "DB0FAR") == {["DB0PR"], 1}
      refute Enum.any?(routes, fn {dest, via, _, _} -> dest == via end)
    end

    test "a neighbour configured with digipeaters is reached through them", %{bstate: bstate} do
      router = connected_router([{"DB0PR", 10, [{"DB0FAR", 0, 20}]}])
      routes = refresh(bstate, router, %{"DB0PR" => %{port: 2, via: ["DB0AA", "DB0BB"]}})

      assert app_path(routes, "DB0PR") == {["DB0AA", "DB0BB"], 2}
      assert app_path(routes, "DB0FAR") == {["DB0AA", "DB0BB", "DB0PR"], 2}
    end

    test "a next hop without a route of its own still ends in its port", %{bstate: bstate} do
      # no link time measured yet, so no route to the neighbour itself
      router = connected_router([{"DB0PR", nil, [{"DB0FAR", 0, 20}]}])
      routes = refresh(bstate, router, %{"DB0PR" => %{port: 3, via: []}})

      assert app_path(routes, "DB0FAR") == {["DB0PR"], 3}
    end

    test "two neighbours that offer each other make no loop", %{bstate: bstate} do
      router =
        connected_router([
          {"DB0PR", nil, [{"DB0XY", 0, 20}]},
          {"DB0XY", nil, [{"DB0PR", 0, 20}]}
        ])

      neighbors = %{"DB0PR" => %{port: 0, via: []}, "DB0XY" => %{port: 1, via: []}}
      routes = refresh(bstate, router, neighbors)

      for dest <- ["DB0PR", "DB0XY"], do: assert(app_path(routes, dest) != :loop)
    end

    test "a configured path overrides what was learned about its digipeater",
         %{bstate: bstate} do
      # DB0N3 is on the way to DB0N2 by configuration, and offered by DB0N2
      router = connected_router([{"DB0N2", 10, [{"DB0N3", 0, 20}, {"DB0FAR", 0, 30}]}])
      routes = refresh(bstate, router, %{"DB0N2" => %{port: 1, via: ["DB0N3"]}})

      assert app_path(routes, "DB0N3") == {[], 1}
      assert app_path(routes, "DB0N2") == {["DB0N3"], 1}
      assert app_path(routes, "DB0FAR") == {["DB0N3", "DB0N2"], 1}
    end

    test "a neighbour on another one's path keeps its own port", %{bstate: bstate} do
      router = connected_router([{"DB0AA", 10, []}, {"DB0PR", 10, []}])
      neighbors = %{"DB0AA" => %{port: 2, via: []}, "DB0PR" => %{port: 1, via: ["DB0AA"]}}
      routes = refresh(bstate, router, neighbors)

      assert app_path(routes, "DB0AA") == {[], 2}
      assert {["DB0AA"], _} = app_path(routes, "DB0PR")
    end

    test "no configuration makes the table go in a circle", %{bstate: bstate} do
      # two neighbours, each configured to be reached through the other, and one
      # through itself
      router =
        connected_router([
          {"DB0AA", 10, [{"DB0BB", 0, 20}]},
          {"DB0BB", 10, [{"DB0AA", 0, 20}]},
          {"DB0CC", 10, [{"DB0FAR", 0, 20}]}
        ])

      neighbors = %{
        "DB0AA" => %{port: 0, via: ["DB0BB"]},
        "DB0BB" => %{port: 1, via: ["DB0AA"]},
        "DB0CC" => %{port: 1, via: ["DB0CC"]}
      }

      routes = refresh(bstate, router, neighbors)

      for {dest, _, _, _} <- routes, do: assert(app_path(routes, dest) != :loop)

      for dest <- ["DB0AA", "DB0BB"] do
        assert {_, port} = app_path(routes, dest)
        assert is_integer(port)
      end
    end

    test "the simple route-list mode exports its neighbours the same way", %{bstate: bstate} do
      {:ok, router} = Router.start_link(locals: ["DB0ME"])
      :ok = Router.add_neighbor(router, "DB0PR", cost: 5)
      Router.learn(router, "DB0PR", [{"DB0FAR", 3}])
      routes = refresh(bstate, router, %{"DB0PR" => %{port: 1, via: []}})

      assert app_path(routes, "DB0PR") == {[], 1}
      assert app_path(routes, "DB0FAR") == {["DB0PR"], 1}
    end
  end

  test "multi-port: a connect egresses the port selected in the FRAME (+0x10)" do
    # Two ports on two media. DB0PR is reachable ONLY on port 1's medium.
    {:ok, bus0} = SharedBus.start_link()
    {:ok, bus1} = SharedBus.start_link()
    {:ok, cha0} = BusChannel.start_link(bus: bus0)
    {:ok, cha1} = BusChannel.start_link(bus: bus1)
    {:ok, peer_ch} = BusChannel.start_link(bus: bus1)
    :ok = SharedBus.link(bus1, BusChannel.ref(cha1), BusChannel.ref(peer_ch))

    peer_tx = fn bytes -> BusChannel.send_frame(peer_ch, bytes) end
    {:ok, peer} = Link.start_link(local: "DB0PR", remote: "DB0ME", tx: peer_tx, owner: self())
    :ok = BusChannel.attach(peer_ch, "DB0PR", "DB0ME", peer)

    {:ok, bstate} =
      LinkBackend.init(
        channels: [
          %{port_id: 0, mod: BusChannel, channel: cha0},
          %{port_id: 1, mod: BusChannel, channel: cha1}
        ],
        local: "DB0ME"
      )

    # ax_init reports BOTH ports operational (+ an ident each).
    {pushes, bstate} = LinkBackend.handle_action(:init, bstate)

    assert Enum.sort(for {:ch_state, _, _} = p <- pushes, do: p) == [
             {:ch_state, 0, 8},
             {:ch_state, 1, 8}
           ]

    assert Enum.sort(for {:ident, _, _} = p <- pushes, do: p) == [
             {:ident, 0, "BUSCHANNEL"},
             {:ident, 1, "BUSCHANNEL"}
           ]

    # Connect on PORT 1 — the SABM must egress cha1 to reach DB0PR (on bus1). Were
    # it sent on port 0 — which shares no medium with DB0PR — it would never connect.
    {[{:link_state, 1, 2}], bstate} =
      LinkBackend.handle_action({:connect, 1, 1, "DB0PR", meta("DB0ME")}, bstate)

    {pushes, _bstate} = feed_backend(bstate, peer)
    assert pushes == [{:link_state, 1, 5}]
  end

  test "a port's paclen splits a long send into I-frames (N1, oracle D1)", %{
    bstate: bstate,
    peer: peer
  } do
    bstate = %{bstate | paclens: %{0 => 10}}

    {[{:link_state, 1, 2}], bstate} =
      LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

    {[{:link_state, 1, 5}], bstate} = feed_backend(bstate, peer)
    {[], _} = LinkBackend.handle_action({:send, 1, 0xF0, "0123456789abcdefghijKLMNO"}, bstate)

    for want <- ["0123456789", "abcdefghij", "KLMNO"],
        do: assert_receive({:l2, ^peer, {:data, ^want}}, 2000)
  end

  test "l2_set_pid applies to sends that name no PID", %{bstate: bstate, peer: peer, chb: chb} do
    :ok = BusChannel.monitor(chb, self())

    {[{:link_state, 1, 2}], bstate} =
      LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

    {[{:link_state, 1, 5}], bstate} = feed_backend(bstate, peer)
    {[], bstate} = LinkBackend.handle_action({:set_pid, 1, 0xCC}, bstate)
    {[], _} = LinkBackend.handle_action({:send, 1, 0, "ip"}, bstate)

    assert_receive {:ax25_monitor, %Frame{type: :i, info: "ip", pid: 0xCC}}, 2000
  end

  test "l2_tx_frame (TX_RAW) sends the frame as built, from own calls only", %{
    bstate: bstate,
    chb: chb
  } do
    import ExUnit.CaptureLog
    :ok = BusChannel.monitor(chb, self())
    # an RR response with N(R) 3 from DB0ME-2: not a UI frame
    rr = %{
      Frame.rr(3, false, false)
      | dest: Address.parse("DB0PR"),
        src: Address.parse("DB0ME-2")
    }

    {[], bstate} = LinkBackend.handle_action({:tx_raw, 0, Frame.encode(rr)}, bstate)
    assert_receive {:ax25_monitor, %Frame{type: :rr, nr: 3, command: false} = f}, 2000
    assert {f.src.call, f.src.ssid} == {"DB0ME", 2}

    # an empty source becomes the station call
    ui = %{Frame.ui("x") | dest: Address.parse("CQ"), src: %Address{call: ""}}
    {[], bstate} = LinkBackend.handle_action({:tx_raw, 0, Frame.encode(ui)}, bstate)
    assert_receive {:ax25_monitor, %Frame{type: :ui, src: %{call: "DB0ME"}}}, 2000

    log =
      capture_log(fn ->
        foreign = %{ui | src: Address.parse("N0PAX")}
        {[], _} = LinkBackend.handle_action({:tx_raw, 0, Frame.encode(foreign)}, bstate)
      end)

    assert log =~ "not sent"
    refute_receive {:ax25_monitor, _}, 300
  end

  test "l2_resp_dm sends a DM to the descriptor's address, own call checked", %{
    bstate: bstate,
    chb: chb
  } do
    :ok = BusChannel.monitor(chb, self())
    {[], bstate} = LinkBackend.handle_action({:resp_dm, 0, "N0PAX", "DB0PR"}, bstate)
    {[], _} = LinkBackend.handle_action({:resp_dm, 0, "DB0ME-2", "DB0PR"}, bstate)

    # the first DM on the air is the valid one: the foreign-call one was not sent
    assert_receive {:ax25_monitor, %Frame{type: :dm} = dm}, 2000
    assert {dm.dest.call, dm.src.call, dm.src.ssid} == {"DB0PR", "DB0ME", 2}
  end

  describe "l2_bef teardown funcs 4/5/6 (verified in both kernels)" do
    test "func 5 (:discard): DISC at once, the QSO reads disconnected (1)", %{
      bstate: bstate,
      peer: peer
    } do
      {[{:link_state, 1, 2}], bstate} =
        LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

      {[{:link_state, 1, 5}], bstate} = feed_backend(bstate, peer)
      {[], bstate} = LinkBackend.handle_action({:disconnect, 1, :discard}, bstate)
      # (feed_backend skips the peer's own {:disconnected, :remote})
      assert {[{:link_state, 1, 1}], _} = feed_backend(bstate, peer)
      assert Link.state(peer) == :disconnected
    end

    test "func 6 (:release): nothing is sent, link state 0 at once", %{
      bstate: bstate,
      peer: peer,
      chb: chb
    } do
      {[{:link_state, 1, 2}], bstate} =
        LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

      {[{:link_state, 1, 5}], bstate} = feed_backend(bstate, peer)
      :ok = BusChannel.monitor(chb, self())
      %{1 => link} = bstate.qsos

      assert {[{:link_state, 1, 0}], bstate} =
               LinkBackend.handle_action({:disconnect, 1, :release}, bstate)

      assert bstate.qsos == %{}
      refute Process.alive?(link), "stopped: it cannot answer for the address later"
      refute_receive {:ax25_monitor, _}, 300
      assert Link.state(peer) == :connected, "the peer is not told"
    end

    test "a teardown while still connecting drops it silently (state 2 -> 0)", %{
      bstate: bstate,
      chb: chb
    } do
      :ok = BusChannel.monitor(chb, self())

      {[{:link_state, 1, 2}], bstate} =
        LinkBackend.handle_action({:connect, 1, 0, "NOBODY", meta("DB0ME")}, bstate)

      assert_receive {:ax25_monitor, %Frame{type: :sabm}}, 2000

      assert {[{:link_state, 1, 0}], bstate} =
               LinkBackend.handle_action({:disconnect, 1, :flush}, bstate)

      refute_receive {:ax25_monitor, _}, 300

      # func 3 while connecting: DM, then 0
      {[{:link_state, 2, 2}], bstate} =
        LinkBackend.handle_action({:connect, 2, 0, "NOBODY", meta("DB0ME")}, bstate)

      assert_receive {:ax25_monitor, %Frame{type: :sabm}}, 2000

      assert {[{:link_state, 2, 0}], _} =
               LinkBackend.handle_action({:disconnect, 2, :abort}, bstate)

      assert_receive {:ax25_monitor, %Frame{type: :dm}}, 2000
    end
  end

  test "shutdown (the station stops) disconnects every connected QSO (X2)", %{
    bstate: bstate,
    peer: peer
  } do
    {[{:link_state, 1, 2}], bstate} =
      LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

    {[{:link_state, 1, 5}], bstate} = feed_backend(bstate, peer)
    assert :ok == LinkBackend.shutdown(bstate)
    assert Link.state(peer) == :disconnected, "the peer got DISC (and answered UA)"
  end

  test "abort (l2_bef func 3) sends DM and reports the QSO disconnected", %{
    bstate: bstate,
    peer: peer
  } do
    {[{:link_state, 1, 2}], bstate} =
      LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

    {[{:link_state, 1, 5}], bstate} = feed_backend(bstate, peer)
    {[], bstate} = LinkBackend.handle_action({:disconnect, 1, :abort}, bstate)
    assert {[{:link_state, 1, 1}], _} = feed_backend(bstate, peer)
    # the peer saw the DM and dropped its side too
    assert_receive {:l2, ^peer, {:disconnected, :remote}}, 2000
  end

  describe "the connect's own call (FRAME +0x07, M2)" do
    import ExUnit.CaptureLog

    test "the SABM leaves from the app's own SSID (Paxon picks one)", %{bstate: bstate} do
      # A peer that only accepts DB0ME-3 — so connecting proves the source SSID.
      {:ok, bus} = SharedBus.start_link()
      {:ok, cha} = BusChannel.start_link(bus: bus)
      {:ok, chb} = BusChannel.start_link(bus: bus)
      :ok = SharedBus.link(bus, BusChannel.ref(cha), BusChannel.ref(chb))
      peer_tx = fn bytes -> BusChannel.send_frame(chb, bytes) end

      {:ok, peer} =
        Link.start_link(local: "DB0PR", remote: "DB0ME-3", tx: peer_tx, owner: self())

      :ok = BusChannel.attach(chb, "DB0PR", "DB0ME-3", peer)
      bstate = %{bstate | ports: %{0 => {BusChannel, cha}}}

      assert {[{:link_state, 7, 2}], bstate} =
               LinkBackend.handle_action({:connect, 7, 0, "DB0PR", meta("DB0ME-3")}, bstate)

      assert {[{:link_state, 7, 5}], _} = feed_backend(bstate, peer)
    end

    test "a call that is not this station's is refused, nothing is sent", %{bstate: bstate} do
      log =
        capture_log(fn ->
          assert {[{:link_state, 1, 1}], b} =
                   LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("N0PAX-3")}, bstate)

          assert b.qsos == %{}, "no link started"
        end)

      assert log =~ ~s(connect from "N0PAX-3" refused)
    end

    test "an empty own call falls back to the station call", %{bstate: bstate, peer: peer} do
      assert {[{:link_state, 1, 2}], bstate} =
               LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("")}, bstate)

      assert {[{:link_state, 1, 5}], _} = feed_backend(bstate, peer)
    end

    test "further station calls (:calls, e.g. the node call) are accepted", %{bstate: bstate} do
      bstate = %{bstate | calls: ["DB0NOD"]}

      assert {[{:link_state, 1, 2}], _} =
               LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0NOD-2")}, bstate)
    end
  end

  describe "incoming connects (l2_get_sabm, l2_bef 2/3)" do
    alias FluxChannel.FlexApi.Dispatch

    # A remote station on chb that connects to `to` (one of the shim's calls).
    defp caller(chb, to, opts \\ []) do
      tx = fn bytes -> BusChannel.send_frame(chb, bytes) end
      {:ok, link} = Link.start_link([local: "DB0XY", remote: to, tx: tx, owner: self()] ++ opts)
      :ok = BusChannel.attach(chb, "DB0XY", to, link)
      Link.connect(link)
      link
    end

    # The backend's tap delivers the SABM; fold it in like the Gateway does.
    defp tapped_sabm(bstate) do
      assert_receive {:flexapi_monitor, 0, :rx, %Frame{type: :sabm}} = msg, 2000
      LinkBackend.handle_info(msg, bstate)
    end

    test "a SABM to the station's call is offered; accept answers UA, data flows", %{
      bstate: bstate,
      chb: chb
    } do
      remote = caller(chb, "DB0ME-3")
      {pushes, bstate} = tapped_sabm(bstate)
      assert [{:rx_frame, 0, sabm}, {:incoming, ref, 0, sabm}] = pushes
      assert {:ok, %Frame{type: :sabm, dest: %{call: "DB0ME", ssid: 3}}} = Frame.decode(sabm)
      refute_received {:l2, ^remote, _}, "nothing answered before the app accepts"

      # the sidecar gave it QSO 4; the app accepts (l2_bef 2 -> ACCEPT)
      {[], bstate} = LinkBackend.handle_action({:accept, 4, ref}, bstate)
      assert_receive {:l2, ^remote, :connected}, 2000
      {pushes, bstate} = feed_backend(bstate, remote)
      assert pushes == [{:link_state, 4, 5}], "UA sent: connected"

      Link.send_data(remote, "hello app")
      assert {[{:rx, 4, 0xF0, "hello app"}], bstate} = feed_backend(bstate, remote)
      {[], _} = LinkBackend.handle_action({:send, 4, 0, "hello caller"}, bstate)
      assert_receive {:l2, ^remote, {:data, "hello caller"}}, 2000
    end

    test "a repeated SABM keeps its ref; refuse answers DM", %{bstate: bstate, chb: chb} do
      remote = caller(chb, "DB0ME", t1: 300)
      {[_, {:incoming, ref, 0, _}], bstate} = tapped_sabm(bstate)
      # T1 runs out, the caller repeats its SABM: same ref
      {[_, {:incoming, ^ref, 0, _}], bstate} = tapped_sabm(bstate)

      assert {[{:link_state, 9, 1}], bstate} =
               LinkBackend.handle_action({:refuse, 9, ref}, bstate)

      assert_receive {:l2, ^remote, {:disconnected, :refused}}, 2000
      assert bstate.pending_in == %{}
      # an unknown ref (already answered) reads as disconnected
      assert {[{:link_state, 9, 1}], _} = LinkBackend.handle_action({:accept, 9, ref}, bstate)
    end

    test "drop (l2_bef 4/5/6 while pending) forgets it, a repeat is offered anew", %{
      bstate: bstate,
      chb: chb
    } do
      _ = caller(chb, "DB0ME", t1: 300)
      {[_, {:incoming, ref, 0, _}], bstate} = tapped_sabm(bstate)
      assert {[], bstate} = LinkBackend.handle_action({:drop, 3, ref}, bstate)
      assert bstate.pending_in == %{}
      {[_, {:incoming, ref2, 0, _}], _} = tapped_sabm(bstate)
      assert ref2 != ref
    end

    test "not offered: foreign calls, node SSIDs, and addresses a link answers", %{
      bstate: bstate,
      chb: chb
    } do
      _ = caller(chb, "N0PAX")
      assert {[{:rx_frame, 0, _}], bstate} = tapped_sabm(bstate)

      node = %{bstate | node: %{call: "DB0ME", ssid_lo: 8, ssid_hi: 9}}
      _ = caller(chb, "DB0ME-8")
      assert {[{:rx_frame, 0, _}], _} = tapped_sabm(node)

      # QSO 1 is our own link DB0ME -> DB0XY: a SABM from DB0XY is that link's
      {[{:link_state, 1, 2}], bstate} =
        LinkBackend.handle_action({:connect, 1, 0, "DB0XY", meta("DB0ME")}, bstate)

      sabm = %{Frame.sabm() | dest: Address.parse("DB0ME"), src: Address.parse("DB0XY")}
      BusChannel.send_frame(chb, Frame.encode(sabm))
      assert {[{:rx_frame, 0, _}], bstate} = tapped_sabm(bstate)
      # ... and one that is not repeated by its digi yet is not for us either
      via = %{sabm | src: Address.parse("DB0ZZ"), digis: [Address.parse("DIGI")]}
      BusChannel.send_frame(chb, Frame.encode(via))
      assert {[{:rx_frame, 0, _}], _} = tapped_sabm(bstate)
    end

    test "l2_set_link cross-connects two QSOs: data flows between the peers", %{
      bstate: bstate,
      peer: peer,
      chb: chb
    } do
      # QSO 1: our connect to DB0PR; QSO 2: DB0XY's connect to us, accepted
      {[{:link_state, 1, 2}], bstate} =
        LinkBackend.handle_action({:connect, 1, 0, "DB0PR", meta("DB0ME")}, bstate)

      {[{:link_state, 1, 5}], bstate} = feed_backend(bstate, peer)
      remote = caller(chb, "DB0ME-1")
      {[_, {:incoming, ref, 0, _}], bstate} = tapped_sabm(bstate)
      {[], bstate} = LinkBackend.handle_action({:accept, 2, ref}, bstate)
      {[{:link_state, 2, 5}], bstate} = feed_backend(bstate, remote)

      {[], bstate} = LinkBackend.handle_action({:set_link, 1, 2}, bstate)
      Link.send_data(peer, "pr to xy")
      assert {[], bstate} = feed_shim(bstate, [peer, remote]), "not to the app"
      assert_receive {:l2, ^remote, {:data, "pr to xy"}}, 2000
      Link.send_data(remote, "xy to pr")
      assert {[], bstate} = feed_shim(bstate, [peer, remote])
      assert_receive {:l2, ^peer, {:data, "xy to pr"}}, 2000

      # unlink QSO 1 (b = 0): its data goes to the app again
      {[], bstate} = LinkBackend.handle_action({:set_link, 1, 0}, bstate)
      Link.send_data(peer, "app")
      assert {[{:rx, 1, 0xF0, "app"}], _} = feed_shim(bstate, [peer, remote])
    end

    # The next owner-event of one of the shim's own links (not the test's peers).
    defp feed_shim(bstate, peers) do
      receive do
        {:l2, _link, {:tx_status, _, _}} ->
          feed_shim(bstate, peers)

        {:l2, link, _ev} = m ->
          if link in peers, do: feed_shim(bstate, peers), else: LinkBackend.handle_info(m, bstate)
      after
        2000 -> flunk("no backend L2 event received")
      end
    end

    test "Gateway bodies: INCOMING push, then ACCEPT action", %{bstate: bstate, chb: chb} do
      remote = caller(chb, "DB0ME-3")
      assert_receive {:flexapi_monitor, 0, :rx, %Frame{type: :sabm}} = msg, 2000

      {[<<0x86, 0, sabm::binary>>, <<0x87, ref::little-16, 0, sabm::binary>>], bstate} =
        Dispatch.on_info(msg, LinkBackend, bstate)

      {[], bstate} =
        Dispatch.on_action(<<0x18, 2::little-16, ref::little-16>>, LinkBackend, bstate)

      assert {[<<0x81, 2::little-16, 5>>], _} = dispatch_next(bstate, remote)
    end
  end

  # The Gateway's codec core (Dispatch: what the Gateway runs per Port message)
  # over a real AX.25 exchange. The exact push bodies here are what the sidecar's
  # reader folds in and turns into kernel-event pulses (bridge.rs test
  # pushes_pulse_the_matching_kernel_events): CH_STATE -> "FlexNet Channel State",
  # LINK_STATE change -> "FlexNet QSO State Change", RX -> "FlexNet QSO Data".
  test "Gateway pushes for connect / data / disconnect, byte for byte", %{
    bstate: bstate,
    peer: peer
  } do
    alias FluxChannel.FlexApi.Dispatch

    {[<<0x82, 0, 8>>, <<0x85, 0, "BUSCHANNEL", 0>>, <<0x8A, 0, 0::16>>, <<0x88>>], bstate} =
      Dispatch.on_action(<<0x01>>, LinkBackend, bstate)

    connect = <<0x10, 1::little-16, 0, 1, 1, "DB0ME\0DB0PR">>
    {[<<0x81, 1::little-16, 2>>], bstate} = Dispatch.on_action(connect, LinkBackend, bstate)

    {[<<0x81, 1::little-16, 5>>], bstate} = dispatch_next(bstate, peer)

    Link.send_data(peer, "hi")
    {[<<0x80, 1::little-16, 0xF0, "hi">>], bstate} = dispatch_next(bstate, peer)

    {[], bstate} = Dispatch.on_action(<<0x14, 1::little-16, 0>>, LinkBackend, bstate)
    assert {[<<0x81, 1::little-16, 1>>], _} = dispatch_next(bstate, peer)
  end

  # the stand-in sidecar is a shell script
  @tag :tmp_dir
  @tag :unix
  test "the Gateway fills the sidecar mirror at start: port states, idents, READY", %{
    tmp_dir: dir
  } do
    # a stand-in sidecar that records everything the core writes to it
    out = Path.join(dir, "stdin.bin")
    exe = Path.join(dir, "fake_sidecar")
    File.write!(exe, "#!/bin/sh\nexec cat > \"#{out}\"\n")
    File.chmod!(exe, 0o755)
    {:ok, bus} = SharedBus.start_link()
    {:ok, ch} = BusChannel.start_link(bus: bus)

    {:ok, gw} =
      FluxChannel.FlexApi.Gateway.start_link(
        executable: exe,
        backend: LinkBackend,
        backend_opts: [channel: {BusChannel, ch}, local: "DB0ME"]
      )

    want = [<<0x82, 0, 8>>, <<0x85, 0, "BUSCHANNEL", 0>>, <<0x8A, 0, 0::16>>, <<0x88>>]
    framed = for b <- want, into: <<>>, do: <<byte_size(b)::32, b::binary>>

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(20)
             # the start-up pushes come first (later ones: state polls)
             match?({:ok, <<^framed::binary-size(byte_size(framed)), _::binary>>}, File.read(out))
           end),
           "sent before any client could ax_init: #{inspect(File.read(out))}"

    Process.unlink(gw)
    Process.exit(gw, :kill)
  end

  defp dispatch_next(bstate, peer) do
    receive do
      {:l2, _link, {:tx_status, _, _}} ->
        dispatch_next(bstate, peer)

      {:l2, link, _ev} = m when link != peer ->
        FluxChannel.FlexApi.Dispatch.on_info(m, LinkBackend, bstate)

      {:l2, ^peer, _ev} ->
        dispatch_next(bstate, peer)
    after
      2000 -> flunk("no backend L2 event received")
    end
  end

  defp meta(own), do: %{own: own, mode: 1, desc_mode: 1}

  # Receive the next owner-event from the shim's own link (not the peer), fold it
  # into the backend, and return {pushes, new_state}.
  defp feed_backend(bstate, peer) do
    receive do
      {:l2, _link, {:tx_status, _, _}} -> feed_backend(bstate, peer)
      {:l2, link, _ev} = m when link != peer -> LinkBackend.handle_info(m, bstate)
      {:l2, ^peer, _ev} -> feed_backend(bstate, peer)
    after
      2000 -> flunk("no backend L2 event received")
    end
  end
end
