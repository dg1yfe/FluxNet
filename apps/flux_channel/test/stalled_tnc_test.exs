defmodule FluxChannel.StalledTNCTest do
  @moduledoc """
  A TCP TNC that keeps the connection but stops reading, so that a send cannot
  complete. The bound is `:send_timeout_ms`; the same cases for a port with a
  connection of its own and for ports sharing one:

    1. A send that does not complete within the bound: the connection counts as
       lost, the radios go down, FluxNet connects again and they come up.
    2. What the TNC sent meanwhile is received, no later than the bound.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{KISS, Line, Monitor}
  alias FluxCore.AX25.{Address, Frame}

  @bound 500
  # the bound plus room for a slow machine, well under a call's 5 s
  @limit 2_000

  defp ui(src, info) do
    %{Frame.ui(info, 0xF0) | dest: Address.parse("N0DEST"), src: Address.parse(src)}
    |> Frame.encode()
  end

  # a small receive buffer, so that the sender's side fills soon
  defp listen do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, recbuf: 4_096])

    {:ok, number} = :inet.port(listen)
    {listen, number}
  end

  defp now, do: System.monotonic_time(:millisecond)

  # wait until `count` stands still: the writer is stuck in a send
  defp stuck(count, last \\ -1) do
    case :counters.get(count, 1) do
      ^last when last > 0 -> :ok
      n -> Process.sleep(100) && stuck(count, n)
    end
  end

  defp assert_heard(src) do
    assert_receive {:ax25_monitor, f}, @limit
    assert Address.to_string(f.src) == src
  end

  test "a port's own connection: dropped and opened again, nothing received is lost" do
    {listen, number} = listen()

    {:ok, port} =
      KISS.TCP.start_link(
        host: "127.0.0.1",
        port: number,
        reconnect: true,
        reconnect_ms: 100,
        send_timeout_ms: @bound
      )

    {:ok, tnc} = :gen_tcp.accept(listen, 1_000)
    :ok = Monitor.subscribe(port)

    # far more than the socket buffers take
    frame = ui("N0BIG", :binary.copy("x", 4_000))
    for _ <- 1..1_000, do: KISS.TCP.send_frame(port, frame)
    Process.sleep(100)
    :ok = :gen_tcp.send(tnc, KISS.frame(ui("N0AAA", "hello")))

    started = now()
    assert_heard("N0AAA")
    assert now() - started < @limit

    assert {:ok, again} = :gen_tcp.accept(listen, @limit)
    :ok = :gen_tcp.send(again, KISS.frame(ui("N0BBB", "back")))
    assert_heard("N0BBB")
    assert KISS.TCP.connected?(port)
  end

  test "a shared connection: its radios go down and come up, nothing received is lost" do
    {listen, number} = listen()

    {:ok, line} =
      Line.start_link(
        host: "127.0.0.1",
        port: number,
        channels: [0, 1],
        reopen_ms: 100,
        send_timeout_ms: @bound
      )

    {:ok, tnc} = :gen_tcp.accept(listen, 1_000)

    ports =
      for channel <- [0, 1] do
        {:ok, port} =
          KISS.TCP.start_link(host: "127.0.0.1", port: number, line: line, channel: channel)

        wait_up(port)
        port
      end

    :ok = Monitor.subscribe(Enum.at(ports, 1))
    # the test stands for a third radio, to see the line's state
    {:ok, ^line, true} = GenServer.call(line, {:attach, 2})

    test = self()
    count = :counters.new(1, [])
    packet = KISS.frame(ui("N0BIG", :binary.copy("x", 4_000)))

    spawn_link(fn -> write_until_down(test, line, packet, count, 0) end)
    stuck(count)
    :ok = :gen_tcp.send(tnc, KISS.frame(ui("N0AAA", "hello"), :none, 1))

    assert_heard("N0AAA")
    assert_receive {:written, slowest}, @limit
    assert slowest < @limit
    assert_receive {:line, :down}, @limit

    assert {:ok, _again} = :gen_tcp.accept(listen, @limit)
    assert_receive {:line, :up}, @limit
    Enum.each(ports, &wait_up/1)
  end

  defp write_until_down(test, line, packet, count, slowest) do
    started = now()
    result = Line.write(line, packet)
    slowest = max(slowest, now() - started)

    case result do
      :ok ->
        :counters.add(count, 1, 1)
        write_until_down(test, line, packet, count, slowest)

      :down ->
        send(test, {:written, slowest})
    end
  end

  defp wait_up(port, tries \\ 100) do
    cond do
      KISS.TCP.connected?(port) -> :ok
      tries == 0 -> flunk("port did not come up")
      true -> Process.sleep(20) && wait_up(port, tries - 1)
    end
  end
end
