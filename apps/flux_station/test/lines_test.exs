defmodule FluxStation.LinesTest do
  @moduledoc """
  Which ports share a TNC line and which are left out: cases 11 to 14 of
  `FluxChannel.RadioChannelTest`.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias FluxCore.Config
  alias FluxStation.Lines

  defp plan(ports, extra \\ %{}),
    do: %{"port" => ports} |> Map.merge(extra) |> Config.from_map() |> Lines.plan()

  defp kiss(device, extra \\ %{}),
    do: Map.merge(%{"type" => "serial", "serial" => device}, extra)

  defp sixpack(device, extra \\ %{}),
    do: Map.merge(%{"type" => "6pack", "serial" => device}, extra)

  defp tcp(extra), do: Map.merge(%{"type" => "tcp"}, extra)

  defp ids(ports), do: Enum.map(ports, & &1.id)

  test "a single-radio setup is left as it was" do
    for map <- [%{}, %{"transport" => %{"type" => "6pack", "serial" => "/dev/ttyX"}}] do
      config = Config.from_map(map)
      assert Lines.plan(config) == {config, [], []}
      assert [%{channel: 0}] = Config.ports(config)
    end
  end

  test "11: ports with one serial device and different channels share a line" do
    {config, lines, warnings} =
      plan([
        kiss("/dev/ttyX"),
        kiss("/dev/ttyY", %{"channel" => 1}),
        kiss("/dev/ttyX", %{"channel" => 1})
      ])

    assert warnings == []
    assert [line] = lines
    assert ids(line) == [0, 2]
    assert ids(Config.ports(config)) == [0, 1, 2]
  end

  @tag :unix
  test "11: a symbolic link names the same device" do
    # short, as a serial device name must be
    dir = Path.join("/tmp", "fnl#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "ttyUSB0"), "")
    File.ln_s!("ttyUSB0", Path.join(dir, "tnc"))

    {_, lines, []} =
      plan([
        sixpack(Path.join(dir, "ttyUSB0")),
        sixpack(Path.join(dir, "tnc"), %{"channel" => 1})
      ])

    assert [line] = lines
    assert ids(line) == [0, 1]

    # and the same channel through the link is the same channel
    {config, [], [warning]} =
      plan([sixpack(Path.join(dir, "ttyUSB0")), sixpack(Path.join(dir, "tnc"))])

    assert ids(Config.ports(config)) == [0]
    assert warning =~ "[[port]] 1: channel 0"
  end

  test "11: Windows COM names in any spelling, TCP host names in any case" do
    {_, [line], []} =
      plan([
        kiss("COM3"),
        kiss("com3", %{"channel" => 1}),
        kiss("\\\\.\\COM3", %{"channel" => 2})
      ])

    assert ids(line) == [0, 1, 2]

    {_, lines, []} =
      plan([
        tcp(%{"host" => "tnc.local"}),
        tcp(%{"host" => "TNC.local", "channel" => 1}),
        tcp(%{"host" => "tnc.local", "port" => 8002, "channel" => 1})
      ])

    assert [line] = lines
    assert ids(line) == [0, 1]
  end

  @tag :unix
  test "11: a device name with and without /dev/ is one device" do
    # not plugged in: the serial driver opens /dev/<name> for a bare name
    for {first, second} <- [
          {"ttyFNX0", "/dev/ttyFNX0"},
          {"/dev/ttyFNX0", "ttyFNX0"},
          {"ttyFNX0", "/dev//ttyFNX0"}
        ] do
      {_, lines, warnings} = plan([kiss(first), kiss(second, %{"channel" => 1})])
      assert warnings == [], "#{first} / #{second}"
      assert [line] = lines, "#{first} / #{second}"
      assert ids(line) == [0, 1]

      # and the same channel under the other name is the same channel
      {config, [], [warning]} = plan([sixpack(first), sixpack(second)])
      assert ids(Config.ports(config)) == [0]
      assert warning =~ "[[port]] 1: channel 0"
    end

    # /dev/null exists everywhere: the name is followed like any path
    {_, [line], []} = plan([kiss("null"), kiss("/dev/null", %{"channel" => 1})])
    assert ids(line) == [0, 1]
  end

  @tag :unix
  test "11: Linux and macOS device names differ by case" do
    {config, lines, warnings} = plan([kiss("/dev/ttyFNX0"), kiss("/dev/ttyfnx0")])
    assert {lines, warnings} == {[], []}
    assert ids(Config.ports(config)) == [0, 1]
  end

  test "11: localhost and 127.0.0.1 are one TCP host" do
    {_, lines, warnings} =
      plan([
        tcp(%{"host" => "127.0.0.1"}),
        tcp(%{"host" => "LocalHost", "channel" => 1})
      ])

    assert warnings == []
    assert [line] = lines
    assert ids(line) == [0, 1]
  end

  test "12: the same channel twice on a line: the later port is skipped" do
    extra = %{
      "node" => %{"call" => "N0NOD"},
      "route" => [%{"dest" => "N0FAR-1", "port" => 1}, %{"dest" => "N0OK", "port" => 0}]
    }

    {config, lines, warnings} =
      plan(
        [
          kiss("/dev/ttyX", %{"neighbors" => ["N0AAA"]}),
          kiss("/dev/ttyX", %{"neighbors" => ["N0BBB"]})
        ],
        extra
      )

    assert lines == []
    assert ids(Config.ports(config)) == [0]
    assert config.node_neighbors == ["N0AAA"]
    assert Enum.map(config.routes, & &1.call) == ["N0OK"]

    assert [port, route] = warnings
    assert port =~ "[[port]] 1: channel 0 of /dev/ttyX is already [[port]] 0's"
    assert route =~ "N0FAR-1" and route =~ "port 1 is skipped"
  end

  test "13: another type, speed or CRC on one line: the later port is skipped" do
    one = %{"channel" => 1}

    # the setting that differs, the first port's value, the later port's
    for {first, second, {setting, used, other}} <- [
          {kiss("/dev/ttyX"), sixpack("/dev/ttyX", one), {"type", "\"serial\"", "\"6pack\""}},
          {kiss("/dev/ttyX"), kiss("/dev/ttyX", Map.put(one, "speed", 19_200)),
           {"speed", "9600", "19200"}},
          {sixpack("/dev/ttyX"), sixpack("/dev/ttyX", Map.put(one, "speed", 19_200)),
           {"speed", "9600", "19200"}},
          {kiss("/dev/ttyX"), kiss("/dev/ttyX", Map.put(one, "crc", "smack")),
           {"crc", "\"none\"", "\"smack\""}},
          {tcp(%{}), tcp(Map.put(one, "crc", "smack")), {"crc", "\"none\"", "\"smack\""}}
        ] do
      {config, [], [warning]} = plan([first, second])
      assert ids(Config.ports(config)) == [0]
      assert warning =~ "[[port]] 1:"
      assert warning =~ "shared with [[port]] 0, and their #{setting} differs"
      assert warning =~ "[[port]] 1 has #{other}"
      assert warning =~ "[[port]] 0, which comes first and is used, has #{used}"
      assert warning =~ "correct whichever is wrong"
    end

    # the radios' own settings may differ
    {_, [line], []} =
      plan([
        sixpack("/dev/ttyX", %{"baud" => 1200, "txd" => 30}),
        sixpack("/dev/ttyX", %{"baud" => 9600, "channel" => 1, "duplex" => true})
      ])

    assert ids(line) == [0, 1]
  end

  test "14: a channel the type or CRC cannot express: the port is skipped" do
    for port <- [
          tcp(%{"channel" => 16}),
          tcp(%{"channel" => -1}),
          tcp(%{"channel" => "1"}),
          kiss("/dev/ttyX", %{"channel" => 16}),
          sixpack("/dev/ttyX", %{"channel" => 8}),
          tcp(%{"channel" => 8, "crc" => "smack"}),
          tcp(%{"channel" => 1, "crc" => "rmnc"}),
          tcp(%{"channel" => 1, "port_mode" => "c"})
        ] do
      {config, [], [warning]} = plan([tcp(%{"port" => 1}), port])
      assert ids(Config.ports(config)) == [0], inspect(port)
      assert warning =~ "[[port]] 1: channel"
    end

    for port <- [
          tcp(%{"channel" => 15}),
          sixpack("/dev/ttyX", %{"channel" => 7}),
          tcp(%{"channel" => 7, "crc" => "smack"}),
          tcp(%{"channel" => 0, "crc" => "rmnc"}),
          # no radio channels there: the key means nothing
          %{"type" => "axudp", "port" => 0, "channel" => 99}
        ] do
      {config, [], []} = plan([port])
      assert ids(Config.ports(config)) == [0], inspect(port)
    end
  end

  test "19: a port of unknown type is skipped, not taken for another type" do
    extra = %{"route" => [%{"dest" => "N0FAR-1", "port" => 1}]}

    {config, lines, warnings} =
      plan([kiss("/dev/ttyX"), %{"type" => "6pak", "serial" => "/dev/ttyX"}], extra)

    assert lines == []
    assert ids(Config.ports(config)) == [0]
    assert config.routes == []
    assert [port, route] = warnings
    assert port =~ "[[port]] 1: unknown type \"6pak\""
    assert port =~ "6pack"
    assert route =~ "port 1 is skipped"

    # any case of a known type is that type: it shares the line
    {_, [line], []} =
      plan([sixpack("/dev/ttyX"), %{"type" => "6PACK", "serial" => "/dev/ttyX", "channel" => 1}])

    assert ids(line) == [0, 1]

    log =
      capture_log(fn ->
        config = Config.from_map(%{"transport" => %{"type" => "kiss", "serial" => "COM1"}})
        start_supervised!({FluxStation, config})
      end)

    assert log =~ "[[port]] 0: unknown type \"kiss\""
    assert log =~ "no usable [[port]]"
    refute Process.whereis(FluxStation.channel_name(0))
  end

  defp server do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, number} = :inet.port(listen)
    number
  end

  test "12, 14: the station runs with the ports that can be used" do
    number = server()

    config =
      Config.from_map(%{
        "port" => [
          tcp(%{"port" => number}),
          tcp(%{"port" => number}),
          tcp(%{"port" => number, "channel" => 20}),
          tcp(%{"port" => number, "channel" => 1})
        ]
      })

    log = capture_log(fn -> start_supervised!({FluxStation, config}) end)
    assert log =~ "[[port]] 1: channel 0"
    assert log =~ "[[port]] 2: channel 20"

    assert Process.whereis(FluxStation.channel_name(0))
    assert Process.whereis(FluxStation.channel_name(3))
    refute Process.whereis(FluxStation.channel_name(1))
    refute Process.whereis(FluxStation.channel_name(2))
    assert Process.whereis(FluxStation.Line0)
  end

  test "6PACK TX delay: unset is 25 at every bit rate, a set one stays, 0 too" do
    device = "/dev/tty.fluxnet-none"

    config =
      Config.from_map(%{
        "port" => [
          sixpack(device, %{"baud" => 1200}),
          sixpack(device, %{"baud" => 9600, "channel" => 1}),
          sixpack(device, %{"baud" => 9600, "channel" => 2, "txd" => 0}),
          sixpack(device <> "-2", %{"baud" => 4800})
        ]
      })

    capture_log(fn -> start_supervised!({FluxStation, config}) end)

    assert Enum.map(0..3, &:sys.get_state(FluxStation.channel_name(&1)).txd) ==
             [25, 25, 0, 25]
  end

  test "14: with no usable port the station still starts" do
    config =
      Config.from_map(%{
        "node" => %{"call" => "N0NOD"},
        "transport" => %{"type" => "tcp", "channel" => 16}
      })

    log = capture_log(fn -> start_supervised!({FluxStation, config}) end)
    assert log =~ "[[port]] 0: channel 16"
    assert log =~ "no usable [[port]]"
    assert Process.whereis(FluxStation)
    refute Process.whereis(FluxStation.channel_name(0))
    refute Process.whereis(FluxStation.router())
  end

  test "the link CRC is read in any case" do
    for {written, crc} <- [{"SMACK", :smack}, {"Rmnc", :rmnc}, {"None", :none}] do
      {config, _, warnings} = plan([kiss("/dev/ttyX", %{"crc" => written})])
      assert warnings == []
      assert [%{kiss_crc: ^crc}] = Config.ports(config)
    end

    assert Config.from_map(%{"transport" => %{"crc" => "SMACK"}}).kiss_crc == :smack
  end

  test "an unknown link CRC: the port is skipped, not run without a CRC" do
    {config, _, warnings} =
      plan([
        kiss("/dev/ttyX", %{"crc" => "smak"}),
        tcp(%{"crc" => true, "port_mode" => "c"}),
        kiss("/dev/ttyY")
      ])

    assert [a, b] = warnings
    assert a =~ "[[port]] 0: unknown crc \"smak\" (known: none, rmnc, smack); port skipped"
    assert b =~ "[[port]] 1: unknown crc true"
    assert ids(Config.ports(config)) == [2]

    # no KISS line there: the key does not matter
    {_, _, []} = plan([%{"type" => "axudp", "port" => 0, "crc" => "smak"}])

    {_, _, [warning]} =
      Lines.plan(Config.from_map(%{"transport" => %{"type" => "tcp", "crc" => "crc16"}}))

    assert warning =~ "unknown crc \"crc16\""
  end

  test "a serial or 6PACK port without a serial device is skipped with a warning" do
    {config, _, warnings} =
      plan([
        %{"type" => "serial"},
        %{"type" => "6pack", "serial" => ""},
        tcp(%{})
      ])

    assert [a, b] = warnings
    assert a =~ ~s([[port]] 0: type "serial" needs serial = "<device>"; port skipped)
    assert b =~ ~s([[port]] 1: type "6pack" needs serial = "<device>")
    assert ids(Config.ports(config)) == [2]

    {config, _, [_]} = Lines.plan(Config.from_map(%{"transport" => %{"type" => "serial"}}))
    assert Config.ports(config) == []
  end
end
