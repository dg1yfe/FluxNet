defmodule FluxStation.AddOnE2ETest do
  @moduledoc """
  A whole station with add-ons that fail: fake helper programs (shell scripts,
  so not on Windows) that end at once, with access denied or later on, and a
  TCP port in use. The station, its port and its node keep running.
  """
  # async: false: environment variables and the station's registered names
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.Config

  @moduletag :tmp_dir
  # exit status flux_flexapi gives for "access denied"
  @denied 77

  setup %{tmp_dir: dir} do
    env = ~w(FLUXNET_CONFIG FLUXNET_PTY)
    old = Map.new(env, &{&1, System.get_env(&1)})
    System.put_env("FLUXNET_CONFIG", Path.join(dir, "station.toml"))
    Application.put_env(:flux_core, :add_on, first_ms: 20, max_ms: 200)

    on_exit(fn ->
      Application.delete_env(:flux_core, :add_on)

      for {k, v} <- old,
          do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    # the other end of the station's AXUDP port
    {:ok, radio} = :gen_udp.open(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, udp} = :inet.port(radio)
    %{radio: radio, udp: udp, warnings: Path.join(dir, "last-error.txt")}
  end

  # A helper program that notes each start and then runs `body`.
  defp helper(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\necho start >> \"#{path}.starts\"\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  defp starts(path) do
    case File.read(path <> ".starts") do
      {:ok, text} -> length(String.split(text, "start")) - 1
      _ -> 0
    end
  end

  defp station(udp, extra) do
    map =
      Map.merge(
        %{
          "mycall" => "N0CALL-7",
          "node" => %{"call" => "N0CALL"},
          "port" => [%{"type" => "axudp", "port" => 0, "peers" => ["127.0.0.1:#{udp}"]}]
        },
        extra
      )

    sup = start_supervised!({FluxStation, Config.from_map(map)})

    %{
      sup: sup,
      channel: Process.whereis(FluxStation.channel_name(0)),
      router: Process.whereis(FluxStation.Router)
    }
  end

  # Nothing was restarted, and the node still answers a connect on the port.
  defp assert_station_runs(station, radio, from) do
    assert Process.alive?(station.sup)
    assert Process.whereis(FluxStation.channel_name(0)) == station.channel
    assert Process.whereis(FluxStation.Router) == station.router

    sabm = %{Frame.sabm() | src: Address.parse(from), dest: Address.parse("N0CALL")}
    port = FluxChannel.AXUDP.port(station.channel)
    bytes = FluxNative.fcs_append(Frame.encode(sabm))
    :ok = :gen_udp.send(radio, {127, 0, 0, 1}, port, bytes)
    assert_ua(radio, from)
  end

  defp assert_ua(radio, to) do
    assert {:ok, {_, _, bytes}} = :gen_udp.recv(radio, 0, 2_000)
    {:ok, frame} = Frame.decode(binary_part(bytes, 0, byte_size(bytes) - 2))

    if frame.type == :ua and Address.to_string(frame.dest) == to,
      do: :ok,
      else: assert_ua(radio, to)
  end

  defp eventually(fun, tries \\ 500) do
    cond do
      fun.() -> true
      tries == 0 -> flunk("did not happen")
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  defp count(text, part), do: length(String.split(text, part)) - 1

  defp flexapi(exe, profile), do: %{"flexapi" => %{"executable" => exe, "profile" => profile}}

  describe "fake helper programs" do
    @describetag :unix

    test "FlexNet API refused access at once: the station runs, one warning with the remedy",
         %{tmp_dir: dir, radio: radio, udp: udp, warnings: warnings} do
      exe = helper(dir, "flux_flexapi", "exit #{@denied}")

      log =
        capture_log(fn ->
          station = station(udp, flexapi(exe, "nt"))
          # far more failures than a supervisor would put up with
          eventually(fn -> starts(exe) >= 8 end)
          assert_station_runs(station, radio, "N0TST-1")

          # and no tight loop: one start in 200 ms at most, by now
          before = starts(exe)
          Process.sleep(1_000)
          assert starts(exe) - before <= 6
          assert_station_runs(station, radio, "N0TST-2")
          stop_supervised!(FluxStation)
        end)

      assert count(log, "(for FlexNet programs) is not available") == 1
      assert log =~ "Windows denied access"
      assert log =~ ~s(profile = "legacy")
      assert log =~ "as administrator"
      assert log =~ "Windows service"

      text = File.read!(warnings)
      assert text =~ "FluxNet is running, with a warning."
      refute text =~ "did not start"
      assert count(text, "is not available") == 1
      assert text =~ ~s(profile = "legacy")
    end

    test "FlexNet API ending later in operation: the station runs, one warning",
         %{tmp_dir: dir, radio: radio, udp: udp, warnings: warnings} do
      exe = helper(dir, "flux_flexapi", "sleep 0.3\nexit 3")

      log =
        capture_log(fn ->
          station = station(udp, flexapi(exe, "legacy"))
          refute File.exists?(warnings)
          eventually(fn -> starts(exe) >= 5 end)
          assert_station_runs(station, radio, "N0TST-1")
          stop_supervised!(FluxStation)
        end)

      assert count(log, "(for FlexNet programs) is not available") == 1
      assert log =~ "flux_flexapi ended (3)"
      assert count(File.read!(warnings), "is not available") == 1
    end

    test "flux_tun ending: the IP gateway stays, its helper is started again",
         %{tmp_dir: dir, radio: radio, udp: udp, warnings: warnings} do
      exe = helper(dir, "flux_tun", "sleep 0.2\nexit 3")

      log =
        capture_log(fn ->
          station = station(udp, %{"ip" => %{"address" => "44.0.0.1", "executable" => exe}})
          gateway = Process.whereis(FluxStation.IP)
          eventually(fn -> starts(exe) >= 4 end)
          assert Process.whereis(FluxStation.IP) == gateway
          assert_station_runs(station, radio, "N0TST-1")
          stop_supervised!(FluxStation)
        end)

      assert count(log, "the host side of IP over AX.25 is not available") == 1
      assert count(File.read!(warnings), "is not available") == 1
    end

    test "flux_tun refused the device: the station says why and asks again",
         %{tmp_dir: dir, udp: udp, warnings: warnings} do
      # STATE refused "denied" for every message it is sent (CONFIG)
      exe =
        helper(dir, "flux_tun", """
        while dd bs=1 count=4 of="$0.len" 2>/dev/null && [ -s "$0.len" ]; do
          n=$(od -An -tu1 "$0.len" | awk 'NR==1{print $1*16777216+$2*65536+$3*256+$4}')
          dd bs=1 count="$n" of=/dev/null 2>/dev/null
          echo asked >> "$0.asked"
          printf '\\000\\000\\000\\010\\202\\002denied'
        done
        """)

      log =
        capture_log(fn ->
          station(udp, %{"ip" => %{"address" => "44.0.0.1", "executable" => exe}})

          eventually(fn ->
            case File.read(exe <> ".asked") do
              {:ok, text} -> count(text, "asked") >= 3
              _ -> false
            end
          end)

          assert %{tun: :refused} = FluxChannel.IP.Gateway.info(FluxStation.IP)
          assert starts(exe) == 1
          stop_supervised!(FluxStation)
        end)

      assert count(log, "the host side of IP over AX.25 is not available: denied") == 1
      assert File.read!(warnings) =~ "denied"
    end

    test "flux_as296 ending: the port stays registered and down, the others run",
         %{tmp_dir: dir, radio: radio, udp: udp, warnings: warnings} do
      exe = helper(dir, "flux_as296", "exit 3")

      log =
        capture_log(fn ->
          station =
            station(udp, %{
              "port" => [
                %{"type" => "axudp", "port" => 0, "peers" => ["127.0.0.1:#{udp}"]},
                %{"type" => "as296", "executable" => exe}
              ]
            })

          modem = Process.whereis(FluxStation.channel_name(1))
          eventually(fn -> starts(exe) >= 6 end)
          assert Process.whereis(FluxStation.channel_name(1)) == modem
          assert %{device: :down} = FluxChannel.AS296.info(modem)
          # a frame for the port waits; nothing breaks
          FluxChannel.AS296.send_frame(modem, Frame.encode(frame()))
          FluxChannel.AS296.set_txd(modem, 1, 2, 3)
          assert %{queued: 1} = FluxChannel.AS296.info(modem)
          assert_station_runs(station, radio, "N0TST-1")
          stop_supervised!(FluxStation)
        end)

      assert count(log, "the AS296 modem port is not available") == 1
      assert count(File.read!(warnings), "is not available") == 1
    end

    test "a pty helper that is killed is named in plain words",
         %{tmp_dir: dir, radio: radio, udp: udp, warnings: warnings} do
      exe = helper(dir, "flux_pty", "kill -9 $$")
      System.put_env("FLUXNET_PTY", exe)
      pty = Path.join(dir, "tnc0")

      log =
        capture_log(fn ->
          station = station(udp, %{"hostmode" => [%{"port" => 0, "pty" => pty}]})
          eventually(fn -> starts(exe) >= 3 end)
          assert_station_runs(station, radio, "N0TST-1")
          stop_supervised!(FluxStation)
        end)

      for text <- [log, File.read!(warnings)] do
        assert text =~ "flux_pty ended with exit status 137"
        refute text =~ "sidecar_exit"
      end
    end

    test "flux_as296 that runs again: its warning is gone, one log line says so",
         %{tmp_dir: dir, udp: udp, warnings: warnings} do
      Application.put_env(:flux_core, :add_on, first_ms: 20, max_ms: 100, stable_ms: 200)
      exe = helper(dir, "flux_as296", ~s([ -f "$0.ok" ] || exit 3\nexec cat >/dev/null))

      log =
        capture_log(fn ->
          station(udp, %{
            "port" => [
              %{"type" => "axudp", "port" => 0, "peers" => ["127.0.0.1:#{udp}"]},
              %{"type" => "as296", "executable" => exe}
            ]
          })

          eventually(fn -> File.exists?(warnings) end)
          File.write!(exe <> ".ok", "")
          eventually(fn -> not File.exists?(warnings) end)
          Process.sleep(300)
          stop_supervised!(FluxStation)
        end)

      assert count(log, "the AS296 modem port is available again") == 1
    end

    test "flux_tun that gets the device at last: its warning is gone",
         %{tmp_dir: dir, udp: udp, warnings: warnings} do
      Application.put_env(:flux_core, :add_on, first_ms: 20, max_ms: 100, stable_ms: 200)

      # STATE refused "denied", until "$0.ok" exists: then STATE up
      exe =
        helper(dir, "flux_tun", """
        while dd bs=1 count=4 of="$0.len" 2>/dev/null && [ -s "$0.len" ]; do
          n=$(od -An -tu1 "$0.len" | awk 'NR==1{print $1*16777216+$2*65536+$3*256+$4}')
          dd bs=1 count="$n" of=/dev/null 2>/dev/null
          if [ -f "$0.ok" ]; then
            printf '\\000\\000\\000\\004\\202\\001up'
          else
            printf '\\000\\000\\000\\010\\202\\002denied'
          fi
        done
        """)

      log =
        capture_log(fn ->
          station(udp, %{"ip" => %{"address" => "44.0.0.1", "executable" => exe}})
          eventually(fn -> File.exists?(warnings) end)
          # running, but refused: not recovered however long it runs
          Process.sleep(500)
          assert File.exists?(warnings)
          File.write!(exe <> ".ok", "")
          eventually(fn -> not File.exists?(warnings) end)
          stop_supervised!(FluxStation)
        end)

      assert count(log, "the host side of IP over AX.25 is available again") == 1
    end

    test "a pty that cannot be served: the station runs, one warning",
         %{tmp_dir: dir, radio: radio, udp: udp, warnings: warnings} do
      exe = helper(dir, "flux_pty", "exit 1")
      System.put_env("FLUXNET_PTY", exe)
      pty = Path.join(dir, "tnc0")

      log =
        capture_log(fn ->
          station = station(udp, %{"hostmode" => [%{"port" => 0, "pty" => pty}]})
          eventually(fn -> starts(exe) >= 6 end)
          assert_station_runs(station, radio, "N0TST-1")
          stop_supervised!(FluxStation)
        end)

      assert count(log, "[hostmode] host mode over a pty is not available") == 1
      assert File.read!(warnings) =~ "must not name an existing file"
    end
  end

  test "a host-mode TCP port in use: one warning, and it listens once the port is free",
       %{radio: radio, udp: udp, warnings: warnings} do
    {:ok, other} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, tcp} = :inet.port(other)

    log =
      capture_log(fn ->
        station = station(udp, %{"hostmode" => [%{"port" => 0, "tcp" => tcp}]})
        Process.sleep(500)
        assert_station_runs(station, radio, "N0TST-1")
        :gen_tcp.close(other)

        eventually(fn ->
          case :gen_tcp.connect({127, 0, 0, 1}, tcp, [], 100) do
            {:ok, sock} -> :gen_tcp.close(sock) == :ok
            _ -> false
          end
        end)

        stop_supervised!(FluxStation)
      end)

    assert count(log, "[hostmode] host mode over TCP is not available") == 1
    assert File.read!(warnings) =~ "TCP 127.0.0.1:#{tcp} cannot be used"
  end

  defp frame do
    %Frame{type: :ui, command: true, src: Address.parse("N0CALL"), dest: Address.parse("QST")}
  end
end
