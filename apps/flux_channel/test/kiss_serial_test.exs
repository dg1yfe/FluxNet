defmodule FluxChannel.KISS.SerialTest do
  @moduledoc """
  Serial-transport smoke tests. A full serial loopback needs a real port or a
  PTY pair (e.g. `socat -d -d pty,raw,echo=0 pty,raw,echo=0`); the datapath
  (KISS deframe + routing) is identical to `KISS.TCP` and is covered there. Here
  we check the dependency integration and the open-failure path.
  """
  use ExUnit.Case
  alias FluxChannel.KISS.Serial

  test "Circuits.UART.enumerate/0 is available" do
    assert is_map(Circuits.UART.enumerate())
  end

  test "opening a nonexistent device fails gracefully" do
    Process.flag(:trap_exit, true)

    assert {:error, {:uart_open, _reason}} =
             Serial.start_link(device: "/dev/tty.fluxnet-does-not-exist")
  end
end
