defmodule FluxClient.CLITest do
  use ExUnit.Case, async: true
  alias FluxClient.CLI
  alias FluxCore.AX25.{Address, Frame}

  describe "interpret/1" do
    test "commands (long and short forms)" do
      assert CLI.interpret("/connect") == :connect
      assert CLI.interpret("/c") == :connect
      assert CLI.interpret("/disconnect") == :disconnect
      assert CLI.interpret("/d") == :disconnect
      assert CLI.interpret("/quit") == :quit
      assert CLI.interpret("/q") == :quit
      assert CLI.interpret("/monitor") == :monitor
      assert CLI.interpret("/help") == :help
      assert CLI.interpret("/?") == :help
    end

    test "unknown command falls back to help" do
      assert CLI.interpret("/frobnicate") == :help
    end

    test "blank line is ignored" do
      assert CLI.interpret("") == :ignore
    end

    test "plain text is data" do
      assert CLI.interpret("hello world") == {:data, "hello world"}
      # a leading space means it is not a command
      assert CLI.interpret(" /notacommand") == {:data, " /notacommand"}
    end

    test "beacon carries its text (case preserved)" do
      assert CLI.interpret("/beacon Hello de N0CALL") == {:beacon, "Hello de N0CALL"}
      assert CLI.interpret("/b QST QST") == {:beacon, "QST QST"}
    end
  end

  describe "parse/1 defaults" do
    test "TCP defaults to Direwolf's 127.0.0.1:8001" do
      cfg = CLI.parse(mycall: "N0CALL-1", call: "DB0ABC")
      assert cfg.host == "127.0.0.1"
      assert cfg.port == 8001
      assert cfg.mycall == "N0CALL-1"
      assert cfg.call == "DB0ABC"
      assert cfg.monitor == false
    end

    test "serial options carry through" do
      cfg = CLI.parse(serial: "/dev/ttyUSB0", speed: 19_200, monitor: true)
      assert cfg.serial == "/dev/ttyUSB0"
      assert cfg.speed == 19_200
      assert cfg.monitor == true
    end
  end

  describe "format_monitor/1" do
    test "renders src>dest, type and info" do
      f = %{
        Frame.info(0, 0, "hi")
        | dest: Address.parse("DB0ABC"),
          src: Address.parse("N0CALL-1")
      }

      line = CLI.format_monitor(f)
      assert line =~ "MON N0CALL-1>DB0ABC"
      assert line =~ "[i]"
      assert line =~ ~s("hi")
    end
  end

  describe "beacon_frame/3" do
    test "builds a decodable UI frame" do
      {:ok, f} = CLI.beacon_frame("N0CALL-1", "CQ", "hello world") |> Frame.decode()
      assert f.type == :ui
      assert f.dest.call == "CQ"
      assert f.src.call == "N0CALL" and f.src.ssid == 1
      assert f.info == "hello world"
    end
  end
end
