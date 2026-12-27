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
end
