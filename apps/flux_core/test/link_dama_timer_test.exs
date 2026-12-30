defmodule FluxCore.L2.LinkDamaTimerTest do
  @moduledoc """
  A DAMA master's link: the port's scheduler keeps T1 only while the link is up.
  A call, a disconnect and an enquiry end by themselves, whatever else the
  station sends meanwhile.
  """
  # not async: the DAMA tick is application-wide
  use ExUnit.Case, async: false
  import FluxCore.LinkHelper
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  setup do
    before = Application.get_env(:flux_core, :dama)
    Application.put_env(:flux_core, :dama, tick_ms: 1)

    on_exit(fn ->
      if before,
        do: Application.put_env(:flux_core, :dama, before),
        else: Application.delete_env(:flux_core, :dama)
    end)
  end

  defp master(opts \\ []) do
    {:ok, a} = start(Keyword.merge([t1: 100, t3: 60_000, n2: 3], opts))
    a
  end

  # a frame from the station, as the master's port hands it over
  defp from_station(a, frame) do
    bytes = Frame.encode(%{frame | dest: Address.parse("AAA-1"), src: Address.parse("BBB-2")})
    Link.deliver(a, bytes, %{role: :master, coord: self(), scale: 0})
  end

  defp types, do: Enum.map(drain_tx([], 1_500), & &1.type)

  test "calls crossed, the station's SABM again: our SABM goes on, and the call ends" do
    a = master()
    Link.connect(a)
    assert %Frame{type: :sabm} = next_tx()
    from_station(a, Frame.sabm(true))
    from_station(a, Frame.sabm(true))

    assert :sabm in types()
    assert_receive {:l2, ^a, {:disconnected, :timeout}}, 10_000
  end

  test "a frame other than the UA during our DISC: the DISC goes on, and the link ends" do
    a = master()
    from_station(a, Frame.sabm(true))
    assert %Frame{type: :ua} = next_tx()
    Link.disconnect(a)
    assert %Frame{type: :disc} = next_tx()
    from_station(a, Frame.rr(0, false, false))

    assert :disc in types()
    assert_receive {:l2, ^a, {:disconnected, :timeout}}, 10_000
  end

  # T3 runs from the SABM to the first frame or poll after it
  test "a frame that does not answer our enquiry: it is asked again, and the link ends" do
    a = master(t3: 50)
    from_station(a, Frame.sabm(true))
    assert %Frame{type: :ua} = next_tx()
    assert %Frame{type: :rr, command: true, pf: true} = next_tx(2_000)
    from_station(a, Frame.rr(0, false, false))

    assert :rr in types()
    assert_receive {:l2, ^a, {:disconnected, :timeout}}, 10_000
  end

  test "an enquiry that was answered leaves no T1 behind" do
    a = master(t3: 50)
    from_station(a, Frame.sabm(true))
    assert %Frame{type: :ua} = next_tx()
    assert %Frame{type: :rr, command: true, pf: true} = next_tx(2_000)
    from_station(a, Frame.rr(0, false, true))

    assert types() == []
    assert Link.state(a) == :connected
  end
end
