defmodule FluxCore.FlexNetImportTest do
  use ExUnit.Case, async: true
  alias FluxCore.{Config, FlexNetImport}

  # Decoded FlexNet registry channels, as read_registry/0 yields them (a captured
  # HKLM\Software\FlexNet\Drv32 export): a 6PACK ring, a KISS TNC, an AXUDP link,
  # a soundcard modem, and the node channel.
  defp sample do
    [
      %{
        channel: 0,
        values: %{
          "DLL" => "C:\\FlexNet\\6PACK.DLL",
          "Port" => "COM1",
          "COM Baudrate" => 19_200,
          "Channels" => 2,
          "TxDelays" => <<30, 25>>
        }
      },
      %{channel: 1, values: %{"DLL" => "KISS.DLL", "Port" => "COM3", "Baudrate" => 9600}},
      %{channel: 2, values: %{"DLL" => "axip.dll"}},
      %{channel: 3, values: %{"DLL" => "PR430.DLL"}},
      %{channel: 15, values: %{"DLL" => "flxnod32.dll"}}
    ]
  end

  test "maps each FlexNet channel to a [[port]] with translated params" do
    toml = FlexNetImport.to_toml(sample())

    # 6PACK -> sixpack (Port->serial, COM Baudrate->speed, TxDelays[0]->txd)
    assert toml =~ ~s(type = "sixpack")
    assert toml =~ ~s(serial = "COM1")
    assert toml =~ "speed = 19200"
    assert toml =~ "txd = 30"
    # KISS -> serial
    assert toml =~ ~s(type = "serial")
    assert toml =~ ~s(serial = "COM3")
    assert toml =~ "speed = 9600"
    # axip -> axudp
    assert toml =~ ~s(type = "axudp")
    # unmapped drivers become review comments (nothing silently dropped)
    assert toml =~ "PR430"
    assert toml =~ "node/digipeater"
    assert toml =~ ~s(mycall = "N0CALL-1")
  end

  test "the emitted TOML is valid FluxNet config (round-trips through Config)" do
    {:ok, map} = Toml.decode(FlexNetImport.to_toml(sample()))
    config = Config.from_map(map)

    # three mappable ports (6PACK ch0, KISS ch1, axip ch2); ids preserved, in order
    assert Enum.map(config.ports, & &1.id) == [0, 1, 2]
    assert Enum.map(config.ports, & &1.transport) == [:sixpack, :serial, :axudp]

    p0 = Enum.find(config.ports, &(&1.id == 0))
    assert p0.serial == "COM1" and p0.speed == 19_200 and p0.txd == 30
  end

  test "registry read is Windows-only" do
    if match?({:win32, _}, :os.type()) do
      # On Windows this reads the real registry (possibly empty) — must not crash.
      assert match?({:ok, _}, FlexNetImport.read_registry()) or
               match?({:error, _}, FlexNetImport.read_registry())
    else
      assert {:error, :not_windows} = FlexNetImport.read_registry()
      assert {:error, :not_windows} = FlexNetImport.run()
    end
  end
end
