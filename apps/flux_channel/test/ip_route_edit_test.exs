defmodule FluxChannel.IP.RouteEditTest do
  @moduledoc "Changing the IP route table while the gateway runs, and keeping the changes."
  use ExUnit.Case
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxChannel.IP.Gateway
  alias FluxCore.AX25.Frame
  alias FluxCore.IP.{Config, Packet, Prefix, RouteStore}

  defp a(t), do: elem(Prefix.parse_addr(t), 1)

  defp udp(dst) do
    h = %{tos: 0, id: 9, ttl: 64, protocol: 17, src: a("44.0.0.10"), dst: a(dst)}
    Packet.build_header(h, <<>>, 32, false, false, 0) <> "hello, radio"
  end

  @cfg %{
    "address" => "44.0.0.10",
    "route" => [
      %{"dest" => "44.1.0.0/16", "via" => "N0AAA-1"},
      %{"dest" => "44.2.2.2", "via" => "N0BBB-1", "mode" => "vc"}
    ]
  }

  setup do
    {:ok, bus} = SharedBus.start_link()
    {:ok, g} = BusChannel.start_link(bus: bus)
    {:ok, p} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(g), BusChannel.ref(p))
    :ok = FluxChannel.Monitor.subscribe(p)
    %{g: g}
  end

  defp gateway(ctx, dir) do
    {:ok, gw} =
      Gateway.start_link(
        ip: Config.parse(@cfg),
        call: "N0GGG-10",
        channels: [%{port_id: 0, mod: BusChannel, channel: ctx.g}],
        tun: {:fake, self()},
        route_store: dir
      )

    gw
  end

  defp routes(gw),
    do: for(r <- Gateway.info(gw).routes, into: %{}, do: {r.dest, {r.via, r.mode, r.source}})

  @tag :tmp_dir
  test "put, delete and reset; the changes outlive a restart", %{tmp_dir: dir} = ctx do
    gw = gateway(ctx, dir)

    # validated as the config file is
    assert {:error, "mode \"xx\"" <> _} =
             Gateway.put_route(gw, %{"dest" => "44.3.0.0/16", "via" => "N0C", "mode" => "xx"})

    assert {:error, _} = Gateway.put_route(gw, %{"dest" => "nonsense", "via" => "N0C"})

    # a datagram without a route waits; the default appears and it goes out
    send(gw, {:from_tun, udp("44.9.9.9")})
    Process.sleep(100)
    refute_received {:ax25_monitor, %Frame{type: :ui}}

    assert {:ok, []} = Gateway.put_route(gw, %{"dest" => "default", "via" => "N0DEF-1"})
    assert_receive {:ax25_monitor, %Frame{type: :ui, pid: 0xCC} = f}, 1_000
    assert f.dest.call == "N0DEF"

    # change a configured route, delete another
    assert {:ok, []} =
             Gateway.put_route(gw, %{
               "dest" => "44.1.0.0/16",
               "via" => "N0ZZZ-2",
               "kind" => "manual"
             })

    assert :ok = Gateway.delete_route(gw, "44.2.2.2")
    assert {:error, "no route for 44.7.7.7"} = Gateway.delete_route(gw, "44.7.7.7")

    want = %{
      "0.0.0.0/0" => {"N0DEF-1", :ui, :runtime},
      "44.1.0.0/16" => {"N0ZZZ-2", :ui, :runtime}
    }

    assert routes(gw) == want

    {:ok, json} = File.read(Path.join(dir, RouteStore.file_name()))
    assert %{"deleted" => ["44.2.2.2"], "set" => [_, _]} = JSON.decode!(json)

    # a restart: station.toml's routes with the runtime changes over them
    GenServer.stop(gw)
    gw = gateway(ctx, dir)
    assert routes(gw) == want

    # reset: station.toml's routes again, and nothing kept
    assert :ok = Gateway.reset_routes(gw)

    assert routes(gw) == %{
             "44.1.0.0/16" => {"N0AAA-1", :ui, :config},
             "44.2.2.2/32" => {"N0BBB-1", :vc, :config}
           }

    GenServer.stop(gw)
    gw = gateway(ctx, dir)
    assert map_size(routes(gw)) == 2
  end

  test "without a store the changes last until the gateway stops", ctx do
    gw = gateway(ctx, nil)
    assert {:ok, []} = Gateway.put_route(gw, %{"dest" => "44.5.5.5", "via" => "N0E"})
    assert Map.has_key?(routes(gw), "44.5.5.5/32")
    GenServer.stop(gw)
    refute Map.has_key?(routes(gateway(ctx, nil)), "44.5.5.5/32")
  end
end
