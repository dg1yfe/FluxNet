defmodule FluxStation.CrossPortE2ETest do
  @moduledoc """
  A station with three AXUDP ports on localhost: a user on port 0, a station on
  port 1 that was only heard, one on port 2 with a static route. Node relays and
  a digipeated frame cross the ports, and nothing goes out twice.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.AXUDP
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.Config
  alias FluxCore.L2.Link

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_ports_#{System.unique_integer([:positive])}")
    before = System.get_env("FLUXNET_DATA")
    System.put_env("FLUXNET_DATA", dir)

    on_exit(fn ->
      if before,
        do: System.put_env("FLUXNET_DATA", before),
        else: System.delete_env("FLUXNET_DATA")

      File.rm_rf(dir)
    end)

    far =
      for id <- 0..2 do
        ch = start_supervised!({AXUDP, port: 0}, id: {:far, id})
        :ok = AXUDP.monitor(ch, forwarder(id))
        ch
      end

    config =
      Config.from_map(%{
        "mycall" => "N0DIGI",
        "node" => %{"call" => "N0DIGI"},
        "timing" => %{"t1" => 500, "n2" => 8},
        "port" =>
          for ch <- far do
            %{
              "type" => "axudp",
              "port" => 0,
              "digipeat" => true,
              "peers" => ["127.0.0.1:#{AXUDP.port(ch)}"]
            }
          end,
        "route" => [%{"dest" => "N0STA", "port" => 2}]
      })

    start_supervised!(%{id: FluxStation, start: {FluxStation, :start_link, [config]}})

    for {ch, id} <- Enum.with_index(far) do
      station = Process.whereis(FluxStation.channel_name(id))
      :ok = AXUDP.add_peer(ch, ~c"127.0.0.1", AXUDP.port(station))
    end

    %{far: far}
  end

  # tags what a far-end channel receives with its port number
  defp forwarder(id) do
    test = self()

    spawn_link(fn ->
      Stream.repeatedly(fn ->
        receive do
          {:ax25_monitor, f} -> send(test, {:on, id, f})
          _ -> :ok
        end
      end)
      |> Stream.run()
    end)
  end

  defp station(ch, local, remote) do
    {:ok, link} =
      Link.start_link(
        local: local,
        remote: remote,
        owner: self(),
        tx: fn b -> AXUDP.send_frame(ch, b) end,
        t1: 500,
        n2: 8
      )

    :ok = AXUDP.attach(ch, local, remote, link)
    link
  end

  defp await_data(link, substr) do
    receive do
      {:l2, ^link, {:data, d}} -> if d =~ substr, do: :ok, else: await_data(link, substr)
    after
      3_000 -> flunk("no data matching #{inspect(substr)}")
    end
  end

  # every {port, frame} received by the far ends so far
  defp received(acc \\ []) do
    receive do
      {:on, id, f} -> received([{id, f} | acc])
    after
      300 -> Enum.reverse(acc)
    end
  end

  defp call(a), do: Address.to_string(a)
  defp path(f), do: Enum.map(f.digis, &{call(&1), Address.repeated?(&1)})

  defp ui(dest, src, digis) do
    %{
      Frame.ui("via the digi")
      | dest: Address.parse(dest),
        src: Address.parse(src),
        digis: Enum.map(digis, &Address.parse/1)
    }
  end

  test "node relays and digipeating across three ports", %{far: [user_ch, pc_ch, sta_ch]} do
    # the PC on port 1 is only heard
    AXUDP.send_frame(pc_ch, Frame.encode(ui("BEACON", "N0PC-2", [])))
    Process.sleep(100)

    user = station(user_ch, "N0USR-3", "N0DIGI")
    pc = station(pc_ch, "N0PC-2", "N0USR-3")
    sta = station(sta_ch, "N0STA", "N0USR-3")

    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 3_000
    await_data(user, "FluxNet node N0DIGI")

    # onward to the heard station: port 1
    Link.send_data(user, "C N0PC-2\r")
    assert_receive {:l2, ^pc, :connected}, 3_000
    await_data(user, "connected to N0PC-2")
    Link.send_data(user, "to the pc\r")
    await_data(pc, "to the pc")
    Link.send_data(pc, "from the pc\r")
    await_data(user, "from the pc")

    frames = received()

    for {id, f} <- frames do
      case {id, call(f.src)} do
        # the onward link: the user's call, our call passed, port 1 only
        {1, src} -> assert {src, path(f)} == {"N0USR-3", [{"N0DIGI", true}]}
        # the user's own link to the node; the PC's frames never come out again
        {0, src} -> assert {src, path(f)} == {"N0DIGI", []}
        other -> flunk("unexpected frame #{inspect(other)}")
      end
    end

    # digipeated from port 1 to port 0, once (unproto, so not the link's)
    AXUDP.send_frame(pc_ch, Frame.encode(ui("N0USR-3", "N0PC-2", ["N0DIGI"])))
    digipeated = for {id, %{type: :ui} = f} <- received(), do: {id, call(f.src), path(f)}
    assert digipeated == [{0, "N0PC-2", [{"N0DIGI", true}]}]

    # a statically routed station: port 2
    Link.disconnect(pc)
    await_data(user, "disconnected from N0PC-2")
    Link.send_data(user, "C N0STA\r")
    assert_receive {:l2, ^sta, :connected}, 3_000
    await_data(user, "connected to N0STA")
    Link.send_data(sta, "static here\r")
    await_data(user, "static here")
  end
end
