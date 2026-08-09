defmodule FluxChannel.DigipeatQsoTest do
  @moduledoc """
  A 3-station digipeated QSO on a shared medium with realistic topology:
  A ↔ DIGI ↔ B, where **A and B cannot hear each other directly**. The QSO only
  completes if the digipeater actually repeats each frame.
  """
  use ExUnit.Case
  alias FluxChannel.{BusChannel, DigipeaterNode, SharedBus}
  alias FluxCore.L2.Link

  test "A connects to B only via the digipeater, exchanges data, disconnects" do
    {:ok, bus} = SharedBus.start_link()
    {:ok, cha} = BusChannel.start_link(bus: bus)
    {:ok, chd} = BusChannel.start_link(bus: bus)
    {:ok, chb} = BusChannel.start_link(bus: bus)

    # Topology: A <-> DIGI <-> B (A and B are NOT linked directly).
    :ok = SharedBus.link(bus, BusChannel.ref(cha), BusChannel.ref(chd))
    :ok = SharedBus.link(bus, BusChannel.ref(chd), BusChannel.ref(chb))

    {:ok, _digi} = DigipeaterNode.start_link(mod: BusChannel, channel: chd, mycall: "DIGI")

    me = self()

    {:ok, la} =
      Link.start_link(
        local: "AAA-1",
        remote: "BBB-2",
        path: ["DIGI"],
        owner: me,
        tx: fn b -> BusChannel.send_frame(cha, b) end,
        t1: 2_000,
        n2: 8
      )

    {:ok, lb} =
      Link.start_link(
        local: "BBB-2",
        remote: "AAA-1",
        owner: me,
        tx: fn b -> BusChannel.send_frame(chb, b) end,
        t1: 2_000,
        n2: 8
      )

    :ok = BusChannel.attach(cha, "AAA-1", "BBB-2", la)
    :ok = BusChannel.attach(chb, "BBB-2", "AAA-1", lb)

    Link.connect(la)
    assert_receive {:l2, ^la, :connected}, 3_000
    assert_receive {:l2, ^lb, :connected}, 3_000

    Link.send_data(la, "digipeated hello")
    assert_receive {:l2, ^lb, {:data, "digipeated hello"}}, 3_000

    # reply travels back through DIGI (path auto-reversed by B)
    Link.send_data(lb, "heard you via DIGI")
    assert_receive {:l2, ^la, {:data, "heard you via DIGI"}}, 3_000

    Link.disconnect(la)
    assert_receive {:l2, ^la, {:disconnected, _}}, 3_000
    assert_receive {:l2, ^lb, {:disconnected, _}}, 3_000
  end

  test "without the digipeater, A and B cannot connect (proves the topology)" do
    {:ok, bus} = SharedBus.start_link()
    {:ok, cha} = BusChannel.start_link(bus: bus)
    {:ok, chd} = BusChannel.start_link(bus: bus)
    {:ok, chb} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(cha), BusChannel.ref(chd))
    :ok = SharedBus.link(bus, BusChannel.ref(chd), BusChannel.ref(chb))
    # NOTE: no DigipeaterNode started

    me = self()

    {:ok, la} =
      Link.start_link(
        local: "AAA-1",
        remote: "BBB-2",
        path: ["DIGI"],
        owner: me,
        tx: fn b -> BusChannel.send_frame(cha, b) end,
        t1: 150,
        n2: 3
      )

    {:ok, lb} =
      Link.start_link(
        local: "BBB-2",
        remote: "AAA-1",
        owner: me,
        tx: fn b -> BusChannel.send_frame(chb, b) end,
        t1: 150,
        n2: 3
      )

    :ok = BusChannel.attach(cha, "AAA-1", "BBB-2", la)
    :ok = BusChannel.attach(chb, "BBB-2", "AAA-1", lb)

    Link.connect(la)
    refute_receive {:l2, ^lb, :connected}, 500
    assert_receive {:l2, ^la, {:disconnected, :timeout}}, 2_000
  end
end
