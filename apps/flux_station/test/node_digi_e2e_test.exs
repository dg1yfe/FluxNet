defmodule FluxStation.NodeDigiE2ETest do
  @moduledoc """
  A running node passes on connected-mode frames that name its node call as the
  next digipeater, without `digipeat = true`: the path a neighbour node sends a
  connect over. Two AXUDP ports on localhost: the previous node on port 0, the
  target on port 1.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.AXUDP
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.Config
  alias FluxCore.L2.Link

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_ndigi_#{System.unique_integer([:positive])}")
    before = System.get_env("FLUXNET_DATA")
    System.put_env("FLUXNET_DATA", dir)

    on_exit(fn ->
      if before,
        do: System.put_env("FLUXNET_DATA", before),
        else: System.delete_env("FLUXNET_DATA")

      File.rm_rf(dir)
    end)

    far =
      for id <- 0..1 do
        ch = start_supervised!({AXUDP, port: 0}, id: {:far, id})
        :ok = AXUDP.monitor(ch, forwarder(id))
        ch
      end

    %{far: far}
  end

  defp start_station(far, digipeat) do
    config =
      Config.from_map(%{
        "mycall" => "N0NODE",
        "node" => %{},
        "timing" => %{"t1" => 500, "n2" => 8},
        "port" =>
          for ch <- far do
            %{
              "type" => "axudp",
              "port" => 0,
              "digipeat" => digipeat,
              "peers" => ["127.0.0.1:#{AXUDP.port(ch)}"]
            }
          end
      })

    start_supervised!(%{id: FluxStation, start: {FluxStation, :start_link, [config]}})

    for {ch, id} <- Enum.with_index(far) do
      station = Process.whereis(FluxStation.channel_name(id))
      :ok = AXUDP.add_peer(ch, ~c"127.0.0.1", AXUDP.port(station))
    end
  end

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

  defp received(acc \\ []) do
    receive do
      {:on, id, f} -> received([{id, f} | acc])
    after
      300 -> Enum.reverse(acc)
    end
  end

  defp call(a), do: Address.to_string(a)
  defp path(f), do: Enum.map(f.digis, &{call(&1), Address.repeated?(&1)})

  defp frame(f, dest, src, digis) do
    %{
      f
      | dest: Address.parse(dest),
        src: Address.parse(src),
        digis:
          Enum.map(digis, fn
            {d, passed?} -> %{Address.parse(d) | command: passed?}
            d -> Address.parse(d)
          end)
    }
  end

  defp station(ch, local, remote, opts) do
    {:ok, link} =
      Link.start_link(
        [
          local: local,
          remote: remote,
          owner: self(),
          tx: fn b -> AXUDP.send_frame(ch, b) end,
          t1: 500,
          n2: 8
        ] ++ opts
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

  test "a connect through the node call works without digipeat = true", %{far: far} do
    start_station(far, false)
    [hop_ch, tgt_ch] = far

    # the target is heard on port 1
    AXUDP.send_frame(tgt_ch, Frame.encode(frame(Frame.ui("x"), "BEACON", "N0TGT", [])))
    Process.sleep(100)
    received()

    # a connect from a user that has already passed the previous node
    sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", [{"N0PREV", true}, "N0NODE"])
    AXUDP.send_frame(hop_ch, Frame.encode(sabm))

    assert [{1, %{type: :sabm} = out}] = received()
    assert path(out) == [{"N0PREV", true}, {"N0NODE", true}]

    # a whole connection through the node, both ways
    tgt = station(tgt_ch, "N0TGT", "N0USR", [])
    user = station(hop_ch, "N0USR", "N0TGT", path: ["N0NODE"])
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 3_000
    Link.send_data(user, "to the target\r")
    await_data(tgt, "to the target")
    Link.send_data(tgt, "from the target\r")
    await_data(user, "from the target")
    Link.disconnect(user)
    assert_receive {:l2, ^user, {:disconnected, :local}}, 3_000
    received()

    # no unproto: that is the digipeater's job
    AXUDP.send_frame(hop_ch, Frame.encode(frame(Frame.ui("x"), "N0TGT", "N0USR", ["N0NODE"])))
    assert received() == []
  end

  test "with digipeat = true and mycall the node call, a frame goes out once", %{far: far} do
    start_station(far, true)
    [hop_ch, tgt_ch] = far
    AXUDP.send_frame(tgt_ch, Frame.encode(frame(Frame.ui("x"), "BEACON", "N0TGT", [])))
    Process.sleep(100)
    received()

    sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", ["N0NODE"])
    AXUDP.send_frame(hop_ch, Frame.encode(sabm))
    assert [{1, %{type: :sabm}}] = received()

    AXUDP.send_frame(hop_ch, Frame.encode(frame(Frame.ui("x"), "N0TGT", "N0USR", ["N0NODE"])))
    assert [{1, %{type: :ui}}] = received()
  end
end
