defmodule FluxCore.FlexNetImportTest do
  use ExUnit.Case, async: true
  alias FluxCore.{Config, FlexNetImport}

  # Decoded FlexNet registry channels, as read_registry/1 yields them (a captured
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
          "TxDelays" => <<30, 25>>,
          "Baudrates" => <<12, 0, 96, 0>>
        }
      },
      # KISS with Mode bit 0x2 set -> RMNC KISS-CRC (verified: kiss.dll Mode & 0x2)
      %{
        channel: 1,
        values: %{"DLL" => "KISS.DLL", "Port" => "COM3", "Baudrate" => 9600, "Mode" => 2}
      },
      %{
        channel: 2,
        values: %{
          "DLL" => "axip.dll",
          # axip: `Port` is a 2-byte big-endian bind port (93), NOT a COM string.
          "Port" => <<0, 93>>,
          "Channels" => 2,
          # two parallel arrays: 44.0.0.1 and 10.0.0.5 ...
          "Destinations" => <<44, 0, 0, 1, 10, 0, 0, 5>>,
          # ... on ports 93 and 10093 (0x276D), both big-endian.
          "Destination Ports" => <<0, 93, 0x27, 0x6D>>
        }
      },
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
    # KISS -> serial, Mode & 0x2 -> RMNC KISS-CRC
    assert toml =~ ~s(type = "serial")
    assert toml =~ ~s(serial = "COM3")
    assert toml =~ "speed = 9600"
    assert toml =~ ~s(crc = "rmnc")
    # axip -> axudp, with the bind port and the parallel peer arrays decoded
    assert toml =~ ~s(type = "axudp")
    assert toml =~ "port = 93"
    assert toml =~ ~s(peers = ["44.0.0.1:93", "10.0.0.5:10093"])
    # unmapped drivers become review comments (nothing silently dropped)
    assert toml =~ "PR430"
    assert toml =~ "node/digipeater"
    assert toml =~ ~s(mycall = "N0CALL-1")
  end

  test "as296.dll maps 1:1, with the DLL's defaults and clamps" do
    chans = [
      %{
        channel: 0,
        values: %{
          "DLL" => "AS296.DLL",
          "Mode" => 4,
          "TxD9600" => 10,
          "TxD4800" => 300,
          "TxD1200" => 30
        }
      },
      # nothing stored: the DLL's defaults; Mode out of range -> 0
      %{channel: 1, values: %{"DLL" => "as296.dll", "Mode" => 9}}
    ]

    {:ok, map} = Toml.decode(FlexNetImport.to_toml(chans))
    [a, b] = Config.from_map(map).ports
    assert a.transport == :as296
    # TxD4800 > 255 falls back to 12, as as296.dll does (its clamp uses the 9600 default)
    assert %{mode: 4, txd9600: 10, txd4800: 12, txd1200: 30} = a.as296
    assert %{mode: 0, txd9600: 12, txd4800: 16, txd1200: 25} = b.as296
  end

  test "a 6PACK channel without an HF rate (Baudrates missing or 0) is disabled, as in FlexNet" do
    for v <- [%{}, %{"Baudrates" => <<0, 0>>}] do
      chans = [%{channel: 4, values: Map.merge(%{"DLL" => "6PACK.DLL", "Port" => "COM1"}, v)}]
      toml = FlexNetImport.to_toml(chans)
      refute toml =~ ~s(type = "sixpack")
      assert toml =~ "channel 4: 6PACK with no HF bit rate"
    end
  end

  test "6PACK Baudrates and Modes (u16 per channel) become baud and duplex" do
    chans = [
      %{
        channel: 0,
        values: %{
          "DLL" => "6PACK.DLL",
          "Port" => "COM1",
          "Baudrates" => <<96, 0, 12, 0>>,
          "Modes" => <<0x80, 0, 0, 0>>
        }
      }
    ]

    {:ok, map} = Toml.decode(FlexNetImport.to_toml(chans))
    [p] = Config.from_map(map).ports
    assert p.baud == 9600 and p.duplex == true
  end

  test "6PACK TX delay: a stored value is kept, a missing one is left to the bit rate" do
    imported = fn extra ->
      values = Map.merge(%{"DLL" => "6PACK.DLL", "Port" => "COM1"}, extra)
      toml = FlexNetImport.to_toml([%{channel: 0, values: values}])
      {:ok, map} = Toml.decode(toml)
      [port] = Config.from_map(map).ports
      {toml, port}
    end

    rate = %{"Baudrates" => <<96, 0>>}

    for {stored, txd} <- [{<<30>>, 30}, {<<0>>, 0}, {<<25, 30>>, 25}] do
      {toml, port} = imported.(Map.put(rate, "TxDelays", stored))
      assert toml =~ "txd = #{txd}"
      assert port.txd == txd
    end

    for extra <- [rate, Map.put(rate, "TxDelays", <<>>)] do
      {toml, port} = imported.(extra)
      refute toml =~ "txd ="
      assert port.txd == nil and port.baud == 9600
    end
  end

  test "the emitted TOML is valid FluxNet config (round-trips through Config)" do
    {:ok, map} = Toml.decode(FlexNetImport.to_toml(sample()))
    config = Config.from_map(map)

    # three mappable ports (6PACK ch0, KISS ch1, axip ch2); ids preserved, in order
    assert Enum.map(config.ports, & &1.id) == [0, 1, 2]
    assert Enum.map(config.ports, & &1.transport) == [:sixpack, :serial, :axudp]

    p0 = Enum.find(config.ports, &(&1.id == 0))
    assert p0.serial == "COM1" and p0.speed == 19_200 and p0.txd == 30

    # KISS Mode & 0x2 -> :rmnc survives the round-trip
    p1 = Enum.find(config.ports, &(&1.id == 1))
    assert p1.transport == :serial and p1.kiss_crc == :rmnc

    # the axip peers survive the round-trip as {host, port} tuples FluxNet AXUDP uses
    p2 = Enum.find(config.ports, &(&1.id == 2))
    assert p2.port == 93
    assert p2.peers == [{~c"44.0.0.1", 93}, {~c"10.0.0.5", 10_093}]
  end

  test "registry read is Windows-only (without an injected reader)" do
    if match?({:win32, _}, :os.type()) do
      # On Windows this reads the real registry (possibly empty) — must not crash.
      assert match?({:ok, %{channels: _}}, FlexNetImport.read_registry()) or
               match?({:error, _}, FlexNetImport.read_registry())
    else
      assert {:error, :not_windows} = FlexNetImport.read_registry()
      assert {:error, :not_windows} = FlexNetImport.run()
    end
  end

  describe "registry path selection (32-bit WOW6432Node view vs native)" do
    @vstore "HKCU\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32"
    @wow "HKLM\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32"
    @native "HKLM\\SOFTWARE\\FlexNet\\Drv32"
    @vstore_native "HKCU\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\FlexNet\\Drv32"

    # A fake :win32reg reader: `by_path` maps a display path to its read result;
    # unlisted paths read as empty (no FlexNet key there).
    defp reader(by_path) do
      keys = Map.new(FlexNetImport.registry_paths(), fn {label, key} -> {key, label} end)
      fn key -> Map.get(by_path, Map.fetch!(keys, key), {:ok, []}) end
    end

    defp kiss(n), do: %{channel: n, values: %{"DLL" => "KISS.DLL", "Port" => "COM#{n + 1}"}}

    test "searches the VirtualStore, WOW6432Node, native, native VirtualStore, with the exact keys" do
      assert [
               {@vstore, vs_key},
               {@wow, wow_key},
               {@native, native_key},
               {@vstore_native, vsn_key}
             ] =
               FlexNetImport.registry_paths()

      assert vs_key ==
               ~c"\\hkcu\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32"

      assert wow_key == ~c"\\hklm\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32"
      assert native_key == ~c"\\hklm\\SOFTWARE\\FlexNet\\Drv32"

      assert vsn_key ==
               ~c"\\hkcu\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\FlexNet\\Drv32"

      me = self()

      FlexNetImport.read_registry(
        reader: fn key ->
          send(me, {:read, key})
          {:ok, []}
        end
      )

      # read in preference order, once each
      assert [^vs_key, ^wow_key, ^native_key, ^vsn_key] =
               for(_ <- 1..4, do: receive(do: ({:read, k} -> k), after: (0 -> :missing)))

      refute_received {:read, _}
    end

    # Measured with the original FlexNet/32: a non-elevated FLEXCTL wrote its
    # AXIP channel only to the VirtualStore. These are the measured values.
    test "the measured non-elevated config in the VirtualStore is imported (axip)" do
      measured = %{
        channel: 0,
        values: %{
          "DLL" => "C:\\FlexNet\\AXIP.DLL",
          "Channels" => 1,
          "Port" => <<0x00, 0x5D>>,
          "Destinations" => <<0x7F, 0x00, 0x00, 0x01>>,
          "Destination Ports" => <<0x27, 0x6E>>,
          "Modes" => <<0x00, 0x00>>
        }
      }

      r = reader(%{@vstore => {:ok, [measured]}, @wow => {:ok, [kiss(1)]}})

      assert {:ok, %{channels: [^measured], source: @vstore, also_found: [@wow]}} =
               FlexNetImport.read_registry(reader: r)

      assert {:ok, toml, @vstore} = FlexNetImport.run(reader: r)
      {:ok, cfg} = Toml.decode(toml)

      assert [%{"id" => 0, "type" => "axudp", "port" => 93, "peers" => ["127.0.0.1:10094"]}] =
               cfg["port"]
    end

    test "keys only under WOW6432Node are imported (an elevated 32-bit FLEXCTL)" do
      r = reader(%{@wow => {:ok, [kiss(0)]}})

      assert {:ok, %{channels: [%{channel: 0}], source: @wow, also_found: []}} =
               FlexNetImport.read_registry(reader: r)
    end

    test "keys only under the native path are imported (32-bit Windows, 64-bit regedit)" do
      r = reader(%{@native => {:ok, [kiss(1)]}})

      assert {:ok, %{channels: [%{channel: 1}], source: @native}} =
               FlexNetImport.read_registry(reader: r)
    end

    test "both have channels: WOW6432Node wins, the native path is reported" do
      r = reader(%{@wow => {:ok, [kiss(0)]}, @native => {:ok, [kiss(1), kiss(2)]}})

      assert {:ok, %{channels: [%{channel: 0}], source: @wow, also_found: [@native]}} =
               FlexNetImport.read_registry(reader: r)
    end

    test "neither has channels: empty, no source; run/1 reports :no_flexnet" do
      r = reader(%{})
      assert {:ok, %{channels: [], source: nil}} = FlexNetImport.read_registry(reader: r)
      assert {:error, :no_flexnet} = FlexNetImport.run(reader: r)
    end

    test "a read error on one path does not hide channels on the other" do
      r = reader(%{@wow => {:error, {:registry, :boom}}, @native => {:ok, [kiss(0)]}})
      assert {:ok, %{source: @native}} = FlexNetImport.read_registry(reader: r)
    end

    test "a read error is surfaced when no path has channels" do
      r = reader(%{@wow => {:error, {:registry, :boom}}})
      assert {:error, {:registry, :boom}} = FlexNetImport.read_registry(reader: r)
    end

    test "run/1 names the source path in the TOML header" do
      r = reader(%{@wow => {:ok, [kiss(0)]}})
      assert {:ok, toml, @wow} = FlexNetImport.run(reader: r)
      assert toml =~ "# (#{@wow})."
      assert {:ok, _} = Toml.decode(toml)
    end

    @tag :tmp_dir
    test "cli_import/2 reports the path it read and writes the file", %{tmp_dir: dir} do
      path = Path.join(dir, "station.toml")
      r = reader(%{@wow => {:ok, [kiss(0)]}, @native => {:ok, [kiss(1)]}})

      out = ExUnit.CaptureIO.capture_io(fn -> FlexNetImport.cli_import(path, reader: r) end)
      assert out =~ "Imported FlexNet config from #{@wow} -> #{path}"
      assert out =~ "Note: #{@native} also has FlexNet channels; not imported."
      assert File.read!(path) =~ "# (#{@wow})."

      # never overwrites an existing station.toml
      again = ExUnit.CaptureIO.capture_io(fn -> FlexNetImport.cli_import(path, reader: r) end)
      assert again =~ "already exists"
    end

    test "default_path/1: FLUXNET_IMPORT_TARGET, then FLUXNET_CONFIG, then ./station.toml" do
      assert FlexNetImport.default_path(%{
               "FLUXNET_IMPORT_TARGET" => "/t/import.toml",
               "FLUXNET_CONFIG" => "/t/station.toml"
             }) == "/t/import.toml"

      assert FlexNetImport.default_path(%{"FLUXNET_CONFIG" => "/t/station.toml"}) ==
               "/t/station.toml"

      assert FlexNetImport.default_path(%{}) == Path.join(File.cwd!(), "station.toml")
    end

    @tag :tmp_dir
    test "cli_import/2 writes an explicit target that does not exist yet", %{tmp_dir: dir} do
      # the installer's case: the target is the not-yet-created station.toml
      path = Path.join([dir, "FluxNet", "station.toml"])
      File.mkdir_p!(Path.dirname(path))
      refute File.exists?(path)
      r = reader(%{@wow => {:ok, [kiss(0)]}})

      ExUnit.CaptureIO.capture_io(fn -> FlexNetImport.cli_import(path, reader: r) end)
      assert {:ok, %FluxCore.Config{}} = FluxCore.Config.load(path)
    end

    @tag :tmp_dir
    test "cli_import/2 lists every searched path when nothing is found", %{tmp_dir: dir} do
      path = Path.join(dir, "station.toml")

      out =
        ExUnit.CaptureIO.capture_io(fn -> FlexNetImport.cli_import(path, reader: reader(%{})) end)

      assert out =~
               "No FlexNet config in the registry (checked #{@vstore}, #{@wow}, #{@native}, #{@vstore_native})"

      refute File.exists?(path)
    end
  end
end
