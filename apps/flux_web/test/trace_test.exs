defmodule FluxWeb.TraceTest do
  use ExUnit.Case, async: true
  alias FluxCore.AX25.{Address, Frame}
  alias FluxWeb.Trace

  describe "format/1" do
    test "UI frame: callsigns, type, printable info" do
      f = %Frame{
        type: :ui,
        src: Address.parse("DL1ABC-7"),
        dest: Address.parse("APRS"),
        info: "hello",
        pid: 0xF0
      }

      e = Trace.format(f)
      assert e.from == "DL1ABC-7"
      assert e.to == "APRS"
      assert e.type == "UI"
      assert e.pid == "—"
      assert e.info == "hello"
      assert e.len == 5
    end

    test "I frame carries N(S)/N(R) and a non-F0 PID as hex" do
      f = %Frame{
        type: :i,
        src: Address.parse("DL1ABC"),
        dest: Address.parse("DB0FBB"),
        ns: 3,
        nr: 5,
        command: true,
        info: "x",
        pid: 0xCF
      }

      e = Trace.format(f)
      assert e.type == "I s3 r5"
      assert e.pid == "0xCF"
    end

    test "supervisory + unnumbered labels, with P/F" do
      assert Trace.format(%Frame{type: :rr, nr: 4, command: false, pf: true}).type == "RR r4 F"
      assert Trace.format(%Frame{type: :sabm, command: true, pf: true}).type == "SABM P"
      assert Trace.format(%Frame{type: :ua, command: false, pf: false}).type == "UA"
    end

    test "digipeater path shows '*' once repeated" do
      f = %Frame{
        type: :ui,
        src: Address.parse("DL1ABC"),
        dest: Address.parse("APRS"),
        digis: [
          %Address{call: "DB0XYZ", ssid: 0, command: true},
          %Address{call: "DB0REL", ssid: 1, command: false}
        ]
      }

      assert Trace.format(f).via == "DB0XYZ*,DB0REL-1"
    end

    test "non-printable info bytes are dotted" do
      f = %Frame{type: :ui, src: Address.parse("A"), dest: Address.parse("B"), info: <<0, 65, 10>>}
      assert Trace.format(f).info == ".A."
    end
  end

  describe "tap → buffer + broadcast" do
    test "a heard frame is buffered and published" do
      topic = "trace_test_#{System.unique_integer([:positive])}"
      name = :"trace_test_#{System.unique_integer([:positive])}"
      chan = :"no_channel_#{System.unique_integer([:positive])}"

      pid =
        start_supervised!(
          {Trace, name: name, channel: chan, pubsub: FluxWeb.PubSub, topic: topic}
        )

      Phoenix.PubSub.subscribe(FluxWeb.PubSub, topic)

      frame = %Frame{
        type: :ui,
        src: Address.parse("DL1ABC"),
        dest: Address.parse("APRS"),
        info: "cq"
      }

      send(pid, {:ax25_monitor, frame})

      assert_receive {:trace, entry}
      assert entry.from == "DL1ABC"
      assert entry.info == "cq"
      assert entry.id == "f1"
      assert entry.dir == :rx
      assert is_binary(entry.at)

      assert [^entry] = GenServer.call(pid, {:recent, 10})

      # A transmitted frame is monitored too, tagged :tx.
      tx = %Frame{type: :ui, src: Address.parse("DB0XYZ"), dest: Address.parse("BEACON")}
      send(pid, {:ax25_monitor_tx, tx})
      assert_receive {:trace, %{dir: :tx, from: "DB0XYZ"} = txe}
      assert [^txe, ^entry] = GenServer.call(pid, {:recent, 10})
    end
  end
end
