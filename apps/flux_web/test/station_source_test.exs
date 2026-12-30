defmodule FluxWeb.StationSourceTest do
  # registers the station's names, so it runs alone
  use ExUnit.Case, async: false

  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.Router
  alias FluxWeb.Source.Station

  # a channel process, as far as the console looks at it
  defp channel do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    Process.register(pid, FluxStation.Channel0)
    on_exit(fn -> Process.exit(pid, :kill) end)
  end

  defp station_info(info) do
    start_supervised!(%{
      id: FluxStation.Info,
      start: {Agent, :start_link, [fn -> info end, [name: FluxStation.Info]]}
    })
  end

  setup do
    channel()

    station_info(%{
      node_call: "N0CALL",
      neighbors: ["N1CALL"],
      ports: %{0 => %{transport: "AXUDP", link: "10.0.2.2:10194 (UDP 10193)"}}
    })

    :ok
  end

  test "a port shows its transport and peer" do
    assert [%{name: "Port 0", transport: "AXUDP", peer: "10.0.2.2:10194 (UDP 10193)"}] =
             Station.snapshot().channels
  end

  test "a link that is up is listed until it ends" do
    test = self()
    tx = fn bytes -> send(test, {:tx, bytes}) end

    {:ok, link} =
      Link.start_link(local: "N0CALL-2", remote: "N1CALL-2", owner: test, tx: tx, path: ["N0DIG"])

    refute Enum.any?(Station.snapshot().links, &(&1.local == "N0CALL-2"))

    Link.connect(link)

    assert [%{state: "connecting", since: "—"}] =
             Enum.filter(Station.snapshot().links, &(&1.local == "N0CALL-2"))

    ua = %{
      Frame.ua(true)
      | dest: Address.parse("N0CALL-2"),
        src: Address.parse("N1CALL-2")
    }

    Link.deliver(link, Frame.encode(ua))

    assert [%{remote: "N1CALL-2 via N0DIG", state: "connected", since: since}] =
             Enum.filter(Station.snapshot().links, &(&1.local == "N0CALL-2"))

    assert since =~ ~r/^\d\d:\d\d:\d\d$/

    Process.unlink(link)
    Link.release(link)
    refute Enum.any?(Station.snapshot().links, &(&1.local == "N0CALL-2"))
  end

  test "the node line shows its call, neighbours and routes" do
    assert %{enabled: false} = Station.snapshot().node

    {:ok, router} = Router.start_link(locals: ["N0CALL"], name: FluxStation.Router)
    :ok = Router.add_neighbor(router, "N1CALL", cost: 3)

    assert %{enabled: true, call: "N0CALL", neighbors: 1, routes: 1} = Station.snapshot().node
    GenServer.stop(router)
  end
end
