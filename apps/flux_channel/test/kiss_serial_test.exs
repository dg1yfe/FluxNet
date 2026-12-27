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

  test "a nonexistent device leaves the channel up and down, not crashed" do
    {:ok, pid} = Serial.start_link(device: "/dev/tty.fluxnet-does-not-exist")
    assert %{up: false} = :sys.get_state(pid)
    GenServer.stop(pid)
  end
end
