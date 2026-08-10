defmodule FluxCore.L3.Protocol.FlexNetTest do
  @moduledoc """
  Bit-exact golden assertions for the legacy FlexNet inter-node wire format
  (PID 0xCE messages + route entries), the acceptance gate for on-air interop.
  The expected byte strings are the documented on-air format (see
  `doc/node-router.md` in the analysis project) — protocol facts, not internals.
  """
  use ExUnit.Case, async: true
  alias FluxCore.L3.Protocol.FlexNet, as: P

  describe "route entry — exact bytes (6-call | 0x30|ssid | 0x30|maxssid | decimal cost | space)" do
    test "full 6-char call, SSID 2, maxSSID 5, cost 42" do
      # "DB0ABC" + '2' + '5' + "42" + " "
      assert P.entry("DB0ABC-2", 5, 42) == "DB0ABC2542 "
    end

    test "short call is space-padded to 6; SSID 0" do
      # "DB0FC " + '0' + '0' + "7" + " "
      assert P.entry("DB0FC", 0, 7) == "DB0FC 007 "
    end

    test "high SSID (11) encodes as 0x30|11 = ';'" do
      assert P.entry("DB0AB-11", 11, 3) == "DB0AB " <> <<0x3B, 0x3B>> <> "3 "
    end
  end

  describe "messages — exact bytes" do
    test "3 routing-table dump = \"3\" + entries (maxssid defaults to ssid)" do
      assert P.encode_advert([{"DB0ABC-2", 42}]) == "3DB0ABC2242 "
      assert P.encode_advert([]) == ""

      assert P.encode_advert([{"DB0ABC-2", 42}, {"DB0FC", 7}]) ==
               "3DB0ABC2242 DB0FC 007 "
    end

    test "0 hello, 1 metric, 2 keepalive, 4 poll-window, 3- full-sync, flow" do
      assert P.hello(3, ?A) == "03  A\r"
      assert P.metric(1234) == "11234\r"
      assert P.keepalive() == "2"
      assert P.poll_window(300, ?W) == "4300W\r"
      assert P.full_sync_end() == "3-\r"
      assert P.flow(?+) == "+"
    end

    test "PIDs and FIND marker" do
      assert P.pid() == 0xCE
      assert P.find_pid() == 0xF0
      assert P.find_marker() == "FlexNet-Search"
      assert P.find?("FlexNet-Search DB0XYZ")
      assert P.find?("FlexNet-Se")
      refute P.find?("FlexNet-S")
      refute P.find?("not a search")
    end
  end

  describe "decode" do
    test "dispatches each message type" do
      assert P.decode("03  A\r") == {:hello, 3, ?A}
      assert P.decode("11234\r") == {:metric, 1234}
      assert P.decode("2") == :keepalive
      assert P.decode("4300W\r") == {:poll_window, 300, ?W}
      assert P.decode("3-\r") == :full_sync_end
      assert P.decode("+") == {:flow, "+"}
      assert P.decode("garbage") == :unknown
    end

    test "3 message yields {dest, maxssid, cost} entries" do
      assert P.decode("3DB0ABC2542 DB0FC 007 ") ==
               {:routes, [{"DB0ABC-2", 5, 42}, {"DB0FC", 0, 7}]}
    end

    test "decode_advert extracts {dest, cost}, ignoring non-3 messages" do
      assert P.decode_advert("3DB0ABC2242 ") == [{"DB0ABC-2", 42}]
      assert P.decode_advert("11234\r") == []
    end
  end

  describe "round-trips" do
    test "encode_advert/decode_advert round-trip over assorted routes" do
      routes = [
        {"DB0ABC-2", 42},
        {"DB0FC", 7},
        {"DL1XYZ-15", 0},
        {"N0CALL", 12_345},
        {"OE1ABC-9", 1}
      ]

      assert P.decode_advert(P.encode_advert(routes)) == routes
    end

    test "property: any legal {call, ssid, cost} entry round-trips" do
      for _ <- 1..200 do
        call = random_call()
        ssid = Enum.random(0..15)
        cost = Enum.random(0..30_000)
        dest = if ssid == 0, do: call, else: "#{call}-#{ssid}"
        assert P.decode_advert(P.encode_advert([{dest, cost}])) == [{dest, cost}]
      end
    end
  end

  defp random_call do
    len = Enum.random(3..6)
    for(_ <- 1..len, into: "", do: <<Enum.random(?A..?Z)>>)
  end
end
