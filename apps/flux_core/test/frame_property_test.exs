defmodule FluxCore.AX25.FramePropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias FluxCore.AX25.{Address, Frame}

  @dest %Address{call: "BBB", ssid: 2}
  @src %Address{call: "AAA", ssid: 1}

  property "I-frames round-trip N(S)/N(R)/info for arbitrary values" do
    check all(
            ns <- integer(0..7),
            nr <- integer(0..7),
            info <- binary()
          ) do
      {:ok, g} =
        %{Frame.info(ns, nr, info) | dest: @dest, src: @src}
        |> Frame.encode()
        |> Frame.decode()

      assert g.type == :i
      assert g.ns == ns
      assert g.nr == nr
      assert g.info == info
    end
  end

  property "supervisory frames round-trip type/N(R)" do
    check all(
            type <- member_of([:rr, :rnr, :rej]),
            nr <- integer(0..7),
            command <- boolean(),
            pf <- boolean()
          ) do
      f = %{%Frame{type: type, command: command, pf: pf, nr: nr} | dest: @dest, src: @src}
      {:ok, g} = f |> Frame.encode() |> Frame.decode()
      assert g.type == type
      assert g.nr == nr
      assert g.pf == pf
    end
  end

  property "addresses round-trip callsign/SSID" do
    check all(
            call <- string(?A..?Z, min_length: 1, max_length: 6),
            ssid <- integer(0..15)
          ) do
      d = %Address{call: call, ssid: ssid, last: true} |> Address.encode() |> Address.decode()
      assert d.call == call
      assert d.ssid == ssid
    end
  end
end
