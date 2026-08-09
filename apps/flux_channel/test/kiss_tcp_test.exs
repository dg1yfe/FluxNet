defmodule FluxChannel.KISS.TCPTest do
  @moduledoc """
  End-to-end over **real TCP sockets**: two FluxNet nodes (each a `L2.Link` +
  `KISS.TCP` channel) connect through a TCP relay and complete a connected-mode
  QSO. Exercises the actual socket read/write + KISS deframing path.
  """
  use ExUnit.Case
  alias FluxChannel.KISS.TCP
  alias FluxChannel.TestRelay
  alias FluxCore.L2.Link

  test "two nodes complete a QSO over KISS-over-TCP" do
    {:ok, _relay, port} = TestRelay.start_link()
    me = self()

    {:ok, cha} = TCP.start_link(host: ~c"127.0.0.1", port: port)
    {:ok, chb} = TCP.start_link(host: ~c"127.0.0.1", port: port)

    {:ok, la} =
      Link.start_link(
        local: "AAA-1",
        remote: "BBB-2",
        owner: me,
        tx: fn bytes -> TCP.send_frame(cha, bytes) end,
        t1: 1_000,
        n2: 6
      )

    {:ok, lb} =
      Link.start_link(
        local: "BBB-2",
        remote: "AAA-1",
        owner: me,
        tx: fn bytes -> TCP.send_frame(chb, bytes) end,
        t1: 1_000,
        n2: 6
      )

    :ok = TCP.attach(cha, "AAA-1", "BBB-2", la)
    :ok = TCP.attach(chb, "BBB-2", "AAA-1", lb)

    # connect
    Link.connect(la)
    assert_receive {:l2, ^la, :connected}, 2_000
    assert_receive {:l2, ^lb, :connected}, 2_000

    # data A -> B
    Link.send_data(la, "CQ CQ de AAA over TCP")
    assert_receive {:l2, ^lb, {:data, "CQ CQ de AAA over TCP"}}, 2_000

    # data B -> A
    Link.send_data(lb, "AAA de BBB, 599")
    assert_receive {:l2, ^la, {:data, "AAA de BBB, 599"}}, 2_000

    # disconnect
    Link.disconnect(la)
    assert_receive {:l2, ^la, {:disconnected, _}}, 2_000
    assert_receive {:l2, ^lb, {:disconnected, _}}, 2_000
  end

  for crc <- [:rmnc, :smack] do
    test "two nodes complete a QSO over KISS-over-TCP with the #{crc} link CRC" do
      {:ok, _relay, port} = TestRelay.start_link()
      me = self()

      {:ok, cha} = TCP.start_link(host: ~c"127.0.0.1", port: port, crc: unquote(crc))
      {:ok, chb} = TCP.start_link(host: ~c"127.0.0.1", port: port, crc: unquote(crc))

      {:ok, la} =
        Link.start_link(
          local: "AAA-1",
          remote: "BBB-2",
          owner: me,
          tx: fn b -> TCP.send_frame(cha, b) end,
          t1: 1_000,
          n2: 6
        )

      {:ok, lb} =
        Link.start_link(
          local: "BBB-2",
          remote: "AAA-1",
          owner: me,
          tx: fn b -> TCP.send_frame(chb, b) end,
          t1: 1_000,
          n2: 6
        )

      :ok = TCP.attach(cha, "AAA-1", "BBB-2", la)
      :ok = TCP.attach(chb, "BBB-2", "AAA-1", lb)

      Link.connect(la)
      assert_receive {:l2, ^la, :connected}, 2_000
      assert_receive {:l2, ^lb, :connected}, 2_000

      Link.send_data(la, "CQ with a link CRC")
      assert_receive {:l2, ^lb, {:data, "CQ with a link CRC"}}, 2_000

      Link.disconnect(la)
      assert_receive {:l2, ^la, {:disconnected, _}}, 2_000
    end
  end

  test "monitor/2 delivers heard frames to a subscriber" do
    {:ok, _relay, port} = TestRelay.start_link()
    me = self()

    {:ok, cha} = TCP.start_link(host: ~c"127.0.0.1", port: port)
    {:ok, chb} = TCP.start_link(host: ~c"127.0.0.1", port: port)

    {:ok, la} =
      Link.start_link(
        local: "AAA-1",
        remote: "BBB-2",
        owner: me,
        tx: fn b -> TCP.send_frame(cha, b) end,
        t1: 1_000,
        n2: 6
      )

    {:ok, lb} =
      Link.start_link(
        local: "BBB-2",
        remote: "AAA-1",
        owner: me,
        tx: fn b -> TCP.send_frame(chb, b) end,
        t1: 1_000,
        n2: 6
      )

    :ok = TCP.attach(cha, "AAA-1", "BBB-2", la)
    :ok = TCP.attach(chb, "BBB-2", "AAA-1", lb)
    :ok = TCP.monitor(cha, me)

    Link.connect(la)
    # B's UA (a response to our SABM) is heard at A's channel
    assert_receive {:ax25_monitor, %FluxCore.AX25.Frame{type: :ua}}, 2_000
  end
end
