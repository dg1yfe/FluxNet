defmodule FluxChannel.TestRelay do
  @moduledoc """
  A minimal TCP "shared medium" for tests: listens on an ephemeral port, accepts
  exactly two clients, and forwards raw bytes between them (each hears the other,
  like two KISS TNCs on one frequency). Returns the chosen port so tests can
  point two `FluxChannel.KISS.TCP` channels at it.
  """

  @doc "Start the relay; returns `{:ok, pid, port}`."
  def start_link do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, reuseaddr: true])

    {:ok, {_ip, port}} = :inet.sockname(listen)
    pid = spawn_link(fn -> accept_two(listen) end)
    {:ok, pid, port}
  end

  defp accept_two(listen) do
    {:ok, a} = :gen_tcp.accept(listen)
    {:ok, b} = :gen_tcp.accept(listen)
    :gen_tcp.close(listen)
    :inet.setopts(a, active: true)
    :inet.setopts(b, active: true)
    relay(a, b)
  end

  defp relay(a, b) do
    receive do
      {:tcp, ^a, data} ->
        :gen_tcp.send(b, data)
        relay(a, b)

      {:tcp, ^b, data} ->
        :gen_tcp.send(a, data)
        relay(a, b)

      {:tcp_closed, _} ->
        :ok

      {:tcp_error, _, _} ->
        :ok
    end
  end
end
