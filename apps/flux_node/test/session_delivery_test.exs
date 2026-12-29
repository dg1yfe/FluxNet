defmodule FluxNode.SessionDeliveryTest do
  @moduledoc """
  What the node has acknowledged to one station still reaches the other: across
  an onward connection that one side leaves, at the speed the slower side takes
  it, and in conversations. Three ports (node SSIDs 0, 1, 2). The stations
  that have to be slow are played frame by frame.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Router
  alias FluxCore.Reach

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    test = self()
    router = start_supervised!({Router, locals: ["N0NODE"]})

    ports =
      for id <- 0..2 do
        bus = start_supervised!({SharedBus, []}, id: {:bus, id})
        ch = start_supervised!({BusChannel, bus: bus}, id: {:near, id})
        far = start_supervised!({BusChannel, bus: bus}, id: {:far, id})
        :ok = SharedBus.link(bus, BusChannel.ref(ch), BusChannel.ref(far))

        spawn_link(fn ->
          :ok = BusChannel.monitor(far, self())
          send(test, {:ready, id})
          monitor(test, id)
        end)

        assert_receive {:ready, ^id}
        {%{port_id: id, mod: BusChannel, channel: ch}, far}
      end

    {channels, far} = Enum.unzip(ports)
    node = %{call: "N0NODE", lo: 0, hi: 2, ports: %{0 => 0, 1 => 1, 2 => 2}, direct: MapSet.new()}

    start_supervised!(
      {FluxNode,
       channels: channels,
       router: router,
       node_call: node.call,
       ssid_hi: 2,
       mheard_opts: [dir: dir],
       link_opts: [t1: 2_000, n2: 8],
       idle_minutes: 2,
       reach: %Reach{node: node, router: router}}
    )

    %{far: far}
  end

  defp monitor(test, id) do
    receive do
      {:ax25_monitor, f} -> send(test, {:wire, id, f})
    end

    monitor(test, id)
  end

  # a station played by hand: `vs`/`vr` are its sequence counts
  defp raw(ctx, port, local, remote, path) do
    %{ch: Enum.at(ctx.far, port), id: port, local: local, remote: remote, path: path}
  end

  defp tx(s, frame) do
    digis = Enum.map(s.path, &%{Address.parse(&1) | command: false})

    f = %{
      frame
      | src: Address.parse(s.local),
        dest: Address.parse(s.remote),
        digis: digis
    }

    BusChannel.send_frame(s.ch, Frame.encode(f))
  end

  # the next frame the node sends this station, of one of these types
  defp heard(s, types, timeout \\ 2_000) do
    %{id: id, local: local} = s

    receive do
      {:wire, ^id, %Frame{type: type, dest: dest} = f} ->
        if type in types and Address.to_string(dest) == local,
          do: f,
          else: heard(s, types, timeout)
    after
      timeout -> flunk("#{local}: nothing of #{inspect(types)}")
    end
  end

  # text of the next I-frame, not yet acknowledged
  defp text(s, timeout \\ 2_000), do: heard(s, [:i], timeout)

  defp ack(s, ns), do: tx(s, Frame.rr(rem(ns + 1, 8), false, false))

  defp say(s, ns, nr, line), do: tx(s, Frame.info(rem(ns, 8), rem(nr, 8), line, false))

  # connect to the node and take the banner
  defp login(s) do
    tx(s, Frame.sabm(true))
    heard(s, [:ua])
    banner = text(s)
    ack(s, banner.ns)
    s
  end

  # "C N0TGT" from a logged-in raw user; the target answers
  defp onward(ctx, user) do
    say(user, 0, 1, "C N0TGT\r")
    sabm = heard(%{id: 2, local: "N0TGT"}, [:sabm])
    node = sabm.digis |> List.last() |> Address.to_string()
    target = raw(ctx, 2, "N0TGT", Address.to_string(sabm.src), [node])
    tx(target, Frame.ua(true))
    connected = text(user)
    assert connected.info =~ "connected to N0TGT"
    ack(user, connected.ns)
    target
  end

  defp session(call) do
    [{pid, _}] = Registry.lookup(FluxNode.Search, call)
    pid
  end

  defp user(ctx, call \\ "N0USR"), do: raw(ctx, 0, call, "N0NODE-2", [])

  test "a user who leaves: the target gets all of it before the DISC", ctx do
    user = login(user(ctx))
    target = onward(ctx, user)
    pid = session("N0USR")
    ref = Process.monitor(pid)

    for i <- 0..6 do
      say(user, i + 1, 2, "line #{i}\r")
      assert heard(user, [:rr]).nr == rem(i + 2, 8)
    end

    first = for _ <- 1..4, do: text(target)
    assert Enum.map(first, & &1.info) == for(i <- 0..3, do: "line #{i}\r")

    tx(user, Frame.disc(true))
    heard(user, [:ua])
    refute_receive {:wire, 2, %Frame{type: :disc}}, 200

    # the user's call is free at once
    again = login(user(ctx))
    tx(again, Frame.disc(true))
    heard(again, [:ua])

    ack(target, 3)
    rest = for _ <- 1..3, do: text(target)
    assert Enum.map(rest, & &1.info) == for(i <- 4..6, do: "line #{i}\r")
    refute_receive {:wire, 2, %Frame{type: :disc}}, 200
    ack(target, 6)
    heard(target, [:disc])
    tx(target, Frame.ua(true))
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
  end

  test "a target that takes nothing makes the user wait (RNR)", ctx do
    user = login(user(ctx))
    target = onward(ctx, user)
    line = fn i -> say(user, i + 1, 2, "line #{i}\r") end

    accepted =
      Enum.find(1..30, fn n ->
        line.(n - 1)
        assert heard(user, [:rr]).nr == rem(n + 1, 8)
        heard_busy?(100)
      end)

    assert accepted in 24..28

    # sent all the same: not taken, and not acknowledged
    for i <- accepted..29, do: line.(i)
    assert heard(user, [:rnr]).nr == rem(accepted + 1, 8)

    # the target catches up, then the user is asked to send again
    take = fn range ->
      for i <- range do
        f = text(target, 5_000)
        ack(target, f.ns)
        assert f.info == "line #{i}\r"
      end
    end

    take.(0..(accepted - 1))
    rej = heard(user, [:rej])
    assert {rej.command, rej.pf, rej.nr} == {true, true, rem(accepted + 1, 8)}
    tx(user, Frame.rr(2, false, true))
    for i <- accepted..29, do: line.(i)
    take.(accepted..29)
    refute_receive {:wire, 2, %Frame{type: :i}}, 200
  end

  defp heard_busy?(timeout) do
    receive do
      {:wire, 0, %Frame{type: :rnr}} -> true
    after
      timeout -> false
    end
  end

  test "data on its way to the user counts against the idle limit", ctx do
    user = login(user(ctx))
    target = onward(ctx, user)
    pid = session("N0USR")

    # one minute without input, then a block from the target
    send(pid, :session_minute)
    say(target, 0, 0, "block\r")
    block = text(user)
    assert block.info == "block\r"
    ack(user, block.ns)
    # the minute in which it arrived is not an idle one at all
    send(pid, :session_minute)
    send(pid, :session_minute)
    refute_receive {:wire, 0, %Frame{type: :i}}, 200

    # a second block the user has not yet taken: still not idle
    say(target, 1, 0, "block 2\r")
    block = text(user)
    send(pid, :session_minute)
    send(pid, :session_minute)
    refute_receive {:wire, 0, %Frame{type: :i, info: "\r*** Timeout\r"}}, 200
    ack(user, block.ns)

    # nothing on its way any more: two minutes end the session
    Process.sleep(100)
    send(pid, :session_minute)
    send(pid, :session_minute)
    assert heard(user, [:i]).info == "\r*** Timeout\r"
  end

  test "a conversation listener far behind is removed and told so", ctx do
    listener = login(user(ctx, "N0SLOW"))
    say(listener, 0, 1, "C\r")
    roster = text(listener)
    ack(listener, roster.ns)
    say(listener, 1, 2, "7\r")
    started = text(listener)

    {:ok, talker} =
      Link.start_link(
        local: "N0TALK",
        remote: "N0NODE-1",
        owner: self(),
        tx: fn b -> BusChannel.send_frame(Enum.at(ctx.far, 1), b) end
      )

    :ok = BusChannel.attach(Enum.at(ctx.far, 1), "N0TALK", "N0NODE-1", talker)
    Link.connect(talker)
    assert_receive {:l2, ^talker, :connected}, 2_000
    Link.send_data(talker, "C\r")
    Link.send_data(talker, "7\r")
    pid = session("N0SLOW")

    # from here on the listener acknowledges nothing
    for i <- 1..120 do
      Link.send_data(talker, "message #{i} " <> String.duplicate("x", 60) <> "\r")
      Process.sleep(10)
    end

    assert_receive {:l2, ^talker, {:data, "<N0SLOW>:  *** Logoff\r"}}, 5_000
    assert Link.queued(:sys.get_state(pid).user) <= 8

    # once it listens again, it is told
    ack(listener, started.ns)
    assert drain(listener, "") =~ "*** reception too slow, removed from convers\r=>"
    Link.disconnect(talker)
  end

  defp drain(s, acc) do
    f = text(s)
    ack(s, f.ns)
    acc = acc <> f.info
    if acc =~ "=>", do: acc, else: drain(s, acc)
  end
end
