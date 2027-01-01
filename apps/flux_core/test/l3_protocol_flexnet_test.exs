defmodule FluxCore.L3.Protocol.FlexNetTest do
  @moduledoc """
  Bit-exact golden assertions for the legacy FlexNet inter-node wire format
  (PID 0xCE messages + route entries), the acceptance gate for on-air interop.
  The expected byte strings are the on-air format — protocol facts, not
  internals.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L3.PeerMessage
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

  describe "greeting, in both parsers" do
    test "from three bytes on; the fifth byte names capabilities unless it is the CR" do
      for {bytes, high, flags} <- [
            # five bytes, as (X)Net sends it: software id and version, no capabilities
            {<<0x30, 0x3F, 0x25, 0x21, 0x0D>>, 15, nil},
            {<<0x30, 0x32, 0x20, 0x20, 0x21, 0x0D>>, 2, 0x21},
            {"0?\r", 15, nil},
            {"0?%\r", 15, nil},
            {"02  \r", 2, nil},
            {"02ab!\r", 2, ?!},
            {"02ab!cd\r", 2, ?!}
          ] do
        assert P.decode(bytes) == {:hello, high, flags}, inspect(bytes)
        assert PeerMessage.decode(bytes) == {:hello, high, flags}, inspect(bytes)
      end
    end

    test "without CR or with an impossible SSID it is none" do
      for bytes <- ["0", "0?", "0?%!", "0@  !\r", "0/\r"] do
        assert P.decode(bytes) == :unknown, inspect(bytes)
        assert PeerMessage.decode(bytes) == :unknown, inspect(bytes)
      end
    end
  end

  test "a cost limit with and without flag character" do
    assert PeerMessage.decode("4120\r") == {:ceiling, 120, false}
    assert PeerMessage.decode("4120 \r") == {:ceiling, 120, false}
    assert PeerMessage.decode("4120!\r") == {:ceiling, 120, true}
    assert PeerMessage.decode("4\r") == :unknown
    assert P.decode("4120\r") == {:poll_window, 120, ?\s}
  end

  test "link time and probe, the two that also count with PID F0" do
    for bytes <- ["10\r", "1600\r", "2", "2\r", "2   ", "2" <> String.duplicate(" ", 240)],
        do: assert(PeerMessage.link_time?(bytes), inspect(bytes))

    for bytes <- ["1", "10", "1x\r", "2x", "2 \r ", "3+\r", "hello", ""],
        do: refute(PeerMessage.link_time?(bytes), inspect(bytes))
  end

  property "neither parser fails on any bytes" do
    check all(
            type <- StreamData.member_of(["", "0", "0?", "1", "2", "3", "3N0DST ", "4", "6"]),
            rest <- StreamData.binary(max_length: 40),
            tail <- StreamData.member_of(["", "\r", " \r", "0?9 \r"])
          ) do
      bytes = type <> rest <> tail
      assert PeerMessage.decode(bytes)
      assert P.decode(bytes)
      assert is_boolean(PeerMessage.link_time?(bytes))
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

  describe "FIND search frame (searched call = DEST address, bare marker info)" do
    test "find_frame: searched call in DEST, marker in info, UI/PID 0xF0" do
      f = P.find_frame("DB0XYZ-3", "AAA-1", ["DB0REL-1"])
      assert f.type == :ui
      assert f.pid == 0xF0
      assert f.info == "FlexNet-Search"
      assert Address.to_string(f.dest) == "DB0XYZ-3"
      assert Address.to_string(f.src) == "AAA-1"
      assert Enum.map(f.digis, &Address.to_string/1) == ["DB0REL-1"]
    end

    test "round-trips through a real AX.25 UI frame; find_target recovers the call" do
      {:ok, decoded} = "DB0XYZ-3" |> P.find_frame("AAA-1") |> Frame.encode() |> Frame.decode()
      assert P.find?(decoded.info)
      assert P.find_target(decoded) == {:ok, "DB0XYZ-3"}
    end

    test "find_target rejects non-FIND frames" do
      d = %Address{call: "X", ssid: 0}
      assert P.find_target(%Frame{type: :ui, pid: 0xF0, info: "hello", dest: d}) == :error
      assert P.find_target(%Frame{type: :i, pid: 0xF0, info: "FlexNet-Search", dest: d}) == :error
    end
  end
end
