defmodule FluxStation.ChannelRestartE2ETest do
  @moduledoc """
  A port's channel process dies and its supervisor starts it again. Everything
  that listened to it or had a link attached to it has to be there again, and
  the other port must not notice.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{AXUDP, Monitor}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.{Config, PortHeard}
  alias FluxCore.L2.Link

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_restart_#{System.unique_integer([:positive])}")
    before = System.get_env("FLUXNET_DATA")
    System.put_env("FLUXNET_DATA", dir)

    on_exit(fn ->
      if before,
        do: System.put_env("FLUXNET_DATA", before),
        else: System.delete_env("FLUXNET_DATA")

      File.rm_rf(dir)
    end)

    test = self()

    far =
      for id <- 0..1 do
        ch = start_supervised!({AXUDP, port: 0}, id: {:far, id})

        spawn_link(fn ->
          :ok = AXUDP.monitor(ch, self())
          send(test, {:ready, id})
          forward(test, id)
        end)

        assert_receive {:ready, ^id}
        ch
      end

    config =
      Config.from_map(%{
        "mycall" => "N0NODE",
        "node" => %{"call" => "N0NODE"},
        "timing" => %{"t1" => 500, "n2" => 8},
        "port" =>
          for {ch, id} <- Enum.with_index(far) do
            %{
              "type" => "axudp",
              "port" => 0,
              "digipeat" => true,
              "node_ssid" => id,
              "neighbors" => ["N0NB#{id}"],
              "peers" => ["127.0.0.1:#{AXUDP.port(ch)}"]
            }
          end
      })

    start_supervised!(%{id: FluxStation, start: {FluxStation, :start_link, [config]}})
    Enum.each(0..1, &point_at_station(Enum.at(far, &1), &1))
    %{far: far}
  end

  defp forward(test, id) do
    receive do
      {:ax25_monitor, f} -> send(test, {:on, id, f})
    end

    forward(test, id)
  end

  defp point_at_station(far, id) do
    station = Process.whereis(FluxStation.channel_name(id))
    :ok = AXUDP.add_peer(far, ~c"127.0.0.1", AXUDP.port(station))
  end

  defp user(far, id, call) do
    ch = Enum.at(far, id)

    {:ok, link} =
      Link.start_link(
        local: call,
        remote: "N0NODE",
        owner: self(),
        tx: fn b -> AXUDP.send_frame(ch, b) end,
        t1: 500,
        n2: 8
      )

    :ok = AXUDP.attach(ch, call, "N0NODE", link)
    link
  end

  defp login(far, id, call) do
    link = user(far, id, call)
    Link.connect(link)
    assert_receive {:l2, ^link, :connected}, 3_000
    assert_receive {:l2, ^link, {:data, "[FluxNet node " <> _}}, 3_000
    link
  end

  defp info(link) do
    Link.send_data(link, "I\r")
    assert_receive {:l2, ^link, {:data, "FluxNet node " <> _}}, 3_000
  end

  defp kill_channel(far, id) do
    name = FluxStation.channel_name(id)
    old = Process.whereis(name)
    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, :killed}
    wait(fn -> Process.whereis(name) not in [nil, old] end)
    # the new channel has another UDP port
    point_at_station(Enum.at(far, id), id)
    Process.sleep(500)
  end

  defp wait(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the channel did not come back")
      true -> Process.sleep(20) && wait(fun, tries - 1)
    end
  end

  defp send_from(far, id, f, src, dest, digis \\ []) do
    f = %{
      f
      | src: Address.parse(src),
        dest: Address.parse(dest),
        digis: Enum.map(digis, &Address.parse/1)
    }

    AXUDP.send_frame(Enum.at(far, id), Frame.encode(f))
  end

  test "after a port's channel restarts, the node is all there again", %{far: far} do
    here = login(far, 0, "N0AAA")
    there = login(far, 1, "N0BBB")
    :ok = Monitor.subscribe(FluxStation.channel_name(0))
    kill_channel(far, 0)

    # the node answers a connect there, and the session from before lives on
    new = login(far, 0, "N0CCC")
    info(new)
    info(here)
    # the other port was not disturbed
    info(there)

    # monitor and heard list
    assert_receive {:ax25_monitor, %Frame{src: %Address{call: "N0CCC"}}}, 1_000
    assert PortHeard.port_of_call(FluxStation.Heard, "N0CCC") == 0

    # digipeater, out to the other port
    send_from(far, 0, Frame.ui("across"), "N0AAA", "N0DST", ["N0NODE-1"])
    assert_receive {:on, 1, %Frame{type: :ui, info: "across"}}, 2_000

    # the routing link of that port: the neighbour's call is answered
    send_from(far, 0, Frame.sabm(true), "N0NB0", "N0NODE")
    assert_receive {:on, 0, %Frame{type: :ua, dest: %Address{call: "N0NB0"}}}, 2_000
    # the node was calling it at the same time: its own call is answered too
    send_from(far, 0, Frame.ua(true), "N0NB0", "N0NODE")
    assert_receive {:on, 0, %Frame{type: :i, pid: 0xCE, info: "0" <> _}}, 2_000
  end
end
