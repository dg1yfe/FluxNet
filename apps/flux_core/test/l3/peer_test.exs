defmodule FluxCore.L3.PeerTest do
  use ExUnit.Case, async: true
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.{Peer, PeerMessage, Router}

  @pid 0xCE
  @ping "2" <> String.duplicate(" ", 199) <> "\r"

  defp station(opts \\ []) do
    test = self()
    local = opts[:local] || "N0AAA"
    neighbor = opts[:neighbor] || "N0BBB"

    router =
      start_supervised!(
        {Router, [mode: :connected, own: %{call: Address.parse(local).call, lo: 0, hi: 2}]}
      )

    options =
      Keyword.merge(
        [
          router: router,
          local: local,
          neighbor: neighbor,
          ssid_hi: 2,
          port_id: 1,
          tx: fn bytes -> send(test, {:wire, Frame.decode(bytes)}) end,
          tick_ms: 5,
          link_opts: [t1: 500, t3: 60_000, n2: 3]
        ],
        opts
      )

    peer =
      start_supervised!({Peer, options})

    %{router: router, peer: peer, link: Peer.link(peer), local: local, neighbor: neighbor}
  end

  defp rx(s, frame) do
    bytes = Frame.encode(%{frame | src: Address.parse(s.neighbor), dest: Address.parse(s.local)})
    Link.deliver(s.link, bytes)
  end

  defp info(s, ns, nr, payload, pid \\ @pid), do: rx(s, Frame.info(ns, nr, payload, false, pid))
  defp ack(s, nr), do: rx(s, Frame.rr(nr, false, false))

  defp wire(type, timeout \\ 3_000) do
    assert_receive {:wire, {:ok, %Frame{type: ^type} = frame}}, timeout
    frame
  end

  defp message(payload, timeout \\ 3_000) do
    assert_receive {:wire, {:ok, %Frame{type: :i, pid: @pid, info: ^payload} = frame}}, timeout
    frame
  end

  defp route(s, call, tries \\ 100)
  defp route(s, call, 0), do: Router.resolve(s.router, call)

  defp route(s, call, tries) do
    case Router.resolve(s.router, call) do
      :no_route ->
        Process.sleep(5)
        route(s, call, tries - 1)

      result ->
        result
    end
  end

  test "outgoing waits for peer hello, answers with highest SSID and delayed ping" do
    s = station()
    assert Link.state(s.link) == :awaiting_connection
    sabm = wire(:sabm)
    assert Address.to_string(sabm.src) == "N0AAA"
    assert Address.to_string(sabm.dest) == "N0BBB"
    rx(s, Frame.ua(true))
    refute_receive {:wire, {:ok, %Frame{type: :i}}}, 60
    info(s, 0, 0, "03  !\r")
    hello = message("02   \r")
    assert Address.to_string(hello.src) == "N0AAA"
    ack(s, 1)
    refute_receive {:wire, {:ok, %Frame{type: :i}}}, 100
    message(@ping, 400)
    info(s, 1, 2, "19\r")
    assert {:ok, route} = route(s, "N0BBB-3")
    assert route.next_hop == "N0BBB"
    assert route.cost >= 1
    # A peer's ping demands a reply with the local mean, not the combined cost.
    info(s, 2, 2, "2")
    assert_receive {:wire, {:ok, %Frame{type: :i, pid: @pid, info: <<?1, _::binary>>}}}, 500
  end

  test "passive accepts SABM, sends hello immediately and pings on peer hello" do
    s = station(passive: true)
    refute_receive {:wire, _}, 30
    rx(s, Frame.sabm(true))
    wire(:ua)
    message("02   \r")
    info(s, 0, 1, "03  !\r")
    message(@ping)
    info(s, 1, 2, "15\r")
    info(s, 2, 2, "3+\r")
    message("3-\r")
    info(s, 3, 3, "3N0DST 1327 -\r")
    assert {:ok, route} = route(s, "N0DST-2")
    assert route.cost == 27
  end

  test "crossed SABM: UA at once, the greeting once our own SABM is answered" do
    s = station()
    wire(:sabm)
    rx(s, Frame.sabm(true))
    wire(:ua)
    refute_receive {:wire, {:ok, %Frame{type: :i}}}, 80
    rx(s, Frame.ua(true))
    message("02   \r")
    info(s, 0, 1, "03   \r")
    message(@ping)
    info(s, 1, 2, "13\r")
    assert {:ok, _} = route(s, "N0BBB")
  end

  # The frames of a neighbour that calls while we call it: its SABM, its UA to
  # ours and its greeting, in every order. A greeting that arrives before we
  # are connected is repeated afterwards, as any AX.25 station repeats it.
  for order <- [
        [:sabm, :ua, :greeting],
        [:sabm, :greeting, :ua],
        [:ua, :sabm, :greeting],
        [:ua, :greeting, :sabm],
        [:greeting, :sabm, :ua],
        [:greeting, :ua, :sabm],
        [:sabm, :rr, :ua, :greeting]
      ] do
    test "crossed call, the neighbour's frames in the order #{inspect(order)}" do
      s = station(link_opts: [t1: 2_000, t3: 60_000, n2: 3])
      wire(:sabm)

      for step <- unquote(order) do
        case step do
          :sabm -> rx(s, Frame.sabm(true))
          :ua -> rx(s, Frame.ua(true))
          :greeting -> info(s, 0, 0, "03   \r")
          # an acknowledgement of nothing we have sent
          :rr -> ack(s, if(Link.state(s.link) == :connected, do: 1, else: 0))
        end

        Process.sleep(30)
      end

      # our last greeting starts at N(S)=0 and is what the neighbour counts from
      frames = settled()
      assert Enum.all?(frames, &(&1.type not in [:dm, :disc])), inspect(frames)
      greeting = frames |> Enum.filter(&(&1.type == :i and &1.info == "02   \r")) |> List.last()
      assert %Frame{ns: 0} = greeting, inspect(frames)

      # did our link take the neighbour's greeting since it last started over?
      reset_at = Enum.find_index(Enum.reverse(frames), &(&1.type == :ua))
      since = Enum.take(frames, -(reset_at || length(frames)))
      heard? = Enum.any?(since, &(&1.type in [:i, :rr] and &1.nr == 1))
      unless heard?, do: info(s, 0, 0, "03   \r")

      ping = Enum.find(frames, &(&1.type == :i and &1.info == @ping)) || message(@ping, 1_000)
      assert ping.ns == 1
      info(s, 1, 2, "13\r")
      assert {:ok, _} = route(s, "N0BBB")
      assert Link.state(s.link) == :connected
      refute Enum.any?(settled(), &(&1.type in [:dm, :disc, :sabm]))
    end
  end

  # every frame sent until the air is quiet
  defp settled(acc \\ []) do
    receive do
      {:wire, {:ok, f}} -> settled([f | acc])
    after
      1_000 -> Enum.reverse(acc)
    end
  end

  test "an incoming SABM during the initial dial guard cancels the outgoing attempt" do
    s = station(initial_dial_delay_ms: 250)
    assert Link.state(s.link) == :disconnected
    refute_receive {:wire, {:ok, %Frame{type: :sabm}}}, 30
    rx(s, Frame.sabm(true))
    wire(:ua)
    message("02   \r")
    info(s, 0, 1, "03   \r")
    message(@ping)
    info(s, 1, 2, "13\r")
    assert {:ok, _} = route(s, "N0BBB")
    refute_receive {:wire, {:ok, %Frame{type: :sabm}}}, 350
    assert Link.state(s.link) == :connected
  end

  test "hello timeout closes the link; the peer waits before calling but accepts a call" do
    s = station(tick_ms: 1)
    wire(:sabm)
    rx(s, Frame.ua(true))
    wire(:disc, 1_000)
    rx(s, Frame.ua(true))
    refute_receive {:wire, {:ok, %Frame{type: :sabm}}}, 100
    wire(:sabm, 2_500)
    rx(s, Frame.ua(true))
    wire(:disc, 1_000)
    rx(s, Frame.ua(true))
    rx(s, Frame.sabm(true))
    wire(:ua)
    message("02   \r")
    # the accepted link is an ordinary one, and no own call follows
    info(s, 0, 1, "03   \r")
    message(@ping)
    info(s, 1, 2, "13\r")
    assert {:ok, _} = route(s, "N0BBB")
  end

  test "an acknowledged ping without a routing metric still times out the peer" do
    s = station(passive: true, tick_ms: 1)
    rx(s, Frame.sabm(true))
    wire(:ua)
    message("02   \r")
    info(s, 0, 1, "03   \r")
    message(@ping)
    ack(s, 2)
    # An L2 acknowledgement acknowledges the frame, but does not answer the ping.
    wire(:disc, 3_500)
  end

  test "a required extended callsign capability missing in the peer hello refuses negotiation" do
    s = station(local: "ABC1DE")
    wire(:sabm)
    rx(s, Frame.ua(true))
    info(s, 0, 0, "03   \r")
    wire(:disc)
    refute_receive {:wire, {:ok, %Frame{type: :i}}}, 80
  end

  test "route turn sends the final eligible entry with a minus, applying the peer ceiling" do
    s = station(passive: true)
    rx(s, Frame.sabm(true))
    wire(:ua)
    message("02   \r")
    info(s, 0, 1, "03   \r")
    message(@ping)
    info(s, 1, 2, "15\r")
    assert {:ok, peer_route} = route(s, "N0BBB")

    # A pause on introducing new destinations, then an ordinary ceiling of 120.
    info(s, 2, 2, "3;\r")
    info(s, 3, 2, "4120!\r")
    :ok = Router.peer_register(s.router, "N0DDD", 2)
    _ = Router.peer_hello(s.router, "N0DDD", 0)
    :ok = Router.peer_metric(s.router, "N0DDD", 500)
    :ok = Router.peer_learn(s.router, "N0DDD", [{"N0DST-1", 3, 20}])
    refute_receive {:wire, {:ok, %Frame{type: :i, info: <<?3, _::binary>>}}}, 80

    info(s, 4, 2, "3:\r")
    info(s, 5, 2, "3+\r")
    raw = 20 + peer_route.cost + 1
    offered = raw + div(raw, 8)
    message("3N0DST 13#{offered} -\r")
  end

  test "requests that cross: the higher address keeps waiting for the minus, then sends" do
    s = station(local: "N0CCC", neighbor: "N0BBB", passive: true)
    rx(s, Frame.sabm(true))
    wire(:ua)
    message("02   \r")
    info(s, 0, 1, "03  !\r")
    message(@ping)
    info(s, 1, 2, "13\r")

    :ok = Router.peer_register(s.router, "N0DDD")
    _ = Router.peer_hello(s.router, "N0DDD", 0)
    :ok = Router.peer_metric(s.router, "N0DDD", 3)
    :ok = Router.peer_learn(s.router, "N0DDD", [{"N0DST-1", 3, 20}])
    message("3+\r", 500)
    # (X)Net answers our request and asks again later: nothing to send, no DISC
    info(s, 2, 3, "3+\r")
    refute_receive {:wire, {:ok, %Frame{type: :disc}}}, 100
    refute_receive {:wire, {:ok, %Frame{type: :i, info: <<?3, _::binary>>}}}, 50
    info(s, 3, 3, "3-\r")

    assert_receive {:wire, {:ok, %Frame{type: :i, info: <<"3N0DDD 00", _::binary>> = list}}},
                   2_000

    assert list =~ "N0DST 13"
    assert Link.state(s.link) == :connected
  end

  describe "out of turn: the link stays up" do
    # a routing link on a clock that stands still, so that nothing the node does
    # by time gets in the way; frames 0 and 1 of ours are greeting and probe
    defp linked(local, opts \\ []) do
      clock = :atomics.new(1, signed: true)

      s =
        station([local: local, passive: true, clock: fn -> :atomics.get(clock, 1) end] ++ opts)

      rx(s, Frame.sabm(true))
      wire(:ua)
      message("02   \r")
      info(s, 0, 1, "03   \r")
      message(@ping)
      info(s, 1, 2, "13\r")
      assert {:ok, _} = route(s, "N0BBB")
      # the link time has been acted on, at tick 0
      true = Peer.negotiated?(s.peer)
      Map.put(s, :clock, clock)
    end

    defp no_route_frames(ms),
      do: refute_receive({:wire, {:ok, %Frame{type: :i, info: <<?3, _::binary>>}}}, ms)

    test "we have the turn: a minus is ignored, entries with it count" do
      s = linked("N0AAA")
      info(s, 2, 2, "3-\r")
      info(s, 3, 2, "3N0DST 1327 -\r")
      assert {:ok, %{cost: 27}} = route(s, "N0DST-2")
      no_route_frames(100)
      refute_received {:wire, {:ok, %Frame{type: :disc}}}
    end

    test "we are ending our turn: entries count, one minus answers a second request" do
      s = linked("N0AAA", tick_ms: 50)
      info(s, 2, 2, "3+\r")
      info(s, 3, 2, "3N0DST 1327 \r")
      info(s, 4, 2, "3+\r")
      info(s, 5, 2, "3-\r")
      assert {:ok, _} = route(s, "N0DST-2")
      message("3-\r", 2_000)
      no_route_frames(700)
      refute_received {:wire, {:ok, %Frame{type: :disc}}}
    end

    test "we do not have the turn: a request is answered with a minus, once while under way" do
      s = linked("N0CCC", neighbor: "N0BBB")
      info(s, 2, 2, "3+\r")
      message("3-\r")
      # repeated before our minus has arrived: that one answers it
      info(s, 3, 2, "3+\r")
      no_route_frames(100)
      # the minus has arrived, and it asks once more
      info(s, 4, 3, "3+\r")
      message("3-\r")
      refute_received {:wire, {:ok, %Frame{type: :disc}}}
    end

    test "a minus nobody asked for is passed back, at most once a minute" do
      s = linked("N0CCC", neighbor: "N0BBB")
      # our one request after the greeting first, and the turn back
      :atomics.put(s.clock, 1, 60)
      message("3+\r")
      info(s, 2, 3, "3-\r")
      info(s, 3, 3, "3+\r")
      message("3-\r")

      info(s, 4, 4, "3-\r")
      message("3-\r")
      info(s, 5, 5, "3-\r")
      no_route_frames(150)
      :atomics.put(s.clock, 1, 700)
      message(@ping)
      info(s, 6, 6, "3-\r")
      message("3-\r")
      refute_received {:wire, {:ok, %Frame{type: :disc}}}
    end
  end

  test "greetings shorter than six bytes are taken, and ours is the same six" do
    for greeting <- ["0?\r", "0?%\r", "0?%!\r"] do
      s = station(passive: true)
      rx(s, Frame.sabm(true))
      wire(:ua)
      message("02   \r")
      info(s, 0, 1, greeting)
      message(@ping)
      info(s, 1, 2, "13\r")
      assert {:ok, _} = route(s, "N0BBB-15")
      stop_supervised!(Peer)
      stop_supervised!(Router)
    end
  end

  test "a request for a turn times out without a minus, even when its I-frame is acknowledged" do
    s = station(local: "N0CCC", neighbor: "N0BBB", passive: true, tick_ms: 1)
    rx(s, Frame.sabm(true))
    wire(:ua)
    message("02   \r")
    info(s, 0, 1, "03   \r")
    message(@ping)
    # A high peer mean schedules the next ping beyond the permission timeout.
    info(s, 1, 2, "1200\r")
    assert {:ok, _} = route(s, "N0BBB")
    :ok = Router.peer_register(s.router, "N0DDD", 2)
    _ = Router.peer_hello(s.router, "N0DDD", 0)
    :ok = Router.peer_metric(s.router, "N0DDD", 3)
    message("3+\r")
    ack(s, 3)
    # asked once more after a minute; the neighbour acknowledges that too
    message("3+\r")
    ack(s, 4)
    wire(:disc, 3_500)
  end

  # A neighbour that holds its routes: whoever has the turn sends them only when
  # asked for it with "3+". We are the lower address and start with the turn.
  describe "asking the neighbour for its routes" do
    defp greeted(opts, metric \\ "15\r") do
      s = station([passive: true, tick_ms: 2] ++ opts)
      rx(s, Frame.sabm(true))
      wire(:ua)
      message("02   \r")
      info(s, 0, 1, "03   \r")
      message(@ping)
      info(s, 1, 2, metric)
      s
    end

    # no further "3+" for `ms`
    defp no_more_asking(ms),
      do: refute_receive({:wire, {:ok, %Frame{type: :i, info: "3+\r"}}}, ms)

    test "after the neighbour has taken the turn, it is asked back" do
      s = greeted([])
      info(s, 2, 2, "3+\r")
      message("3-\r")
      message("3+\r")
      info(s, 3, 4, "3N0DST 1327 -\r")
      assert {:ok, %{next_hop: "N0BBB"}} = route(s, "N0DST-2")
    end

    test "it takes the turn again and sends nothing: asked again, but not for ever" do
      s = greeted([])
      info(s, 2, 2, "3+\r")
      message("3-\r")
      message("3+\r")
      info(s, 3, 4, "3N0DST 1327 -\r")
      assert {:ok, _} = route(s, "N0DST-2")
      # it has a change: asks for the turn and then holds the change
      info(s, 4, 4, "3+\r")
      message("3-\r")
      message("3+\r")
      info(s, 5, 6, "3-\r")
      # an answer without routes, then another turn: no asking back this time
      info(s, 6, 6, "3+\r")
      message("3-\r")
      ack(s, 7)
      no_more_asking(500)
      assert Link.state(s.link) != :disconnected
    end

    test "as the higher address it asks although it has nothing to send" do
      s = greeted(local: "N0CCC", neighbor: "N0BBB")
      message("3+\r")
      info(s, 2, 3, "3N0DST 1327 -\r")
      assert {:ok, _} = route(s, "N0DST-2")
      no_more_asking(500)
    end

    test "no answer in a minute: asked once more" do
      # a high metric: the next ping is well beyond this test
      s = greeted([local: "N0CCC", neighbor: "N0BBB"], "1200\r")
      message("3+\r")
      ack(s, 3)
      # 600 ticks of 2 ms
      refute_receive {:wire, {:ok, %Frame{type: :i, info: "3+\r"}}}, 900
      message("3+\r", 1_500)
      ack(s, 4)
      no_more_asking(500)
      info(s, 2, 4, "3N0DST 1327 -\r")
      assert {:ok, _} = route(s, "N0DST-2")
    end

    test "a repeated request for the turn does not reset the link" do
      s = greeted([])
      info(s, 2, 2, "3+\r")
      message("3-\r")
      info(s, 3, 3, "3+\r")
      message("3-\r")
      refute_receive {:wire, {:ok, %Frame{type: :disc}}}, 100
      assert Link.state(s.link) == :connected
    end
  end

  describe "a route list without CR before the greeting" do
    defp called(first) do
      s = station(passive: true, tick_ms: 1)
      rx(s, Frame.sabm(true))
      wire(:ua)
      message("02   \r")
      info(s, 0, 1, first)
      s
    end

    test "a plain route list: the link is kept, and a greeting that follows is taken" do
      s = called("3N0DST 0?5 N0ABC 0?12 ")
      # well past the greeting's time limit of 600 ticks
      refute_receive {:wire, {:ok, %Frame{type: :disc}}}, 1_500
      info(s, 1, 1, "03   \r")
      message(@ping)
      info(s, 2, 2, "13\r")
      assert {:ok, _} = route(s, "N0BBB")
    end

    test "anything else: given up without a greeting, and the next call is taken as usual" do
      s = called("3N0DST 0?5 rubbish")
      refute_receive {:wire, {:ok, %Frame{type: :disc}}}, 300
      wire(:disc, 2_000)
      rx(s, Frame.ua(true))
      rx(s, Frame.sabm(true))
      wire(:ua)
      message("02   \r")
      info(s, 0, 1, "03   \r")
      message(@ping)
    end

    test "what counts as a plain route list" do
      assert PeerMessage.plain_list?("3N0DST 0?5 ")
      assert PeerMessage.plain_list?("3N0AAA 000 N0B   3?29999 ")

      for other <- ["3", "3+", "3N0DST 0?5", "3N0DST 0?5 \r", "3N0DST 0?5 x", "3       0?5 "] do
        refute PeerMessage.plain_list?(other), inspect(other)
      end
    end
  end

  test "damaged route lists: the good entries and the turn token are kept" do
    decode = &PeerMessage.decode/1
    good = [{"N0DST-1", 3, 27}, {"N0ABC", 15, 9}]

    for bad <- [
          "N0BAD 0? ",
          "N0BAD 0?x7 ",
          "N0BAD ",
          "N0B 0?5 ",
          "n0bad 0?5 ",
          "N0BAD 507 ",
          "\r\0\xFF ",
          " "
        ] do
      list = "3N0DST 1327 " <> bad <> "N0ABC 0?9 -\r"
      assert decode.(list) == {:routes, good, ?-, :damaged}, inspect(bad)
    end

    assert decode.("3N0DST 1327 N0BAD 0?5\r") ==
             {:routes, [{"N0DST-1", 3, 27}], nil, :damaged}

    assert decode.("3junk+\r") == {:routes, [], ?+, :damaged}
    assert decode.("3N0DST 1327 ") == :unknown
    assert decode.("3") == :unknown

    # far longer than any real list
    for filler <- [" ", "x", "9 ", "N0BAD 0? ", "?????? "] do
      list = "3" <> String.duplicate(filler, div(60_000, byte_size(filler))) <> " N0ABC 0?9 -\r"
      {time, result} = :timer.tc(fn -> decode.(list) end)
      assert {:routes, [{"N0ABC", 15, 9}], ?-, :damaged} = result
      assert time < 500_000
    end
  end

  test "numbers beyond the protocol's range are cut off there" do
    huge = String.duplicate("9", 60_000)
    assert PeerMessage.decode("1#{huge}\r") == {:metric, 4095}
    assert PeerMessage.decode("14096\r") == {:metric, 4095}
    assert PeerMessage.decode("14095\r") == {:metric, 4095}
    assert PeerMessage.decode("4#{huge}!\r") == {:ceiling, 10_000, true}
    # a route cost stays above 10000, which withdraws
    assert PeerMessage.decode("3N0ABC 0?#{huge} \r") ==
             {:routes, [{"N0ABC", 15, 10_001}], nil}

    assert PeerMessage.decode("3N0ABC 0?10000 \r") == {:routes, [{"N0ABC", 15, 10_000}], nil}
  end

  test "a foreign PID disconnects the ordinary routing exchange" do
    s = station(passive: true)
    rx(s, Frame.sabm(true))
    wire(:ua)
    message("02   \r")
    info(s, 0, 1, "03  !\r")
    message(@ping)
    info(s, 1, 2, "message", 0xF0)
    wire(:disc)
  end

  test "capability bits, exact fractional mean and ping interval" do
    assert Peer.capabilities("N0AAA", 0) == 0x20
    assert Peer.capabilities("N0AAA", 0, true) == 0x21
    assert Peer.capabilities("N0AAA", 2, true) == 0x20
    assert Peer.capabilities("ABC1DE", 0) == 0x22
    assert Peer.mean([4, 7]) == 6
    assert Peer.cost(6, 9) == 8
    assert Peer.cost(6, 0) == 6
    assert Peer.ping_delay(8) == 384
    assert Peer.ping_delay(96) == 3200
  end

  test "route control suffixes, range validation and intact batch entries" do
    assert PeerMessage.decode("3N0DST 1327 N0ABC 0?9 -\r") ==
             {:routes, [{"N0DST-1", 3, 27}, {"N0ABC", 15, 9}], ?-}

    assert PeerMessage.decode("3N0DST 3027 +\r") == {:routes, [], ?+, :damaged}
    assert PeerMessage.decode("4120!\r") == {:ceiling, 120, true}
    assert PeerMessage.ceiling(120, ?!) == "4120!\r"
    assert PeerMessage.decode("+") == :unknown
    assert PeerMessage.decode("1+7\r") == :unknown

    entries = for n <- 1..40, do: {"N#{n}", 0, n}
    assert entries |> PeerMessage.batches() |> List.flatten() == entries

    for batch <- PeerMessage.batches(entries) do
      assert {:routes, ^batch, nil} = PeerMessage.routes(batch) |> PeerMessage.decode()
      assert byte_size(PeerMessage.routes(batch)) <= 220
    end
  end
end
