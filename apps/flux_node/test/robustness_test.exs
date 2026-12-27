defmodule FluxNode.RobustnessTest do
  @moduledoc "What users and the air may send a node without breaking it."
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Protocol.FlexNet
  alias FluxCore.L3.Router
  alias FluxCore.StaticRoute

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_robust_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, router} = Router.start_link(advertise_ms: 60_000)
    %{dir: dir, router: router}
  end

  defp medium do
    {:ok, bus} = SharedBus.start_link()
    {:ok, node_ch} = BusChannel.start_link(bus: bus)
    {:ok, far_ch} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(node_ch), BusChannel.ref(far_ch))
    {node_ch, far_ch}
  end

  defp start_node(ctx, node_chs, extra \\ []) do
    channels =
      for {ch, id} <- Enum.with_index(node_chs),
          do: %{port_id: id, mod: BusChannel, channel: ch}

    opts =
      [
        channels: channels,
        router: ctx.router,
        node_call: "NODE",
        mheard_opts: [dir: ctx.dir],
        link_opts: [t1: 500, n2: 8]
      ] ++ extra

    start_supervised!({FluxNode, opts})
  end

  defp station(ch, local, remote) do
    {:ok, link} =
      Link.start_link(
        local: local,
        remote: remote,
        owner: self(),
        tx: fn b -> BusChannel.send_frame(ch, b) end,
        t1: 500,
        n2: 8
      )

    :ok = BusChannel.attach(ch, local, remote, link)
    link
  end

  defp login(ch, call) do
    user = station(ch, call, "NODE")
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 2_000
    await_data(user, "FluxNet node")
    user
  end

  defp await_data(link, substr) do
    receive do
      {:l2, ^link, {:data, d}} ->
        if d =~ substr, do: d, else: await_data(link, substr)
    after
      2_000 -> flunk("no data matching #{inspect(substr)}")
    end
  end

  defp command(user, line, expected) do
    Link.send_data(user, line <> "\r")
    await_data(user, expected)
  end

  test "a bad callsign in FIND or CONNECT is answered, and nothing crashes", ctx do
    {node_ch, far_ch} = medium()
    :ok = Router.add_neighbor(ctx.router, "N0NBR", cost: 1)
    start_node(ctx, [node_ch])
    listener = Process.whereis(FluxNode.listener_name(0))
    user = login(far_ch, "N0USR")

    for bad <- ["DB0-X", "N0X-", "N0X-99", "TOOLONGCALL", "N0X!", <<0x84, ?-, 0x81>>] do
      command(user, "F " <> bad, "invalid callsign")
      command(user, "C " <> bad, "invalid callsign")
      # (a valid command, or the session ends for too many bad lines)
      command(user, "I", "uptime")
    end

    command(user, "F ,", "find what?")
    command(user, "F n0nbr", "N0NBR found via N0NBR")

    assert Process.alive?(ctx.router)
    assert Process.whereis(FluxNode.listener_name(0)) == listener
    assert {:ok, _} = Router.resolve(ctx.router, "N0NBR")

    # the public functions take bad text too
    assert Router.resolve(ctx.router, "DB0-X") == :no_route
    assert FluxNode.Listener.search(listener, "DB0-X") == {:invalid, "DB0-X"}
  end

  test "ten lines in a row that are no command end the session", ctx do
    {node_ch, far_ch} = medium()
    start_node(ctx, [node_ch])
    user = login(far_ch, "N0USR")

    # a command in between starts the count again
    for _ <- 1..9, do: command(user, "nonsense", "invalid command")
    command(user, "I", "uptime")
    for _ <- 1..4, do: command(user, "nonsense", "invalid command")
    for _ <- 1..3, do: command(user, "", "=> ")
    command(user, "C N0-X", "invalid callsign")
    command(user, "F", "find what?")
    refute_receive {:l2, ^user, {:disconnected, _}}, 200

    command(user, "nonsense", "too many invalid commands")
    assert_receive {:l2, ^user, {:disconnected, :remote}}, 2_000
  end

  test "a machine that answers everything cannot keep a session going", ctx do
    {node_ch, far_ch} = medium()
    start_node(ctx, [node_ch])
    echo = station(far_ch, "N0ECHO", "NODE")
    Link.connect(echo)
    assert_receive {:l2, ^echo, :connected}, 2_000
    # the banner, ten answers, the last word
    assert echo_until_disconnected(echo, 0) <= 12
  end

  # the frames heard so far on the monitored channel
  defp heard(acc \\ []) do
    receive do
      {:ax25_monitor, %Frame{} = f} -> heard([f | acc])
    after
      300 -> Enum.reverse(acc)
    end
  end

  test "a search heard on two ports is relayed once", ctx do
    {node0, far0} = medium()
    {node1, far1} = medium()
    {node2, far2} = medium()
    :ok = Router.add_neighbor(ctx.router, "N0NBR", cost: 1)

    start_node(ctx, [node0, node1, node2],
      neighbor_port: %{"N0NBR" => 2},
      search_neighbors: ["N0NBR"]
    )

    :ok = BusChannel.monitor(far2, self())

    for target <- ["N0FAR-0", "N0FAR-1", "N0FAR-2", "N0FAR-3"] do
      search = target |> FlexNet.find_frame("N0ASK", ["NODE"]) |> Frame.encode()
      BusChannel.send_frame(far0, search)
      BusChannel.send_frame(far1, search)
    end

    assert length(heard()) == 4
  end

  test "a connect still on its way through a digipeater is not answered", ctx do
    {node_ch, far_ch} = medium()
    start_node(ctx, [node_ch])
    :ok = BusChannel.monitor(far_ch, self())

    sabm = %{
      Frame.sabm(true)
      | dest: Address.parse("NODE"),
        src: Address.parse("N0USR"),
        digis: [Address.parse("N0DIG")]
    }

    BusChannel.send_frame(far_ch, Frame.encode(sabm))
    assert heard() == []
    assert FluxNode.users() == []

    # once repeated it is for us, and the answer takes the way back
    passed = %{sabm | digis: [%{Address.parse("N0DIG") | command: true}]}
    BusChannel.send_frame(far_ch, Frame.encode(passed))
    assert [%{type: :ua, digis: [%{call: "N0DIG", command: false}]} | _] = heard()
  end

  test "FIND knows the stations CONNECT reaches: static and heard", ctx do
    {node0, far0} = medium()
    {node1, far1} = medium()

    {routes, []} =
      StaticRoute.parse(
        [
          %{"dest" => "N0STA", "port" => 1},
          %{"dest" => "N0VIA", "port" => 1, "via" => ["N0DIG"]}
        ],
        [0, 1]
      )

    # as a station's router has it: our own call, a neighbour and what that knows
    :ok = Router.add_local(ctx.router, "NODE")
    :ok = Router.add_neighbor(ctx.router, "N0NBR", cost: 1)
    Router.learn(ctx.router, "N0NBR", [{"N0FAR", 2}])
    start_node(ctx, [node0, node1], routes: routes)
    user = login(far0, "N0USR")

    ui = %{Frame.ui("x") | dest: Address.parse("CQ"), src: Address.parse("N0HRD")}
    BusChannel.send_frame(far1, Frame.encode(ui))
    Process.sleep(100)

    command(user, "F N0STA", "N0STA found here")
    command(user, "F n0hrd", "N0HRD found here")
    command(user, "F N0VIA", "N0VIA found via N0DIG")
    command(user, "F N0FAR", "N0FAR found via N0NBR")
    command(user, "F N0NBR", "N0NBR found via N0NBR")
    command(user, "F NODE", "NODE found here")
    command(user, "F N0NONE", "no route to N0NONE")
  end

  # send every text straight back; how many came before the node hung up
  defp echo_until_disconnected(link, n) do
    receive do
      {:l2, ^link, {:data, text}} when n < 40 ->
        Link.send_data(link, text)
        echo_until_disconnected(link, n + 1)

      {:l2, ^link, {:disconnected, _}} ->
        n
    after
      2_000 -> flunk("still connected after #{n} exchanges")
    end
  end
end
