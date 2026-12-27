defmodule FluxChannel.BadAddressTest do
  @moduledoc """
  A callsign with a "-" on air is not a callsign: the frame is dropped, and the
  channel and the digipeater stay up.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, DigipeaterNode, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.PortHeard
  alias FluxCore.Reach

  defp ui(dest, src, digis) do
    %{Frame.ui("x") | dest: dest, src: src, digis: digis}
  end

  defp a(text), do: Address.parse(text)

  test "a frame with a '-' in any address is dropped; channel and digipeater live on" do
    {:ok, bus} = SharedBus.start_link()
    {:ok, near} = BusChannel.start_link(bus: bus)
    {:ok, far} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(near), BusChannel.ref(far))
    {:ok, heard} = PortHeard.start_link([])

    {:ok, digi} =
      DigipeaterNode.start_link(
        mod: BusChannel,
        channel: near,
        mycall: "N0DIGI",
        reach: %Reach{heard: heard}
      )

    :ok = BusChannel.monitor(near, self())
    :ok = BusChannel.monitor(far, self())
    Process.flag(:trap_exit, true)

    odd = %Address{call: "A-B", ssid: 0}
    odd_ssid = %Address{call: "A-3", ssid: 5}

    for bad <- [
          ui(odd, a("N0USR"), [a("N0DIGI")]),
          ui(a("N0TGT"), odd_ssid, [a("N0DIGI")]),
          ui(a("N0TGT"), a("N0USR"), [a("N0DIGI"), odd])
        ] do
      :ok = BusChannel.send_frame(far, Frame.encode(bad))
    end

    refute_receive {:ax25_monitor, _}, 300
    assert Process.alive?(digi)
    assert Process.alive?(near)

    # the next good frame is repeated as usual
    :ok = BusChannel.send_frame(far, Frame.encode(ui(a("N0TGT"), a("N0USR"), [a("N0DIGI")])))
    assert_receive {:ax25_monitor, %Frame{digis: [%{call: "N0DIGI", command: true}]}}, 500
  end
end
