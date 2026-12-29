defmodule FluxCore.L2.LinkBusyTest do
  @moduledoc """
  The own-receiver-busy condition (AX.25 6.4.2.2 and 6.4.10): while the owner
  cannot take data, I-frames are neither delivered nor acknowledged.
  """
  use ExUnit.Case, async: true
  import FluxCore.LinkHelper
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  defp up(opts \\ []) do
    {:ok, a} = start(Keyword.merge([t1: 5_000, t3: 60_000, n2: 5], opts))
    bring_up(a)
  end

  # a link whose owner is busy, its RNR already taken
  defp busy(opts \\ []) do
    a = up(opts)
    Link.set_busy(a, true)
    %Frame{type: :rnr} = next_tx()
    a
  end

  defp i(ns, nr, info, pf \\ false), do: Frame.info(ns, nr, info, pf)

  defp sent, do: drain_tx([], 60)

  defp brief(frames), do: Enum.map(frames, &{&1.type, &1.command, &1.pf, &1.nr})

  test "becoming busy sends RNR once, with the current N(R)" do
    a = up()
    from_peer(a, i(0, 0, "one"))
    assert %Frame{type: :rr, nr: 1} = next_tx()
    Link.set_busy(a, true)
    Link.set_busy(a, true)
    assert brief(sent()) == [{:rnr, false, false, 1}]
  end

  test "an I-frame while busy: discarded, V(R) unchanged, its N(R) still counts" do
    a = up()
    Link.send_data(a, "mine")
    assert %Frame{type: :i, ns: 0} = next_tx()
    Link.set_busy(a, true)
    assert %Frame{type: :rnr, nr: 0} = next_tx()
    from_peer(a, i(0, 1, "theirs"))
    assert brief(sent()) == [{:rnr, false, false, 0}]
    assert Link.queued(a) == 0, "our frame is acknowledged"
    refute_received {:l2, ^a, {:data, _}}
  end

  test "with P the answer is one RNR with F, in or out of sequence" do
    a = busy()

    for ns <- [0, 2] do
      from_peer(a, i(ns, 0, "x", true))
      assert brief(sent()) == [{:rnr, false, true, 0}]
    end

    refute_received {:l2, ^a, {:data, _}}
  end

  test "a burst gets one RNR, and no REJ for what is out of sequence" do
    a = busy(notify_tx: true)
    # a peer that did not hear the RNR, twice over, wrapping modulo 8
    for _ <- 1..2 do
      for ns <- 0..6, do: from_peer(a, i(ns, 0, "burst #{ns}"))
      assert brief(sent()) == [{:rnr, false, false, 0}]
    end

    # nothing of this burst starts at V(R): the peer's poll gets the answer
    for ns <- 1..3, do: from_peer(a, i(ns, 0, "rest"))
    assert sent() == []
    assert Link.state(a) == :connected
    refute_received {:l2, ^a, {:data, _}}
    # 0x08 = a REJ of ours is outstanding
    refute_received {:l2, ^a, {:tx_status, _, 0x08}}
  end

  test "RR, RNR and REJ are handled while busy; a poll gets RNR F" do
    a = busy()
    Link.send_data(a, "one")
    Link.send_data(a, "two")
    assert [%Frame{type: :i, ns: 0, nr: 0}, %Frame{type: :i, ns: 1, nr: 0}] = sent()

    from_peer(a, Frame.rej(0, false, false))
    assert [%Frame{ns: 0, nr: 0, info: "one"}, %Frame{ns: 1, nr: 0, info: "two"}] = sent()

    from_peer(a, Frame.rnr(1, true, true))
    assert brief(sent()) == [{:rnr, false, true, 0}]
    Link.send_data(a, "three")
    assert sent() == [], "the peer is busy too"

    from_peer(a, Frame.rr(2, true, true))
    assert [{:i, true, false, 0}, {:rnr, false, true, 0}] = Enum.sort(brief(sent()))
  end

  test "ready again after discarding: REJ command with P, answered in timer recovery" do
    a = busy()
    from_peer(a, i(0, 0, "lost"))
    sent()
    Link.set_busy(a, false)
    assert brief(sent()) == [{:rej, true, true, 0}]
    assert Link.state(a) == :timer_recovery

    from_peer(a, i(0, 0, "lost"))
    assert_receive {:l2, ^a, {:data, "lost"}}, 500
    assert %Frame{type: :rr, nr: 1} = next_tx()
    from_peer(a, Frame.rr(0, false, true))
    assert Link.state(a) == :connected
  end

  test "ready again with nothing discarded: RR command with P" do
    a = busy()
    Link.set_busy(a, false)
    assert brief(sent()) == [{:rr, true, true, 0}]
    from_peer(a, Frame.rr(0, false, true))
    assert Link.state(a) == :connected
    Link.set_busy(a, false)
    assert sent() == [], "not busy: nothing to say"
  end

  test "a lost RR or REJ is made good by our own enquiry (T1)" do
    for discard? <- [false, true] do
      a = busy(t1: 80, n2: 10)

      if discard? do
        from_peer(a, i(0, 0, "x"))
        next_tx()
      end

      Link.set_busy(a, false)
      %Frame{pf: true, command: true} = next_tx()
      # unanswered: T1 asks again
      assert %Frame{type: :rr, command: true, pf: true, nr: 0} = next_tx(500)
      from_peer(a, Frame.rr(0, false, true))
      assert Link.state(a) == :connected
      sent()
    end
  end

  test "timer recovery: discarded the same way, and cleared without a second poll" do
    a = up(t1: 100, n2: 10)
    Link.send_data(a, "hi")
    assert %Frame{type: :i} = next_tx()
    assert %Frame{type: :rr, command: true, pf: true} = next_tx(500)
    assert Link.state(a) == :timer_recovery

    Link.set_busy(a, true)
    assert %Frame{type: :rnr, command: false, pf: false} = next_tx()
    from_peer(a, i(0, 0, "x", true))
    assert %Frame{type: :rnr, command: false, pf: true, nr: 0} = next_tx()
    refute_received {:l2, ^a, {:data, _}}

    Link.set_busy(a, false)
    assert %Frame{type: :rej, command: false, pf: false, nr: 0} = next_tx()
    from_peer(a, Frame.rr(1, false, true))
    assert Link.state(a) == :connected
  end

  test "a busy peer gets no I-frames, not even repeated ones" do
    a = up(t1: 80, n2: 10)
    Link.send_data(a, "kept")
    assert %Frame{type: :i} = next_tx()
    from_peer(a, Frame.rnr(0, false, false))
    assert %Frame{type: :rr, command: true, pf: true} = next_tx(500)
    from_peer(a, Frame.rnr(0, false, true))
    assert Link.state(a) == :connected
    assert %Frame{type: :rr, command: true, pf: true} = next_tx(500), "polled again, no I-frame"
    from_peer(a, Frame.rr(0, false, true))
    assert %Frame{type: :i, ns: 0, info: "kept"} = next_tx()
  end

  test "a busy peer is polled on a timer that other traffic does not restart" do
    a = up(t1: 200, n2: 10)
    Link.send_data(a, "held")
    assert %Frame{type: :i} = next_tx()
    from_peer(a, Frame.rnr(1, false, false))
    Link.send_data(a, "queued")

    # the peer's own data keeps coming, more often than T1
    polls =
      for ns <- 0..11, reduce: [] do
        acc ->
          from_peer(a, i(ns, 1, "from the busy side"))
          Process.sleep(50)
          acc ++ Enum.filter(drain_tx([], 1), & &1.command)
      end

    assert [%Frame{type: :rr, pf: true} | _] = polls
    from_peer(a, Frame.rr(1, false, true))
    assert Enum.any?(sent(), &(&1.type == :i and &1.info == "queued"))
  end

  test "disconnecting while busy, and a new connection starts ready" do
    a = busy()
    Link.disconnect(a)
    assert %Frame{type: :disc} = next_tx()
    from_peer(a, Frame.ua(true))
    assert_receive {:l2, ^a, {:disconnected, :local}}, 500
    bring_up(a)
    from_peer(a, i(0, 0, "new"))
    assert_receive {:l2, ^a, {:data, "new"}}, 500

    for frame <- [Frame.disc(true), Frame.dm(false)] do
      Link.set_busy(a, true)
      from_peer(a, frame)
      assert_receive {:l2, ^a, {:disconnected, :remote}}, 500
      sent()
      bring_up(a)
      from_peer(a, i(0, 0, "again"))
      assert_receive {:l2, ^a, {:data, "again"}}, 500
      assert %Frame{type: :rr, nr: 1} = next_tx()
    end
  end

  test "a peer's reset does not make the owner ready: UA, then RNR" do
    a = busy()
    from_peer(a, i(0, 0, "x"))
    sent()
    from_peer(a, Frame.sabm(true))
    assert [{:ua, false, true, _}, {:rnr, false, false, 0}] = brief(sent())
    from_peer(a, i(0, 0, "after reset"))
    assert brief(sent()) == [{:rnr, false, false, 0}]
    refute_received {:l2, ^a, {:data, _}}
    Link.set_busy(a, false)
    assert brief(sent()) == [{:rej, true, true, 0}]
  end

  describe "DAMA" do
    defp dama(a, frame, role) do
      mine = %{frame | dest: Address.parse("AAA-1"), src: Address.parse("BBB-2")}
      Link.deliver(a, Frame.encode(mine), %{role: role, coord: self(), scale: 16})
    end

    # a marked poll: the DAMA bit is a reserved bit of the source SSID octet, cleared
    defp marked(a, frame) do
      bytes =
        Frame.encode(%{frame | dest: Address.parse("AAA-1"), src: Address.parse("BBB-2")})

      <<head::binary-size(13), ssid, rest::binary>> = bytes
      bytes = <<head::binary, Bitwise.band(ssid, 0xDF), rest::binary>>
      true = FluxCore.Dama.marked?(bytes)
      Link.deliver(a, bytes, %{role: :auto, coord: self(), scale: 16})
    end

    defp slave do
      a = up()
      marked(a, Frame.rr(0, true, true))
      assert %Frame{type: :rr, command: false, pf: true} = next_tx()
      a
    end

    test "a slave says busy and ready only in the answer to a poll" do
      a = slave()
      Link.set_busy(a, true)
      assert sent() == []
      marked(a, i(0, 0, "x"))
      marked(a, i(1, 0, "y"))
      assert sent() == [], "no poll yet"
      marked(a, i(0, 0, "x", true))
      assert brief(sent()) == [{:rnr, false, true, 0}]
      marked(a, Frame.rr(0, true, true))
      assert brief(sent()) == [{:rnr, false, true, 0}]
      from_reset = Frame.sabm(true)
      marked(a, from_reset)
      assert [{:ua, false, true, _}] = brief(sent())
      marked(a, i(0, 0, "x"))
      Link.set_busy(a, false)
      assert sent() == []
      marked(a, Frame.rr(0, true, true))
      assert brief(sent()) == [{:rej, false, true, 0}]
      marked(a, Frame.rr(0, true, true))
      assert brief(sent()) == [{:rr, false, true, 0}]
      refute_received {:l2, ^a, {:data, _}}
    end

    test "a slave ready again: the resent frame as the poll is taken, a later one gets REJ F" do
      for {ns, expect} <- [{0, {:rr, false, true, 1}}, {1, {:rej, false, true, 0}}] do
        a = slave()
        Link.set_busy(a, true)
        marked(a, i(0, 0, "x", true))
        sent()
        Link.set_busy(a, false)
        marked(a, i(ns, 0, "z", true))
        assert brief(sent()) == [expect]
      end
    end

    test "a busy master polls with RNR, sends its own data, then REJ and no poll of its own" do
      a = up()
      dama(a, Frame.rr(0, false, false), :master)
      Link.set_busy(a, true)
      assert %Frame{type: :rnr} = next_tx()
      dama(a, i(0, 0, "x"), :master)
      assert brief(sent()) == [{:rnr, false, false, 0}]
      send(self(), :nothing)
      :gen_statem.cast(a, {:dama_poll, 16})
      assert brief(sent()) == [{:rnr, true, true, 0}]
      Link.send_data(a, "mine")
      :gen_statem.cast(a, {:dama_poll, 16})
      assert [%Frame{type: :i, ns: 0, nr: 0, info: "mine"}] = sent()
      Link.set_busy(a, false)
      assert brief(sent()) == [{:rej, false, false, 0}]
      assert Link.state(a) == :connected
      refute_received {:l2, ^a, {:data, _}}
    end
  end

  describe "two links" do
    # A wire between two links that loses what `drop` says, and notes each frame.
    defp pair(opts) do
      test = self()
      wire = spawn_link(fn -> wire(%{}, fn _, _ -> false end, test) end)
      tx = fn from -> &send(wire, {:frame, from, &1}) end
      opts = Keyword.merge([t1: 100, t3: 300, n2: 40, owner: test], opts)
      {:ok, a} = Link.start_link([local: "AAA", remote: "BBB", tx: tx.(:a)] ++ opts)
      {:ok, b} = Link.start_link([local: "BBB", remote: "AAA", tx: tx.(:b)] ++ opts)
      send(wire, {:links, %{a: b, b: a}})
      Link.connect(a)
      assert_receive {:l2, ^a, :connected}, 1_000
      assert_receive {:l2, ^b, :connected}, 1_000
      {a, b, wire}
    end

    defp wire(links, drop, test) do
      receive do
        {:links, links} ->
          wire(links, drop, test)

        {:drop, fun} ->
          wire(links, fun, test)

        {:frame, from, bytes} ->
          {:ok, f} = Frame.decode(bytes)
          unless drop.(from, f), do: Link.deliver(Map.fetch!(links, from), bytes)
          wire(links, drop, test)
      end
    end

    defp drop(wire, fun), do: send(wire, {:drop, fun})

    defp take(link, n) do
      for _ <- 1..n do
        assert_receive {:l2, ^link, {:data, line}}, 5_000
        line
      end
    end

    defp lines(tag, n), do: Enum.map(1..n, &"#{tag} #{&1}")

    defp stalled(a, b) do
      Link.set_busy(b, true)
      for line <- lines("a", 50), do: Link.send_data(a, line)
      Process.sleep(500)
      refute_received {:l2, ^b, {:data, _}}
      assert Link.queued(a) == 50, "nothing was acknowledged"
      assert Link.state(a) in [:connected, :timer_recovery]
    end

    defp resumed(b) do
      assert take(b, 50) == lines("a", 50)
      refute_receive {:l2, ^b, {:data, _}}, 300
    end

    test "a long stall, then every line once and in order (sequence wraps)" do
      {a, b, _} = pair([])
      stalled(a, b)
      Link.set_busy(b, false)
      resumed(b)
    end

    test "the RNR is lost, and then every RNR: still nothing is taken" do
      {a, b, wire} = pair([])
      drop(wire, fn from, f -> from == :b and f.type == :rnr and not f.pf end)
      stalled(a, b)
      drop(wire, fn _, _ -> false end)
      Link.set_busy(b, false)
      resumed(b)
    end

    test "every RR and REJ without F is lost when the busy one is ready" do
      {a, b, wire} = pair([])
      stalled(a, b)
      test = self()

      drop(wire, fn
        :b, %Frame{type: type, command: true, pf: true} when type in [:rr, :rej] ->
          # only the first: the one that says "ready"
          first? = Process.put(:dropped, true) == nil
          if first?, do: send(test, {:lost, type})
          first?

        _, _ ->
          false
      end)

      Link.set_busy(b, false)
      assert_receive {:lost, _}, 1_000
      resumed(b)
    end

    test "the RR is lost while data keeps coming the other way" do
      {a, b, wire} = pair(t3: 60_000)
      Link.set_busy(b, true)
      for line <- lines("a", 10), do: Link.send_data(a, line)
      Process.sleep(300)
      drop(wire, fn from, f -> from == :b and f.type in [:rr, :rej] end)
      Link.set_busy(b, false)
      Process.sleep(20)
      drop(wire, fn _, _ -> false end)

      feeder =
        spawn_link(fn ->
          for i <- 1..100 do
            Link.send_data(b, "x#{i}")
            Process.sleep(40)
          end
        end)

      assert take(b, 10) == lines("a", 10)
      Process.unlink(feeder)
      Process.exit(feeder, :kill)
    end

    test "both busy, each freed in turn: neither direction stops" do
      {a, b, _} = pair([])
      Link.set_busy(a, true)
      Link.set_busy(b, true)
      for line <- lines("a", 30), do: Link.send_data(a, line)
      for line <- lines("b", 30), do: Link.send_data(b, line)
      Process.sleep(500)
      refute_received {:l2, _, {:data, _}}

      Link.set_busy(b, false)
      assert take(b, 30) == lines("a", 30)
      refute_received {:l2, ^a, {:data, _}}
      Link.set_busy(a, false)
      assert take(a, 30) == lines("b", 30)
      refute_receive {:l2, _, {:data, _}}, 300
    end

    test "busy on and off during a transfer: no duplicate, no gap" do
      {a, b, _} = pair([])
      for line <- lines("a", 300), do: Link.send_data(a, line)

      got =
        Enum.flat_map(1..20, fn _ ->
          part = take(b, 10)
          Link.set_busy(b, true)
          Process.sleep(5)
          Link.set_busy(b, false)
          part
        end)

      assert got ++ take(b, 100) == lines("a", 300)
      refute_receive {:l2, ^b, {:data, _}}, 300
    end
  end
end
