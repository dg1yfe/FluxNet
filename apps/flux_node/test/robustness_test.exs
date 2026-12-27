defmodule FluxNode.RobustnessTest do
  @moduledoc "What users and the air may send a node without breaking it."
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Router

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
end
