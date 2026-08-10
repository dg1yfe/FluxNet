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

  test "ax_init reports the port up (ch_state 0 = 1)", %{bstate: bstate} do
    assert {[{:ch_state, 0, 1}], _} = LinkBackend.handle_action(:init, bstate)
  end

  test "connect / send / receive over real AX.25 on the bus", %{bstate: bstate, peer: peer} do
    # Connect QSO 1 to DB0PR — starts an L2.Link, SABM goes out, peer accepts.
    {[], bstate} = LinkBackend.handle_action({:connect, 1, "DB0PR"}, bstate)

    # The shim link reaches :connected → a link_state push for the QSO.
    {pushes, bstate} = feed_backend(bstate, peer)
    assert pushes == [{:link_state, 1, 1}]

    # Sending on the QSO really delivers an I-frame to the peer over AX.25.
    {[], bstate} = LinkBackend.handle_action({:send, 1, "hello"}, bstate)
    assert_receive {:l2, ^peer, {:data, "hello"}}, 2000

    # The peer replies → the shim link delivers it → an :rx push for the QSO.
    Link.send_data(peer, "world")
    {pushes, _bstate} = feed_backend(bstate, peer)
    assert pushes == [{:rx, 1, "world"}]
  end

  test "disconnect tears the QSO down and pushes link_state 0", %{bstate: bstate, peer: peer} do
    {[], bstate} = LinkBackend.handle_action({:connect, 1, "DB0PR"}, bstate)
    {[{:link_state, 1, 1}], bstate} = feed_backend(bstate, peer)

    {[], bstate} = LinkBackend.handle_action({:disconnect, 1}, bstate)
    {pushes, _bstate} = feed_backend(bstate, peer)
    assert pushes == [{:link_state, 1, 0}]
  end

  test "monitoring turns received frames into trace pushes", %{bstate: bstate, chb: chb} do
    # enable monitoring — subscribes cha's frame tap to this test process
    {[], bstate} = LinkBackend.handle_action({:monitor_set, true}, bstate)

    # a UI frame crosses the bus; cha receives and taps it
    ui = %{Frame.ui("beacon") | dest: Address.parse("CQ"), src: Address.parse("DB0PR")}
    BusChannel.send_frame(chb, Frame.encode(ui))

    assert_receive {:ax25_monitor, %Frame{} = frame}, 2000
    {pushes, _bstate} = LinkBackend.handle_info({:ax25_monitor, frame}, bstate)
    assert [{:monitor, bytes}] = pushes
    assert {:ok, %Frame{info: "beacon"}} = Frame.decode(bytes)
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

  # Receive the next owner-event from the shim's own link (not the peer), fold it
  # into the backend, and return {pushes, new_state}.
  defp feed_backend(bstate, peer) do
    receive do
      {:l2, link, _ev} = m when link != peer -> LinkBackend.handle_info(m, bstate)
      {:l2, ^peer, _ev} -> feed_backend(bstate, peer)
    after
      2000 -> flunk("no backend L2 event received")
    end
  end
end
