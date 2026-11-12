defmodule FluxHostmode.PtyTest do
  @moduledoc "Host mode over the flux_pty sidecar (macOS/Linux; skipped if it is not built)."
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}

  @exe Path.expand("../../../sidecar/flux_pty/target/debug/flux_pty", __DIR__)

  @moduletag skip:
               if(
                 match?({:win32, _}, :os.type()) or not File.exists?(@exe) or
                   System.find_executable("perl") == nil,
                 do: "flux_pty sidecar not built (or Windows, or no perl)"
               )

  @tag :tmp_dir
  test "a program opening the symlinked device gets a session", %{tmp_dir: dir} do
    {:ok, bus} = SharedBus.start_link()
    {:ok, g} = BusChannel.start_link(bus: bus)
    path = Path.join(dir, "tnc0")

    pty =
      start_supervised!(
        {FluxHostmode.Pty,
         path: path, executable: @exe, mod: BusChannel, channel: g, mycall: "N0TST"}
      )

    dev = wait_device(pty, 40)
    assert {:ok, ^dev} = File.read_link(path)

    fd = open_raw(path)
    :ok = :file.write(fd, <<0x1B, "JHOST1", 0x0D>>)
    assert read(fd, 10) == "* JHOST1\r\n"
    :ok = :file.write(fd, <<0, 1, 0, "I">>)
    assert read(fd, 8) == <<0, 1, "N0TST", 0>>
    :file.close(fd)
    Process.sleep(300)

    # closed and opened again: a fresh session, in terminal mode
    fd = open_raw(path)
    :ok = :file.write(fd, <<0x1B, "V", 0x0D>>)
    assert read(fd, 5) == "* V\r\n"
    :file.close(fd)

    stop_supervised!(FluxHostmode.Pty)
    Process.sleep(200)
    assert {:error, :enoent} = File.read_link(path)
  end

  # Open the device and make the line raw while it is open, as a serial
  # program does (a pty starts cooked, like a serial port; macOS resets it on
  # each first open). Not stty: a child of the VM runs in its own session, so
  # stty would make the pty its controlling terminal and its exit would hang
  # the line up. perl opens it with O_NOCTTY.
  @raw ~S"""
  use POSIX;
  sysopen(my $f, $ARGV[0], O_RDWR | O_NOCTTY) or die "open: $!";
  my $t = POSIX::Termios->new;
  $t->getattr(fileno $f) or die "getattr: $!";
  $t->setiflag(0); $t->setoflag(0); $t->setlflag(0);
  $t->setcflag(($t->getcflag & ~(CSIZE | PARENB)) | CS8 | CREAD | CLOCAL);
  $t->setattr(fileno $f, TCSANOW) or die "setattr: $!";
  """

  defp open_raw(path) do
    {:ok, fd} = :file.open(String.to_charlist(path), [:read, :write, :raw, :binary])
    {_, 0} = System.cmd("perl", ["-e", @raw, path], stderr_to_stdout: true)
    fd
  end

  defp wait_device(pty, 0), do: flunk("no device from #{inspect(pty)}")

  defp wait_device(pty, n) do
    case FluxHostmode.Pty.device(pty) do
      nil ->
        Process.sleep(50)
        wait_device(pty, n - 1)

      dev ->
        dev
    end
  end

  # Read exactly n bytes (the pty may deliver them in pieces).
  defp read(fd, n, acc \\ "") do
    if byte_size(acc) >= n do
      acc
    else
      {:ok, b} = :file.read(fd, n - byte_size(acc))
      read(fd, n, acc <> b)
    end
  end
end
