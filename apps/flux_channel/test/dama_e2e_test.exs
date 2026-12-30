defmodule FluxChannel.DamaE2ETest do
  @moduledoc """
  DAMA between two FluxNet stations over AXUDP on loopback: A's port is a
  master (`m`), B's port has no mode letters and becomes a slave when A's
  marked UA arrives. B connects, data goes both ways, B disconnects.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.AXUDP
  alias FluxCore.AX25.Frame
  alias FluxCore.L2.Link

  @m FluxCore.PortMode.dama_master()

  defp link(ch, local, remote, owner) do
    {:ok, l} =
      Link.start_link(local: local, remote: remote, tx: &AXUDP.send_frame(ch, &1), owner: owner)

    :ok = AXUDP.attach(ch, local, remote, l)
    l
  end

  # B's channel as seen by this process: {ms, :rx | :tx, frame}
  defp air(acc) do
    receive do
      {:ax25_monitor, f} -> air([{now(), :rx, f} | acc])
      {:ax25_monitor_tx, f} -> air([{now(), :tx, f} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @tag timeout: 60_000
  test "master and slave: connect, data both ways, disconnect" do
    {:ok, a} = AXUDP.start_link(port: 0, port_mode: @m)
    {:ok, b} = AXUDP.start_link(port: 0)
    :ok = AXUDP.add_peer(a, ~c"127.0.0.1", AXUDP.port(b))
    :ok = AXUDP.add_peer(b, ~c"127.0.0.1", AXUDP.port(a))
    :ok = FluxChannel.Monitor.subscribe(b)

    me = self()
    owner_a = spawn_link(fn -> relay(me, :a) end)
    la = link(a, "N0MST", "N0SLV", owner_a)
    lb = link(b, "N0SLV", "N0MST", self())

    # the first connect: a normal SABM with P; A's marked UA makes B a slave
    Link.connect(lb)
    assert_receive {:l2, ^lb, :connected}, 2_000
    assert_receive {:a, {:l2, ^la, :connected}}, 2_000
    Process.sleep(100)
    assert FluxChannel.Dama.info(FluxChannel.PortMode.dama(b)).slave_mode

    Link.send_data(la, "from the master\r")
    Link.send_data(lb, "from the slave\r")
    assert_receive {:l2, ^lb, {:data, "from the master\r"}}, 10_000
    assert_receive {:a, {:l2, ^la, {:data, "from the slave\r"}}}, 10_000

    Link.disconnect(lb)
    assert_receive {:l2, ^lb, {:disconnected, :local}}, 10_000
    assert_receive {:a, {:l2, ^la, {:disconnected, :remote}}}, 10_000

    log = air([])
    from_a = for {t, :rx, %Frame{src: %{call: "N0MST"}} = f} <- log, do: {t, f}
    from_b = for {t, :tx, %Frame{src: %{call: "N0SLV"}} = f} <- log, do: {t, f}

    # nothing was lost, so nothing is sent twice by either side
    for frames <- [from_a, from_b] do
      sent = for {_, %Frame{type: :i} = f} <- frames, do: f.info
      assert sent == Enum.uniq(sent)
    end

    # A marks all it sends; B never does
    assert from_a != [] and Enum.all?(from_a, fn {_, f} -> f.dama end)
    refute Enum.any?(from_b, fn {_, f} -> f.dama end)

    # after the first SABM, B sends only in an opening: right after a marked
    # command with P from A
    polls = for {t, f} <- from_a, f.command and f.pf, do: t

    for {t, f} <- tl(from_b) do
      assert Enum.any?(polls, &(&1 <= t and t - &1 <= 150)),
             "B sent #{f.type} at #{t} outside a poll opening"
    end
  end

  defp relay(to, tag) do
    receive do
      msg -> send(to, {tag, msg})
    end

    relay(to, tag)
  end
end
