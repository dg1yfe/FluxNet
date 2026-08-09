defmodule FluxChannel.KISS.TCPReconnectTest do
  @moduledoc "The reconnect option keeps the channel alive across a down endpoint."
  use ExUnit.Case
  alias FluxChannel.KISS.TCP

  defp free_port do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, {_ip, port}} = :inet.sockname(l)
    :gen_tcp.close(l)
    port
  end

  defp eventually(_fun, remaining) when remaining <= 0, do: false

  defp eventually(fun, remaining) do
    if fun.() do
      true
    else
      Process.sleep(50)
      eventually(fun, remaining - 50)
    end
  end

  test "stays up while the endpoint is down, then connects when it appears" do
    port = free_port()

    {:ok, ch} =
      TCP.start_link(host: ~c"127.0.0.1", port: port, reconnect: true, reconnect_ms: 100)

    # nothing is listening yet — the channel must not crash
    Process.sleep(150)
    assert Process.alive?(ch)
    refute TCP.connected?(ch)

    # bring up a listener; the channel should reconnect on its own
    {:ok, listen} = :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true])
    spawn_link(fn -> accept_loop(listen) end)

    assert eventually(fn -> TCP.connected?(ch) end, 3_000)

    :gen_tcp.close(listen)
  end

  defp accept_loop(listen) do
    case :gen_tcp.accept(listen) do
      {:ok, _sock} -> accept_loop(listen)
      _ -> :ok
    end
  end
end
