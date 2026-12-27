defmodule FluxChannel.DigipeatCrossPortTest do
  @moduledoc "Which port a digipeated frame goes out on, when there are several."
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, DigipeaterNode, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.{PortHeard, Reach, StaticRoute}

  # ports 0 and 1 digipeat, port 2 does not; each its own medium with one station
  setup do
    {:ok, heard} = PortHeard.start_link(own: ["DIGI"])

    ports =
      for id <- 0..2, into: %{} do
        {:ok, bus} = SharedBus.start_link()
        {:ok, near} = BusChannel.start_link(bus: bus)
        {:ok, far} = BusChannel.start_link(bus: bus)
        :ok = SharedBus.link(bus, BusChannel.ref(near), BusChannel.ref(far))
        {id, %{mod: BusChannel, channel: near, far: far}}
      end

    {routes, []} = StaticRoute.parse([%{"dest" => "STATIC", "port" => 1}], [0, 1, 2])
    reach = %Reach{routes: routes, heard: heard}

    for id <- [0, 1] do
      {:ok, _} =
        DigipeaterNode.start_link(
          mod: BusChannel,
          channel: ports[id].channel,
          mycall: "DIGI",
          port_id: id,
          ports: Map.take(ports, [0, 1]),
          reach: reach
        )
    end

    # what was heard on port 2, which has no digipeater
    PortHeard.record(heard, 2, ui("CQ", "OFF"))
    for {_, p} <- ports, do: :ok = BusChannel.monitor(p.far, self())
    %{ports: ports, heard: heard}
  end

  defp ui(dest, src, digis \\ []) do
    digis = Enum.map(digis, &Address.parse/1)
    %{Frame.ui("x") | dest: Address.parse(dest), src: Address.parse(src), digis: digis}
  end

  defp send_from(ports, id, frame),
    do: BusChannel.send_frame(ports[id].far, Frame.encode(frame))

  # the ports whose far end got a frame after `frame` arrived on port 0
  defp out(ctx, frame) do
    before = counts(ctx.ports)
    send_from(ctx.ports, 0, frame)
    Process.sleep(150)
    Enum.sort(for {id, n} <- counts(ctx.ports), n > before[id], do: id)
  end

  defp counts(ports),
    do: Map.new(ports, fn {id, p} -> {id, elem(FluxChannel.PortMode.frames(p.far), 1)} end)

  test "to the next station's port; else back on the receiving one; never both", ctx do
    # nothing known yet, and pseudo destinations: the receiving port
    assert out(ctx, ui("APRS", "USR", ["DIGI"])) == [0]

    # FAR-1 is heard on port 1
    send_from(ctx.ports, 1, ui("CQ", "FAR-1"))
    Process.sleep(100)

    assert out(ctx, ui("FAR-1", "USR", ["DIGI"])) == [1]
    assert out(ctx, ui("STATIC", "USR", ["DIGI"])) == [1]
    # the next station is the next digipeater, not the destination
    assert out(ctx, ui("APRS", "USR", ["DIGI", "FAR-1"])) == [1]
    assert out(ctx, ui("FAR-1", "USR", ["DIGI", "NOONE"])) == [0]
    # known on a port without digipeating: stay
    assert out(ctx, ui("OFF", "USR", ["DIGI"])) == [0]
    # known on the receiving port (the sender of the frames above)
    assert out(ctx, ui("USR", "USR2", ["DIGI"])) == [0]
  end

  test "the port changes only for a next station reached there without a digipeater", ctx do
    alias FluxCore.L3.Router
    {:ok, router} = Router.start_link(advertise_ms: 60_000)
    :ok = Router.add_neighbor(router, "NBR", cost: 1)
    Router.learn(router, "NBR", [{"LEARNED", 3}])

    {routes, []} =
      StaticRoute.parse(
        [
          %{"dest" => "BEHIND", "port" => 1, "via" => ["RELAY"]},
          %{"dest" => "BOTH", "port" => 1}
        ],
        [0, 1]
      )

    reach = %Reach{routes: routes, router: router, neighbor_port: %{"NBR" => 1}, heard: ctx.heard}
    ports = %{0 => :port0, 1 => :port1}

    out_port = fn dest, via ->
      {:repeat, f} = FluxCore.AX25.Digipeater.repeat(ui(dest, "USR", ["DIGI" | via]), "DIGI")
      DigipeaterNode.out_port(f, 0, ports, reach)
    end

    # the frame does not name the neighbour, so nobody would repeat it there
    assert out_port.("LEARNED", []) == 0
    # nor the digipeater of a static route
    assert out_port.("BEHIND", []) == 0
    assert out_port.("NBR", []) == 0

    # heard directly on the other port: there
    PortHeard.record(ctx.heard, 1, ui("CQ", "LEARNED"))
    PortHeard.record(ctx.heard, 1, ui("CQ", "NBR"))
    assert out_port.("LEARNED", []) == 1
    assert out_port.("LEARNED", ["NBR"]) == 1

    # also heard directly on the receiving port, before or after: stay
    PortHeard.record(ctx.heard, 0, ui("CQ", "TWICE"))
    PortHeard.record(ctx.heard, 1, ui("CQ", "TWICE"))
    assert out_port.("TWICE", []) == 0
    PortHeard.record(ctx.heard, 0, ui("CQ", "LEARNED"))
    PortHeard.record(ctx.heard, 1, ui("CQ", "LEARNED"))
    assert out_port.("LEARNED", []) == 0

    # a static route without via, unless the station is heard here
    assert out_port.("BOTH", []) == 1
    PortHeard.record(ctx.heard, 0, ui("CQ", "BOTH"))
    assert out_port.("BOTH", []) == 0
  end
end
