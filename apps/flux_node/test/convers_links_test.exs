defmodule FluxNode.ConversLinksTest do
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Router
  alias FluxCore.Reach

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    router = start_supervised!({Router, locals: ["N0NODE"]})

    ports =
      for id <- 0..2 do
        bus = start_supervised!({SharedBus, []}, id: {:bus, id})
        ch = start_supervised!({BusChannel, bus: bus}, id: {:near, id})
        user = start_supervised!({BusChannel, bus: bus}, id: {:far, id})
        :ok = SharedBus.link(bus, BusChannel.ref(ch), BusChannel.ref(user))
        {%{port_id: id, mod: BusChannel, channel: ch}, user}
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
       idle_minutes: 2,
       reach: %Reach{node: node, router: router}}
    )

    %{far: far}
  end

  defp login(ch, local, dest) do
    {:ok, user} =
      Link.start_link(
        local: local,
        remote: dest,
        owner: self(),
        tx: fn b -> BusChannel.send_frame(ch, b) end
      )

    :ok = BusChannel.attach(ch, local, dest, user)
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 1500
    assert_receive {:l2, ^user, {:data, "[FluxNet node " <> _}}, 1500
    user
  end

  defp exchange(user, line, expected) do
    Link.send_data(user, line <> "\r")
    assert_receive {:l2, ^user, {:data, ^expected}}, 1500
  end

  test "a conversation spans node SSIDs and ports and leaves other users at the prompt", %{
    far: [first, second, third]
  } do
    a = login(first, "N0AAAA-1", "N0NODE-2")
    b = login(second, "N0BBBB", "N0NODE")
    c = login(third, "N0CCCC", "N0NODE-1")
    exchange(b, "CONNECT", "users:\r---: N0AAAA  ---: N0BBBB  ---: N0CCCC  \rchannel? ")
    exchange(b, "7", "\r*** starting convers\r")
    exchange(a, "C", "users:\r---: N0AAAA    7: N0BBBB  ---: N0CCCC  \rchannel? ")
    exchange(a, "007", "\r*** starting convers\r")
    Link.send_data(a, "hello\r")
    assert_receive {:l2, ^b, {:data, "<N0AAAA>:  *** Logon\r<N0AAAA>: hello\r"}}, 3500
    refute_receive {:l2, ^c, {:data, _}}, 100
    Link.send_data(a, "/m N0CCCC hello\r")
    assert_receive {:l2, ^c, {:data, "\r*N0AAAA*: hello\r=>"}}, 1000
    exchange(c, "C", "users:\r  7: N0AAAA    7: N0BBBB  ---: N0CCCC  \rchannel? ")
    Link.send_data(a, "/m N0CCCC choosing\r")
    assert_receive {:l2, ^c, {:data, "\r*N0AAAA*: choosing\r"}}, 1000
    exchange(c, "256", "\r=>")
    exchange(a, "/q", "\r=>")
    exchange(c, "CONVERS", "users:\r---: N0AAAA    7: N0BBBB  ---: N0CCCC  \rchannel? ")
    exchange(c, "256", "\r=>")
    Link.send_data(c, "I\r")
    assert_receive {:l2, ^c, {:data, "FluxNet node " <> _}}, 1000
    assert_receive {:l2, ^b, {:data, "<N0AAAA>:  *** Logoff\r"}}, 3500
    for user <- [a, b, c], do: Link.disconnect(user)
  end

  test "user input resets the idle count at a channel prompt, then timeout flushes before DISC",
       %{far: [ch | _]} do
    user = login(ch, "N0IDLE", "N0NODE")
    [{pid, _}] = Registry.lookup(FluxNode.Search, "N0IDLE")
    send(pid, :session_minute)
    exchange(user, "C", "users:\r---: N0IDLE  \rchannel? ")
    send(pid, :session_minute)
    refute_receive {:l2, ^user, {:data, _}}, 100
    send(pid, :session_minute)
    assert_receive {:l2, ^user, {:data, "\r*** Timeout\r"}}, 1000
    assert_receive {:l2, ^user, {:disconnected, :remote}}, 1000
  end

  test "an unexpectedly dead user link leaves no ghost conversation membership", %{
    far: [first, second | _]
  } do
    a = login(first, "N0AAAA", "N0NODE-2")
    b = login(second, "N0BBBB", "N0NODE")
    exchange(a, "C", "users:\r---: N0AAAA  ---: N0BBBB  \rchannel? ")
    exchange(a, "7", "\r*** starting convers\r")
    exchange(b, "C", "users:\r  7: N0AAAA  ---: N0BBBB  \rchannel? ")
    exchange(b, "7", "\r*** starting convers\r")
    assert_receive {:l2, ^a, {:data, "<N0BBBB>:  *** Logon\r"}}, 3500
    [{pid, _}] = Registry.lookup(FluxNode.Search, "N0BBBB")
    ref = Process.monitor(pid)
    Process.exit(:sys.get_state(pid).user, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
    assert_receive {:l2, ^a, {:data, "<N0BBBB>:  *** Link failed\r"}}, 3500
    exchange(a, "/w", "users:\r  7: N0AAAA  \r")
  end

  test "conversation service failure closes the affected user sessions", %{far: [ch | _]} do
    user = login(ch, "N0AAAA", "N0NODE")
    [{pid, _}] = Registry.lookup(FluxNode.Search, "N0AAAA")
    ref = Process.monitor(pid)
    Process.exit(Process.whereis(FluxNode.Convers), :kill)
    assert_receive {:l2, ^user, {:disconnected, :remote}}, 1500
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1500
  end
end
