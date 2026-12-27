defmodule FluxStation.NodeDigiE2ETest do
  @moduledoc """
  A running node passes on connected-mode frames that name its node call as the
  next digipeater when the port enables digipeating (FD-22). Three AXUDP ports
  on localhost: the previous node on port 0, the target on port 1 and an unrelated
  peer on port 2.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.AXUDP
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.{Config, PortHeard}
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
      for id <- 0..2 do
        ch = start_supervised!({AXUDP, port: 0}, id: {:far, id})
        :ok = AXUDP.monitor(ch, forwarder(id))
        ch
      end

    %{far: far}
  end

  defp start_station(far, digipeat, mycall \\ "N0DIGI") do
    config =
      Config.from_map(%{
        "mycall" => mycall,
        "node" => %{"call" => "N0NODE"},
        "timing" => %{"t1" => 500, "n2" => 8},
        "port" =>
          for {ch, enabled} <- Enum.zip(far, digipeat) do
            %{
              "type" => "axudp",
              "port" => 0,
              "digipeat" => enabled,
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

  # Wait for the listener to process the beacon before checking a port decision.
  defp announce(far, id, call) do
    ch = Enum.at(far, id)
    AXUDP.send_frame(ch, Frame.encode(frame(Frame.ui("x"), "BEACON", call, [])))

    assert Enum.any?(1..100, fn _ ->
             if PortHeard.port_of(FluxStation.Heard, call) == id do
               true
             else
               Process.sleep(10)
               false
             end
           end)
  end

  # Onward claims outlive a session briefly to catch late replies. Keep this
  # user's address pair independent of the through connections below.
  test "a logged-in user can CONNECT across ports with repeating disabled", %{far: far} do
    start_station(far, [false, false, false])
    [user_ch, target_ch, _] = far
    announce(far, 1, "N0END")
    user = station(user_ch, "N0CLI", "N0NODE", [])
    target = station(target_ch, "N0END", "N0CLI", [])
    Link.connect(user)
    assert_receive {:l2, ^user, :connected}, 3_000
    await_data(user, "FluxNet node")
    Link.send_data(user, "C N0END\r")
    assert_receive {:l2, ^target, :connected}, 3_000
    await_data(user, "connected to N0END")
    Link.send_data(target, "onward\r")
    await_data(user, "onward")
    frames = received()
    assert [{1, out}] = for({id, %{type: :sabm} = f} <- frames, do: {id, f})
    assert {call(out.src), call(out.dest), path(out)} == {"N0CLI", "N0END", [{"N0NODE", true}]}
    refute Enum.any?(frames, fn {id, f} -> id == 2 or call(f.src) == "N0END" end)
    Link.disconnect(user)
  end

  test "a connect through a distinct node call works with digipeating enabled", %{far: far} do
    start_station(far, [true, true, true])
    [hop_ch, tgt_ch, _unrelated_ch] = far

    # the target is heard on port 1
    announce(far, 1, "N0TGT")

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
    start_station(far, [true, true, true], "N0NODE")
    [hop_ch, _tgt_ch, _unrelated_ch] = far
    announce(far, 1, "N0TGT")

    sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", ["N0NODE"])
    AXUDP.send_frame(hop_ch, Frame.encode(sabm))
    assert [{1, %{type: :sabm}}] = received()

    AXUDP.send_frame(hop_ch, Frame.encode(frame(Frame.ui("x"), "N0TGT", "N0USR", ["N0NODE"])))
    assert [{1, %{type: :ui}}] = received()
  end

  test "FD-22: when both ports are disabled, neither call is repeated", %{far: far} do
    start_station(far, [false, false, true])
    [hop_ch, _tgt_ch, _unrelated_ch] = far

    announce(far, 1, "N0TGT")

    for digi <- ["N0NODE", "N0DIGI"] do
      sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", [digi])
      AXUDP.send_frame(hop_ch, Frame.encode(sabm))
      assert received() == []
    end
  end

  test "FD-22: asymmetric permissions prevent either direction crossing the disabled port", %{
    far: far
  } do
    start_station(far, [false, true, true])
    [hop_ch, tgt_ch, _unrelated_ch] = far

    announce(far, 0, "N0USR")
    announce(far, 1, "N0TGT")

    for digi <- ["N0NODE", "N0DIGI"] do
      sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", [digi])
      AXUDP.send_frame(hop_ch, Frame.encode(sabm))
      assert received() == []

      reverse = frame(Frame.sabm(true), "N0USR", "N0TGT", [digi])
      AXUDP.send_frame(tgt_ch, Frame.encode(reverse))
      assert [{1, %{type: :sabm} = out}] = received()
      assert {call(out.src), call(out.dest), path(out)} == {"N0TGT", "N0USR", [{digi, true}]}
    end

    ui = frame(Frame.ui("x"), "N0TGT", "N0USR", ["N0DIGI"])
    AXUDP.send_frame(hop_ch, Frame.encode(ui))
    assert received() == []

    reverse_ui = frame(Frame.ui("x"), "N0USR", "N0TGT", ["N0DIGI"])
    AXUDP.send_frame(tgt_ch, Frame.encode(reverse_ui))
    assert [{1, %{type: :ui} = out}] = received()
    assert path(out) == [{"N0DIGI", true}]
  end

  test "a non-boolean configuration value does not enable digipeating", %{far: far} do
    start_station(far, ["false", true, true])
    [hop_ch, tgt_ch, _unrelated_ch] = far

    announce(far, 0, "N0USR")
    announce(far, 1, "N0TGT")

    for digi <- ["N0NODE", "N0DIGI"] do
      sabm = frame(Frame.sabm(true), "N0TGT", "N0USR", [digi])
      AXUDP.send_frame(hop_ch, Frame.encode(sabm))
      assert received() == []

      reverse = frame(Frame.sabm(true), "N0USR", "N0TGT", [digi])
      AXUDP.send_frame(tgt_ch, Frame.encode(reverse))
      assert [{1, %{type: :sabm} = out}] = received()
      assert path(out) == [{digi, true}]
    end
  end
end
