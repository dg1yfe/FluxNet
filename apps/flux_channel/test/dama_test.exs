defmodule FluxChannel.DamaTest do
  @moduledoc """
  DAMA master and slave against a scripted peer (the spec's vectors V1-V11).
  Port g is FluxNet's (a link on it); the test plays the peer on port p and
  watches the air there.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.PortMode, as: M

  @m M.dama_master()
  @u M.refuse_dama()

  setup do
    prev = Application.get_env(:flux_core, :dama)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:flux_core, :dama, prev),
        else: Application.delete_env(:flux_core, :dama)
    end)

    :ok
  end

  defp ports(mode) do
    {:ok, bus} = SharedBus.start_link()
    {:ok, g} = BusChannel.start_link(bus: bus, port_mode: mode)
    {:ok, p} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(g), BusChannel.ref(p))
    :ok = FluxChannel.Monitor.subscribe(p)
    %{g: g, p: p}
  end

  defp link(ctx, opts \\ []) do
    {:ok, l} =
      Link.start_link(
        [local: "N0FLX", remote: "N0B", tx: &BusChannel.send_frame(ctx.g, &1), owner: self()] ++
          opts
      )

    :ok = BusChannel.attach(ctx.g, "N0FLX", "N0B", l)
    l
  end

  # a frame from the peer N0B to N0FLX
  defp peer(ctx, %Frame{} = f, marked \\ false) do
    f = %{f | dest: Address.parse("N0FLX"), src: Address.parse("N0B"), dama: marked}
    BusChannel.send_frame(ctx.p, Frame.encode(f))
  end

  # the next frame N0FLX put on air, within `ms`
  defp air(ms \\ 1_000) do
    receive do
      {:ax25_monitor, %Frame{src: %Address{call: "N0FLX"}} = f} -> f
      {:ax25_monitor, _} -> air(ms)
    after
      ms -> nil
    end
  end

  defp drain do
    receive do
      {:ax25_monitor, _} -> drain()
    after
      0 -> :ok
    end
  end

  # B connects to the master's link and gets UA
  defp connected_master(mode, opts \\ []) do
    ctx = ports(mode)
    l = link(ctx, opts)
    peer(ctx, Frame.sabm(true))
    assert %Frame{type: :ua, dama: true} = air()
    assert_receive {:l2, ^l, :connected}
    Map.put(ctx, :l, l)
  end

  defp rr_f(ctx, nr), do: peer(ctx, Frame.rr(nr, false, true))

  # ---- master ------------------------------------------------------------------------
  @tag timeout: 30_000
  test "V1: an idle link is polled with marked RR P, every 5th pass", _ do
    ctx = connected_master(@m)

    polls =
      for _ <- 1..3 do
        assert %Frame{type: :rr, command: true, pf: true, dama: true} = air(4_000)
        t = System.monotonic_time(:millisecond)
        rr_f(ctx, 0)
        t
      end

    gaps = polls |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)
    # F sets the timer to 0, then 4 passes of 0.6 s without a selection
    for g <- gaps, do: assert(g in 2_200..3_300, "gap #{g} ms")
  end

  test "data: bursts up to the adaptive window (2, then +1), P on the last; an F only restarts the pass" do
    ctx = connected_master(@m)
    drain()
    for i <- 1..5, do: Link.send_data(ctx.l, "data #{i}")

    # window 2 at first
    burst = for _ <- 1..2, do: air(4_000)

    assert Enum.map(burst, &{&1.type, &1.ns, &1.pf, &1.dama}) ==
             [{:i, 0, false, true}, {:i, 1, true, true}]

    assert air(400) == nil

    # everything acknowledged: the window grows to 3; the next poll comes a
    # pass later (0.8 s), not on the next tick
    rr_f(ctx, 2)
    t = System.monotonic_time(:millisecond)
    burst = for _ <- 1..3, do: air(2_000)
    assert (System.monotonic_time(:millisecond) - t) in 600..1_100
    assert Enum.map(burst, &{&1.ns, &1.pf}) == [{2, false}, {3, false}, {4, true}]
  end

  @tag timeout: 30_000
  test "a station that stops answering is dropped silently when T1 runs out" do
    Application.put_env(:flux_core, :dama, tick_ms: 5)
    ctx = connected_master(@m)
    drain()
    # T1 = 900 ticks (4.5 s here) from the first unanswered poll
    assert_receive {:l2, l, {:disconnected, :timeout}} when l == ctx.l, 15_000
    frames = Stream.repeatedly(fn -> air(0) end) |> Enum.take_while(&(&1 != nil))
    refute Enum.any?(frames, &(&1.type in [:disc, :dm]))
  end

  test "the master's poll timer stands still while the channel is busy (DCD/PTT/RX)" do
    ctx = connected_master(@m)
    assert %Frame{type: :rr, pf: true} = air(4_000)
    rr_f(ctx, 0)
    :ets.insert(:flux_port_modes, {{ctx.g, :l1}, 0x10})
    assert air(4_000) == nil
    :ets.insert(:flux_port_modes, {{ctx.g, :l1}, 0})
    assert %Frame{type: :rr, pf: true} = air(4_000)
  end

  test "scale: the idle pass interval is 6 + scale x 10 / 512 ticks" do
    ctx = connected_master(@m)
    :ets.insert(:flux_port_modes, {{ctx.g, :scale}, 512})
    coord = FluxChannel.PortMode.dama(ctx.g)

    seen =
      for _ <- 1..40, reduce: 0 do
        top ->
          Process.sleep(50)
          max(top, FluxChannel.Dama.info(coord).pass_timer)
      end

    # 16 ticks after a pass without a selection (6 with scale 0)
    assert seen in 13..16
  end

  test "V6: a UI frame on a master port is marked and waits for the poll window" do
    ctx = connected_master(@m)
    assert %Frame{type: :rr, pf: true} = air(4_000)
    # the port is blocked now; a beacon waits for the next selection
    ui = %Frame{
      Frame.ui("beacon", 0xF0)
      | dest: Address.parse("QST"),
        src: Address.parse("N0FLX")
    }

    BusChannel.send_frame(ctx.g, Frame.encode(ui))
    assert air(300) == nil
    # it goes when the block ends (the next selection, or 1 s at most)
    assert %Frame{type: :ui, dama: true, info: "beacon"} = air(3_000)
  end

  defp await(type, ms) do
    case air(ms) do
      %Frame{type: ^type} = f -> f
      nil -> nil
      _ -> await(type, ms)
    end
  end

  # ---- slave -------------------------------------------------------------------------
  # FluxNet's link connects to the master N0B: SABM with P under normal access,
  # N0B's marked UA makes the link a slave link.
  defp connected_slave(mode \\ 0) do
    ctx = ports(mode)
    l = link(ctx)
    Link.connect(l)
    assert %Frame{type: :sabm, pf: true, dama: false} = air()
    peer(ctx, Frame.ua(true), true)
    assert_receive {:l2, ^l, :connected}
    Process.sleep(50)
    Map.put(ctx, :l, l)
  end

  test "V7: a slave sends only when polled, then F and its I-frames in one burst" do
    ctx = connected_slave()
    Link.send_data(ctx.l, "one")
    Link.send_data(ctx.l, "two")
    assert air(500) == nil

    peer(ctx, Frame.rr(0, true, true), true)
    burst = for _ <- 1..3, do: air(500)
    assert Enum.map(burst, &{&1.type, &1.pf}) == [{:rr, true}, {:i, false}, {:i, false}]
    assert air(300) == nil
  end

  test "V8: an unmarked poll opens nothing and ends slave mode (about 2 s later)" do
    ctx = connected_slave()
    peer(ctx, Frame.rr(0, true, true), false)
    # the RR F is held while the port is still in slave mode
    assert air(1_500) == nil
    assert %Frame{type: :rr, pf: true, command: false} = air(1_000)
  end

  test "V9: a connect in slave mode: SABM without P, inside the next poll opening" do
    ctx = connected_slave()

    {:ok, c} =
      Link.start_link(
        local: "N0FLX",
        remote: "N0C",
        tx: &BusChannel.send_frame(ctx.g, &1),
        owner: self()
      )

    :ok = BusChannel.attach(ctx.g, "N0FLX", "N0C", c)
    Link.connect(c)
    assert air(500) == nil
    peer(ctx, Frame.rr(0, true, true), true)
    # in the opening: the held SABM first (FluxNet sends what it held first), and the F
    opening = [air(500), air(500)]
    assert Enum.any?(opening, &match?(%Frame{type: :rr, pf: true}, &1))

    assert Enum.any?(
             opening,
             &match?(%Frame{type: :sabm, pf: false, dest: %Address{call: "N0C"}}, &1)
           )
  end

  test "V10: the last slave link ends: normal access about 2 s later (10 ticks + the final block)" do
    ctx = connected_slave()
    # a marked DISC with P is a poll too: the UA goes in its opening
    peer(ctx, Frame.disc(true), true)
    assert_receive {:l2, _, {:disconnected, :remote}}
    assert %Frame{type: :ua} = air(500)
    # after the opening has closed
    Process.sleep(150)
    t = System.monotonic_time(:millisecond)
    ui = %Frame{Frame.ui("hello", 0xF0) | dest: Address.parse("QST"), src: Address.parse("N0FLX")}
    BusChannel.send_frame(ctx.g, Frame.encode(ui))
    assert %Frame{type: :ui, dama: false} = air(3_000)
    assert (System.monotonic_time(:millisecond) - t) in 1_500..2_300
  end

  test "a held slave link the application disconnects: no DISC, later polls get DM F" do
    ctx = connected_slave()
    Link.disconnect(ctx.l)
    assert_receive {:l2, _, {:disconnected, :local}}
    assert air(500) == nil
    peer(ctx, Frame.rr(0, true, true), true)
    assert %Frame{type: :dm, pf: true} = air(500)
  end

  test "V11: port u: a marked poll gets DAMA master not allowed, then DISC" do
    ctx = ports(@u)
    l = link(ctx)
    peer(ctx, Frame.sabm(true))
    assert %Frame{type: :ua} = air()
    assert_receive {:l2, ^l, :connected}
    peer(ctx, Frame.rr(0, true, true), true)
    assert %Frame{type: :rr, pf: true, command: false} = air()
    assert %Frame{type: :i, info: "DAMA master not allowed"} = air()
    rr_f(ctx, 1)
    assert %Frame{type: :disc} = await(:disc, 2_000)
  end

  test "marking: digipeated frames pass a master port unchanged; the mark survives decode/encode" do
    ctx = ports(@m)
    Process.sleep(150)

    f = %Frame{
      Frame.ui("x", 0xF0)
      | dest: Address.parse("QST"),
        src: Address.parse("N0FLX"),
        digis: [%{Address.parse("N0DIG") | command: true}]
    }

    BusChannel.send_frame(ctx.g, Frame.encode(f))
    assert %Frame{dama: false} = air()

    bytes = Frame.encode(%{f | dama: true, digis: []})
    assert FluxCore.Dama.marked?(bytes)
    {:ok, back} = Frame.decode(bytes)
    assert back.dama and Frame.encode(back) == bytes
  end
end
