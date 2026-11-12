defmodule FluxCore.HostmodeConfigTest do
  use ExUnit.Case, async: true
  alias FluxCore.{Config, HostmodeConfig}

  test "[[hostmode]] entries: defaults, tcp forms, pty, warnings" do
    c =
      Config.from_map(%{
        "mycall" => "N0CALL",
        "hostmode" => [
          %{"tcp" => 8100},
          %{
            "port" => 1,
            "tcp" => "0.0.0.0:8101",
            "pty" => "~/.fluxnet/tnc1",
            "channels" => 4,
            "mycall" => "N0CALL-2"
          },
          %{"port" => 2},
          %{"tcp" => "nonsense", "pty" => "/tmp/tnc", "channels" => 0}
        ]
      })

    assert [a, b, none, bad] = c.hostmode

    assert %HostmodeConfig{port: 0, tcp: {{127, 0, 0, 1}, 8100}, pty: nil, channels: 10} = a
    assert a.mycall == "N0CALL" and a.warnings == []

    assert %HostmodeConfig{port: 1, tcp: {{0, 0, 0, 0}, 8101}, pty: "~/.fluxnet/tnc1"} = b
    assert {b.channels, b.mycall} == {4, "N0CALL-2"}

    refute HostmodeConfig.usable?(none)
    assert [w] = none.warnings
    assert w =~ "neither tcp nor pty"

    assert HostmodeConfig.usable?(bad)
    assert {bad.tcp, bad.channels} == {nil, 10}
    assert length(bad.warnings) == 2
  end

  test "no [[hostmode]], no entries" do
    assert Config.from_map(%{}).hostmode == []
  end
end
