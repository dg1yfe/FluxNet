defmodule FluxCore.L3.XNetLinkTest do
  @moduledoc """
  A routing link with a scripted (X)Net neighbour (`FluxCore.XNetPeer`). The
  node's clock belongs to the test, so that minutes and hours pass at once:
  `run/2` lets ticks of 100 ms go by. Not confirmed against a real (X)Net.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias FluxCore.{TestWire, XNetPeer}
  alias FluxCore.AX25.Address
  alias FluxCore.L2.Link
  alias FluxCore.L3.{Neighbor, Peer, Protocol, Router}

  @xnet "N0XNT"
  # our greeting (highest SSID 2, no compression), our probe, and the bare turn
  @hello "02   \r"
  @ping "2" <> String.duplicate(" ", 199) <> "\r"
  @request "3+\r"
  @minus "3-\r"

  defp start(opts \\ []) do
    local = opts[:local] || "N0AAA"
    wire = start_supervised!({TestWire, watcher: self()})
    clock = :atomics.new(1, signed: true)

    router =
      start_supervised!(
        {Router, [mode: :connected, own: %{call: Address.parse(local).call, lo: 0, hi: 2}]}
      )

    xnet =
      start_supervised!(
        {XNetPeer,
         [test: self(), wire: wire, local: @xnet, remote: local] ++ Keyword.get(opts, :xnet, [])}
      )

    calls? = Keyword.get(opts, :xnet_calls, true)

    peer =
      start_supervised!(
        {Peer,
         router: router,
         local: local,
         neighbor: @xnet,
         ssid_hi: 2,
         port_id: 1,
         passive: calls?,
         tick_ms: 2,
         clock: fn -> :atomics.get(clock, 1) end,
         link_opts: [t1: 500, t3: 60_000, n2: 5],
         tx: TestWire.tx(wire),
         on_link: &TestWire.plug(wire, local, @xnet, &1)}
      )

    ctx = %{
      wire: wire,
      clock: clock,
      router: router,
      xnet: xnet,
      peer: peer,
      link: Peer.link(peer)
    }

    if calls?, do: Link.connect(XNetPeer.link(xnet))
    ctx
  end

  # everything under way has arrived and been acted on
  defp settle(ctx) do
    for _ <- 1..2 do
      Peer.negotiated?(ctx.peer)
      Link.state(ctx.link)
      :sys.get_state(ctx.wire)
      Link.state(XNetPeer.link(ctx.xnet))
      :sys.get_state(ctx.xnet)
      :sys.get_state(ctx.wire)
    end
  end

  defp run(ctx, ticks, step \\ 10) do
    for _ <- 1..div(ticks, step) do
      :atomics.add(ctx.clock, 1, step)
      Process.sleep(4)
      settle(ctx)
    end
  end

  # the payloads the neighbour got since the last call
  defp received(acc \\ []) do
    receive do
      {:xnet_rx, bytes, 0xCE} -> received([bytes | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # ticks until our next probe
  defp until_probe(ctx, waited \\ 0) do
    assert waited < 4000
    run(ctx, 10)

    if @ping in received(),
      do: waited + 10,
      else: until_probe(ctx, waited + 10)
  end

  # the same without our probes, whose time depends on the link time measured
  defp turns, do: Enum.reject(received(), &(&1 == @ping))

  defp say(ctx, payload, pid \\ 0xCE) do
    :ok = XNetPeer.say(ctx.xnet, payload, pid)
    settle(ctx)
  end

  defp up?(ctx), do: Link.state(ctx.link) == :connected

  defp never_dropped(ctx) do
    refute_received {:xnet_down, _}
    refute_received {:wire, _, _, %{type: :disc}}
    refute_received {:wire, _, _, %{type: :dm}}
    assert up?(ctx)
  end

  defp cost(ctx, dest) do
    case Router.resolve(ctx.router, dest) do
      {:ok, route} -> {route.next_hop, route.cost}
      :no_route -> nil
    end
  end

  # a second routing neighbour, known to the router only
  defp other_neighbor(ctx, call, cost, entries) do
    :ok = Router.peer_register(ctx.router, call, 2)
    _ = Router.peer_hello(ctx.router, call, 0)
    :ok = Router.peer_metric(ctx.router, call, cost)
    :ok = Router.peer_learn(ctx.router, call, entries)
  end

  defp wire_info(acc \\ []) do
    receive do
      {:wire, from, _, %{type: :i, info: info}} -> wire_info([{from, info} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp count(list, prefix), do: Enum.count(list, &String.starts_with?(&1, prefix))

  for {who, xnet_calls} <- [{"(X)Net calls", true}, {"we call", false}],
      {order, local} <- [{"lower", "N0AAA"}, {"higher", "N0ZZZ"}] do
    test "#{who}, our callsign the #{order} one: greeting, probes, routes, ten quiet minutes" do
      ctx = start(local: unquote(local), xnet_calls: unquote(xnet_calls))
      run(ctx, 200)
      assert [@hello, @ping | asked] = received()
      # the higher callsign does not have the turn and asks once
      assert Enum.reject(asked, &(&1 == @ping)) ==
               if(unquote(local) == "N0ZZZ", do: [@request], else: [])

      frames = wire_info()

      unless unquote(xnet_calls) do
        # called by us it greets at once, and we only after it
        assert [{@xnet, greeting} | _] = frames
        assert greeting == XNetPeer.greeting()
      end

      # its probe, 241 bytes without CR, is answered once
      XNetPeer.probe(ctx.xnet)
      run(ctx, 20)
      assert [<<?1, _::binary>> = reply] = received()
      assert reply =~ ~r/\A1\d+\r\z/

      # it asks for the turn and then sends its list
      say(ctx, @request)
      run(ctx, 200)
      # the lower callsign had the turn so far: its one request comes now
      assert turns() ==
               if(unquote(local) == "N0AAA", do: [@minus, @request], else: [@minus])

      say(ctx, "3NODEC 0?27 \r")
      assert cost(ctx, "NODEC") == {@xnet, 27}
      assert cost(ctx, "NODEC-15") == {@xnet, 27}

      # ten minutes, its probes every 189 s
      replies =
        for _ <- 1..3 do
          run(ctx, 1890, 30)
          XNetPeer.probe(ctx.xnet)
          run(ctx, 20)
          got = received()
          assert Enum.all?(got, &(&1 == @ping or &1 =~ ~r/\A1\d+\r\z/)), inspect(got)
          count(got, "1")
        end

      run(ctx, 400, 20)
      assert replies == [1, 1, 1]
      assert count(received(), "1") == 0
      assert cost(ctx, "NODEC") == {@xnet, 27}
      never_dropped(ctx)
    end
  end

  test "a route list of 256 bytes is taken whole" do
    ctx = start(local: "N0AAA")
    run(ctx, 100)
    list = "3" <> Enum.map_join(10..32, &"N0L#{&1} 0?27 ") <> "-\r"
    assert byte_size(list) == 256
    say(ctx, list)
    assert cost(ctx, "N0L10") == {@xnet, 27}
    assert cost(ctx, "N0L32") == {@xnet, 27}
    never_dropped(ctx)
  end

  describe "routes sent unasked" do
    test "while we have the turn: learned, and the turn stays ours" do
      ctx = start(local: "N0AAA")
      run(ctx, 100)
      received()
      say(ctx, "3NODEC 0?27 \r")
      assert cost(ctx, "NODEC") == {@xnet, 27}
      # with a closing minus: the entries count, the minus changes nothing
      say(ctx, "3NODED 0?30 -\r")
      assert cost(ctx, "NODED") == {@xnet, 30}
      run(ctx, 100)
      assert received() == []

      # still ours: our own change goes out unasked
      other_neighbor(ctx, "N0DDD", 3, [{"N0DST-1", 3, 20}])
      run(ctx, 100)
      assert [<<"3", _::binary>> = list] = received()
      assert list =~ "N0DST 13"
      refute list =~ "+"
      never_dropped(ctx)
    end

    test "while the neighbour has the turn, and once we have it" do
      ctx = start(local: "N0ZZZ")
      run(ctx, 20)
      assert [@hello, @ping] = received()
      say(ctx, "3NODEC 0?27 \r")
      assert cost(ctx, "NODEC") == {@xnet, 27}
      # we ask once, it answers with a bare minus
      run(ctx, 100)
      assert turns() == [@request]
      say(ctx, "3NODED 0?30 \r")
      assert cost(ctx, "NODED") == {@xnet, 30}
      run(ctx, 1000, 20)
      assert count(received(), "3") == 0
      never_dropped(ctx)
    end

    test "a bare minus at once, its request and list 21 s later" do
      ctx = start(local: "N0ZZZ")
      run(ctx, 100)
      assert [@hello, @ping, @request] = received()
      run(ctx, 210)
      say(ctx, @request)
      run(ctx, 200)
      assert turns() == [@minus]
      say(ctx, "3NODEC 0?27 \r")
      run(ctx, 700, 20)
      assert cost(ctx, "NODEC") == {@xnet, 27}
      assert count(received(), "3") == 0
      never_dropped(ctx)
    end
  end

  test "a damaged entry costs neither the good ones nor the turn, said once a minute" do
    ctx = start(local: "N0ZZZ", xnet: [minus: false])
    run(ctx, 100)
    assert [@hello, @ping, @request] = received()

    log =
      capture_log(fn ->
        say(ctx, "3NODEC 0?27 N0BAD 0?x NODED 0?30 -\r")
        say(ctx, "3N0BAD 0?NODEE 0?31 \r")
        say(ctx, "3NODEF 0?32 trash")
        say(ctx, "3NODEG 0?33 N0BAD\r")
        run(ctx, 20)
      end)

    assert cost(ctx, "NODEC") == {@xnet, 27}
    assert cost(ctx, "NODED") == {@xnet, 30}
    assert cost(ctx, "NODEG") == {@xnet, 33}
    # without the closing CR it is no route list
    assert cost(ctx, "NODEF") == nil
    assert [_, _] = String.split(log, "route entries that cannot be read"), log

    # the minus counted: the turn is ours, our own change goes out unasked
    received()
    other_neighbor(ctx, "N0DDD", 3, [{"N0DST-1", 3, 20}])
    run(ctx, 100)
    assert Enum.join(received()) =~ "N0DST 13"

    later =
      capture_log(fn ->
        run(ctx, 600, 20)
        say(ctx, "3rubbish \r")
        run(ctx, 20)
      end)

    assert later =~ "route entries that cannot be read"
    never_dropped(ctx)
  end

  test "link times and costs beyond the protocol's range" do
    ctx = start(local: "N0AAA", xnet: [greeting: "02  !\r", metrics: []])
    run(ctx, 20)
    received()
    huge = "50000000000000000001"

    say(ctx, "1#{huge}\r")
    assert {@xnet, link} = cost(ctx, @xnet)
    assert link <= 4095

    say(ctx, "3NODEC 0?27 \r")
    assert {@xnet, 27} = cost(ctx, "NODEC")
    # beyond 10000 it is a withdrawal, however many digits it has
    say(ctx, "3NODEC 0?#{huge} -\r")
    assert cost(ctx, "NODEC") == nil

    say(ctx, "4#{huge}\r")
    run(ctx, 20)
    never_dropped(ctx)
  end

  describe "the first link time of a five-byte neighbour" do
    test "600 is left out, and it is asked again after 30 s" do
      ctx = start(xnet: [metrics: [600, 10]])
      run(ctx, 10)
      assert [@hello, @ping] = received()
      assert {@xnet, first} = cost(ctx, @xnet)
      assert first <= 20

      run(ctx, 280)
      assert count(received(), "2") == 0
      run(ctx, 40)
      assert received() == [@ping]
      assert {@xnet, second} = cost(ctx, @xnet)
      assert second <= 20
      never_dropped(ctx)
    end

    test "600 again and again: a probe every 30 s, not more" do
      ctx = start(xnet: [metrics: [600]])
      run(ctx, 10)
      received()
      run(ctx, 3000, 20)
      probes = count(received(), "2")
      assert probes in 8..10
    end

    test "600 every time: five quick probes, then as seldom as any link that slow" do
      ctx = start(xnet: [metrics: []])
      run(ctx, 10)
      assert [@hello, @ping] = received()

      # each answered after 10 s, so our own link time is 100 ticks
      answer = fn value ->
        run(ctx, 100)
        say(ctx, "1#{value}\r")
      end

      for _ <- 1..5 do
        answer.(600)
        assert until_probe(ctx) in 290..330
      end

      for _ <- 1..2 do
        answer.(600)
        assert until_probe(ctx) in 3190..3230
      end

      assert {@xnet, cost} = cost(ctx, @xnet)
      assert cost <= 120

      # it has measured: the next 600 is asked about again
      answer.(10)
      until_probe(ctx)
      answer.(600)
      assert until_probe(ctx) in 290..330
      never_dropped(ctx)
    end

    test "from a six-byte neighbour 600 is a link time like any other" do
      ctx = start(xnet: [greeting: "02  !\r", metrics: [600]])
      run(ctx, 20)
      assert {@xnet, cost} = cost(ctx, @xnet)
      assert cost >= 300
      run(ctx, 3000, 20)
      assert count(received(), "2") == 1
    end

    test "with a long link time of our own 600 is believed" do
      ctx = start(xnet: [metrics: []])
      run(ctx, 20)
      received()
      run(ctx, 400, 20)
      say(ctx, "1600\r")
      assert {@xnet, cost} = cost(ctx, @xnet)
      assert cost >= 500
    end

    test "before the greeting it is ignored" do
      ctx = start(xnet: [greeting: nil])
      run(ctx, 10)
      assert received() == [@hello]
      say(ctx, "1600\r")
      run(ctx, 100)
      assert received() == []
      say(ctx, XNetPeer.greeting())
      run(ctx, 100)
      assert [@ping] = received()
      never_dropped(ctx)
    end
  end

  test "greeted again on an established link: start over, our greeting only if old" do
    ctx = start(local: "N0AAA")
    run(ctx, 100)
    assert [@hello, @ping] = received()
    say(ctx, "3NODEC 0?27 \r")

    say(ctx, XNetPeer.greeting())
    assert cost(ctx, "NODEC") == nil
    run(ctx, 100)
    assert count(received(), "0") == 0

    run(ctx, 600, 20)
    received()
    say(ctx, XNetPeer.greeting())
    run(ctx, 20)
    assert [@hello | _] = received()
    say(ctx, "3NODEC 0?27 \r")
    assert cost(ctx, "NODEC") == {@xnet, 27}
    never_dropped(ctx)
  end

  test "a five-byte greeting is not held to capabilities our callsign would need" do
    ctx = start(local: "ABC1DE")
    run(ctx, 100)
    assert [<<"02  ", _, ?\r>>, @ping | _] = received()
    never_dropped(ctx)
  end

  test "other PIDs and messages it does not know leave the link alone, said once" do
    ctx = start()
    run(ctx, 100)
    received()

    log =
      capture_log(fn ->
        # another protocol
        say(ctx, "3NODEX 0?1 \r", 0xCF)
        say(ctx, "anything", 0xCF)
        # path queries and rubbish
        say(ctx, "6!    5N0XNT N0AAA NODEC")
        say(ctx, "7\"    5N0XNT N0AAA NODEC\r")
        say(ctx, "9?")
        say(ctx, "3rubbish\r")
        say(ctx, "1x\r")
        say(ctx, "")
        run(ctx, 50)
      end)

    assert received() == []
    assert cost(ctx, "NODEX") == nil
    assert [_, _] = String.split(log, "a path query, which FluxNet does not answer"), log

    # a probe and a link time with PID F0 count
    say(ctx, "2\r", 0xF0)
    assert [<<?1, _::binary>>] = received()
    say(ctx, "13\r", 0xF0)
    never_dropped(ctx)
  end

  test "withdrawal with cost 0 or above 10000: the second neighbour takes over" do
    ctx = start(local: "N0AAA")
    run(ctx, 100)
    received()
    say(ctx, "3N0DST 0?20 N0FAR 0?9 \r")
    other_neighbor(ctx, "N0DDD", 3, [{"N0DST", 15, 27}, {"N0FAR", 15, 40}, {"N0OTH", 0, 5}])
    assert cost(ctx, "N0DST") == {@xnet, 20}

    say(ctx, "3N0DST 0?0 \r")
    assert cost(ctx, "N0DST") == {"N0DDD", 27}
    say(ctx, "3N0FAR 0?60000 -\r")
    assert cost(ctx, "N0FAR") == {"N0DDD", 40}

    # what we offered it from elsewhere we withdraw with 0
    run(ctx, 200)
    assert Enum.join(received()) =~ "N0OTH 00"
    :ok = Router.peer_reset(ctx.router, "N0DDD")
    run(ctx, 200)
    got = Enum.join(received())
    assert got =~ "N0OTH 000 "
    refute got =~ "60000"
    assert cost(ctx, "N0DST") == nil
    never_dropped(ctx)
  end

  test "an idle hour: a probe as often as the link time asks, and nothing else" do
    ctx = start(local: "N0AAA")
    run(ctx, 100)
    received()
    say(ctx, "3NODEC 0?27 \r")

    # its probes every 189 s
    for _ <- 1..19 do
      run(ctx, 1890, 30)
      XNetPeer.probe(ctx.xnet)
    end

    run(ctx, 300, 20)
    got = received()
    replies = Enum.filter(got, &String.starts_with?(&1, "1"))
    probes = Enum.filter(got, &(&1 == @ping))

    assert length(replies) == 19
    assert length(got) == length(replies) + length(probes), inspect(got -- (replies ++ probes))
    # at most one probe per 32 x (1 + 4) ticks
    assert length(probes) <= div(36_210, 160)
    assert cost(ctx, "NODEC") == {@xnet, 27}
    never_dropped(ctx)
  end

  test "random messages neither end the link nor draw a flood" do
    ctx = start(local: "N0AAA")
    run(ctx, 100)
    received()
    wire_info()
    :rand.seed(:exsss, {1, 2, 3})

    sent =
      for _ <- 1..600 do
        type = Enum.random(~c"01234679+-\r ")
        tail = for _ <- 1..Enum.random(0..12)//1, into: "", do: <<Enum.random(~c" 0?3+-:;!\r5A")>>
        random = :rand.bytes(Enum.random(0..8))
        payload = <<type>> <> Enum.random([tail, random, tail <> "\r"])
        :ok = XNetPeer.say(ctx.xnet, payload, Enum.random([0xCE, 0xCE, 0xCF]))
        payload
      end

    run(ctx, 1000, 10)
    assert length(received()) <= length(sent)
    assert Process.alive?(ctx.peer)
    assert up?(ctx)

    say(ctx, "3NODEC 0?27 \r")
    assert cost(ctx, "NODEC") == {@xnet, 27}
  end

  test "a node without node_ssid: the short greeting is said, the link stays up" do
    wire = start_supervised!({TestWire, watcher: self()})
    router = start_supervised!({Router, locals: ["N0AAA"]})
    xnet = start_supervised!({XNetPeer, test: self(), wire: wire, local: @xnet, remote: "N0AAA"})

    log =
      capture_log(fn ->
        start_supervised!(
          {Neighbor,
           router: router,
           local: "N0AAA",
           neighbor: @xnet,
           protocol: Protocol.FlexNet,
           link_opts: [t1: 500, n2: 5],
           tx: TestWire.tx(wire),
           on_link: &TestWire.plug(wire, "N0AAA", @xnet, &1)}
        )

        assert_receive {:xnet_rx, <<"3", _::binary>>, 0xCE}, 2_000
        Process.sleep(200)
        :ok = XNetPeer.say(xnet, XNetPeer.greeting())
        Process.sleep(200)
      end)

    assert log =~ "greets as a node with port SSIDs"
    assert Link.state(XNetPeer.link(xnet)) == :connected
    refute_received {:xnet_down, _}
  end

  test "two FluxNets and an (X)Net neighbour: routes pass both ways and are withdrawn" do
    wire = start_supervised!({TestWire, watcher: self()})

    node = fn call, neighbor ->
      router =
        case Process.whereis(:"xnet3_#{call}") do
          nil ->
            start_supervised!(
              {Router,
               name: :"xnet3_#{call}", mode: :connected, own: %{call: call, lo: 0, hi: 2}},
              id: {:router, call}
            )

          pid ->
            pid
        end

      start_supervised!(
        {Peer,
         router: router,
         local: call,
         neighbor: neighbor,
         ssid_hi: 2,
         port_id: 0,
         tick_ms: 3,
         link_opts: [t1: 500, n2: 5, t3: 60_000],
         tx: TestWire.tx(wire),
         on_link: &TestWire.plug(wire, call, neighbor, &1)},
        id: {:peer, call, neighbor}
      )

      router
    end

    # the (X)Net node has the higher callsign: N0AAA starts with the turn
    xnet = start_supervised!({XNetPeer, test: self(), wire: wire, local: @xnet, remote: "N0AAA"})
    a = node.("N0AAA", "N0BBB")
    node.("N0AAA", @xnet)
    b = node.("N0BBB", "N0AAA")

    wait = fn fun ->
      assert Enum.any?(1..500, fn _ -> fun.() || (Process.sleep(10) && false) end)
    end

    resolves = fn router, dest, hop ->
      match?({:ok, %{next_hop: ^hop}}, Router.resolve(router, dest))
    end

    wait.(fn -> resolves.(a, "N0BBB", "N0BBB") and resolves.(a, @xnet, @xnet) end)
    wait.(fn -> resolves.(b, @xnet, "N0AAA") end)

    # the (X)Net node is told about B without asking, as we have the turn
    assert_receive {:xnet_rx, <<"3N0BBB ", _::binary>>, 0xCE}, 5_000

    :ok = XNetPeer.say(xnet, "3NODEC 0?27 \r")
    wait.(fn -> resolves.(a, "NODEC", @xnet) and resolves.(b, "NODEC", "N0AAA") end)

    :ok = XNetPeer.say(xnet, "3NODEC 0?0 \r")
    wait.(fn -> Router.resolve(a, "NODEC") == :no_route end)
    wait.(fn -> Router.resolve(b, "NODEC") == :no_route end)

    assert resolves.(b, @xnet, "N0AAA")
    refute_received {:xnet_down, _}
    refute_received {:wire, _, _, %{type: :disc}}
    refute_received {:wire, _, _, %{type: :dm}}
  end
end
