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
      f = %Frame{
        type: :ui,
        src: Address.parse("A"),
        dest: Address.parse("B"),
        info: <<0, 65, 10>>
      }

      assert Trace.format(f).info == ".A."
    end
  end

  describe "record → buffer + broadcast (per-port taps forward {:heard, …})" do
    test "buffers + publishes heard/sent frames, tagged with port and direction" do
      topic = "trace_test_#{System.unique_integer([:positive])}"
      name = :"trace_test_#{System.unique_integer([:positive])}"
      # a station namespace with no channels → no taps spawned; we drive :heard
      station = Module.concat(["NoStation#{System.unique_integer([:positive])}"])

      pid =
        start_supervised!(
          {Trace, name: name, station: station, pubsub: FluxWeb.PubSub, topic: topic}
        )

      Phoenix.PubSub.subscribe(FluxWeb.PubSub, topic)

      rx = %Frame{
        type: :ui,
        src: Address.parse("DL1ABC"),
        dest: Address.parse("APRS"),
        info: "cq"
      }

      send(pid, {:heard, 0, :rx, rx})

      # Synchronise on the server instead of a receive timeout. The trace handles
      # our `:heard` before this call (messages from one sender arrive in order),
      # and Phoenix.PubSub's local dispatch `send`s `{:trace, _}` from the trace
      # process itself, before it sends the reply. So once the call returns, the
      # broadcast is already in our mailbox. A fixed `assert_receive` timeout
      # failed on a cold VM, where the first `:heard` also loads `Time` from disk
      # (seen on the windows-latest CI runner).
      recent = GenServer.call(pid, {:recent, 10})
      assert_received {:trace, %{dir: :rx, port: 0, from: "DL1ABC", info: "cq"} = e0}
      assert e0.id == "f1"
      assert is_binary(e0.at)
      assert [^e0] = recent

      # A transmitted frame on a different port is tagged :tx / port 1.
      tx = %Frame{type: :ui, src: Address.parse("DB0XYZ"), dest: Address.parse("BEACON")}
      send(pid, {:heard, 1, :tx, tx})
      recent = GenServer.call(pid, {:recent, 10})
      assert_received {:trace, %{dir: :tx, port: 1, from: "DB0XYZ"} = e1}
      assert [^e1, ^e0] = recent
    end
  end
end
