defmodule FluxCore.ConfigTest do
  use ExUnit.Case, async: true
  alias FluxCore.Config

  describe "from_map/1" do
    test "node inactivity limit defaults to off and counts whole minutes" do
      assert Config.from_map(%{}).node_idle_minutes == 0
      limit = fn n -> Config.from_map(%{"node" => %{"idle_minutes" => n}}) end
      assert limit.(0).node_idle_minutes == 0
      assert limit.(2).node_idle_minutes == 2

      for bad <- [-1, 0.1, "2", true] do
        assert_raise ArgumentError, ~r/idle_minutes/, fn -> limit.(bad) end
      end
    end

    test "a neighbour that is no callsign is skipped with a warning" do
      c =
        Config.from_map(%{
          "port" => [
            %{"type" => "tcp", "neighbors" => ["N0AAA-A", "N0BBB-1", 7, "N0CCC-16"]},
            %{"type" => "tcp", "neighbors" => "N0DDD"}
          ]
        })

      assert Enum.map(Config.ports(c), & &1.neighbors) == [["N0BBB-1"], []]
      assert c.node_neighbors == ["N0BBB-1"]
      [p0, p1] = Config.ports(c)
      assert length(p0.warnings) == 3
      assert Enum.any?(p0.warnings, &(&1 =~ "N0AAA-A"))
      assert [_] = p1.warnings

      single =
        Config.from_map(%{
          "node" => %{"neighbors" => ["N0AAA-A"], "search_neighbors" => ["N0X-Y", "N0EEE"]}
        })

      assert hd(Config.ports(single)).neighbors == []
      assert hd(Config.ports(single)).warnings != []
      assert single.node_search_neighbors == ["N0EEE"]
      assert Enum.any?(single.route_warnings, &(&1 =~ "N0X-Y"))
    end

    test "port SSIDs are optional integers in the served range" do
      config = %{"node" => %{"ssid_lo" => 1, "ssid_hi" => 3}}

      for bad <- [0, 4, "2", true] do
        assert_raise ArgumentError, ~r/node_ssid/, fn ->
          Config.from_map(Map.put(config, "port", [%{"node_ssid" => bad}]))
        end
      end

      c = Config.from_map(Map.put(config, "port", [%{"node_ssid" => 1}, %{}]))
      assert [1, nil] == Enum.map(c.ports, & &1.node_ssid)
      refute hd(c.ports).digipeat
    end

    test "TOML neighbour tables keep the link path and range, rejecting bad paths" do
      {:ok, map} =
        Toml.decode("""
        [node]
        call = "N0NODE"
        [[port]]
        node_ssid = 0
        neighbors = [{call = "N0NBR-1", ssid_hi = 3, via = ["n0mid"]}, {call = "N0BAD", via = ["x-16"]}]
        """)

      assert [p] = Config.from_map(map).ports
      assert p.neighbors == ["N0NBR-1"]
      assert p.neighbor_paths == %{"N0NBR-1" => %{port: 0, hi: 3, via: ["N0MID"]}}
      assert [_] = p.warnings
    end

    test "fills defaults from a partial map" do
      c = Config.from_map(%{"mycall" => "N0CALL-1"})
      assert c.mycall == "N0CALL-1"
      # untouched fields keep defaults
      assert c.host == "127.0.0.1"
      assert c.port == 8001
      assert c.transport == :tcp
      assert c.t1 == 3_000
      assert c.path == []
    end

    test "paclen (N1): 256 by default, per [[port]] or in [transport]" do
      assert Config.from_map(%{}).ports |> hd() |> Map.fetch!(:paclen) == 256

      c =
        Config.from_map(%{
          "port" => [
            %{"type" => "axudp", "port" => 10_093, "paclen" => 128},
            %{"type" => "tcp", "paclen" => "lots"}
          ]
        })

      assert Enum.map(c.ports, & &1.paclen) == [128, 256], "invalid -> 256"
      assert c.paclen == 128, "port 0 mirrored"
      legacy = Config.from_map(%{"transport" => %{"type" => "tcp", "paclen" => 200}})
      assert hd(legacy.ports).paclen == 200
    end

    test "flattens [transport] and [timing] sections" do
      c =
        Config.from_map(%{
          "mycall" => "DL0XYZ",
          "path" => ["DB0REL-1", "DB0FOO"],
          "transport" => %{"type" => "tcp", "host" => "10.0.0.5", "port" => 8010},
          "timing" => %{"t1" => 5000, "t3" => 60_000, "n2" => 6}
        })

      assert c.mycall == "DL0XYZ"
      assert c.host == "10.0.0.5" and c.port == 8010
      assert c.t1 == 5000 and c.t3 == 60_000 and c.n2 == 6
      assert c.path == ["DB0REL-1", "DB0FOO"]
    end

    test "infers serial transport from a device without an explicit type" do
      c = Config.from_map(%{"transport" => %{"serial" => "/dev/ttyUSB0", "speed" => 19_200}})
      assert c.transport == :serial
      assert c.serial == "/dev/ttyUSB0"
      assert c.speed == 19_200
    end

    test "parses an AXUDP transport with peers" do
      c =
        Config.from_map(%{
          "transport" => %{
            "type" => "axudp",
            "port" => 93,
            "peers" => ["44.0.0.1:93", "gw.example:10093"]
          }
        })

      assert c.transport == :axudp
      assert c.port == 93
      assert c.peers == [{~c"44.0.0.1", 93}, {~c"gw.example", 10_093}]
    end

    test "parses the KISS link CRC option (default none)" do
      assert Config.from_map(%{}).kiss_crc == :none

      for {s, a} <- [{"none", :none}, {"rmnc", :rmnc}, {"smack", :smack}] do
        c = Config.from_map(%{"transport" => %{"type" => "tcp", "crc" => s}})
        assert c.kiss_crc == a
      end
    end

    test "parses an AXIP transport (peers reused; ports ignored by the driver)" do
      c = Config.from_map(%{"transport" => %{"type" => "axip", "peers" => ["44.0.0.1"]}})
      assert c.transport == :axip
      assert c.peers == [{~c"44.0.0.1", 93}]
    end

    test "parses an AS296 port (mode by number or ident, hex pid, selectors)" do
      c =
        Config.from_map(%{
          "port" => [
            %{"type" => "as296", "mode" => "USB 1212", "txd1200" => 30, "pid" => "0x0607"},
            %{"type" => "as296", "mode" => 4, "usb_serial" => "A1", "refuse_on_flexnet" => true},
            %{"type" => "6pack", "serial" => "COM1", "baud" => 9600, "duplex" => true},
            %{"type" => "serial", "serial" => "COM2", "channel_access" => "none"}
          ]
        })

      [a, b, s, k] = c.ports
      assert a.transport == :as296
      assert %{mode: 3, txd9600: 12, txd4800: 16, txd1200: 30, pid: 0x0607} = a.as296
      assert %{mode: 4, usb_serial: "A1", refuse_on_flexnet: true, pid: 0x0296} = b.as296
      assert s.baud == 9600 and s.duplex and s.as296 == nil
      assert k.channel_access == false and s.channel_access == nil
    end

    test "parses a 6PACK transport (both type spellings)" do
      for type <- ["6pack", "sixpack"] do
        c =
          Config.from_map(%{
            "transport" => %{
              "type" => type,
              "serial" => "/dev/ttyUSB0",
              "channel" => 3,
              "txd" => 8
            }
          })

        assert c.transport == :sixpack
        assert c.serial == "/dev/ttyUSB0"
        assert c.channel == 3
        assert c.txd == 8
      end
    end

    test "type is taken in any case, an unknown one is not guessed" do
      both = fn map ->
        for config <- [%{"port" => [map]}, %{"transport" => map}],
            do: config |> Config.from_map() |> Config.ports() |> hd()
      end

      for {type, transport} <- [
            {"TCP", :tcp},
            {"Serial", :serial},
            {"AXUDP", :axudp},
            {"AxIp", :axip},
            {"6PACK", :sixpack},
            {"SixPack", :sixpack},
            {"AS296", :as296}
          ],
          port <- both.(%{"type" => type, "serial" => "COM1"}) do
        assert port.transport == transport, type
      end

      assert %{as296: %{mode: 3}} =
               hd(Config.from_map(%{"port" => [%{"type" => "As296", "mode" => 3}]}).ports)

      for type <- ["6pak", "kiss", "", 6], port <- both.(%{"type" => type, "serial" => "COM1"}) do
        assert port.transport == :unknown, inspect(type)
        assert Config.type_problem(port) =~ "unknown type #{inspect(type)}"
      end

      # without `type` a device means serial, else TCP
      for {map, transport} <- [{%{"serial" => "COM1"}, :serial}, {%{}, :tcp}],
          port <- both.(map) do
        assert port.transport == transport
        assert Config.type_problem(port) == nil
      end
    end

    test "6PACK TX delay: unset is told from 0" do
      port = %{"type" => "6pack", "serial" => "COM1"}
      only = fn map -> Config.from_map(map) |> Config.ports() |> hd() end

      for {given, txd} <- [{%{}, nil}, {%{"txd" => 0}, 0}, {%{"txd" => 8}, 8}] do
        assert only.(%{"port" => [Map.merge(port, given)]}).txd == txd
        assert only.(%{"transport" => Map.merge(port, given)}).txd == txd
      end
    end

    test "the default TX delay goes by the radio's bit rate" do
      for {baud, txd} <- [
            {300, 25},
            {1200, 25},
            {2400, 25},
            {4799, 25},
            {4800, 16},
            {9599, 16},
            {9600, 12},
            {19_200, 12}
          ] do
        assert Config.default_txd(baud) == txd, "baud #{baud}"
      end
    end

    test "baud under [transport] reaches the port" do
      c =
        Config.from_map(%{
          "transport" => %{"type" => "6pack", "serial" => "COM1", "baud" => 9600}
        })

      assert [%{baud: 9600}] = Config.ports(c)
    end

    test "a [node] section enables the node personality; without it stays plain" do
      refute Config.from_map(%{"mycall" => "N0CALL"}).node

      c =
        Config.from_map(%{
          "mycall" => "DB0XYZ-0",
          "node" => %{
            "call" => "DB0XYZ",
            "ssid_lo" => 1,
            "ssid_hi" => 7,
            "neighbors" => ["DB0REL-1"],
            "search_neighbors" => ["DB0REL-1", "DB0FOO-2"]
          }
        })

      assert c.node
      assert c.node_call == "DB0XYZ"
      assert c.node_ssid_lo == 1
      assert c.node_ssid_hi == 7
      assert c.node_neighbors == ["DB0REL-1"]
      assert c.node_search_neighbors == ["DB0REL-1", "DB0FOO-2"]
    end

    test "a [flexapi] section enables the Windows compat shim with an executable" do
      refute Config.from_map(%{"mycall" => "N0CALL"}).flexapi

      c = Config.from_map(%{"flexapi" => %{"executable" => "/opt/fluxnet/flux_flexapi"}})
      assert c.flexapi
      assert c.flexapi_executable == "/opt/fluxnet/flux_flexapi"
      assert c.flexapi_profile == "legacy"
    end

    test "[flexapi] profile is read (default legacy)" do
      c = Config.from_map(%{"flexapi" => %{"executable" => "x", "profile" => "nt"}})
      assert c.flexapi_profile == "nt"
    end
  end

  describe "load/1" do
    @tag :tmp_dir
    test "parses a TOML file", %{tmp_dir: dir} do
      path = Path.join(dir, "station.toml")

      File.write!(path, """
      mycall = "N0CALL-7"
      path = ["DB0REL-1"]

      [transport]
      type = "tcp"
      host = "192.168.1.2"
      port = 9001

      [timing]
      t1 = 4000
      n2 = 5
      """)

      assert {:ok, c} = Config.load(path)
      assert c.mycall == "N0CALL-7"
      assert c.host == "192.168.1.2" and c.port == 9001
      assert c.t1 == 4000 and c.n2 == 5
      assert c.path == ["DB0REL-1"]
    end

    test "returns an error for a missing file" do
      assert {:error, _} = Config.load("/no/such/station.toml")
    end
  end

  describe "from_env/1 (what config/runtime.exs loads at boot)" do
    @tag :tmp_dir
    test "loads FLUXNET_CONFIG when the file is valid", %{tmp_dir: dir} do
      path = Path.join(dir, "station.toml")
      File.write!(path, ~s(mycall = "DB0XYZ-1"\n))
      assert {:ok, %Config{mycall: "DB0XYZ-1"}} = Config.from_env(%{"FLUXNET_CONFIG" => path})
    end

    test "no FLUXNET_CONFIG -> :none" do
      assert :none = Config.from_env(%{})
      assert :none = Config.from_env(%{"RELEASE_COMMAND" => "eval"})
    end

    test "an unloadable file raises for start, the service and mix" do
      env = %{"FLUXNET_CONFIG" => "/no/such/station.toml"}
      assert_raise RuntimeError, ~r/could not be loaded/, fn -> Config.from_env(env) end

      assert_raise RuntimeError, ~r/could not be loaded/, fn ->
        Config.from_env(Map.put(env, "RELEASE_COMMAND", "start"))
      end
    end

    test "an unloadable file is skipped, not raised, for a release eval" do
      env = %{"FLUXNET_CONFIG" => "/no/such/station.toml", "RELEASE_COMMAND" => "eval"}
      assert {:skipped, "/no/such/station.toml", reason} = Config.from_env(env)
      assert inspect(reason) =~ "enoent"
    end
  end

  describe "ports (multi-port)" do
    test "a [[port]] array parses into per-port structs, id defaults to index" do
      c =
        Config.from_map(%{
          "mycall" => "N0CALL-1",
          "port" => [
            %{"type" => "tcp", "host" => "10.0.0.5", "port" => 8010, "digipeat" => true},
            %{
              "type" => "axudp",
              "port" => 93,
              "peers" => ["44.0.0.1:93"],
              "neighbors" => ["DB0REL-1"]
            }
          ],
          "node" => %{"call" => "N0CALL"}
        })

      assert [p0, p1] = c.ports
      assert p0.id == 0 and p0.transport == :tcp and p0.host == "10.0.0.5" and p0.digipeat
      assert p1.id == 1 and p1.transport == :axudp and p1.peers == [{~c"44.0.0.1", 93}]
      assert p1.neighbors == ["DB0REL-1"]
      # port 0 mirrors the top-level transport fields (single-port consumers)
      assert c.transport == :tcp and c.host == "10.0.0.5" and c.port == 8010
      # node search-list defaults to the union of every port's neighbours
      assert c.node_neighbors == ["DB0REL-1"]
      assert c.node
    end

    test "explicit port id is honoured" do
      c = Config.from_map(%{"port" => [%{"type" => "tcp", "id" => 7}]})
      assert [%{id: 7}] = c.ports
    end

    test "a legacy [transport] (no [[port]]) yields a single port 0" do
      c =
        Config.from_map(%{
          "mycall" => "DL0XYZ",
          "transport" => %{"type" => "serial", "serial" => "/dev/ttyUSB0"},
          "digipeat" => true
        })

      assert [%{id: 0, transport: :serial, serial: "/dev/ttyUSB0", digipeat: true}] = c.ports
    end

    test "Config.ports/1 synthesises a port for a directly-built %Config{} (empty list)" do
      assert [%FluxCore.Config.Port{id: 0, transport: :axip}] =
               Config.ports(%Config{transport: :axip, ports: []})
    end
  end

  describe "a callsign that is not text" do
    test "stops the load and names the key" do
      for {value, shown} <- [{123, "123"}, {true, "true"}, {["N0CALL"], "[\"N0CALL\"]"}] do
        assert_raise ArgumentError, ~r/\Amycall = #{Regex.escape(shown)} is not a callsign/, fn ->
          Config.from_map(%{"mycall" => value})
        end

        assert_raise ArgumentError, ~r/\A\[node\] call = #{Regex.escape(shown)} is not/, fn ->
          Config.from_map(%{"mycall" => "N0CALL", "node" => %{"call" => value}})
        end
      end
    end

    @tag :tmp_dir
    test "from a file: an error like any other, not a crash", %{tmp_dir: dir} do
      path = Path.join(dir, "station.toml")

      File.write!(path, "mycall = 123\n")
      assert {:error, "mycall = 123 is not a callsign" <> _} = Config.load(path)

      File.write!(path, "[node]\ncall = 123\n")
      assert {:error, "[node] call = 123 is not a callsign" <> _} = Config.load(path)
    end
  end

  describe "callsign text" do
    @bad ["N0CALL-X", "TOOLONGCALL", "", "N0CALL-16", "N0CALL-", "-1", "N0 CAL", "N0CALL/P"]
    @good ["N0CALL-1", "N0CALL", "n0call-15", "DB0XYZ-0", "RELAY", "TEST", "A", "N0"]

    defp all_warnings(c) do
      c.route_warnings ++
        Enum.flat_map(c.ports, & &1.warnings) ++
        Enum.flat_map(c.hostmode, & &1.warnings) ++ if(c.ip, do: c.ip.warnings, else: [])
    end

    test "mycall and [node] call: the start is refused, with key, value and an example" do
      for bad <- @bad do
        for {key, map} <- [
              {"mycall", %{"mycall" => bad}},
              {"[node] call", %{"mycall" => "N0CALL", "node" => %{"call" => bad}}},
              {"[ip] call", %{"mycall" => "N0CALL", "ip" => %{"call" => bad}}}
            ],
            # an empty [ip] call means mycall
            not (key == "[ip] call" and bad == "") do
          e = assert_raise ArgumentError, fn -> Config.from_map(map) end
          assert e.message =~ "#{key} = #{inspect(bad)} is not a callsign"
          assert e.message =~ ~s(like "N0CALL-1")
        end
      end
    end

    test "callsigns that are fine, tactical ones and calls without digits included" do
      for good <- @good do
        c =
          Config.from_map(%{
            "mycall" => good,
            "node" => %{"call" => good},
            "ip" => %{"call" => good},
            "hostmode" => [%{"tcp" => 8100, "mycall" => good}]
          })

        assert {c.mycall, c.node_call, c.ip.call, hd(c.hostmode).mycall} ==
                 {good, good, good, good}

        assert all_warnings(c) == []
      end

      # a leading zero in the SSID always worked
      c = Config.from_map(%{"mycall" => "N0CALL-01", "node" => %{"call" => "N0CALL-00"}})
      assert {c.mycall, c.node_call} == {"N0CALL-1", "N0CALL-0"}
    end

    test "an [ip] section that is off does not stop the start" do
      c = Config.from_map(%{"ip" => %{"enabled" => false, "call" => "N0CALL-X"}})
      assert c.ip.call == nil
    end

    test "in lists and tables: a warning, and only that entry is skipped" do
      c =
        Config.from_map(%{
          "path" => ["N0DIG-X", "N0DIG-1"],
          "node" => %{"search_neighbors" => ["TOOLONGCALL", "N0FND"]},
          "port" => [%{"type" => "axudp", "neighbors" => ["", "N0NBR-01"]}],
          "route" => [
            %{"dest" => "N0CALL-X", "port" => 0},
            %{"dest" => "N0DST", "port" => 0, "via" => ["TOOLONGCALL"]},
            %{"dest" => "N0OK", "port" => 0, "via" => ["N0DIG-01"]}
          ],
          "hostmode" => [
            %{"tcp" => 8100, "mycall" => "N0CALL-X"},
            %{"tcp" => 8101, "mycall" => 123},
            %{"tcp" => 8102, "mycall" => ""}
          ],
          "ip" => %{
            "route" => [
              %{"dest" => "44.0.0.1", "via" => "N0CALL-X"},
              %{"dest" => "44.0.0.2", "via" => "N0VIA", "digis" => ["TOOLONGCALL"]},
              %{"dest" => "44.0.0.3", "via" => "N0VIA-01", "digis" => ["N0DIG"]}
            ]
          }
        })

      assert c.path == ["N0DIG-1"]
      assert c.node_search_neighbors == ["N0FND"]
      assert [%{neighbors: ["N0NBR-1"]}] = c.ports
      assert [%{call: "N0OK", via: ["N0DIG-1"]}] = c.routes
      assert [%{tcp: {_, 8102}, mycall: "N0CALL"}] = Enum.filter(c.hostmode, & &1.tcp)
      assert [%{via: %{call: "N0VIA", ssid: 1}}] = c.ip.routes

      warned = Enum.join(all_warnings(c), "\n")

      for part <- [
            ~s(path: "N0DIG-X"),
            ~s(search_neighbors: "TOOLONGCALL"),
            ~s(neighbors: ""),
            "[[route]] entry 1",
            "[[route]] entry 2",
            ~s([[hostmode]] 0: mycall = "N0CALL-X"),
            "[[hostmode]] 1: mycall = 123",
            ~s(via "N0CALL-X" is not a callsign),
            ~s(digi "TOOLONGCALL" is not a callsign)
          ] do
        assert warned =~ part
      end

      assert length(all_warnings(c)) == 9
    end

    test "the shipped example file loads without a warning" do
      path = Path.expand("../../../dist/station.toml.example", __DIR__)
      assert {:ok, c} = Config.load(path)
      assert c.mycall == "N0CALL-1"
      assert all_warnings(c) == []
    end
  end

  describe "merge/2 (CLI overrides win)" do
    test "present keys override, nil/unknown keys ignored" do
      base = Config.from_map(%{"mycall" => "N0FILE", "transport" => %{"port" => 8001}})
      merged = Config.merge(base, mycall: "FROMCLI", port: 8010, call: nil, bogus: 1)
      assert merged.mycall == "FROMCLI"
      assert merged.port == 8010
      # a nil override does not clobber the file value
      assert merged.host == "127.0.0.1"
    end
  end
end
