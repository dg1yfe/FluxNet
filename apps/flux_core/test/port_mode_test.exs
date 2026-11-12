defmodule FluxCore.PortModeTest do
  use ExUnit.Case, async: true
  alias FluxCore.PortMode

  test "letters <-> word round trip, in FlexNet's order" do
    for letters <- ["", "x", "su", "xyasmucdtrz", "c", "ud"] do
      {w, _} = PortMode.parse(letters)
      assert PortMode.format(w) == letters
      assert PortMode.parse(PortMode.format(w)) |> elem(0) == w
    end

    assert PortMode.parse("us") |> elem(0) == 0x0808
    assert PortMode.parse("x") |> elem(0) == 0x8000
    assert PortMode.parse("trz") |> elem(0) == 0x0070
  end

  test "p hides d; a port that is off prints ---; unprinted bits survive" do
    assert PortMode.format(0x0084) == "p"
    assert PortMode.format(0x8001) == "---"
    assert PortMode.parse("---") == {0x0001, []}
    assert PortMode.format(0x7000 ||| 0x0008) == "u"
  end

  test "warnings: unknown letters, m not yet supported, letters without effect" do
    {w, warn} = PortMode.parse("xqm")
    assert w == 0x8400
    assert Enum.any?(warn, &(&1 =~ "unknown letter"))
    assert Enum.any?(warn, &(&1 =~ "not yet supported"))
    assert {0x0100, [_]} = PortMode.parse("a")
  end

  test "config: port_mode, and duplex / crc = rmnc set d / c (either wins)" do
    c =
      FluxCore.Config.from_map(%{
        "port" => [
          %{"type" => "serial", "serial" => "/dev/x", "port_mode" => "sd"},
          %{"type" => "serial", "serial" => "/dev/y", "duplex" => true, "crc" => "rmnc"},
          %{"type" => "axudp", "port_mode" => "xk"}
        ]
      })

    [a, b, x] = c.ports
    assert {PortMode.format(a.port_mode), a.duplex} == {"sd", true}
    assert {PortMode.format(b.port_mode), b.kiss_crc} == {"cd", :rmnc}
    assert PortMode.format(x.port_mode) == "x"
    assert [w] = x.warnings
    assert w =~ "unknown letter"
  end

  defp a ||| b, do: Bitwise.bor(a, b)
end
