defmodule FluxChannel.ThroughTest do
  use ExUnit.Case, async: true
  alias FluxChannel.{BusChannel, Claims, Monitor, SharedBus, Through}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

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

        assert_receive {:ready, ^id}, 5_000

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

  test "the caller repeats its SABM, the UA lost: what the target has sent is not lost", c do
    start_attempt(c)
    accept(c)
    send_from(c.tx, target_frame(Frame.info(0, 0, "banner", false)))
    assert_receive {:wire, 0, %Frame{type: :i, ns: 0, info: "banner"}}, 1_000

    send_from(c.rx, caller_frame(Frame.sabm(true)))
    assert_receive {:wire, 0, %Frame{type: :ua}}, 1_000
    assert_receive {:wire, 0, %Frame{type: :i, ns: 0, info: "banner"}}, 1_000
  end

  # the information of the I-frames heard on port `id`, sequence-checked
  defp take_i(id, n, pid \\ 0xF0) do
    for _ <- 1..n do
      assert_receive {:wire, ^id, %Frame{type: :i, pid: ^pid, info: info}}, 1_000
      info
    end
  end

  defp released?(c, tries \\ 100) do
    cond do
      not Claims.claimed?(caller_frame(Frame.sabm(true)), c.rx.channel) and
          not Claims.through_outgoing?(rewritten(Frame.sabm(true)), c.tx.channel) ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(50)
        released?(c, tries - 1)
    end
  end

  # the target sends `n` lines and disconnects; the caller has not acknowledged
  defp send_and_leave(c, n) do
    for i <- 0..(n - 1) do
      send_from(c.tx, target_frame(Frame.info(rem(i, 8), 0, "line #{i}", false)))
      nr = rem(i + 1, 8)
      assert_receive {:wire, 1, %Frame{type: :rr, nr: ^nr}}, 1_000
    end

    send_from(c.tx, target_frame(Frame.disc(true)))
    assert_receive {:wire, 1, %Frame{type: :ua}}, 1_000
  end

  test "data already acknowledged reaches the caller before the DISC", c do
    start_attempt(c)
    accept(c)
    send_and_leave(c, 7)
    assert take_i(0, 4) == ["line 0", "line 1", "line 2", "line 3"]
    refute_receive {:wire, 0, %Frame{type: :disc}}, 100
    send_from(c.rx, caller_frame(Frame.rr(4, false, false)))
    assert take_i(0, 3) == ["line 4", "line 5", "line 6"]
    refute_receive {:wire, 0, %Frame{type: :disc}}, 100
    send_from(c.rx, caller_frame(Frame.rr(7, false, false)))
    assert_receive {:wire, 0, %Frame{type: :disc}}, 1_000
    send_from(c.rx, caller_frame(Frame.ua(true)))
    assert released?(c)
  end

  test "a caller that vanished with data queued is given up and released", c do
    start_attempt(c)
    accept(c)
    send_and_leave(c, 7)
    # the link's own retries end it: t1 500 ms, n2 3
    refute released?(c, 10)
    assert released?(c, 160)
  end

  test "a caller that stays busy is waited for only so long", c do
    c = %{c | tx: Map.put(c.tx, :drain_ms, 400)}
    start_attempt(c)
    accept(c)
    send_and_leave(c, 7)
    take_i(0, 4)
    send_from(c.rx, caller_frame(Frame.rnr(0, false, false)))
    assert_receive {:wire, 0, %Frame{type: :disc}}, 3_000
    send_from(c.rx, caller_frame(Frame.ua(true)))
    assert released?(c)
  end

  test "the caller's DISC during setup cancels the attempt at both ends", c do
    start_attempt(c)
    send_from(c.rx, caller_frame(Frame.disc(true)))
    assert_receive {:wire, 0, %Frame{type: :dm, pf: true} = dm}, 1_000

    assert addresses(dm) ==
             {"N0BBB", "N0AAA", [{"N0NEXT", true}, {"N0NOD", true}, {"N0PREV", false}]}

    # the target accepts after all: no UA for the caller, a DISC for the target
    send_from(c.tx, target_frame(Frame.ua(true)))
    assert_receive {:wire, 1, %Frame{type: :disc} = disc}, 1_000
    assert addresses(disc) == addresses(rewritten(Frame.sabm(true)))
    refute_receive {:wire, 0, _}, 100
    send_from(c.tx, target_frame(Frame.ua(true)))
    assert released?(c)
    refute_receive {:wire, _, _}, 100
  end

  test "after a cancelled attempt a silent target is told goodbye once", c do
    start_attempt(c)
    send_from(c.rx, caller_frame(Frame.disc(true)))
    assert_receive {:wire, 0, %Frame{type: :dm}}, 1_000
    assert_receive {:wire, 1, %Frame{type: :disc} = disc}, 1_500
    assert addresses(disc) == addresses(rewritten(Frame.sabm(true)))
    assert released?(c)
    refute_receive {:wire, _, _}, 200
  end

  # the next RR or RNR the target hears: what it says and up to where
  defp told do
    assert_receive {:wire, 1, %Frame{type: type, nr: nr, command: false}}
                   when type in [:rr, :rnr],
                   2_000

    {type, nr}
  end

  # the target sends lines up to the limit of 24, each answered before the next
  defp fill_from_target(c) do
    for n <- 1..24 do
      send_from(c.tx, target_frame(Frame.info(rem(n - 1, 8), 0, "line #{n - 1}", false)))
      # RNR with the frame that reaches the limit, not after it
      assert told() == {if(n < 24, do: :rr, else: :rnr), rem(n, 8)}
    end
  end

  test "the sender is told to wait while the other side is behind", c do
    start_attempt(c)
    accept(c)
    send_info = fn i -> target_frame(Frame.info(rem(i, 8), 0, "line #{i}", false)) end

    # the caller acknowledges nothing: the target's data piles up until RNR
    fill_from_target(c)

    # a sender that goes on all the same: nothing is taken
    for i <- 24..29, do: send_from(c.tx, send_info.(i))
    assert_receive {:wire, 1, %Frame{type: :rnr, nr: 0, pf: false}}, 1_000
    send_from(c.tx, target_frame(Frame.rr(0, true, true)))
    assert_receive {:wire, 1, %Frame{type: :rnr, nr: 0, pf: true}}, 1_000

    # ready again when 8 are left, and not before
    assert catch_up(c, 0, 15) == Enum.map(0..14, &"line #{&1}")
    refute_receive {:wire, 1, %Frame{type: :rej}}, 100
    assert catch_up(c, 15, 16) == ["line 15"]
    assert_receive {:wire, 1, %Frame{type: :rej, command: true, pf: true, nr: 0}}, 1_000
    send_from(c.tx, target_frame(Frame.rr(0, false, true)))
    assert catch_up(c, 16, 24) == Enum.map(16..23, &"line #{&1}")
    for i <- 24..29, do: send_from(c.tx, send_info.(i))
    assert catch_up(c, 24, 30) == Enum.map(24..29, &"line #{&1}")
    refute_receive {:wire, 0, %Frame{type: :i}}, 100
  end

  # what the node's link to `side` has delivered and not yet been told is taken
  defp held(through, side) do
    {_, link} = :sys.get_state(:sys.get_state(through)[side])
    {link.held, link.local_busy}
  end

  # until `fun` is true
  defp eventually(fun, tries \\ 1_000) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  # a joined connect with a real station at each end
  defp joined(c, rx_extra \\ %{}, tx_extra \\ %{}) do
    opts = [t1: 2_000, n2: 10]
    rx = Map.merge(%{c.rx | link_opts: opts}, rx_extra)
    tx = Map.merge(Map.put(%{c.tx | link_opts: opts}, :through_t1, 4_000), tx_extra)
    sabm = frame(Frame.sabm(true), "N0AAA", "N0BBB", [{"N0NOD", false}])
    out = frame(Frame.sabm(true), "N0AAA", "N0BBB", [{"N0NOD-1", true}])
    target = station(tx, "N0BBB", "N0AAA", [])
    caller = station(rx, "N0AAA", "N0BBB", ["N0NOD"])
    {:ok, through} = Through.start_link({rx, tx, sabm, out})
    Link.connect(caller)
    assert_receive {:l2, ^target, :connected}, 5_000
    assert_receive {:l2, ^caller, :connected}, 5_000
    {through, caller, target}
  end

  test "a node too slow to look at its messages holds no more than the limit", c do
    start_attempt(c)
    accept(c)
    through = through_of(c)
    link = :sys.get_state(through).target
    :sys.suspend(through)

    # straight to the link, as frames do while the node's process lags behind
    for i <- 0..29 do
      f = target_frame(Frame.info(rem(i, 8), 0, "line #{i}", false))
      Link.deliver(link, Frame.encode(f))
    end

    for n <- 1..24, do: assert(told() == {if(n < 24, do: :rr, else: :rnr), rem(n, 8)})
    :sys.resume(through)
    assert catch_up(c, 0, 24) == Enum.map(0..23, &"line #{&1}")
    refute_receive {:wire, 0, %Frame{type: :i}}, 200
    assert eventually(fn -> held(through, :target) == {0, false} end)
  end

  # the process of the connect set up by start_attempt/1
  defp through_of(c) do
    DynamicSupervisor.which_children(FluxChannel.Through.Supervisor)
    |> Enum.map(fn {_, pid, _, _} -> pid end)
    |> Enum.find(&(:sys.get_state(&1).rx.channel == GenServer.whereis(c.rx.channel)))
  end

  test "every frame is taken: empty ones, and ones cut to a smaller paclen", c do
    # towards the caller every line goes out in several frames
    {through, caller, target} = joined(c, %{paclen: 4})
    lines = Enum.flat_map(1..60, &["line #{&1}\r", ""])
    Enum.each(lines, &Link.send_data(target, &1))
    Enum.each(lines, &Link.send_data(caller, &1))
    want = Enum.join(lines)

    assert received(caller, byte_size(want), "") == want
    assert received(target, byte_size(want), "") == want
    assert eventually(fn -> held(through, :target) == {0, false} end)
    assert eventually(fn -> held(through, :caller) == {0, false} end)
  end

  defp received(_link, size, acc) when byte_size(acc) >= size, do: acc

  defp received(link, size, acc) do
    assert_receive {:l2, ^link, {:data, data}}, 10_000
    received(link, size, acc <> data)
  end

  test "the other side resets its link: what it had not taken does not hold the sender", c do
    start_attempt(c)
    accept(c)
    # the caller has been heard, so another SABM of its is a reset
    send_from(c.rx, caller_frame(Frame.rr(0, false, false)))
    fill_from_target(c)

    send_from(c.rx, caller_frame(Frame.sabm(true)))
    assert_receive {:wire, 1, %Frame{type: :rr, nr: 0, command: true, pf: true}}, 1_000
    send_from(c.tx, target_frame(Frame.rr(0, false, true)))
    send_from(c.tx, target_frame(Frame.info(0, 0, "after", false)))
    assert_receive {:wire, 1, %Frame{type: :rr, nr: 1}}, 1_000
    assert_receive {:wire, 0, %Frame{type: :i, ns: 0, info: "after"}}, 1_000
  end

  test "one side leaves while the other is held back: nothing of its is taken, then DISC", c do
    start_attempt(c)
    accept(c)
    send_info = fn i -> caller_frame(Frame.info(rem(i, 8), 0, "line #{i}", false)) end

    for n <- 1..24 do
      send_from(c.rx, send_info.(n - 1))
      type = if n < 24, do: :rr, else: :rnr
      assert_receive {:wire, 0, %Frame{type: ^type, command: false}}, 1_000
    end

    send_from(c.rx, send_info.(24))
    assert_receive {:wire, 0, %Frame{type: :rnr, nr: 0}}, 1_000
    send_from(c.tx, target_frame(Frame.disc(true)))

    # no word that it may send again: the DISC ends it with line 24 unacknowledged
    assert_receive {:wire, 0, %Frame{type: type} = f} when type in [:rr, :rej, :disc], 1_000
    assert f.type == :disc
    send_from(c.rx, send_info.(24))
    refute_receive {:wire, 0, %Frame{type: :rr}}, 200
    refute_receive {:wire, 0, %Frame{type: :rej}}, 0
    send_from(c.rx, caller_frame(Frame.ua(true)))
    assert released?(c)
  end

  test "one side leaves: while the other is still being served, its data is not taken", c do
    start_attempt(c)
    accept(c)
    send_and_leave(c, 7)
    assert take_i(0, 4) == ["line 0", "line 1", "line 2", "line 3"]

    # nobody is left to receive this: told to wait, and N(R) stays
    send_from(c.rx, caller_frame(Frame.info(0, 0, "to nobody", false)))
    assert_receive {:wire, 0, %Frame{type: :rnr, nr: 0}}, 1_000
    send_from(c.rx, caller_frame(Frame.rr(4, true, true)))
    assert_receive {:wire, 0, %Frame{type: type, nr: 0, pf: true}} when type in [:rr, :rnr], 1_000
    assert type == :rnr
    assert take_i(0, 3) == ["line 4", "line 5", "line 6"]
    refute_receive {:wire, 0, %Frame{type: :rr}}, 100
    refute_receive {:wire, 0, %Frame{type: :rej}}, 0

    send_from(c.rx, caller_frame(Frame.rr(7, false, false)))
    assert_receive {:wire, 0, %Frame{type: :disc}}, 1_000
    send_from(c.rx, caller_frame(Frame.ua(true)))
    assert released?(c)
  end

  # a line the node is still handing on when the other side is already down
  test "data for a side that has just gone is not taken either", c do
    start_attempt(c)
    accept(c)

    for n <- 1..24 do
      send_from(c.rx, caller_frame(Frame.info(rem(n - 1, 8), 0, "line #{n - 1}", false)))
      type = if n < 24, do: :rr, else: :rnr
      assert_receive {:wire, 0, %Frame{type: ^type, command: false}}, 1_000
    end

    through = through_of(c)
    %{caller: caller, target: target} = :sys.get_state(through)
    :sys.suspend(through)
    # ahead of the news that the target is gone. Counted as delivered, sixteen
    # of them would make room for more.
    for _ <- 1..16, do: send(through, {:l2, caller, {:data, "late", 0xF0}})
    Link.deliver(target, Frame.encode(target_frame(Frame.disc(true))))
    assert eventually(fn -> Link.state(target) == :disconnected end)
    :sys.resume(through)

    assert_receive {:wire, 0, %Frame{type: type}} when type in [:rr, :rej, :disc], 1_000
    assert type == :disc
    send_from(c.rx, caller_frame(Frame.ua(true)))
    assert released?(c)
  end

  # the caller takes the lines `have` to `upto` - 1, acknowledging each
  defp catch_up(c, have, upto) do
    for n <- (have + 1)..upto do
      line = hd(take_i(0, 1))
      send_from(c.rx, caller_frame(Frame.rr(rem(n, 8), false, false)))
      line
    end
  end

  # a real station on the far side of `port`
  defp station(port, local, remote, path) do
    {:ok, link} =
      Link.start_link(
        local: local,
        remote: remote,
        path: path,
        owner: self(),
        tx: &BusChannel.send_frame(port.far, &1),
        t1: 2_000,
        n2: 10
      )

    :ok = BusChannel.attach(port.far, local, remote, link)
    link
  end

  @tag timeout: 300_000
  test "a stalled caller: thousands of lines wait at the sender, then arrive once, in order", c do
    {through, caller, target} = joined(c)
    Link.set_busy(caller, true)
    lines = Enum.map(1..3_000, &"line #{&1}\r")
    Enum.each(lines, &Link.send_data(target, &1))

    # the node takes 24 lines and no more: the rest waits at the sender
    assert eventually(fn -> Link.queued(target) == 3_000 - 24 end)
    assert Link.queued(:sys.get_state(through).caller) == 24
    Process.sleep(500)
    assert Link.queued(target) == 3_000 - 24
    assert Link.queued(:sys.get_state(through).caller) == 24
    refute_received {:l2, ^caller, {:data, _}}

    Link.set_busy(caller, false)

    got =
      for _ <- lines do
        assert_receive {:l2, ^caller, {:data, line}}, 10_000
        line
      end

    assert got == lines
    refute_receive {:l2, ^caller, {:data, _}}, 300
    assert eventually(fn -> held(through, :target) == {0, false} end)
  end
end
