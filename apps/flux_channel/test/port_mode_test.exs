defmodule FluxChannel.PortModeTest do
  use ExUnit.Case
  alias FluxChannel.{BusChannel, PortMode, SharedBus, Turns}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  # Two bus channels that hear each other; port modes for each.
  defp pair(mode_a, mode_b) do
    {:ok, bus} = SharedBus.start_link()
    {:ok, a} = BusChannel.start_link(bus: bus, port_mode: mode_a)
    {:ok, b} = BusChannel.start_link(bus: bus, port_mode: mode_b)
    :ok = SharedBus.link(bus, BusChannel.ref(a), BusChannel.ref(b))
    Process.sleep(20)
    {a, b}
  end

  defp ui(text) do
    f = %Frame{Frame.ui(text, 0xF0) | dest: Address.parse("QST"), src: Address.parse("N0AAA")}
    Frame.encode(f)
  end

  defp heard(ms \\ 200) do
    receive do
      {:ax25_monitor, %Frame{info: i}} -> [i | heard(ms)]
    after
      ms -> []
    end
  end

  test "x: reported sent, nothing on air; receiving goes on; clearing restores TX at once" do
    {a, b} = pair(0x8000, 0)
    :ok = FluxChannel.Monitor.subscribe(b)
    assert BusChannel.send_frame(a, ui("muted")) == :ok
    assert heard() == []
    :ok = FluxChannel.Monitor.subscribe(a)
    BusChannel.send_frame(b, ui("to a"))
    assert_receive {:ax25_monitor, %Frame{info: "to a"}}, 500
    PortMode.put(a, 0)
    BusChannel.send_frame(a, ui("back"))
    assert "back" in heard()
  end

  test "-: TX refused, received frames dropped" do
    {a, b} = pair(0x0001, 0)
    :ok = FluxChannel.Monitor.subscribe(a)
    :ok = FluxChannel.Monitor.subscribe(b)
    assert BusChannel.send_frame(a, ui("x")) == {:error, :port_off}
    BusChannel.send_frame(b, ui("to a"))
    # b's own TX is not a monitor RX; nothing reaches a
    refute_receive {:ax25_monitor, %Frame{info: "to a"}}, 300
  end

  # A link N0AAA (on a) <-> N0BBB (on b), connected; b's port mode is `mode_b`.
  defp connected(mode_b) do
    {a, b} = pair(0, mode_b)
    me = self()

    {:ok, la} =
      Link.start_link(
        local: "N0AAA",
        remote: "N0BBB",
        tx: &BusChannel.send_frame(a, &1),
        owner: me
      )

    {:ok, lb} =
      Link.start_link(
        local: "N0BBB",
        remote: "N0AAA",
        tx: &BusChannel.send_frame(b, &1),
        owner: me
      )

    :ok = BusChannel.attach(a, "N0AAA", "N0BBB", la)
    :ok = BusChannel.attach(b, "N0BBB", "N0AAA", lb)
    Link.connect(la)
    assert_receive {:l2, ^la, :connected}, 1_000
    assert_receive {:l2, ^lb, :connected}, 1_000
    {a, b, la, lb}
  end

  # An RR command with P from N0AAA to N0BBB, DAMA-marked or not.
  defp poll(dama?) do
    f = %Frame{
      Frame.rr(0, true, true)
      | dest: Address.parse("N0BBB"),
        src: Address.parse("N0AAA")
    }

    <<pre::binary-13, ssid, rest::binary>> = Frame.encode(f)
    ssid = if dama?, do: Bitwise.band(ssid, Bitwise.bnot(0x20)), else: Bitwise.bor(ssid, 0x20)
    pre <> <<ssid>> <> rest
  end

  test "u: a DAMA-marked polled command on a connected link: the refusal text, then DISC" do
    {a, _b, la, lb} = connected(0x0008)
    BusChannel.send_frame(a, poll(true))
    assert_receive {:l2, ^la, {:data, "DAMA master not allowed"}}, 2_000
    assert_receive {:l2, ^lb, {:disconnected, _}}, 3_000
    # the refusing side's application sees no text
    refute_received {:l2, ^lb, {:data, _}}
  end

  test "u: an unmarked poll, or no u: the link carries on" do
    for {mode, dama?} <- [{0x0008, false}, {0, true}] do
      {a, _b, la, lb} = connected(mode)
      BusChannel.send_frame(a, poll(dama?))
      refute_receive {:l2, ^lb, {:disconnected, _}}, 500
      refute_received {:l2, ^la, {:data, _}}
    end
  end

  describe "s turns (the pure machine)" do
    alias Turns.Machine

    defp run(ports, ticks, busy \\ fn _t -> MapSet.new() end) do
      {_, trace} =
        Enum.reduce(1..ticks, {%Machine{}, []}, fn t, {m, acc} ->
          {m, blocked} = Machine.tick(m, ports, busy.(t))
          {m, acc ++ [{t, m.holder, blocked}]}
        end)

      trace
    end

    test "two s ports are never free at the same time, and they take turns" do
      trace = run([:a, :b], 60)

      for {t, _holder, blocked} <- trace do
        free = Enum.reject([:a, :b], &MapSet.member?(blocked, &1))
        assert length(free) <= 1, "tick #{t}: #{inspect(free)} free"
      end

      holders = trace |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1) |> Enum.dedup()
      assert Enum.take(holders, 4) == [:a, :b, :a, :b]
    end

    test "one s port: an 11-tick cycle, 9 ticks free and 2 blocked (release, wrap)" do
      trace = run([:a], 33)
      blocked = for {t, _, b} <- trace, MapSet.member?(b, :a), do: t
      assert blocked == [10, 11, 21, 22, 32, 33]
    end

    test "no new turn while an s port is busy" do
      trace =
        run([:a, :b], 30, fn t -> if t in 10..20, do: MapSet.new([:b]), else: MapSet.new() end)

      # a's turn ends at tick 10 but b is busy until 20: nobody gets one
      assert for({t, nil, _} <- trace, do: t) |> Enum.min() == 10
      assert {21, :b, _} = Enum.find(trace, fn {t, h, _} -> t > 10 and h != nil end)
    end
  end

  test "the channel-access gate holds frames while the turn is elsewhere" do
    ca = %{FluxChannel.ChannelAccess.new() | turn_blocked: true}
    assert {:wait, 100, _} = FluxChannel.ChannelAccess.permit(ca, 0, 1)
    assert {:ok, _} = FluxChannel.ChannelAccess.permit(%{ca | turn_blocked: false}, 0, 1)
  end

  test "FlexNet-API ch_state: the RF channel's L1 bits, pushed again when they change" do
    me = self()

    rf =
      spawn_link(fn ->
        FluxChannel.PortMode.put_l1(0x10)
        send(me, :ready)

        receive do
          {:l1, b} -> FluxChannel.PortMode.put_l1(b) && send(me, :ready)
        end

        Process.sleep(:infinity)
      end)

    assert_receive :ready

    {:ok, st} =
      FluxChannel.FlexApi.LinkBackend.init(
        channels: [%{port_id: 1, mod: FluxChannel.KISS.Serial, channel: rf}],
        local: "N0AAA"
      )

    {pushes, st} = FluxChannel.FlexApi.LinkBackend.handle_action(:init, st)
    assert {:ch_state, 1, 0x10} in pushes
    send(rf, {:l1, 0x30})
    assert_receive :ready

    ch_states = fn {pushes, st} -> {for({:ch_state, _, _} = p <- pushes, do: p), st} end
    poll = fn st -> ch_states.(FluxChannel.FlexApi.LinkBackend.handle_info(:ch_poll, st)) end
    assert {[{:ch_state, 1, 0x30}], st} = poll.(st)
    assert {[], _} = poll.(st)
  end

  test "FlexNet-API: set_chmode reaches the port; ax_init reports the word" do
    {:ok, bus} = SharedBus.start_link()
    {:ok, ch} = BusChannel.start_link(bus: bus, port_mode: 0x0808)

    {:ok, st} =
      FluxChannel.FlexApi.LinkBackend.init(
        channels: [%{port_id: 3, mod: BusChannel, channel: ch}],
        local: "N0AAA"
      )

    {pushes, st} = FluxChannel.FlexApi.LinkBackend.handle_action(:init, st)
    assert {:ch_mode, 3, 0x0808} in pushes
    FluxChannel.FlexApi.LinkBackend.handle_action({:set_chmode, 3, 0x8001}, st)
    assert PortMode.get(ch) == 0x8001

    assert FluxChannel.FlexApi.Protocol.decode_action(<<0x1D, 3, 0x01, 0x80>>) ==
             {:set_chmode, 3, 0x8001}

    assert FluxChannel.FlexApi.Protocol.encode_push({:ch_mode, 3, 0x8001}) ==
             <<0x8A, 3, 0x01, 0x80>>
  end
end
