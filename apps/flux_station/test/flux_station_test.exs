defmodule FluxStationTest do
  @moduledoc "The station supervisor brings up the channel + optional digipeater from config."
  use ExUnit.Case, async: false
  alias FluxCore.Config

  setup do
    # A TCP listener for the station's KISS.TCP channel to connect to.
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, {_ip, port}} = :inet.sockname(listen)
    spawn_link(fn -> accept_loop(listen) end)
    on_exit(fn -> :gen_tcp.close(listen) end)
    %{port: port}
  end

  test "starts a channel and a digipeater when digipeat is enabled", %{port: port} do
    config = %Config{
      mycall: "DIGI-1",
      transport: :tcp,
      host: "127.0.0.1",
      port: port,
      digipeat: true
    }

    # start_supervised tears the station down synchronously between tests.
    sup = start_supervised!({FluxStation, config})
    assert Process.alive?(sup)
    assert Process.whereis(FluxStation.channel_name(0)) != nil
    assert Process.whereis(FluxStation.Digipeater0) != nil
  end

  test "starts only the channel when digipeat is disabled", %{port: port} do
    config = %Config{
      mycall: "N0CALL",
      transport: :tcp,
      host: "127.0.0.1",
      port: port,
      digipeat: false
    }

    start_supervised!({FluxStation, config})
    assert Process.whereis(FluxStation.channel_name(0)) != nil
    assert Process.whereis(FluxStation.Digipeater0) == nil
  end

  test "starts an AXUDP channel + digipeater for an axudp transport" do
    # port 0 → ephemeral bind (93 is privileged)
    config = %Config{
      mycall: "DIGI-1",
      transport: :axudp,
      port: 0,
      peers: [{~c"127.0.0.1", 10_093}],
      digipeat: true
    }

    start_supervised!({FluxStation, config})
    channel = Process.whereis(FluxStation.channel_name(0))
    assert channel != nil
    assert Process.whereis(FluxStation.Digipeater0) != nil
    # it really is an AXUDP channel bound to a real socket
    assert is_integer(FluxChannel.AXUDP.port(channel))
  end

  test "the AXIP helper: $FLUXNET_RAWFD, else next to the release, else the channel's own lookup" do
    prev = System.get_env("FLUXNET_RAWFD")
    System.put_env("FLUXNET_RAWFD", "/opt/x/flux_rawfd")
    assert FluxStation.rawfd_executable() == "/opt/x/flux_rawfd"
    System.delete_env("FLUXNET_RAWFD")
    # in the test VM nothing is next to the release
    assert FluxStation.rawfd_executable() == nil
    if prev, do: System.put_env("FLUXNET_RAWFD", prev)
  end

  @as296_exe Path.expand(
               "../../../sidecar/flux_as296/target/debug/flux_as296" <>
                 if(match?({:win32, _}, :os.type()), do: ".exe", else: ""),
               __DIR__
             )

  test "an [ip] section starts the IP gateway on the station's ports" do
    config =
      Config.from_map(%{
        "mycall" => "IP-1",
        "port" => [%{"type" => "axudp", "port" => 0}],
        "ip" => %{"address" => "44.0.0.1", "executable" => "/nonexistent/flux_tun"}
      })

    start_supervised!({FluxStation, config})
    gw = Process.whereis(FluxStation.IP)
    assert gw != nil
    assert %{call: "IP-1", addresses: ["44.0.0.1"], tun: :none} = FluxChannel.IP.Gateway.info(gw)
    assert FluxStation.ip_specs(Config.from_map(%{})) == []
    assert FluxStation.ip_specs(Config.from_map(%{"ip" => %{"enabled" => false}})) == []
  end

  test "an as296 port whose sidecar is missing stays down; the station runs" do
    config =
      Config.from_map(%{
        "mycall" => "AS-1",
        "port" => [
          %{"type" => "axudp", "port" => 0},
          %{"type" => "as296", "executable" => "/nonexistent/flux_as296"}
        ]
      })

    start_supervised!({FluxStation, config})
    assert Process.whereis(FluxStation.channel_name(0)) != nil
    # the port is there, down, and looks for its sidecar again later
    assert %{device: :down, info: info} = FluxChannel.AS296.info(FluxStation.channel_name(1))
    assert info =~ "is missing"
  end

  test "an as296 port starts the AS296 channel with its config" do
    if not File.exists?(@as296_exe), do: flunk_skip()

    System.put_env("FLUX_AS296_FAKE", "loopback")
    on_exit(fn -> System.delete_env("FLUX_AS296_FAKE") end)

    config =
      Config.from_map(%{
        "mycall" => "AS-1",
        "port" => [%{"type" => "as296", "mode" => 3, "executable" => @as296_exe}]
      })

    start_supervised!({FluxStation, config})
    ch = Process.whereis(FluxStation.channel_name(0))
    assert ch != nil
    Process.sleep(200)
    assert %{mode: 3} = FluxChannel.AS296.info(ch)
    assert FluxStation.port_ident(hd(config.ports)) == "AS296"
  end

  # The sidecar binary is built by CI before mix test; locally it may not be.
  defp flunk_skip, do: IO.puts("skipped: flux_as296 not built (#{@as296_exe})")

  test "starts a channel (and per-port digipeater) for each port of a multi-port config", %{
    port: port
  } do
    config = %Config{
      mycall: "MP-1",
      ports: [
        %FluxCore.Config.Port{
          id: 0,
          transport: :tcp,
          host: "127.0.0.1",
          port: port,
          digipeat: true
        },
        %FluxCore.Config.Port{id: 1, transport: :axudp, port: 0}
      ]
    }

    start_supervised!({FluxStation, config})

    # both ports' channels are up, distinctly named
    assert Process.whereis(FluxStation.channel_name(0)) != nil
    ch1 = Process.whereis(FluxStation.channel_name(1))
    assert ch1 != nil
    # digipeater only on the port that asked for it
    assert Process.whereis(FluxStation.Digipeater0) != nil
    assert Process.whereis(FluxStation.Digipeater1) == nil
    # port 1 really is a bound AXUDP socket
    assert is_integer(FluxChannel.AXUDP.port(ch1))
  end

  test "auto-starts the node personality (router + FluxNode) from a [node] config", %{port: port} do
    config = %Config{
      mycall: "DB0XYZ-0",
      transport: :tcp,
      host: "127.0.0.1",
      port: port,
      node: true,
      node_call: "DB0XYZ",
      node_ssid_lo: 0,
      node_ssid_hi: 15
    }

    start_supervised!({FluxStation, config})

    assert Process.whereis(FluxStation.channel_name(0)) != nil
    # the L3 router and the node personality came up alongside the channel
    assert Process.whereis(FluxStation.Router) != nil
    assert FluxStation.router() == FluxStation.Router
    assert Process.whereis(FluxNode.listener_name(0)) != nil
  end

  defp accept_loop(listen) do
    case :gen_tcp.accept(listen) do
      {:ok, _sock} -> accept_loop(listen)
      _ -> :ok
    end
  end

  @tag :tmp_dir
  test "[timing] reaches every link the station opens (node, neighbours, shim)", %{tmp_dir: dir} do
    exe = Path.join(dir, "flux_flexapi")
    File.write!(exe, "")

    c =
      Config.from_map(%{
        "mycall" => "N0NOD",
        "timing" => %{"t1" => 2_500, "t3" => 30_000, "n2" => 6},
        "node" => %{"call" => "N0NOD"},
        "port" => [%{"type" => "tcp", "port" => 1, "neighbors" => ["DB0XY"]}],
        "flexapi" => %{"executable" => exe}
      })

    timing = [t1: 2_500, t3: 30_000, t1_max: c.t1_max, n2: 6]
    assert FluxStation.link_timing(c) == timing
    {:ok, {_flags, children}} = FluxStation.init(c)
    # an add-on's spec is inside its guard (FluxCore.AddOn)
    starts =
      for %{start: start} <- children do
        case start do
          {FluxCore.AddOn, :start_link, [guard]} -> guard[:start]
          _ -> start
        end
      end

    opts = for {mod, :start_link, [o]} <- starts, do: {mod, o}

    {FluxNode, node} = List.keyfind(opts, FluxNode, 0)
    assert node[:link_opts] == timing, "node sessions"
    {FluxCore.L3.Neighbor, nb} = List.keyfind(opts, FluxCore.L3.Neighbor, 0)
    assert nb[:link_opts] == timing, "L3 neighbour links"
    {_, gw} = List.keyfind(opts, FluxChannel.FlexApi.Gateway, 0)
    assert gw[:backend_opts][:link_opts] == timing, "FlexNet-API QSOs"
  end

  test "console_info/1 says what each port talks to, for the web console" do
    c =
      Config.from_map(%{
        "mycall" => "N0CALL",
        "node" => %{},
        "port" => [
          %{"type" => "axudp", "port" => 93, "peers" => ["example.org:10093"]},
          %{"type" => "tcp", "host" => "10.0.0.2", "port" => 8001, "neighbors" => ["N1CALL"]},
          %{"type" => "serial", "serial" => "COM3", "speed" => 19200},
          # AXIP is IP protocol 93: there are no port numbers
          %{"type" => "axip", "peers" => ["10.0.0.3", "example.org"]}
        ]
      })

    assert %{node_call: "N0CALL", neighbors: ["N1CALL"], ports: ports} =
             FluxStation.console_info(c)

    assert ports[0] == %{transport: "AXUDP", link: "example.org:10093 (UDP 93)"}
    assert ports[1] == %{transport: "KISS TCP", link: "10.0.0.2:8001"}
    assert ports[2] == %{transport: "KISS", link: "COM3, 19200 baud"}
    assert ports[3] == %{transport: "AXIP", link: "10.0.0.3, example.org"}
  end

  describe "flexapi_specs/1 (the FlexNet-API shim child)" do
    import ExUnit.CaptureLog

    defp shim_config(dir, flexapi) do
      exe = Path.join(dir, "flux_flexapi")
      File.write!(exe, "")
      Config.from_map(%{"mycall" => "N0CALL", "flexapi" => Map.put(flexapi, "executable", exe)})
    end

    @tag :tmp_dir
    test "passes [flexapi] profile to the Gateway (it was ignored before)", %{tmp_dir: dir} do
      assert [{FluxChannel.FlexApi.Gateway, opts}] =
               FluxStation.flexapi_specs(shim_config(dir, %{"profile" => "nt"}))

      assert opts[:profile] == "nt"
    end

    @tag :tmp_dir
    test "identical_strings reaches the Gateway and names AXUDP ports as the original", %{
      tmp_dir: dir
    } do
      assert [{_, opts}] = FluxStation.flexapi_specs(shim_config(dir, %{}))
      refute opts[:identical_strings]

      exe = Path.join(dir, "flux_flexapi")
      File.write!(exe, "")

      c =
        Config.from_map(%{
          "mycall" => "N0CALL",
          "flexapi" => %{"executable" => exe, "identical_strings" => true},
          "port" => [%{"type" => "axudp", "port" => 0}, %{"type" => "tcp"}]
        })

      assert [{_, opts}] = FluxStation.flexapi_specs(c)
      assert opts[:identical_strings]
      assert Enum.map(opts[:backend_opts][:channels], & &1.ident) == ["AXIP UDP", "KISS TCP"]
    end

    @tag :tmp_dir
    test "the shim learns where each routing neighbour is", %{tmp_dir: dir} do
      exe = Path.join(dir, "flux_flexapi")
      File.write!(exe, "")

      c =
        Config.from_map(%{
          "mycall" => "N0CALL",
          "flexapi" => %{"executable" => exe},
          "node" => %{},
          "port" => [
            %{"type" => "axudp", "port" => 0, "neighbors" => ["N1CALL"]},
            %{"type" => "tcp", "neighbors" => [%{"call" => "N2CALL", "via" => ["N3CALL"]}]}
          ]
        })

      assert [{_, opts}] = FluxStation.flexapi_specs(c)

      assert opts[:backend_opts][:neighbors] == %{
               "N1CALL" => %{port: 0, via: []},
               "N2CALL" => %{port: 1, via: ["N3CALL"]}
             }
    end

    @tag :tmp_dir
    test "profile defaults to legacy and is case-insensitive", %{tmp_dir: dir} do
      assert [{_, opts}] = FluxStation.flexapi_specs(shim_config(dir, %{}))
      assert opts[:profile] == "legacy"
      assert [{_, opts}] = FluxStation.flexapi_specs(shim_config(dir, %{"profile" => "NT"}))
      assert opts[:profile] == "nt"
    end

    @tag :tmp_dir
    test "an unknown profile warns and falls back to legacy", %{tmp_dir: dir} do
      log =
        capture_log(fn ->
          assert [{_, opts}] =
                   FluxStation.flexapi_specs(shim_config(dir, %{"profile" => "global"}))

          assert opts[:profile] == "legacy"
        end)

      assert log =~ ~s(unknown profile "global")
    end

    @tag :tmp_dir
    test "each served port carries a get_ident text (ASCII, <= 19 chars)", %{tmp_dir: dir} do
      c = shim_config(dir, %{})

      c = %{
        c
        | ports: [
            %Config.Port{id: 0, transport: :tcp, host: "127.0.0.1", port: 8001},
            %Config.Port{id: 1, transport: :sixpack, serial: "COM1"},
            %Config.Port{id: 2, transport: :serial, serial: "/dev/serial/by-id/usb-FTDI-xyz"},
            %Config.Port{id: 3, transport: :serial, serial: "COM\u00e4"}
          ]
      }

      [{_, opts}] = FluxStation.flexapi_specs(c)
      idents = Map.new(opts[:backend_opts][:channels], &{&1.port_id, &1.ident})
      assert Enum.all?(opts[:backend_opts][:channels], &(&1.paclen == 256)), "paclen per port"

      # driver-style names without host/port, like the original's "AXIP UDP"
      assert idents == %{0 => "KISS TCP", 1 => "6PACK", 2 => "KISS", 3 => "KISS"}

      assert Enum.all?(Map.values(idents), &(byte_size(&1) <= 19))
    end

    test "no [flexapi] section, no shim" do
      assert [] = FluxStation.flexapi_specs(Config.from_map(%{"mycall" => "N0CALL"}))
    end
  end

  test "a neighbour that is no callsign does not stop the station, with or without a node" do
    for extra <- [%{}, %{"node" => %{}}] do
      config =
        Config.from_map(
          Map.merge(
            %{
              "mycall" => "N0CALL",
              "port" => [%{"type" => "axudp", "port" => 0, "neighbors" => ["N0NBR-A"]}]
            },
            extra
          )
        )

      assert {:ok, _} = FluxStation.init(config)
    end
  end
end
