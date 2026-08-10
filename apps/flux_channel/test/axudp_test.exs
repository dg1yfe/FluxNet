defmodule FluxChannel.AXUDPTest do
  @moduledoc """
  End-to-end over **real UDP sockets**: two FluxNet stations (each a `L2.Link` +
  `AXUDP` channel) exchange AX.25 frames as UDP datagrams on localhost and
  complete a connected-mode QSO. Exercises the actual `gen_udp` send/recv path,
  the appended CRC-16/X-25 FCS, and source-peer authentication.
  """
  use ExUnit.Case
  alias FluxChannel.AXUDP
  alias FluxCore.L2.Link

  # Two AXUDP channels bound to ephemeral ports, peered to each other.
  defp peered_pair do
    {:ok, cha} = AXUDP.start_link(port: 0)
    pa = AXUDP.port(cha)
    {:ok, chb} = AXUDP.start_link(port: 0, peers: [{~c"127.0.0.1", pa}])
    pb = AXUDP.port(chb)
    :ok = AXUDP.add_peer(cha, ~c"127.0.0.1", pb)
    {cha, chb}
  end

  test "two stations complete a QSO over AXUDP" do
    {cha, chb} = peered_pair()
    me = self()

    {:ok, la} =
      Link.start_link(
        local: "AAA-1",
        remote: "BBB-2",
        owner: me,
        tx: fn bytes -> AXUDP.send_frame(cha, bytes) end,
        t1: 1_000,
        n2: 6
      )

    {:ok, lb} =
      Link.start_link(
        local: "BBB-2",
        remote: "AAA-1",
        owner: me,
        tx: fn bytes -> AXUDP.send_frame(chb, bytes) end,
        t1: 1_000,
        n2: 6
      )

    :ok = AXUDP.attach(cha, "AAA-1", "BBB-2", la)
    :ok = AXUDP.attach(chb, "BBB-2", "AAA-1", lb)

    Link.connect(la)
    assert_receive {:l2, ^la, :connected}, 2_000
    assert_receive {:l2, ^lb, :connected}, 2_000

    Link.send_data(la, "CQ CQ de AAA over AXUDP")
    assert_receive {:l2, ^lb, {:data, "CQ CQ de AAA over AXUDP"}}, 2_000

    Link.send_data(lb, "AAA de BBB, 599 in NET/ROM land")
    assert_receive {:l2, ^la, {:data, "AAA de BBB, 599 in NET/ROM land"}}, 2_000

    Link.disconnect(la)
    assert_receive {:l2, ^la, {:disconnected, _}}, 2_000
    assert_receive {:l2, ^lb, {:disconnected, _}}, 2_000
  end

  test "monitor/2 delivers heard frames to a subscriber" do
    {cha, chb} = peered_pair()
    me = self()

    {:ok, la} =
      Link.start_link(
        local: "AAA-1",
        remote: "BBB-2",
        owner: me,
        tx: fn b -> AXUDP.send_frame(cha, b) end,
        t1: 1_000,
        n2: 6
      )

    {:ok, lb} =
      Link.start_link(
        local: "BBB-2",
        remote: "AAA-1",
        owner: me,
        tx: fn b -> AXUDP.send_frame(chb, b) end,
        t1: 1_000,
        n2: 6
      )

    :ok = AXUDP.attach(cha, "AAA-1", "BBB-2", la)
    :ok = AXUDP.attach(chb, "BBB-2", "AAA-1", lb)
    :ok = AXUDP.monitor(cha, me)

    Link.connect(la)
    # Our own SABM is monitored as a *transmitted* frame (a packet monitor shows TX)...
    assert_receive {:ax25_monitor_tx, %FluxCore.AX25.Frame{type: :sabm}}, 2_000
    # ...and B's UA (a response to it) is heard as a *received* frame.
    assert_receive {:ax25_monitor, %FluxCore.AX25.Frame{type: :ua}}, 2_000
  end

  test "datagrams from an unconfigured peer are dropped" do
    me = self()
    # Receiver only trusts a bogus peer; frames from an unlisted source are ignored.
    {:ok, rx} = AXUDP.start_link(port: 0, peers: [{~c"127.0.0.1", 1}])
    prx = AXUDP.port(rx)
    {:ok, tx} = AXUDP.start_link(port: 0, peers: [{~c"127.0.0.1", prx}])

    {:ok, lrx} =
      Link.start_link(
        local: "RXX-1",
        remote: "TXX-1",
        owner: me,
        tx: fn b -> AXUDP.send_frame(rx, b) end
      )

    :ok = AXUDP.attach(rx, "RXX-1", "TXX-1", lrx)
    :ok = AXUDP.monitor(rx, me)

    # A well-formed UI frame TXX-1 -> RXX-1, sent from an untrusted source port.
    alias FluxCore.AX25.{Address, Frame}

    frame =
      %{
        Frame.ui("hello", 0xF0)
        | dest: Address.parse("RXX-1"),
          src: Address.parse("TXX-1")
      }
      |> Frame.encode()

    AXUDP.send_frame(tx, frame)
    refute_receive {:ax25_monitor, _}, 300
  end
end
