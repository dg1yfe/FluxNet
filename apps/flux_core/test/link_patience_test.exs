defmodule FluxCore.L2.LinkPatienceTest do
  @moduledoc """
  How long a silent peer is tolerated. The measured round trip may make the
  retries quicker than the configured t1; it does not make the link give up
  sooner than the configured t1 and n2 describe. A routing link with the
  default timing is held as long as FlexNet holds one.
  """
  use ExUnit.Case, async: true
  import FluxCore.LinkHelper
  alias FluxCore.AX25.Frame
  alias FluxCore.L2.Link
  alias FluxCore.L3.{Neighbor, Peer, Router}

  # t1 = 400 ms, n2 = 3: 0.4 + 0.8 + 1.6 = 2.8 s; on a fast link the measured
  # round trip alone would allow 0.1 + 0.2 + 0.4 = 0.7 s
  @timing [t1: 400, t3: 60_000, n2: 3]

  defp now, do: System.monotonic_time(:millisecond)

  # exchange until the measured round trip is as short as it gets
  defp fast(a) do
    for n <- 0..29 do
      Link.send_data(a, "x")
      assert %Frame{type: :i} = next_tx(2_000)
      from_peer(a, Frame.rr(rem(n + 1, 8), false, false))
    end

    assert Link.srtt(a) < 150
    a
  end

  defp sent_until_disconnected(a, acc \\ []) do
    receive do
      {:tx, bytes} ->
        {:ok, f} = Frame.decode(bytes)
        sent_until_disconnected(a, [f | acc])

      {:l2, ^a, {:disconnected, reason}} ->
        {reason, Enum.reverse(acc)}
    after
      10_000 -> flunk("still trying")
    end
  end

  test "a silent peer on a fast link is polled for as long as t1 and n2 say" do
    {:ok, a} = start(@timing)
    a = a |> bring_up() |> fast()
    t0 = now()
    Link.send_data(a, "into the void")
    assert {:timeout, sent} = sent_until_disconnected(a)
    assert now() - t0 >= 2_750
    # quick retries first, and they go on: the peer is asked again and again
    assert Enum.count(sent, &(&1.type == :rr and &1.pf)) >= 6
  end

  test "calling again on such a link takes as long as the first call" do
    {:ok, a} = start(@timing)
    a = a |> bring_up() |> fast()
    from_peer(a, Frame.disc(true))
    assert_receive {:l2, ^a, {:disconnected, :remote}}, 2_000
    drain_tx()
    t0 = now()
    Link.connect(a)
    assert {:timeout, sent} = sent_until_disconnected(a)
    assert now() - t0 >= 2_750
    assert Enum.count(sent, &(&1.type == :sabm)) >= 6
  end

  test "an answer late in that time keeps the link" do
    {:ok, a} = start(@timing)
    a = a |> bring_up() |> fast()
    Link.send_data(a, "late")
    assert %Frame{type: :i} = next_tx()
    Process.sleep(1_800)
    drain_tx()
    from_peer(a, Frame.rr(rem(31, 8), false, true))
    Process.sleep(200)
    assert Link.state(a) == :connected
    assert Link.queued(a) == 0
  end

  test "a lower bound can be set; a link that is slower anyway is not changed" do
    {:ok, a} = start(t1: 100, t3: 60_000, n2: 2, patience: 1_500)
    a = bring_up(a)
    t0 = now()
    Link.send_data(a, "x")
    assert {:timeout, _} = sent_until_disconnected(a)
    assert now() - t0 >= 1_450

    {:ok, b} = start(t1: 200, t3: 60_000, n2: 3, patience: 100)
    b = bring_up(b)
    Link.send_data(b, "x")
    assert {:timeout, sent} = sent_until_disconnected(b)
    assert Enum.count(sent, &(&1.type == :rr)) == 2
  end

  describe "routing links" do
    test "default timing: held 80 s and called for 53 s, as FlexNet does" do
      for opts <- [[], [t1: 3_000, t3: 180_000, t1_max: 30_000, n2: 4]] do
        held = Link.routing_timing(opts)
        assert {held[:patience], held[:connect_patience]} == {80_000, 53_000}
      end
    end

    test "a changed [timing] is left as it is" do
      for opts <- [[t1: 500], [n2: 2], [t1_max: 10_000]] do
        assert Link.routing_timing(opts) == opts
      end
    end

    test "both kinds of routing link use it" do
      tx = fn _ -> :ok end

      for {module, mode} <- [{Neighbor, []}, {Peer, [mode: :connected]}] do
        router =
          start_supervised!({Router, mode ++ [locals: ["N0AAA"]]}, id: {:router, module})

        opts = [router: router, local: "N0AAA", neighbor: "N0BBB", tx: tx]
        pid = start_supervised!({module, opts}, id: module)
        {_, data} = :sys.get_state(module.link(pid))
        assert {data.patience, data.connect_patience} == {80_000, 53_000}
      end
    end
  end
end
