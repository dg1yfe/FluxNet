defmodule FluxStation.NodeDigiE2ETest do
  @moduledoc """
  A running node passes on connected-mode frames that name its node call as the
  next digipeater when the port enables digipeating (FD-22). Three AXUDP ports
  on localhost: the previous node on port 0, the target on port 1 and an unrelated
  peer on port 2.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.AXUDP
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.{Config, PortHeard}
  alias FluxCore.L2.Link

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_ndigi_#{System.unique_integer([:positive])}")
    before = System.get_env("FLUXNET_DATA")
    System.put_env("FLUXNET_DATA", dir)

    on_exit(fn ->
      if before,
        do: System.put_env("FLUXNET_DATA", before),
        else: System.delete_env("FLUXNET_DATA")

      File.rm_rf(dir)
    end)

    far =
      for id <- 0..2 do
        ch = start_supervised!({AXUDP, port: 0}, id: {:far, id})
        :ok = AXUDP.monitor(ch, forwarder(id))
        ch
      end

    %{far: far}
  end

  defp start_station(far, digipeat, mycall \\ "N0DIGI") do
    config =
      Config.from_map(%{
        "mycall" => mycall,
        "node" => %{"call" => "N0NODE"},
        "timing" => %{"t1" => 500, "n2" => 8},
        "port" =>
          for {ch, enabled} <- Enum.zip(far, digipeat) do
            %{
              "type" => "axudp",
              "port" => 0,
              "digipeat" => enabled,
              "peers" => ["127.0.0.1:#{AXUDP.port(ch)}"]
            }
          end
      })

    boot(config, far)
  end

  defp boot(config, far) do
    start_supervised!(%{id: FluxStation, start: {FluxStation, :start_link, [config]}})

    for {ch, id} <- Enum.with_index(far) do
      station = Process.whereis(FluxStation.channel_name(id))
      :ok = AXUDP.add_peer(ch, ~c"127.0.0.1", AXUDP.port(station))
    end
  end

  defp port_station(far, opts \\ []) do
    ssids = Keyword.get(opts, :ssids, [0, 1, 2])
    disabled = Keyword.get(opts, :disabled, [])

    ports =
      for {ch, id} <- Enum.with_index(far) do
        port = %{
          "type" => "axudp",
          "port" => 0,
          "digipeat" => id not in disabled,
          "port_mode" => Map.get(Keyword.get(opts, :modes, %{}), id, ""),
          "neighbors" => Map.get(Keyword.get(opts, :neighbors, %{}), id, []),
          "peers" => ["127.0.0.1:#{AXUDP.port(ch)}"]
        }

        if ssid = Enum.at(ssids, id), do: Map.put(port, "node_ssid", ssid), else: port
      end

    config =
      Config.from_map(%{
        "mycall" => "N0NODE",
        "timing" => Keyword.get(opts, :timing, %{}),
        "node" => %{
          "call" => "N0NODE",
          "ssid_hi" => 3,
          "search_paths" => Keyword.get(opts, :search_paths, [])
        },
        "port" => ports
      })

    boot(config, far)
  end

  defp inject(far, id, f, dest, src, path) do
    AXUDP.send_frame(Enum.at(far, id), Frame.encode(frame(f, dest, src, path)))
  end

  test "node SSIDs select one output and rewrite the return hop, even for UI", %{far: far} do
    port_station(far)

    for {hops, port, tail} <- [
          {["N0NODE"], 0, []},
          {["N0NODE-2"], 2, []},
          {["N0NODE", "2", "N0DIG"], 2, [{"N0DIG", false}]}
        ] do
      inject(far, 1, Frame.ui("test"), "TEST", "N0AAA", hops)
      assert [{^port, %{type: :ui, info: "test"} = f}] = received()

      assert {call(f.src), call(f.dest), path(f)} ==
               {"N0AAA", "TEST", [{"N0NODE-1", true} | tail]}
    end

    inject(far, 1, Frame.ui("test"), "TEST", "N0AAA", ["N0NODE-3"])
    assert received() == []
  end

  test "an SSID or numeric hop cannot override either port permission", %{far: far} do
    port_station(far, disabled: [2])

    for {id, hops} <- [{1, ["N0NODE-2"]}, {1, ["N0NODE", "2"]}, {2, ["N0NODE-1"]}] do
      inject(far, id, Frame.ui("test"), "TEST", "N0AAA", hops)
      inject(far, id, Frame.sabm(), "TEST", "N0AAA", hops)
    end

    assert received() == []
  end

  test "an unassigned input accepts only direct user frames when y is turned on", %{far: far} do
    port_station(far, ssids: [0, nil, 2])
    inject(far, 1, Frame.ui("off"), "TEST", "N0AAA", ["N0NODE-2"])
    assert received() == []
    FluxChannel.PortMode.put(FluxStation.channel_name(1), elem(FluxCore.PortMode.parse("y"), 0))
    inject(far, 1, Frame.ui("direct"), "TEST", "N0AAA", ["N0NODE-2"])
    inject(far, 1, Frame.ui("indirect"), "TEST", "N0AAA", [{"N0DIG", true}, "N0NODE-2"])
    assert [{2, %{info: "direct"} = out}] = received()
    assert path(out) == [{"N0NODE", true}]
  end

  test "onward command keeps earlier hops, uses the input SSID and accepts the return link", %{
    far: far
  } do
    port_station(far, disabled: [0, 1, 2])
    target = station(Enum.at(far, 2), "N0END", "N0CMD", [])
    incoming = [{"N0OLD", true}]
    inject(far, 1, Frame.sabm(), "N0NODE-2", "N0CMD", incoming)
    assert_receive {:on, 1, %{type: :i, info: banner}}, 1500
    assert banner =~ "FluxNet node"
    inject(far, 1, Frame.info(0, 1, "CONNECT N0END\r"), "N0NODE-2", "N0CMD", incoming)
    assert_receive {:on, 2, %{type: :sabm} = out}, 1500

    assert {call(out.src), call(out.dest), path(out)} ==
             {"N0CMD", "N0END", [{"N0OLD", true}, {"N0NODE-1", true}]}

    assert_receive {:l2, ^target, :connected}, 1500
    assert_receive {:on, 1, %{type: :i, info: "\r*** connected to N0END\r"}}, 1500
    refute_receive {:on, 1, %{type: :i, info: "*** trying" <> _}}, 100
    inject(far, 1, Frame.rr(2, false, false), "N0NODE-2", "N0CMD", incoming)
    Link.disconnect(target)
    assert_receive {:on, 2, %{type: :ua}}, 1500
    assert_receive {:on, 1, %{type: :i, info: "\r*** reconnected to N0NODE-2\r=>"}}, 1500
    inject(far, 1, Frame.rr(3, false, false), "N0NODE-2", "N0CMD", incoming)
    refute_receive {:on, 1, %{type: :i, info: "link setup..."}}, 2100
  end

  test "an onward DM returns the busy stream over the existing command connection", %{far: far} do
    port_station(far, disabled: [0, 1, 2])
    incoming = [{"N0OLD", true}]
    inject(far, 1, Frame.sabm(), "N0NODE-2", "N0USR", incoming)
    assert_receive {:on, 1, %{type: :i, info: banner}}, 1500
    assert banner =~ "FluxNet node"
    inject(far, 1, Frame.info(0, 1, "CONNECT N0TWO\r"), "N0NODE-2", "N0USR", incoming)
    assert_receive {:on, 2, %{type: :sabm} = out}, 1500

    assert {call(out.src), call(out.dest), path(out)} ==
             {"N0USR", "N0TWO", [{"N0OLD", true}, {"N0NODE-1", true}]}

    refute_receive {:on, 1, %{type: :i}}, 100
    inject(far, 2, Frame.dm(), "N0USR", "N0TWO", ["N0NODE-1", "N0OLD"])
    assert_receive {:on, 1, %{type: :i, info: "\r*** busy from N0TWO\r=>"}}, 1500
    refute_receive {:on, 1, %{type: :disc}}, 100

    inject(far, 1, Frame.info(1, 2, "I\r"), "N0NODE-2", "N0USR", incoming)
    assert_receive {:on, 1, %{type: :i, info: "FluxNet node" <> _}}, 1500
    inject(far, 1, Frame.rr(3, false, false), "N0NODE-2", "N0USR", incoming)
    refute_receive {:on, 1, %{type: :i, info: "link setup..."}}, 2100
  end

  test "a silent onward target sends one delayed setup message, then failure and the prompt", %{
    far: far
  } do
    port_station(far, disabled: [0, 1, 2], timing: %{"t1" => 1000, "t1_max" => 1000, "n2" => 3})
    inject(far, 1, Frame.sabm(), "N0NODE-2", "N0USR", [])
    assert_receive {:on, 1, %{type: :i, info: banner}}, 1500
    assert banner =~ "FluxNet node"
    inject(far, 1, Frame.info(0, 1, "CONNECT N0TWO\r"), "N0NODE-2", "N0USR", [])
    assert_receive {:on, 2, %{type: :sabm}}, 1500
    refute_receive {:on, 1, %{type: :i}}, 200
    assert_receive {:on, 1, %{type: :i, info: "link setup..."}}, 2500
    inject(far, 1, Frame.rr(2, false, false), "N0NODE-2", "N0USR", [])
    assert_receive {:on, 1, %{type: :i, info: "\r*** failure with N0TWO\r=>"}}, 2500
    refute_receive {:on, 1, %{type: :i, info: "link setup..."}}, 200
  end

  test "a through connect waits for target UA and reverses the original path to the caller", %{
    far: far
  } do
    port_station(far)
    incoming = [{"N0OLD", true}, "N0NODE-2", "N0NEW"]
    inject(far, 1, Frame.sabm(), "N0END", "N0SRC", incoming)
    assert [{2, %{type: :sabm} = out}] = received()

    assert {call(out.src), call(out.dest), path(out)} ==
             {"N0SRC", "N0END", [{"N0OLD", true}, {"N0NODE-1", true}, {"N0NEW", false}]}

    inject(far, 2, Frame.ua(), "N0SRC", "N0END", [{"N0NEW", true}, "N0NODE-1", "N0OLD"])
    assert [{1, %{type: :ua} = reply}] = received()

    assert {call(reply.src), call(reply.dest), path(reply)} ==
             {"N0END", "N0SRC", [{"N0NEW", true}, {"N0NODE-2", true}, {"N0OLD", false}]}

    inject(far, 1, Frame.disc(), "N0END", "N0SRC", incoming)
    assert_receive {:on, 2, %{type: :disc}}, 1500
  end

  test "FIND polls the configured path and a returning DM reaches only its session", %{far: far} do
    port_station(far, search_paths: [["N0NODE-2", "N0HOP"]])
    user = station(Enum.at(far, 1), "N0USR", "N0NODE-2", [])
    Link.connect(user)
    await_data(user, "FluxNet node")
    announce(far, 2, "N0DST")
    Link.send_data(user, "F N0DST\r")

    assert_receive {:on, 2,
                    %{type: :ui, pf: true, command: true, pid: 0xF0, info: "FlexNet-Search"} =
                      poll},
                   1500

    assert {call(poll.src), call(poll.dest), path(poll)} ==
             {"N0NODE-2", "N0DST", [{"N0USR", true}, {"N0NODE", true}, {"N0HOP", false}]}

    back = [{"N0HOP", true}, "N0NODE", "N0USR"]
    inject(far, 2, Frame.dm(), "N0NODE-1", "N0BAD", back)
    inject(far, 2, Frame.dm(), "N0NODE-2", "N0DST", back)
    assert_receive {:l2, ^user, {:data, "*** N0DST found via N0HOP\r=>"}}, 1500
    frames = received()
    refute Enum.any?(frames, fn {_, f} -> f.type == :dm or f.info =~ "N0BAD" end)
    Link.disconnect(user)
  end

  test "only an arrived polled UI receives a DM with all return hops clear", %{far: far} do
    port_station(far)
    passed = [{"N0USR", true}, {"N0HOP", true}]
    ui = Frame.ui("poll")
    inject(far, 2, ui, "N0NODE-1", "N0ASK", passed)
    inject(far, 2, %{ui | pf: true}, "N0NODE-1", "N0ASK", ["N0HOP"])
    inject(far, 2, %{ui | pf: true}, "N0NODE-1", "N0ASK", passed)
    assert [{2, %{type: :dm, command: false, pf: true} = dm}] = received()

    assert {call(dm.src), call(dm.dest), path(dm)} ==
             {"N0NODE-1", "N0ASK", [{"N0HOP", false}, {"N0USR", false}]}
  end

  test "an inactive output cannot reserve a through connection", %{far: far} do
    port_station(far)
    ch = FluxStation.channel_name(2)

    for mode <- [FluxCore.PortMode.off(), FluxCore.PortMode.tx_off()] do
      FluxChannel.PortMode.put(ch, mode)
      inject(far, 1, Frame.sabm(), "N0QUI", "N0OFF", ["N0NODE-2"])
      assert received() == []
    end

    FluxChannel.PortMode.put(ch, 0)
    inject(far, 1, Frame.sabm(), "N0QUI", "N0OFF", ["N0NODE-2"])
    assert [{2, %{type: :sabm}}] = received()
  end

  test "active neighbour waits for a PID CE hello before sending its own", %{far: far} do
    port_station(far, neighbors: %{2 => ["N0PEER"]})
    assert [{2, %{type: :sabm} = request}] = received()
    assert {call(request.src), call(request.dest), path(request)} == {"N0NODE", "N0PEER", []}
    inject(far, 2, Frame.ua(), "N0NODE", "N0PEER", [])
    assert received() == []
    inject(far, 2, %{Frame.info(0, 0, "02  !\r") | pid: 0xCE}, "N0NODE", "N0PEER", [])
    assert_receive {:on, 2, %{type: :i, pid: 0xCE, info: "03   \r"}}, 1500
    refute_receive {:on, _, %{type: :i, info: "3" <> _}}, 250
  end

  test "mode a announces only on its port and opens a new higher peer once", %{far: far} do
    port_station(far, modes: %{2 => "a"})
    assert_receive {:on, 2, %{type: :ui, pf: false, pid: 0xCE, info: ""} = beacon}, 3500
    assert {call(beacon.src), call(beacon.dest), path(beacon)} == {"N0NODE", "FLXNET", []}

    for id <- [1, 2, 2] do
      inject(far, id, Frame.ui("", 0xCE), "FLXNET", "N0PEER", [])
    end

    assert_receive {:on, 2, %{type: :ui, pid: 0xCE} = response}, 1000
    assert {call(response.src), call(response.dest), path(response)} == {"N0NODE", "FLXNET", []}
    refute_receive {:on, _, %{type: :sabm}}, 100
    assert_receive {:on, 2, %{type: :sabm} = request}, 1500
    assert {call(request.src), call(request.dest)} == {"N0NODE", "N0PEER"}
    assert path(request) == []
    refute_receive {:on, _, _}, 250
  end

  test "a lower discovery peer initiates and receives a routing hello without a prompt", %{
    far: far
  } do
    port_station(far, modes: %{1 => "a"})
    assert_receive {:on, 1, %{type: :ui, pid: 0xCE}}, 3500
    inject(far, 1, Frame.ui("", 0xCE), "FLXNET", "N0AAA", [])
    assert [{1, %{type: :ui, pid: 0xCE}}] = received()
    inject(far, 1, Frame.sabm(), "N0NODE", "N0AAA", [])
    assert_receive {:on, 1, %{type: :ua}}, 1500
    assert_receive {:on, 1, %{type: :i, pid: 0xCE, info: "03   \r"}}, 1500
    assert FluxNode.users() == []
    refute_receive {:on, _, %{type: :i, pid: 0xF0}}, 250
  end

  test "two connected peers advertise an SSID range and a withdrawal moves traffic", %{far: far} do
    port_station(far, neighbors: %{1 => ["N0AAA"], 2 => ["N0BBB"]})

    for {id, peer, cost} <- [{1, "N0AAA", 27}, {2, "N0BBB", 20}] do
      assert_receive {:on, ^id, %{type: :sabm}}, 1500
      inject(far, id, Frame.ua(), "N0NODE", peer, [])
      inject(far, id, Frame.info(0, 0, "00   \r", false, 0xCE), "N0NODE", peer, [])
      assert_receive {:on, ^id, %{type: :i, pid: 0xCE, info: "03   \r"}}, 1500
      inject(far, id, Frame.info(1, 1, "3N0DST 13#{cost} \r", false, 0xCE), "N0NODE", peer, [])
      wait_for_route(peer, cost)
    end

    for {id, peer} <- [{2, "N0BBB"}, {1, "N0AAA"}] do
      if id == 1 do
        inject(far, 2, Frame.info(2, 1, "3N0DST 130 \r", false, 0xCE), "N0NODE", "N0BBB", [])
        wait_for_route(peer, 27)
      end

      inject(far, 0, Frame.ui("route"), "N0DST-2", "N0USR", ["N0NODE"])
      assert_receive {:on, ^id, %{type: :ui, info: "route"} = out}, 1000

      assert {call(out.src), call(out.dest), path(out)} ==
               {"N0USR", "N0DST-2", [{"N0NODE", true}, {peer, false}]}

      refute_receive {:on, _, %{type: :ui, info: "route"}}, 100
    end
  end

  test "a second router negotiates a turn, advertises a range and carries the resulting traffic",
       %{far: far} do
    alias FluxCore.L3.{Peer, Router}
    port_station(far, neighbors: %{2 => ["N0PEER"]})
    assert_receive {:on, 2, %{type: :sabm} = sabm}, 1500
    ch = Enum.at(far, 2)

    router =
      start_supervised!(
        {Router, mode: :connected, locals: ["N0PEER"], own: %{call: "N0PEER", lo: 0, hi: 1}}
      )

    :ok = Router.peer_register(router, "N0UP", 1)
    _ = Router.peer_hello(router, "N0UP", 0)
    :ok = Router.peer_metric(router, "N0UP", 3)
    :ok = Router.peer_learn(router, "N0UP", [{"N0DST-1", 3, 20}])

    peer =
      start_supervised!(
        {Peer,
         local: "N0PEER",
         neighbor: "N0NODE",
         passive: true,
         port_id: 2,
         router: router,
         ssid_hi: 1,
         tx: fn b -> AXUDP.send_frame(ch, b) end,
         on_link: fn link -> AXUDP.attach(ch, "N0PEER", "N0NODE", link) end}
      )

    # Replay only the initial SABM captured while setting up the far side.
    Link.deliver(Peer.link(peer), Frame.encode(sabm))
    assert_receive {:on, 2, %{type: :i, pid: 0xCE, info: "03   \r"}}, 1500
    assert_receive {:on, 2, %{type: :i, pid: 0xCE, info: "3-\r"}}, 2500

    assert Enum.any?(1..80, fn _ ->
             case Router.resolve(FluxStation.router(), "N0DST-2") do
               {:ok, %{next_hop: "N0PEER", max_ssid: 3}} ->
                 true

               _ ->
                 Process.sleep(50)
                 false
             end
           end)

    inject(far, 1, Frame.ui("via peer"), "N0DST-2", "N0USR", ["N0NODE"])
    assert_receive {:on, 2, %{type: :ui, info: "via peer"} = f}, 1000
    assert path(f) == [{"N0NODE-1", true}, {"N0PEER", false}]
    refute_receive {:on, _, %{type: :disc}}, 200
  end

  defp wait_for_route(peer, cost) do
    assert Enum.any?(1..100, fn _ ->
             case FluxCore.L3.Router.resolve(FluxStation.router(), "N0DST-2") do
               {:ok, %{next_hop: ^peer, cost: ^cost}} ->
                 true

               _ ->
                 Process.sleep(10)
                 false
             end
           end)
  end

  defp forwarder(id) do
    test = self()

    spawn_link(fn ->
      Stream.repeatedly(fn ->
        receive do
          {:ax25_monitor, f} -> send(test, {:on, id, f})
          _ -> :ok
        end
      end)
      |> Stream.run()
    end)
  end

  defp received(acc \\ []) do
    receive do
      {:on, id, f} -> received([{id, f} | acc])
    after
      300 -> Enum.reverse(acc)
    end
  end

  defp call(a), do: Address.to_string(a)
  defp path(f), do: Enum.map(f.digis, &{call(&1), Address.repeated?(&1)})

  defp frame(f, dest, src, digis) do
    %{
      f
      | dest: Address.parse(dest),
        src: Address.parse(src),
        digis:
          Enum.map(digis, fn
            {d, passed?} -> %{Address.parse(d) | command: passed?}
            d -> Address.parse(d)
          end)
    }
  end

  defp station(ch, local, remote, opts) do
    {:ok, link} =
      Link.start_link(
        [
          local: local,
          remote: remote,
          owner: self(),
          tx: fn b -> AXUDP.send_frame(ch, b) end,
          t1: 500,
          n2: 8
        ] ++ opts
      )

    :ok = AXUDP.attach(ch, local, remote, link)
    link
  end

  defp await_data(link, substr) do
    receive do
      {:l2, ^link, {:data, d}} -> if d =~ substr, do: :ok, else: await_data(link, substr)
    after
      3_000 -> flunk("no data matching #{inspect(substr)}")
    end
  end

  # Wait for the listener to process the beacon before checking a port decision.
  defp announce(far, id, call) do
    ch = Enum.at(far, id)
    AXUDP.send_frame(ch, Frame.encode(frame(Frame.ui("x"), "BEACON", call, [])))

    assert Enum.any?(1..100, fn _ ->
             if PortHeard.port_of(FluxStation.Heard, call) == id do
               true
             else
               Process.sleep(10)
               false
             end
           end)
  end

  # Onward claims outlive a session briefly to catch late replies. Keep this
  # user's address pair independent of the through connections below.
  test "a logged-in user can CONNECT across ports with repeating disabled", %{far: far} do
    start_station(far, [false, false, false])
    [user_ch, target_ch, _] = far
    announce(far, 1, "N0END")
    user = station(user_ch, "N0CLI", "N0NODE", [])
    target = station(target_ch, "N0END", "N0CLI", [])
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 3_000
    await_data(user, "FluxNet node")
    Link.send_data(user, "C N0END\r")
    assert_receive {:l2, ^target, :connected}, 3_000
    await_data(user, "connected to N0END")
    Link.send_data(target, "onward\r")
    await_data(user, "onward")
    frames = received()
    assert [{1, out}] = for({id, %{type: :sabm} = f} <- frames, do: {id, f})
    assert {call(out.src), call(out.dest), path(out)} == {"N0CLI", "N0END", [{"N0NODE", true}]}
    refute Enum.any?(frames, fn {id, f} -> id == 2 or call(f.src) == "N0END" end)
    Link.disconnect(user)
  end

  test "a connect through a distinct node call works with digipeating enabled", %{far: far} do
    start_station(far, [true, true, true])
    [hop_ch, tgt_ch, _unrelated_ch] = far

    # the target is heard on port 1
    announce(far, 1, "N0TGT")

    # a connect from a user that has already passed the previous node
    sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", [{"N0PREV", true}, "N0NODE"])
    AXUDP.send_frame(hop_ch, Frame.encode(sabm))

    assert [{1, %{type: :sabm} = out}] = received()
    assert path(out) == [{"N0PREV", true}, {"N0NODE", true}]

    # a whole connection through the node, both ways
    tgt = station(tgt_ch, "N0TGT", "N0USR", [])
    user = station(hop_ch, "N0USR", "N0TGT", path: ["N0NODE"])
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 3_000
    Link.send_data(user, "to the target\r")
    await_data(tgt, "to the target")
    Link.send_data(tgt, "from the target\r")
    await_data(user, "from the target")
    Link.disconnect(user)
    assert_receive {:l2, ^user, {:disconnected, :local}}, 3_000
    received()

    # no unproto: that is the digipeater's job
    AXUDP.send_frame(hop_ch, Frame.encode(frame(Frame.ui("x"), "N0TGT", "N0USR", ["N0NODE"])))
    assert received() == []
  end

  test "with digipeat = true and mycall the node call, a frame goes out once", %{far: far} do
    start_station(far, [true, true, true], "N0NODE")
    [hop_ch, _tgt_ch, _unrelated_ch] = far
    announce(far, 1, "N0TGT")

    sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", ["N0NODE"])
    AXUDP.send_frame(hop_ch, Frame.encode(sabm))
    assert [{1, %{type: :sabm}}] = received()

    AXUDP.send_frame(hop_ch, Frame.encode(frame(Frame.ui("x"), "N0TGT", "N0USR", ["N0NODE"])))
    assert [{1, %{type: :ui}}] = received()
  end

  test "FD-22: when both ports are disabled, neither call is repeated", %{far: far} do
    start_station(far, [false, false, true])
    [hop_ch, _tgt_ch, _unrelated_ch] = far

    announce(far, 1, "N0TGT")

    for digi <- ["N0NODE", "N0DIGI"] do
      sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", [digi])
      AXUDP.send_frame(hop_ch, Frame.encode(sabm))
      assert received() == []
    end
  end

  test "FD-22: asymmetric permissions prevent either direction crossing the disabled port", %{
    far: far
  } do
    start_station(far, [false, true, true])
    [hop_ch, tgt_ch, _unrelated_ch] = far

    announce(far, 0, "N0USR")
    announce(far, 1, "N0TGT")

    for digi <- ["N0NODE", "N0DIGI"] do
      sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", [digi])
      AXUDP.send_frame(hop_ch, Frame.encode(sabm))
      assert received() == []

      reverse = frame(Frame.sabm(true), "N0USR", "N0TGT", [digi])
      AXUDP.send_frame(tgt_ch, Frame.encode(reverse))
      assert [{1, %{type: :sabm} = out}] = received()
      assert {call(out.src), call(out.dest), path(out)} == {"N0TGT", "N0USR", [{digi, true}]}
    end

    ui = frame(Frame.ui("x"), "N0TGT", "N0USR", ["N0DIGI"])
    AXUDP.send_frame(hop_ch, Frame.encode(ui))
    assert received() == []

    reverse_ui = frame(Frame.ui("x"), "N0USR", "N0TGT", ["N0DIGI"])
    AXUDP.send_frame(tgt_ch, Frame.encode(reverse_ui))
    assert [{1, %{type: :ui} = out}] = received()
    assert path(out) == [{"N0DIGI", true}]
  end

  test "a non-boolean configuration value does not enable digipeating", %{far: far} do
    start_station(far, ["false", true, true])
    [hop_ch, tgt_ch, _unrelated_ch] = far

    announce(far, 0, "N0USR")
    announce(far, 1, "N0TGT")

    for digi <- ["N0NODE", "N0DIGI"] do
      sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", [digi])
      AXUDP.send_frame(hop_ch, Frame.encode(sabm))
      assert received() == []

      reverse = frame(Frame.sabm(true), "N0USR", "N0TGT", [digi])
      AXUDP.send_frame(tgt_ch, Frame.encode(reverse))
      assert [{1, %{type: :sabm} = out}] = received()
      assert path(out) == [{digi, true}]
    end
  end
end
