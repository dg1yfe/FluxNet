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
  alias FluxCore.L3.{Peer, Router}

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

    @impl true
    def init(nil), do: {:ok, %{links: %{}, cut?: false}}

    @impl true
    def handle_call({:plug, call, link}, _, s), do: {:reply, :ok, put_in(s.links[call], link)}
    def handle_call({:cut, cut?}, _, s), do: {:reply, :ok, %{s | cut?: cut?}}

    @impl true
    def handle_cast({:tx, from, bytes}, s) do
      {:ok, f} = Frame.decode(bytes)
      link = s.links[Address.to_string(f.dest)]
      if link && not s.cut? && from != Address.to_string(f.dest), do: Link.deliver(link, bytes)
      {:noreply, s}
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
      Wire.cut(wire, true)
      stop_node(down)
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
end
