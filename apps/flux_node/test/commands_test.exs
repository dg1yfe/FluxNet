defmodule FluxNode.CommandsTest do
  use ExUnit.Case, async: true
  alias FluxCore.L3.Route
  alias FluxNode.Commands

  test "in channel mode only a bare connect starts a conversation" do
    for word <- ["C", "connect", "CONVERS"] do
      assert Commands.parse(word <> "\r", true) == :convers
      assert Commands.parse(word <> " 7\r", true) == {:connect, "7"}
      assert Commands.parse(word <> " N0DST\r", true) == {:connect, "N0DST"}
    end

    assert Commands.parse("\r", true) == :ignore
  end

  describe "parse/1" do
    test "connect needs a target; abbreviations and case are handled" do
      assert Commands.parse("CONNECT DB0ABC") == {:connect, "DB0ABC"}
      assert Commands.parse("c db0abc") == {:connect, "db0abc"}
      assert Commands.parse("C DB0ABC via DB0REL") == {:connect, "DB0ABC via DB0REL"}
      assert Commands.parse("C") == {:error, "connect to?"}
    end

    test "prefix-matched commands" do
      assert Commands.parse("I") == :info
      assert Commands.parse("info") == :info
      assert Commands.parse("N") == :nodes
      assert Commands.parse("D") == :nodes
      assert Commands.parse("U") == :users
      assert Commands.parse("MH") == :mheard
      assert Commands.parse("H") == :help
      assert Commands.parse("?") == :help
      assert Commands.parse("B") == :bye
      assert Commands.parse("Q") == :bye
    end

    test "find needs a target; abbreviations and case are handled" do
      assert Commands.parse("FIND DB0XYZ") == {:find, "DB0XYZ"}
      assert Commands.parse("f db0xyz-3") == {:find, "db0xyz-3"}
      assert Commands.parse("F") == {:error, "find what?"}
    end

    test "blank is ignored; unknown is an error" do
      assert Commands.parse("") == :ignore
      assert Commands.parse("   ") == :ignore
      assert Commands.parse("XYZZY") == {:error, "invalid command (try HELP)"}
    end
  end

  describe "connect_args/1" do
    test "target, optionally through digipeaters" do
      assert Commands.connect_args("db0abc") == {:ok, "DB0ABC", []}

      assert Commands.connect_args("DB0ABC-0 via db0rel,db0two-1") ==
               {:ok, "DB0ABC", ["DB0REL", "DB0TWO-1"]}

      assert Commands.connect_args("DB0ABC v DB0REL") == {:ok, "DB0ABC", ["DB0REL"]}
      assert Commands.connect_args("DB0ABC DB0REL") == {:ok, "DB0ABC", []}
    end

    test "refuses what is no callsign" do
      assert Commands.connect_args(",") == {:error, "connect to?"}
      assert Commands.connect_args("DB0ABC-16") == {:error, "invalid callsign DB0ABC-16"}
      assert Commands.connect_args("DB0ABC via ??") == {:error, "invalid callsign ??"}
    end
  end

  describe "renderers" do
    test "find_result phrasing for each outcome" do
      assert Commands.find_result({:found, "DB0ABC-2", "DB0REL-1"}) ==
               "*** DB0ABC-2 found via DB0REL-1\r"

      assert Commands.find_result({:found, "DB0ABC-2", :local}) == "*** DB0ABC-2 found here\r"

      assert Commands.find_result({:searching, "DB0ABC", 1}) ==
               "*** searching for DB0ABC (1 neighbour)\r"

      assert Commands.find_result({:searching, "DB0ABC", 3}) ==
               "*** searching for DB0ABC (3 neighbours)\r"

      assert Commands.find_result({:no_route, "DB0ABC"}) == "*** no route to DB0ABC\r"
    end

    test "info shows call, SSID range and uptime" do
      out = Commands.info("DB0XYZ", 1, 15, 90_061)
      assert out =~ "DB0XYZ"
      assert out =~ "SSIDs: 1-15"
      assert out =~ "uptime: 1d 1h 1m"
    end

    test "nodes lists destinations (or a placeholder)" do
      assert Commands.nodes([]) =~ "no destinations"

      routes = [
        %Route{dest: "DB0ABC", next_hop: "DB0REL", cost: 2},
        %Route{dest: "SVC-1", next_hop: :local, cost: 0}
      ]

      out = Commands.nodes(routes)
      assert out =~ "DB0ABC via DB0REL (2)"
      assert out =~ "SVC-1 via local (0)"
    end

    test "users and mheard" do
      assert Commands.users([]) =~ "no users"
      assert Commands.users([{"N0CALL-1", 0}]) =~ "N0CALL-1"
      assert Commands.mheard([]) =~ "nothing heard"
      assert Commands.mheard([{"DB0ABC", 3, 0}]) =~ "DB0ABC (3)"
    end

    test "help lists the commands" do
      h = Commands.help()
      assert h =~ "C(onnect)" and h =~ "N(odes)" and h =~ "MH(eard)" and h =~ "B(ye)"
    end
  end
end
