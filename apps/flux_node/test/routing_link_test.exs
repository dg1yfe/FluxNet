defmodule FluxNode.RoutingLinkTest do
  @moduledoc """
  Two nodes configured as each other's neighbour, over AXUDP on localhost: the
  connect between them is their routing link, never a user session. The routers
  run on short timers, so that routes have to be refreshed to survive the test.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.AXUDP
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L3.{Neighbor, Protocol, Router}
  alias FluxNode.Listener

  @ttl 1_500
  @advertise 300

  setup do
    a = start_supervised!({AXUDP, port: 0}, id: :a)
    b = start_supervised!({AXUDP, port: 0}, id: :b)
    :ok = AXUDP.add_peer(a, ~c"127.0.0.1", AXUDP.port(b))
    :ok = AXUDP.add_peer(b, ~c"127.0.0.1", AXUDP.port(a))
    :ok = AXUDP.monitor(a, self())
    :ok = AXUDP.monitor(b, self())
    %{a: a, b: b}
  end

  # What a station starts for a node with one neighbour, in the station's order.
  # `delay` holds every routing-link frame back that long (frames can cross).
  defp node_(call, ch, peer, opts \\ []) do
    {:ok, router} = Router.start_link(ttl: @ttl, advertise_ms: @advertise, locals: [call])
    :ok = Router.add_local(router, String.replace(call, "NODE", "DST"))
    delay = Keyword.get(opts, :delay, 0)
    send_now = fn b -> AXUDP.send_frame(ch, b) end

    tx =
      if delay == 0 do
        send_now
      else
        wire = spawn_link(fn -> wire(send_now) end)
        fn b -> Process.send_after(wire, {:tx, b}, delay) && :ok end
      end

    {:ok, _} =
      Neighbor.start_link(
        router: router,
        local: call,
        neighbor: peer,
        protocol: Protocol.FlexNet,
        cost: :rtt,
        rtt_sample_ms: @advertise,
        tx: tx,
        on_link: fn l -> AXUDP.attach(ch, call, peer, l) end,
        link_opts: Keyword.get(opts, :link_opts, t1: 500, n2: 8)
      )

    {:ok, listener} =
      Listener.start_link(
        mod: AXUDP,
        channel: ch,
        router: router,
        node_call: call,
        neighbors: [{0, peer}],
        link_opts: [t1: 500, n2: 8]
      )

    %{router: router, listener: listener}
  end

  defp wire(send_now) do
    receive do
      {:tx, b} -> send_now.(b)
    end

    wire(send_now)
  end

  # every frame received by either node during `ms`, at most `limit`
  defp frames(ms, limit \\ 500) do
    collect(System.monotonic_time(:millisecond) + ms, limit, [])
  end

  defp collect(_until, 0, acc), do: Enum.reverse(acc)

  defp collect(until, limit, acc) do
    case until - System.monotonic_time(:millisecond) do
      left when left > 0 ->
        receive do
          {:ax25_monitor, %Frame{} = f} -> collect(until, limit - 1, [f | acc])
        after
          left -> Enum.reverse(acc)
        end

      _ ->
        Enum.reverse(acc)
    end
  end

  defp next_hop(node, dest) do
    case Router.resolve(node.router, dest) do
      {:ok, route} -> route.next_hop
      :no_route -> nil
    end
  end

  # past the routes' expiry time the routing link still carries them, quietly
  defp assert_quiet_routing(x, y, seen) do
    seen = seen ++ frames(3 * @ttl)

    assert length(seen) < 200, "#{length(seen)} frames"

    text = for %{type: :i, pid: 0xF0} = f <- seen, do: {Address.to_string(f.src), f.info}
    assert text == [], "session text on the routing link: #{inspect(Enum.take(text, 3))}"
    assert Listener.users(x.listener) == []
    assert Listener.users(y.listener) == []

    assert next_hop(x, "N0DST-2") == "N0NODE-2"
    assert next_hop(y, "N0DST-1") == "N0NODE-1"
  end

  test "one node is started after the other", ctx do
    x = node_("N0NODE-1", ctx.a, "N0NODE-2")
    early = frames(300)
    y = node_("N0NODE-2", ctx.b, "N0NODE-1")
    assert_quiet_routing(x, y, early)
  end

  test "both connect at the same time: one routing link", ctx do
    x = node_("N0NODE-1", ctx.a, "N0NODE-2", delay: 100)
    y = node_("N0NODE-2", ctx.b, "N0NODE-1", delay: 100)
    assert_quiet_routing(x, y, [])
  end

  test "the other node calls after this one has given up for the moment", ctx do
    x = node_("N0NODE-1", ctx.a, "N0NODE-2", link_opts: [t1: 200, n2: 2])
    early = frames(800)
    y = node_("N0NODE-2", ctx.b, "N0NODE-1")
    assert_quiet_routing(x, y, early)
  end
end
