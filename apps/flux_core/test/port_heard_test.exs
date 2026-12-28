defmodule FluxCore.PortHeardTest do
  use ExUnit.Case, async: true
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.PortHeard

  defp frame(src, digis \\ []) do
    digis = Enum.map(digis, fn {call, passed} -> %{Address.parse(call) | command: passed} end)
    %{Frame.ui("x") | dest: Address.parse("CQ"), src: Address.parse(src), digis: digis}
  end

  test "records the station that transmitted, newest port first, never our own" do
    {:ok, h} = PortHeard.start_link(own: ["N0ME-1"])
    PortHeard.record(h, 0, frame("DL1AAA-2"))
    PortHeard.record(h, 1, frame("DL1AAA-2"))
    assert PortHeard.port_of(h, "dl1aaa-2") == 1
    assert PortHeard.port_of(h, "DL1AAA") == nil

    # repeated: the last passed digipeater was heard, the source was not
    PortHeard.record(h, 2, frame("DL2BBB", [{"DB0ONE", true}, {"DB0TWO", true}, {"X1X", false}]))
    assert PortHeard.port_of(h, "DB0TWO") == 2
    assert PortHeard.port_of(h, "DB0ONE") == nil
    assert PortHeard.port_of(h, "DL2BBB") == nil

    PortHeard.record(h, 2, frame("N0ME-1"))
    assert PortHeard.port_of(h, "N0ME-1") == nil
  end

  test "keeps at most :limit stations, the longest silent go first" do
    {:ok, h} = PortHeard.start_link(limit: 2)
    for call <- ~w(DL1AAA DL2BBB DL3CCC), do: PortHeard.record(h, 0, frame(call))
    assert PortHeard.port_of(h, "DL1AAA") == nil
    assert PortHeard.port_of(h, "DL3CCC") == 0
  end

  test "node lookup prefers exact SSID, else the latest SSID of the same directly heard call" do
    {:ok, h} = PortHeard.start_link([])
    PortHeard.record(h, 0, frame("N0AAA-1"))
    PortHeard.record(h, 1, frame("N0AAA-2"))
    PortHeard.record(h, 2, frame("N0AAA-3", [{"N0DIG", true}]))
    assert PortHeard.port_of_call(h, "N0AAA-1") == 0
    assert PortHeard.port_of_call(h, "N0AAA-3") == 1
    assert PortHeard.port_of_call(h, "N0DIG-2") == 2
    assert PortHeard.port_of(h, "N0AAA-3") == nil
    assert PortHeard.port_of_call(h, "N0CCC") == nil
    PortHeard.record(h, 2, frame("N0AAA", [{"N0XXX", false}, {"N0ERR", true}]))
    assert PortHeard.port_of(h, "N0ERR") == nil
  end

  test "persistent node heard list retains exact port and recency, rejects vanished ports and own calls" do
    dir = Path.join(System.tmp_dir!(), "fluxnet-heard-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, h} = PortHeard.start_link(persist_ports: [0, 1, 2], dir: dir, limit: 3)
    PortHeard.record(h, 0, frame("N0AAA-1"))
    PortHeard.record(h, 1, frame("N0AAA-2"))
    PortHeard.record(h, 2, frame("N0BBB"))
    assert PortHeard.port_of_call(h, "N0AAA-3") == 1
    GenServer.stop(h)

    {:ok, h} = PortHeard.start_link(persist_ports: [0, 1], dir: dir, limit: 3)
    assert PortHeard.port_of(h, "N0AAA-1") == 0
    assert PortHeard.port_of_call(h, "N0AAA-3") == 1
    assert PortHeard.port_of(h, "N0BBB") == nil
    GenServer.stop(h)

    {:ok, h} = PortHeard.start_link(persist_ports: [0, 1], dir: dir, own: ["N0AAA-2"])
    assert PortHeard.port_of(h, "N0AAA-2") == nil
    assert PortHeard.port_of_call(h, "N0AAA-3") == 0
    GenServer.stop(h)
  end

  test "invalid heard data and malformed transmitters do not break queries" do
    dir = Path.join(System.tmp_dir!(), "fluxnet-heard-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "port_heard.json"), "not JSON")
    {:ok, h} = PortHeard.start_link(persist_ports: [0], dir: dir)
    PortHeard.record(h, 0, %{frame("N0AAA") | src: %Address{call: "N0-??"}})
    PortHeard.record(h, 0, frame("N0AAA-1"))
    assert PortHeard.port_of_call(h, "N0AAA-2") == 0
    GenServer.stop(h)
  end
end
