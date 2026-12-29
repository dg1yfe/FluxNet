defmodule FluxStation.SharedLineE2ETest do
  @moduledoc """
  One TCP connection to a TNC with three radios, a `[[port]]` each, and a
  station on each radio. The fake TNC keeps the radios apart by the KISS
  channel: each station hears its own radio only, and everything FluxNet sends
  is recorded with the channel it went out on (cases 2, 6, 7, 10 and 11 of
  `FluxChannel.RadioChannelTest`). Ports 0, 1, 2 have channels 5, 1, 12.

  Input on a channel -> output on a port and channel:

    * SABM and commands for the node on channel n (5, 1, 12) -> answered on
      channel n;
    * a UI via FluxNet from a station to the one on another radio -> that
      radio's channel, once;
    * a UI on channel 1 via FluxNet to an unknown station -> channel 1;
    * SABM on channel 2, which no port uses -> nothing.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{KISS, Line}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.Config
  alias FluxCore.L2.Link

  # The TNC: accepts FluxNet's connections, reports what is sent to each radio
  # and lets the station on that radio hear it.
  defp tnc(test, listen) do
    {:ok, sock} = :gen_tcp.accept(listen)
    send(test, {:connected, sock})
    :ok = :inet.setopts(sock, active: true)
    on_air(test, sock, %{}, <<>>)
  end

  defp on_air(test, sock, stations, buf) do
    receive do
      {:station, channel, call, link} ->
        on_air(test, sock, Map.put(stations, channel, {call, link}), buf)

      {:tcp, ^sock, data} ->
        {frames, rest} = KISS.deframe(buf <> data)

        for {cmd, ax25} <- frames do
          {:ok, f} = Frame.decode(ax25)
          channel = div(cmd, 16)
          send(test, {:air, channel, rem(cmd, 16), f})

          with {call, link} <- stations[channel],
               ^call <- Address.to_string(f.dest),
               do: Link.deliver(link, ax25)
        end

        on_air(test, sock, stations, rest)
    end
  end

  defp transmit(sock, channel, ax25),
    do: :ok = :gen_tcp.send(sock, KISS.frame(ax25, :none, channel))

  defp station(tnc, sock, channel, call) do
    {:ok, link} =
      Link.start_link(
        local: call,
        remote: "N0NOD",
        owner: self(),
        tx: fn b -> transmit(sock, channel, b) end,
        t1: 1_000,
        n2: 6
      )

    send(tnc, {:station, channel, call, link})
    link
  end

  defp await_data(link, text) do
    receive do
      {:l2, ^link, {:data, data}} -> if data =~ text, do: data, else: await_data(link, text)
    after
      3_000 -> flunk("no data with #{inspect(text)}")
    end
  end

  # everything sent so far, as {channel, source, destination, type}
  defp aired(acc \\ []) do
    receive do
      {:air, channel, command, f} ->
        assert command == 0
        aired([{channel, Address.to_string(f.src), Address.to_string(f.dest), f.type} | acc])
    after
      300 -> Enum.reverse(acc)
    end
  end

  defp ui(src, dest, text) do
    %{
      Frame.ui(text)
      | dest: Address.parse(dest),
        src: Address.parse(src),
        digis: [Address.parse("N0NOD")]
    }
    |> Frame.encode()
  end

  test "three stations on three radios of one TNC, nothing crosses" do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, number} = :inet.port(listen)
    test = self()
    tnc = spawn_link(fn -> tnc(test, listen) end)

    # ports 0, 1, 2 on radios 5, 1 and 12: the channel is not the port's number,
    # and 12's command byte is the one KISS has to escape
    port = fn channel ->
      %{"type" => "tcp", "port" => number, "channel" => channel, "digipeat" => true}
    end

    config =
      Config.from_map(%{
        "mycall" => "N0NOD",
        "node" => %{"call" => "N0NOD"},
        "timing" => %{"t1" => 1_000, "n2" => 6},
        "port" => [port.(5), port.(1), port.(12)]
      })

    start_supervised!({FluxStation, config})
    assert_receive {:connected, sock}, 2_000
    # one connection for all ports
    assert {:error, :timeout} = :gen_tcp.accept(listen, 200)

    stations = [{5, "N0AAA"}, {1, "N0BBB"}, {12, "N0CCC"}]
    links = Map.new(stations, fn {ch, call} -> {call, station(tnc, sock, ch, call)} end)

    for call <- ["N0BBB", "N0CCC", "N0AAA"] do
      link = links[call]
      Link.connect(link)
      assert_receive {:l2, ^link, :connected}, 3_000
      await_data(link, "FluxNet node")
    end

    for {_ch, call} <- stations do
      Link.send_data(links[call], "I\r")
      await_data(links[call], "FluxNet node")
    end

    frames = aired()

    assert frames
           |> Enum.map(fn {ch, src, dest, _} -> {ch, src, dest} end)
           |> Enum.uniq()
           |> Enum.sort() == [
             {1, "N0NOD", "N0BBB"},
             {5, "N0NOD", "N0AAA"},
             {12, "N0NOD", "N0CCC"}
           ]

    for {channel, _} <- stations,
        do: assert(Enum.any?(frames, &match?({^channel, _, _, :ua}, &1)))

    for {_ch, call} <- stations do
      link = links[call]
      Link.disconnect(link)
      assert_receive {:l2, ^link, {:disconnected, _}}, 3_000
    end

    aired()

    # digipeating: to the radio the destination was heard on, else back out
    for {from, src, dest, to} <- [
          {1, "N0BBB", "N0AAA", 5},
          {5, "N0AAA", "N0CCC", 12},
          {12, "N0CCC", "N0BBB", 1},
          {1, "N0BBB", "N0XYZ", 1}
        ] do
      transmit(sock, from, ui(src, dest, "via"))
      assert_receive {:air, ^to, 0, %{type: :ui, info: "via", digis: [digi]} = out}, 2_000
      assert Address.to_string(out.dest) == dest
      assert Address.repeated?(digi)
      assert aired() == []
    end

    # a fourth radio that no [[port]] names
    sabm = %{Frame.sabm() | dest: Address.parse("N0NOD"), src: Address.parse("N0DDD")}
    transmit(sock, 2, Frame.encode(sabm))
    assert aired() == []
    assert Line.ignored(FluxStation.Line0) == %{2 => 1}
  end
end
