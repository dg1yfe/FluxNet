defmodule FluxNode.DiscoveryTest do
  @moduledoc """
  Mode a discovery against announcements that nothing follows: anyone can send
  one with any call.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L3.Router
  alias FluxCore.Reach
  alias FluxNode.Discovery

  @keep 400

  setup do
    test = self()
    bus = start_supervised!({SharedBus, []})
    ch = start_supervised!({BusChannel, bus: bus, port_mode: mode_a()}, id: :near)
    far = start_supervised!({BusChannel, bus: bus}, id: :far)
    :ok = SharedBus.link(bus, BusChannel.ref(ch), BusChannel.ref(far))

    spawn_link(fn ->
      :ok = BusChannel.monitor(far, self())
      send(test, :ready)
      monitor(test)
    end)

    assert_receive :ready

    router =
      start_supervised!({Router, mode: :connected, own: %{call: "N0NODE", lo: 0, hi: 2}})

    node = %{call: "N0NODE", lo: 0, hi: 2, ports: %{0 => 0}, direct: MapSet.new()}
    reach = %Reach{node: node, router: router, neighbor_port: %{"N0CFG" => 0}}

    start_supervised!(
      {Discovery,
       reach: reach,
       ports: %{0 => %{port_id: 0, mod: BusChannel, channel: ch}},
       link_opts: [t1: 500, n2: 2],
       unproven_ms: @keep}
    )

    %{far: far}
  end

  defp mode_a, do: elem(FluxCore.PortMode.parse("a"), 0)

  defp monitor(test) do
    receive do
      {:ax25_monitor, f} -> send(test, {:wire, f})
    end

    monitor(test)
  end

  defp announce(call) do
    ui = %{Frame.ui("", 0xCE) | src: Address.parse(call), dest: Address.parse("FLXNET")}
    Discovery.receive_announcement(ui, 0)
  end

  defp member?(call), do: Discovery.member?(0, call)

  defp send_to_node(far, call, frame) do
    f = %{frame | src: Address.parse(call), dest: Address.parse("N0NODE")}
    BusChannel.send_frame(far, Frame.encode(f))
  end

  # a lower call that dials us and greets: a routing node
  defp greet(far, call) do
    announce(call)
    assert member?(call)
    send_to_node(far, call, Frame.sabm(true))
    assert_receive {:wire, %Frame{type: :ua}}, 1_000
    assert_receive {:wire, %Frame{type: :i, info: "02   \r"}}, 1_000
    send_to_node(far, call, Frame.info(0, 1, "03   \r", false, 0xCE))
    assert_receive {:wire, %Frame{type: :i, info: "2" <> _}}, 1_000
  end

  test "one announcement that nothing follows is soon forgotten" do
    announce("N0USR")
    assert member?("N0USR")
    Process.sleep(@keep + 200)
    refute member?("N0USR")
  end

  test "a call that keeps announcing is kept while it does" do
    for _ <- 1..5 do
      announce("N0USR")
      Process.sleep(div(@keep, 2))
    end

    assert member?("N0USR")
    Process.sleep(@keep + 200)
    refute member?("N0USR")
  end

  test "a discovered call that sends ordinary text is forgotten at once", %{far: far} do
    announce("N0AAA")
    assert member?("N0AAA")
    send_to_node(far, "N0AAA", Frame.sabm(true))
    assert_receive {:wire, %Frame{type: :ua}}, 1_000
    send_to_node(far, "N0AAA", Frame.info(0, 1, "help\r", false, 0xF0))
    assert_receive {:wire, %Frame{type: :disc}}, 1_000
    refute member?("N0AAA")
  end

  test "invented calls do not keep out or push out real and configured neighbours", %{far: far} do
    greet(far, "N0AAA")
    for i <- 1..25, do: announce("N9F#{i}")
    # 20 slots, one of them the configured neighbour's
    assert Enum.count(1..25, &member?("N9F#{&1}")) == 18
    announce("N0REAL")
    assert member?("N0REAL")
    assert member?("N0AAA")
    refute member?("N0CFG")
    Process.sleep(@keep + 200)
    refute member?("N0REAL")
    # a neighbour that greeted stays under the three-chances rule
    assert member?("N0AAA")
  end
end
