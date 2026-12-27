defmodule FluxChannel.RepeatControlsTest do
  @moduledoc "FD-22 cases 1 and 4. Capture bytes at a peer on each separate medium."
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, DigipeaterNode, SharedBus}
  alias FluxCore.AX25.Address
  alias FluxCore.{PortHeard, Reach}

  test "a repeated frame changes just the H bit and reaches only the destination port" do
    {:ok, heard} = PortHeard.start_link(own: ["N0DIG"])
    parent = self()

    ports =
      for id <- 0..2, into: %{} do
        {:ok, bus} = SharedBus.start_link()
        {:ok, channel} = BusChannel.start_link(bus: bus)
        peer = SharedBus.join(bus, fn bytes -> send(parent, {:heard, id, bytes}) end)
        :ok = SharedBus.link(bus, peer, BusChannel.ref(channel))
        {id, %{channel: channel, mod: BusChannel, bus: bus, peer: peer}}
      end

    digis =
      for {id, port} <- ports, into: %{} do
        {:ok, digi} =
          DigipeaterNode.start_link(
            mod: BusChannel,
            channel: port.channel,
            mycall: "N0DIG",
            port_id: id,
            ports: ports,
            reach: %Reach{heard: heard}
          )

        {id, digi}
      end

    # A directly heard UI on port 1 supplies the route.
    :ok =
      SharedBus.tx(
        ports[1].bus,
        ports[1].peer,
        addr("CQ", true, false) <> addr("N0BBB", false, true) <> <<0x03, 0xF0>>
      )

    drain(ports[1], digis[1])
    assert PortHeard.port_of(heard, "N0BBB") == 1

    # A truncated frame must leave the repeater alive for the next input.
    :ok = SharedBus.tx(ports[0].bus, ports[0].peer, <<0>>)

    for {cmd, body} <- [
          # FRMR
          {false, <<0x87, 0x21, 0, 8>>},
          # SREJ with N(R) and F set
          {false, <<0xBD>>},
          # SABME with P set
          {true, <<0x7F>>},
          # XID
          {true, <<0xAF, 0x82, 0x80, 0, 0>>},
          # TEST
          {true, <<0xF3, 0, 0xFF, 0xC0>>},
          {true, <<0x03, 0xF0, "still here">>}
        ] do
      endpoints = addr("N0BBB", cmd, false) <> addr("N0AAA", not cmd, false)
      incoming = endpoints <> addr("N0DIG", false, true) <> body
      expected = endpoints <> addr("N0DIG", true, true) <> body
      :ok = SharedBus.tx(ports[0].bus, ports[0].peer, incoming)
      assert_receive {:heard, 1, ^expected}, 1_000
    end

    drain(ports[0], digis[0])

    for {_, port} <- ports do
      BusChannel.ref(port.channel)
      :sys.get_state(port.bus)
    end

    refute_received {:heard, _, _}
  end

  defp addr(call, bit, last),
    do: Address.encode(%{Address.parse(call) | command: bit, last: last})

  defp drain(port, digi) do
    :sys.get_state(port.bus)
    BusChannel.ref(port.channel)
    :sys.get_state(digi)
  end
end
