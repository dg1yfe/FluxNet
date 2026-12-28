defmodule FluxChannel.ThroughTest do
  use ExUnit.Case, async: true
  alias FluxChannel.{BusChannel, Claims, Monitor, SharedBus, Through}
  alias FluxCore.AX25.{Address, Frame}

  setup do
    test = self()

    ports =
      for id <- 0..2 do
        bus = start_supervised!({SharedBus, []}, id: {:bus, id})
        channel = start_supervised!({BusChannel, bus: bus}, id: {:near, id})
        far = start_supervised!({BusChannel, bus: bus}, id: {:far, id})
        :ok = SharedBus.link(bus, BusChannel.ref(channel), BusChannel.ref(far))

        spawn_link(fn ->
          Process.monitor(test)
          :ok = BusChannel.monitor(far, self())
          send(test, {:ready, id})
          monitor(test, id)
        end)

        assert_receive {:ready, ^id}

        %{
          mod: BusChannel,
          channel: channel,
          port_id: id,
          far: far,
          through_t1: 500,
          link_opts: [t1: 500, n2: 3]
        }
      end

    [rx, tx, unrelated] = ports
    %{rx: rx, tx: tx, unrelated: unrelated}
  end

  defp monitor(test, id) do
    receive do
      {:DOWN, _, :process, ^test, _} ->
        :ok

      {:ax25_monitor, frame} ->
        send(test, {:wire, id, frame})
        monitor(test, id)

      _ ->
        monitor(test, id)
    end
  end

  defp frame(f, src, dest, path) do
    digis = Enum.map(path, fn {call, passed} -> %{Address.parse(call) | command: passed} end)
    %{f | src: Address.parse(src), dest: Address.parse(dest), digis: digis}
  end

  defp caller_frame(f),
    do: frame(f, "N0AAA", "N0BBB", [{"N0PREV", true}, {"N0NOD", false}, {"N0NEXT", false}])

  defp target_frame(f),
    do: frame(f, "N0BBB", "N0AAA", [{"N0NEXT", true}, {"N0NOD-1", false}, {"N0PREV", false}])

  defp rewritten(f),
    do: frame(f, "N0AAA", "N0BBB", [{"N0PREV", true}, {"N0NOD-1", true}, {"N0NEXT", false}])

  defp send_from(port, f), do: BusChannel.send_frame(port.far, Frame.encode(f))

  defp addresses(f),
    do:
      {Address.to_string(f.src), Address.to_string(f.dest),
       Enum.map(f.digis, &{Address.to_string(&1), Address.repeated?(&1)})}

  defp start_attempt(c) do
    assert :ok =
             Through.start(
               c.rx,
               c.tx,
               caller_frame(Frame.sabm(true)),
               rewritten(Frame.sabm(true))
             )

    assert_receive {:wire, 1, %Frame{type: :sabm} = out}
    assert addresses(out) == addresses(rewritten(Frame.sabm(true)))
  end

  defp accept(c) do
    send_from(c.tx, target_frame(Frame.ua(true)))
    assert_receive {:wire, 0, %Frame{type: :ua} = ua}

    assert addresses(ua) ==
             {"N0BBB", "N0AAA", [{"N0NEXT", true}, {"N0NOD", true}, {"N0PREV", false}]}
  end

  test "SABM joins two links after the target accepts, with exact port/path claims", c do
    start_attempt(c)
    assert Claims.claimed?(caller_frame(Frame.sabm(true)), c.rx.channel)
    refute Claims.claimed?(caller_frame(Frame.sabm(true)), c.unrelated.channel)
    refute Claims.claimed?(%{caller_frame(Frame.sabm(true)) | digis: []}, c.rx.channel)
    assert Claims.through_outgoing?(rewritten(Frame.sabm(true)), c.tx.channel)
    refute Claims.through_outgoing?(rewritten(Frame.sabm(true)), c.rx.channel)
    refute Claims.claimed?(caller_frame(Frame.ui("x")), c.rx.channel)
    refute Claims.through_outgoing?(rewritten(Frame.ui("x")), c.tx.channel)
    send_from(c.rx, caller_frame(Frame.sabm(true)))

    assert :ok =
             Through.start(
               c.rx,
               c.tx,
               caller_frame(Frame.sabm(true)),
               rewritten(Frame.sabm(true))
             )

    refute_receive {:wire, _, _}, 80
    send_from(c.unrelated, target_frame(Frame.ua(true)))
    refute_receive {:wire, _, _}, 80
    accept(c)

    send_from(c.rx, caller_frame(Frame.info(0, 0, "first", false, 0xCC)))
    assert_receive {:wire, 0, %Frame{type: :rr, nr: 1}}
    assert_receive {:wire, 1, %Frame{type: :i, ns: 0, nr: 0, pid: 0xCC, info: "first"}}
    send_from(c.tx, target_frame(Frame.rr(1, false, false)))
    refute_receive {:wire, _, _}, 30

    send_from(c.tx, target_frame(Frame.info(0, 1, "reply", false)))
    assert_receive {:wire, 1, %Frame{type: :rr, nr: 1}}
    assert_receive {:wire, 0, %Frame{type: :i, ns: 0, nr: 1, info: "reply"}}
    send_from(c.rx, caller_frame(Frame.rr(1, false, false)))
    refute_receive {:wire, _, _}, 30

    send_from(c.rx, caller_frame(Frame.disc(true)))
    assert_receive {:wire, 0, %Frame{type: :ua}}
    assert_receive {:wire, 1, %Frame{type: :disc}}
    send_from(c.tx, target_frame(Frame.ua(true)))
    refute_receive {:wire, _, _}, 30
  end

  test "target DM refuses the caller, preserving the addressed ingress SSID", c do
    :ok = Monitor.subscribe(c.tx.channel, self(), through: true)
    start_attempt(c)
    send_from(c.tx, target_frame(Frame.dm(true)))
    assert_receive {:ax25_monitor_claimed, %Frame{type: :dm}}
    assert_receive {:wire, 0, %Frame{type: :dm} = dm}

    assert addresses(dm) ==
             {"N0BBB", "N0AAA", [{"N0NEXT", true}, {"N0NOD", true}, {"N0PREV", false}]}

    refute_receive {:wire, _, _}, 30
  end

  test "two users on the same port have a joined connection", c do
    assert :ok =
             Through.start(
               c.rx,
               c.rx,
               caller_frame(Frame.sabm(true)),
               rewritten(Frame.sabm(true))
             )

    assert_receive {:wire, 0, %Frame{type: :sabm}}
    send_from(c.rx, target_frame(Frame.ua(true)))
    assert_receive {:wire, 0, %Frame{type: :ua}}
    send_from(c.rx, target_frame(Frame.disc(true)))
    assert_receive {:wire, 0, %Frame{type: :ua}}
    assert_receive {:wire, 0, %Frame{type: :disc} = disc}
    assert Address.to_string(disc.dest) == "N0AAA"
    send_from(c.rx, caller_frame(Frame.ua(true)))
  end

  test "closing a channel removes both claims without moving the links", c do
    start_attempt(c)
    accept(c)
    :ok = stop_supervised({:near, 0})
    refute_receive {:wire, _, _}, 100
    refute Claims.claimed?(caller_frame(Frame.sabm(true)), c.rx.channel)
    refute Claims.through_outgoing?(rewritten(Frame.sabm(true)), c.tx.channel)
  end

  test "silent target sends no UA, DM or automatic SABM retry; caller may try again", c do
    start_attempt(c)
    refute_receive {:wire, _, _}, 650
    refute Claims.claimed?(caller_frame(Frame.sabm(true)), c.rx.channel)
    start_attempt(c)
    accept(c)
  end

  test "a failure sends the remaining peer a notice before disconnect", c do
    start_attempt(c)
    accept(c)
    send_from(c.tx, target_frame(Frame.rr(4, false, false)))
    assert_receive {:wire, 1, %Frame{type: :dm}}
    assert_receive {:wire, 0, %Frame{type: :i, ns: 0, info: text}}
    assert text =~ "Link failure with N0BBB"
    refute_receive {:wire, 0, %Frame{type: :disc}}, 30
    send_from(c.rx, caller_frame(Frame.rr(1, false, false)))
    assert_receive {:wire, 0, %Frame{type: :disc}}
    send_from(c.rx, caller_frame(Frame.ua(true)))
  end
end
