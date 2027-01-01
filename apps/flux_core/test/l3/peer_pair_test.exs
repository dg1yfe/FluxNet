defmodule FluxCore.L3.PeerPairTest do
  @moduledoc """
  Two nodes with port SSIDs that list each other as neighbour, over a wire that
  can be cut. Whatever happens to the link, the routes come back:

    * at once (well inside one retry wait) when a node starts or restarts,
    * within one retry wait (1800 ticks, 3 minutes) after a link cut or a DISC
      or DM that neither of the two sent.

  A tick is 100 ms on air and a few ms here.
  """
  use ExUnit.Case, async: false
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.{Neighbor, Peer, Protocol, Router}
  import ExUnit.CaptureLog

  @tick_ms 3
  @retry_ms 1800 * @tick_ms
  # setup, hello and the first probe
  @margin_ms 2_000
  @a "N0AAA"
  @b "N0BBB"

  defmodule Wire do
    @moduledoc false
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    def plug(wire, call, link), do: GenServer.call(wire, {:plug, call, link})
    def cut(wire, cut?), do: GenServer.call(wire, {:cut, cut?})
    def send_from(wire, call, bytes), do: GenServer.cast(wire, {:tx, call, bytes})
    def watch(wire), do: GenServer.call(wire, {:watch, self()})
    def hold(wire), do: GenServer.call(wire, :hold)
    # deliver (or lose) the oldest held frame `from` sent
    def release(wire, from, how \\ :pass), do: GenServer.call(wire, {:release, from, how})
    def open(wire), do: GenServer.call(wire, :open)

    @impl true
    def init(nil), do: {:ok, %{links: %{}, cut?: false, watcher: nil, held: nil}}

    @impl true
    def handle_call({:plug, call, link}, _, s), do: {:reply, :ok, put_in(s.links[call], link)}
    def handle_call({:cut, cut?}, _, s), do: {:reply, :ok, %{s | cut?: cut?}}
    def handle_call({:watch, pid}, _, s), do: {:reply, :ok, %{s | watcher: pid}}
    def handle_call(:hold, _, s), do: {:reply, :ok, %{s | held: []}}

    def handle_call({:release, from, how}, _, s) do
      case Enum.find_index(s.held, &match?({^from, _}, &1)) do
        nil ->
          {:reply, :none, s}

        i ->
          {{_, bytes}, held} = List.pop_at(s.held, i)
          if how == :pass, do: deliver(s, from, bytes)
          {:reply, :ok, %{s | held: held}}
      end
    end

    def handle_call(:open, _, s) do
      for {from, bytes} <- s.held, do: deliver(s, from, bytes)
      {:reply, :ok, %{s | held: nil}}
    end

    @impl true
    def handle_cast({:tx, from, bytes}, s) do
      {:ok, f} = Frame.decode(bytes)
      if s.watcher, do: send(s.watcher, {:wire, from, f})

      if s.held do
        {:noreply, %{s | held: s.held ++ [{from, bytes}]}}
      else
        deliver(s, from, bytes)
        {:noreply, s}
      end
    end

    defp deliver(s, from, bytes) do
      {:ok, f} = Frame.decode(bytes)
      link = s.links[Address.to_string(f.dest)]
      if link && not s.cut? && from != Address.to_string(f.dest), do: Link.deliver(link, bytes)
    end
  end

  setup do
    %{wire: start_supervised!(Wire)}
  end

  defp router(call) do
    start_supervised!(
      {Router, [mode: :connected, own: %{call: Address.parse(call).call, lo: 0, hi: 2}]},
      id: {:router, call}
    )
  end

  defp start_node(wire, call, other) do
    router = router(call)

    peer =
      start_supervised!(
        {Peer,
         [
           router: router,
           local: call,
           neighbor: other,
           ssid_hi: 2,
           port_id: 0,
           tick_ms: @tick_ms,
           link_opts: [t1: 100, n2: 3, t3: 600],
           tx: fn bytes -> Wire.send_from(wire, call, bytes) end,
           on_link: fn link -> Wire.plug(wire, call, link) end
         ]},
        id: {:peer, call}
      )

    %{call: call, router: router, peer: peer}
  end

  defp stop_node(node) do
    :ok = stop_supervised({:peer, node.call})
    :ok = stop_supervised({:router, node.call})
  end

  defp route?(node, other), do: match?({:ok, _}, Router.resolve(node.router, other))

  defp wait(fun, ms) do
    cond do
      fun.() -> true
      ms <= 0 -> false
      true -> Process.sleep(10) && wait(fun, ms - 10)
    end
  end

  defp assert_routes(a, b, ms) do
    assert wait(fn -> route?(a, b.call) and route?(b, a.call) end, ms),
           "no routes after #{ms} ms: #{inspect({route?(a, b.call), route?(b, a.call)})}"
  end

  defp assert_lost(node, other, ms \\ 8_000),
    do: assert(wait(fn -> not route?(node, other) end, ms), "#{node.call} kept its route")

  defp pair(wire) do
    a = start_node(wire, @a, @b)
    b = start_node(wire, @b, @a)
    assert_routes(a, b, @margin_ms)
    {a, b}
  end

  test "both start at the same time", %{wire: wire} do
    Wire.cut(wire, true)
    a = start_node(wire, @a, @b)
    b = start_node(wire, @b, @a)
    Wire.cut(wire, false)
    assert_routes(a, b, @margin_ms)
  end

  test "the second node starts after the first has given up calling", %{wire: wire} do
    a = start_node(wire, @a, @b)
    # past the L2 retries of the first attempt: a is in its retry wait
    Process.sleep(1_200)
    b = start_node(wire, @b, @a)
    assert_routes(a, b, @margin_ms)
  end

  defp turn_requests(acc \\ 0) do
    receive do
      {:wire, _, %{type: :i, info: <<?3, rest::binary>>}} ->
        turn_requests(acc + if(String.ends_with?(rest, "+\r"), do: 1, else: 0))

      {:wire, _, _} ->
        turn_requests(acc)
    after
      0 -> acc
    end
  end

  test "two nodes do not keep passing the turn to and fro", %{wire: wire} do
    Wire.watch(wire)
    {_a, _b} = pair(wire)
    # long enough for everything asked after a connect
    Process.sleep(3_000)
    assert turn_requests() in 1..4
    # 1500 ticks on, nothing has changed: nobody asks
    Process.sleep(1500 * @tick_ms)
    assert turn_requests() == 0
  end

  # both SABMs are on the air before either arrives
  for {label, script} <- [
        {"the lower node's SABM first", [{@a, :pass}, {@b, :pass}, {@a, :pass}, {@b, :pass}]},
        {"the higher node's SABM first", [{@b, :pass}, {@a, :pass}, {@a, :pass}, {@b, :pass}]},
        {"one UA early", [{@a, :pass}, {@b, :pass}, {@b, :pass}, {@a, :pass}]},
        {"one SABM lost", [{@a, :pass}, {@b, :lose}, {@b, :pass}]},
        {"one UA lost", [{@a, :pass}, {@b, :pass}, {@a, :lose}, {@b, :pass}]}
      ] do
    test "both call at once: #{label}", %{wire: wire} do
      Wire.watch(wire)
      Wire.hold(wire)
      a = start_node(wire, @a, @b)
      b = start_node(wire, @b, @a)

      for {from, how} <- unquote(script) do
        assert wait(fn -> Wire.release(wire, from, how) == :ok end, 2_000)
      end

      Wire.open(wire)
      # well inside one retry wait: the first link holds
      assert_routes(a, b, @margin_ms)
      # a greeting that reached a node still in setup is asked for again (REJ, RR)
      seen = wire_types()
      assert Enum.filter(seen, &(&1 in [:dm, :disc])) == [], inspect(seen)
    end
  end

  for {who, label} <- [{0, "lower"}, {1, "higher"}] do
    test "a clean restart of the #{label} node", %{wire: wire} do
      {a, b} = pair(wire)
      {down, up} = if unquote(who) == 0, do: {a, b}, else: {b, a}
      stop_node(down)
      assert_lost(up, down.call)
      Process.sleep(200)
      again = start_node(wire, down.call, up.call)
      assert_routes(up, again, @margin_ms)
    end

    test "a restart of the #{label} node whose DISC is lost", %{wire: wire} do
      {a, b} = pair(wire)
      {down, up} = if unquote(who) == 0, do: {a, b}, else: {b, a}
      link = GenServer.call(down.peer, :link)
      ref = Process.monitor(link)
      Wire.cut(wire, true)
      stop_node(down)
      # the link says DISC as it goes, after its owner: that one is to be lost
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
      Wire.cut(wire, false)
      again = start_node(wire, down.call, up.call)
      assert_routes(up, again, @margin_ms)
    end
  end

  test "a link cut longer than the link retries", %{wire: wire} do
    {a, b} = pair(wire)
    Wire.cut(wire, true)
    assert_lost(a, @b)
    assert_lost(b, @a)
    # long enough that both nodes' first redial fails as well
    Process.sleep(@retry_ms + 1_500)
    Wire.cut(wire, false)
    assert_routes(a, b, @retry_ms + @margin_ms)
  end

  for {type, frame} <- [disc: :disc, dm: :dm] do
    test "a #{type} that neither node sent", %{wire: wire} do
      {a, b} = pair(wire)
      f = apply(Frame, unquote(frame), [true])
      bytes = Frame.encode(%{f | src: Address.parse(@b), dest: Address.parse(@a)})
      Wire.send_from(wire, "N0SPF", bytes)
      assert_lost(a, @b)
      assert_routes(a, b, @retry_ms + @margin_ms)
    end
  end

  # a node without node_ssid: it sends its whole route list and calls again
  # 2 s after every disconnect
  defp start_plain_node(wire, call, other) do
    router = start_supervised!({Router, [locals: [call]]}, id: {:router, call})

    start_supervised!(
      {Neighbor,
       [
         router: router,
         local: call,
         neighbor: other,
         protocol: Protocol.FlexNet,
         link_opts: [t1: 100, n2: 3],
         tx: fn bytes -> Wire.send_from(wire, call, bytes) end,
         on_link: fn link -> Wire.plug(wire, call, link) end
       ]},
      id: {:peer, call}
    )

    router
  end

  defp wire_types(acc \\ []) do
    receive do
      {:wire, _, f} -> wire_types([f.type | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  for first <- [:port_ssid_node, :plain_node] do
    test "next to a node without node_ssid the link stays quiet, said once (#{first} first)",
         %{wire: wire} do
      Wire.watch(wire)

      log =
        capture_log(fn ->
          if unquote(first) == :plain_node, do: start_plain_node(wire, @b, @a)
          start_node(wire, @a, @b)
          if unquote(first) != :plain_node, do: start_plain_node(wire, @b, @a)
          # past the greeting's time limit and several redials of the plain node
          Process.sleep(3_000)
          wire_types()
          Process.sleep(6_000)
        end)

      seen = wire_types()

      assert Enum.reject(seen, &(&1 in [:i, :rr])) == [],
             "link setup or teardown still going on: #{inspect(seen)}"

      assert [_, _] = String.split(log, "N0BBB on port 0 has no node_ssid"), log
      assert log =~ "set node_ssid on a [[port]] of that node"
    end
  end

  test "next to a node without node_ssid: ten minutes, one connect, few frames", %{wire: wire} do
    Wire.watch(wire)
    clock = :atomics.new(1, signed: true)

    start_supervised!(
      {Peer,
       router: router(@a),
       local: @a,
       neighbor: @b,
       ssid_hi: 2,
       port_id: 0,
       passive: true,
       tick_ms: @tick_ms,
       clock: fn -> :atomics.get(clock, 1) end,
       link_opts: [t1: 500, n2: 3, t3: 60_000],
       tx: fn bytes -> Wire.send_from(wire, @a, bytes) end,
       on_link: fn link -> Wire.plug(wire, @a, link) end}
    )

    plain = start_plain_node(wire, @b, @a)

    # 6000 ticks; the plain node sends its list every 30 s
    for step <- 1..600 do
      :atomics.add(clock, 1, 10)
      if rem(step, 30) == 0, do: Router.advertise_now(plain)
      Process.sleep(5)
    end

    seen = wire_types()
    assert Enum.count(seen, &(&1 == :sabm)) == 1, inspect(seen)
    assert Enum.count(seen, &(&1 == :ua)) == 1, inspect(seen)
    assert Enum.reject(seen, &(&1 in [:sabm, :ua, :i, :rr])) == [], inspect(seen)
    assert length(seen) <= 60, inspect(seen)
  end
end
