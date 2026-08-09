defmodule FluxNode.CommandsTest do
  use ExUnit.Case, async: true
  alias FluxCore.L3.Route
  alias FluxNode.Commands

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

    test "blank is ignored; unknown is an error" do
      assert Commands.parse("") == :ignore
      assert Commands.parse("   ") == :ignore
      assert Commands.parse("XYZZY") == {:error, "invalid command (try HELP)"}
    end
  end

  describe "renderers" do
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
