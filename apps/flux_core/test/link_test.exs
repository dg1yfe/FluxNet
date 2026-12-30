defmodule FluxCore.L2.LinkTest do
  use ExUnit.Case, async: true
  import FluxCore.LinkHelper
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  describe "link setup" do
    test "outgoing connect: SABM then UA → connected" do
      {:ok, a} = start(t1: 200, n2: 5)
      Link.connect(a)
      assert %Frame{type: :sabm, command: true} = next_tx()
      from_peer(a, Frame.ua(true))
      assert_receive {:l2, ^a, :connected}, 500
      assert Link.state(a) == :connected
    end

    test "srtt/1 reads the smoothed RTT, starting at the configured T1" do
      {:ok, a} = start(t1: 700, n2: 5)
      assert Link.srtt(a) == 700
    end

    test "incoming connect: SABM → UA, notify connected" do
      {:ok, a} = start(t1: 200, n2: 5)
      from_peer(a, Frame.sabm(true))
      assert %Frame{type: :ua, command: false} = next_tx()
      assert_receive {:l2, ^a, :connected}, 500
      assert Link.state(a) == :connected
    end

    test "connect refused: DM → disconnected" do
      {:ok, a} = start(t1: 200, n2: 5)
      Link.connect(a)
      assert %Frame{type: :sabm} = next_tx()
      from_peer(a, Frame.dm(true))
      assert_receive {:l2, ^a, {:disconnected, :refused}}, 500
    end
  end

  describe "information transfer" do
    setup do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
      %{a: bring_up(a)}
    end

    test "sends an I-frame and clears it on RR ack", %{a: a} do
      Link.send_data(a, "hello")
      assert %Frame{type: :i, ns: 0, nr: 0, info: "hello"} = next_tx()
      # peer acks: its V(R) is now 1
      from_peer(a, Frame.rr(1, false, false))
      # nothing further should be retransmitted
      assert drain_tx() == []
      assert Link.state(a) == :connected
    end

    test "send_data/3 sends I-frames with the given PID, retransmits keep it", %{a: a} do
      Link.send_data(a, "ip", 0xCC)
      assert %Frame{type: :i, ns: 0, pid: 0xCC, info: "ip"} = next_tx()
      Link.send_data(a, "text")
      assert %Frame{type: :i, ns: 1, pid: 0xF0, info: "text"} = next_tx()
      # REJ(0) -> both are retransmitted with their own PIDs
      from_peer(a, Frame.rej(0, false, false))

      assert [%Frame{ns: 0, pid: 0xCC}, %Frame{ns: 1, pid: 0xF0}] =
               Enum.filter(drain_tx(), &(&1.type == :i))
    end

    test "data_pid: true also reports the I-frame's PID" do
      {:ok, b} = start(t1: 5_000, t3: 60_000, n2: 5, data_pid: true)
      b = bring_up(b)
      from_peer(b, Frame.info(0, 0, "ip", false, 0xCC))
      assert_receive {:l2, ^b, {:data, "ip", 0xCC}}, 500
    end

    test "delivers a received I-frame and acknowledges with RR", %{a: a} do
      from_peer(a, Frame.info(0, 0, "ping"))
      assert_receive {:l2, ^a, {:data, "ping"}}, 500
      assert %Frame{type: :rr, nr: 1} = next_tx()
    end
  end

  describe "error recovery (REJ)" do
    setup do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
      %{a: bring_up(a)}
    end

    test "out-of-sequence I-frame triggers a single REJ, then resyncs", %{a: a} do
      # expected N(S) is 0; send 1 out of order
      from_peer(a, Frame.info(1, 0, "future"))
      assert %Frame{type: :rej, nr: 0} = next_tx()
      # a second out-of-order frame does NOT re-REJ
      from_peer(a, Frame.info(2, 0, "future2"))
      assert drain_tx() == []
      # the expected frame arrives → delivered + RR, REJ condition cleared
      from_peer(a, Frame.info(0, 0, "now"))
      assert_receive {:l2, ^a, {:data, "now"}}, 500
      assert %Frame{type: :rr, nr: 1} = next_tx()
    end

    test "received REJ retransmits outstanding I-frames", %{a: a} do
      Link.send_data(a, "one")
      Link.send_data(a, "two")
      assert %Frame{type: :i, ns: 0, info: "one"} = next_tx()
      assert %Frame{type: :i, ns: 1, info: "two"} = next_tx()
      # peer rejects starting at 0
      from_peer(a, Frame.rej(0, false, false))
      assert %Frame{type: :i, ns: 0, info: "one"} = next_tx()
      assert %Frame{type: :i, ns: 1, info: "two"} = next_tx()
    end
  end

  describe "flow control (RNR)" do
    setup do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
      %{a: bring_up(a)}
    end

    test "holds I-frames while peer is busy, resumes on RR", %{a: a} do
      from_peer(a, Frame.rnr(0, false, false))
      Link.send_data(a, "waiting")
      assert drain_tx() == []
      from_peer(a, Frame.rr(0, false, false))
      assert %Frame{type: :i, ns: 0, info: "waiting"} = next_tx()
    end
  end

  describe "timer recovery (T1)" do
    test "T1 expiry polls with RR(P=1) and recovers on the final response" do
      {:ok, a} = start(t1: 80, t3: 60_000, n2: 6)
      bring_up(a)
      Link.send_data(a, "hi")
      assert %Frame{type: :i, ns: 0} = next_tx()
      # no ack → T1 fires → RR command poll
      assert %Frame{type: :rr, command: true, pf: true} = next_tx(500)
      assert Link.state(a) == :timer_recovery
      # peer answers the poll and acks
      from_peer(a, Frame.rr(1, false, true))
      assert drain_tx() == []
      assert Link.state(a) == :connected
    end

    test "gives up after N2 tries: DM + disconnect(:timeout)" do
      {:ok, a} = start(t1: 40, t3: 60_000, n2: 3)
      bring_up(a)
      Link.send_data(a, "hi")
      assert %Frame{type: :i, ns: 0} = next_tx()
      assert_receive {:l2, ^a, {:disconnected, :timeout}}, 2_000
      assert Link.state(a) == :disconnected
    end
  end

  describe "idle keepalive (T3)" do
    test "T3 expiry polls the link" do
      {:ok, a} = start(t1: 5_000, t3: 80, n2: 5)
      bring_up(a)
      # idle → T3 fires → RR command poll
      assert %Frame{type: :rr, command: true, pf: true} = next_tx(500)
      assert Link.state(a) == :timer_recovery
      from_peer(a, Frame.rr(0, false, true))
      assert Link.state(a) == :connected
    end
  end

  describe "protocol errors" do
    test "an N(R) outside the window drops the link with DM" do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
      bring_up(a)
      Link.send_data(a, "hi")
      assert %Frame{type: :i, ns: 0} = next_tx()
      # window is {0..1}; N(R)=5 is invalid
      from_peer(a, Frame.rr(5, false, false))
      assert %Frame{type: :dm} = next_tx()
      assert_receive {:l2, ^a, {:disconnected, :error}}, 500
      assert Link.state(a) == :disconnected
    end
  end

  describe ":paclen (N1) segmentation (D1)" do
    test "a long send goes out as I-frames of at most 256 info bytes" do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
      a = bring_up(a)
      data = :binary.copy("x", 600)
      Link.send_data(a, data, 0xF0)
      frames = for _ <- 1..3, do: next_tx()
      assert Enum.map(frames, &byte_size(&1.info)) == [256, 256, 88]
      assert Enum.map(frames, & &1.ns) == [0, 1, 2]
      assert Enum.map_join(frames, & &1.info) == data
    end

    test "a configured paclen, and :infinity for no segmentation" do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5, paclen: 100)
      a = bring_up(a)
      Link.send_data(a, :binary.copy("y", 150))
      assert [100, 50] == for(_ <- 1..2, do: byte_size(next_tx().info))

      {:ok, b} = start(t1: 5_000, t3: 60_000, n2: 5, paclen: :infinity)
      b = bring_up(b)
      Link.send_data(b, :binary.copy("z", 300))
      assert byte_size(next_tx().info) == 300
    end
  end

  describe "DM is the end in every state (D2)" do
    test "timer recovery: the poll answered with DM F disconnects" do
      {:ok, a} = start(t1: 5_000, t3: 100, n2: 5)
      a = bring_up(a)
      assert %Frame{type: :rr, pf: true, command: true} = next_tx(1_000), "T3 poll"
      from_peer(a, %{Frame.dm(true) | command: false})
      assert_receive {:l2, ^a, {:disconnected, :remote}}, 500
      assert Link.state(a) == :disconnected
    end

    test "connected and awaiting connection: DM disconnects; disconnected: ignored" do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
      a = bring_up(a)
      from_peer(a, Frame.dm(false))
      assert_receive {:l2, ^a, {:disconnected, :remote}}, 500
      from_peer(a, Frame.dm(false))
      assert next_tx(200) == :none, "no answer to a DM while disconnected"
      Link.connect(a)
      assert %Frame{type: :sabm} = next_tx()
      from_peer(a, Frame.dm(true))
      assert_receive {:l2, ^a, {:disconnected, :refused}}, 500
    end
  end

  describe "the owner's end ends the link" do
    test "a connected link sends DISC and stops; an idle one just stops" do
      for {up?, frames} <- [{true, [:disc]}, {false, []}] do
        test_pid = self()
        owner = spawn(fn -> receive do: (:go -> :ok) end)

        {:ok, a} =
          Link.start_link(
            local: "A",
            remote: "B",
            owner: owner,
            tx: fn b -> send(test_pid, {:tx, b}) end
          )

        Process.unlink(a)
        ref = Process.monitor(a)

        if up? do
          Link.deliver(
            a,
            Frame.encode(%{Frame.sabm(true) | dest: Address.parse("A"), src: Address.parse("B")})
          )

          assert_receive {:tx, _ua}, 500
        end

        send(owner, :go)
        assert_receive {:DOWN, ^ref, :process, ^a, :normal}, 1_000
        sent = for {:tx, b} <- drain(), do: elem(Frame.decode(b), 1).type
        assert sent == frames
      end
    end
  end

  describe "both ends call at once (AX.25: collision of equal commands)" do
    test "UA to the peer's SABM, connected only once our own is answered" do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
      Link.connect(a)
      assert %Frame{type: :sabm} = next_tx()
      from_peer(a, Frame.sabm(true))
      assert %Frame{type: :ua, pf: true} = next_tx()
      assert Link.state(a) == :awaiting_connection
      refute_received {:l2, ^a, :connected}
      from_peer(a, Frame.ua(true))
      assert_receive {:l2, ^a, :connected}, 500
      Link.send_data(a, "first")
      assert %Frame{type: :i, ns: 0, nr: 0} = next_tx()
    end

    test "the peer did not hear ours: it is repeated one T1 later, however backed off" do
      {:ok, a} = start(t1: 500, t3: 60_000, n2: 8)
      Link.connect(a)
      # the first and three repeats; the next one would be 4 s away
      for _ <- 1..4, do: assert(%Frame{type: :sabm} = next_tx(5_000))
      from_peer(a, Frame.sabm(true))
      assert %Frame{type: :ua} = next_tx()
      assert %Frame{type: :sabm} = next_tx(2_000)
      from_peer(a, Frame.ua(true))
      assert_receive {:l2, ^a, :connected}, 500
    end

    test "our UA and the peer's SABM in any order: nothing is lost or sent under old numbers" do
      for order <- [[:sabm, :ua], [:ua, :sabm]] do
        {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
        Link.connect(a)
        assert %Frame{type: :sabm} = next_tx()

        for step <- order do
          from_peer(a, if(step == :sabm, do: Frame.sabm(true), else: Frame.ua(true)))
        end

        assert_receive {:l2, ^a, :connected}, 500
        Link.send_data(a, "first")
        sent = drain_tx()
        assert [%Frame{type: :ua}] = Enum.filter(sent, &(&1.type == :ua)), inspect(order)
        assert %Frame{type: :i, ns: 0, nr: 0, info: "first"} = List.last(sent)
        from_peer(a, Frame.rr(1, false, false))
        assert drain_tx() == []
        assert Link.queued(a) == 0
      end
    end

    test "a SABM again before the peer was heard: data is sent again from N(S)=0, not dropped" do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5, notify_reset: true)
      a = bring_up(a)
      for n <- 1..6, do: Link.send_data(a, "line #{n}")
      assert length(drain_tx()) == 4
      from_peer(a, Frame.sabm(true))

      assert [%Frame{type: :ua} | again] = drain_tx()
      assert Enum.map(again, &{&1.ns, &1.info}) == for(n <- 0..3, do: {n, "line #{n + 1}"})
      assert Link.queued(a) == 6
      assert_received {:l2, ^a, :reset}

      from_peer(a, Frame.rr(4, false, false))
      assert Enum.map(drain_tx(), &{&1.ns, &1.info}) == [{4, "line 5"}, {5, "line 6"}]
    end

    test "a SABM after the peer was heard is a reset: what was under way is dropped" do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5, notify_reset: true)
      a = bring_up(a)
      Link.send_data(a, "old")
      assert %Frame{type: :i} = next_tx()
      from_peer(a, Frame.rr(0, false, false))
      from_peer(a, Frame.sabm(true))
      assert [%Frame{type: :ua}] = drain_tx()
      assert_receive {:l2, ^a, :reset}, 500
      assert Link.queued(a) == 0
    end
  end

  describe "two links calling each other" do
    # every frame goes to the test, which delivers it when and if it wants
    defp two do
      test = self()

      for {me, peer, tag} <- [{"N0AAA", "N0BBB", :a}, {"N0BBB", "N0AAA", :b}], into: %{} do
        {:ok, link} =
          Link.start_link(
            local: me,
            remote: peer,
            tx: fn bytes -> send(test, {:sent, tag, bytes}) end,
            owner: spawn(fn -> relay_events(test, tag) end),
            t1: 300,
            t3: 60_000,
            n2: 8
          )

        {tag, link}
      end
    end

    defp relay_events(test, tag) do
      receive do
        {:l2, _, event} ->
          send(test, {:event, tag, event})

          # each side greets as soon as it is connected
          if event == :connected, do: send(test, {:greet, tag})
          relay_events(test, tag)
      end
    end

    defp other(:a), do: :b
    defp other(:b), do: :a

    # deliver (or lose) frames in the order given, then all the rest as they come
    # a link's own notifications first, then the script, then everything else
    defp run(links, script, got) do
      receive do
        {:greet, _} = note -> note(links, script, got, note)
        {:event, _, _} = note -> note(links, script, got, note)
      after
        0 -> step(links, script, got)
      end
    end

    defp note(links, script, got, {:greet, tag}) do
      Link.send_data(links[tag], "greeting from #{tag}")
      run(links, script, got)
    end

    defp note(links, script, got, {:event, tag, {:data, data}}),
      do: run(links, script, [{tag, data} | got])

    defp note(_, _, _, {:event, _, {:disconnected, why}}), do: flunk("disconnected: #{why}")
    defp note(links, script, got, {:event, _, _}), do: run(links, script, got)

    defp step(links, [{action, from} | rest], got) do
      receive do
        {:sent, ^from, bytes} ->
          if action == :pass, do: Link.deliver(links[other(from)], bytes)
          Process.sleep(20)
          run(links, rest, got)
      after
        2_000 -> flunk("nothing to deliver from #{from}")
      end
    end

    # until both greetings are in and acknowledged
    defp step(links, [], got) do
      if length(got) >= 2 and Enum.all?(Map.values(links), &(Link.queued(&1) == 0)) do
        Enum.sort(got)
      else
        receive do
          {:sent, from, bytes} ->
            {:ok, f} = Frame.decode(bytes)
            assert f.type not in [:dm, :disc]
            Link.deliver(links[other(from)], bytes)
            run(links, [], got)

          {:greet, _} = note ->
            note(links, [], got, note)

          {:event, _, _} = note ->
            note(links, [], got, note)
        after
          10_000 -> Enum.sort(got)
        end
      end
    end

    test "whatever order the SABMs and UAs arrive in, or if one is lost" do
      scripts = [
        [pass: :a, pass: :b, pass: :a, pass: :b],
        [pass: :a, pass: :b, pass: :b, pass: :a],
        [pass: :b, pass: :a, pass: :a, pass: :b],
        [pass: :a, pass: :b, pass: :b],
        # B's SABM is lost
        [pass: :a, lose: :b, pass: :b],
        # one UA is lost
        [pass: :a, pass: :b, lose: :a, pass: :b],
        [pass: :a, pass: :b, pass: :a, lose: :b]
      ]

      for script <- scripts do
        links = two()
        Link.connect(links.a)
        Link.connect(links.b)

        assert {script, run(links, script, [])} ==
                 {script, [a: "greeting from b", b: "greeting from a"]}

        for {_, link} <- links do
          assert Link.state(link) == :connected, inspect(script)
          assert {script, Link.queued(link)} == {script, 0}
          GenServer.stop(link)
        end

        drain_sent()
      end
    end

    defp drain_sent do
      receive do
        {:sent, _, _} -> drain_sent()
        {:event, _, _} -> drain_sent()
        {:greet, _} -> drain_sent()
      after
        50 -> :ok
      end
    end
  end

  defp peer_loop(a) do
    receive do
      {:tx, b} ->
        with {:ok, %Frame{type: :disc}} <- Frame.decode(b) do
          ua = %{Frame.ua(true) | dest: Address.parse("A"), src: Address.parse("B")}
          Link.deliver(a, Frame.encode(ua))
        end

        peer_loop(a)
    end
  end

  defp drain(acc \\ []) do
    receive do
      m -> drain([m | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  describe "an orderly owner shutdown (X2)" do
    test "a link stopped with its supervisor-style :shutdown parent sends DISC" do
      test_pid = self()

      parent =
        spawn(fn ->
          {:ok, a} =
            Link.start_link(local: "A", remote: "B", tx: fn b -> send(test_pid, {:tx, b}) end)

          send(test_pid, {:link, a})
          receive do: (:stop -> exit(:shutdown))
        end)

      assert_receive {:link, a}, 500
      ref = Process.monitor(a)
      sabm = %{Frame.sabm(true) | dest: Address.parse("A"), src: Address.parse("B")}
      Link.deliver(a, Frame.encode(sabm))
      assert_receive {:tx, _ua}, 500
      send(parent, :stop)
      assert_receive {:DOWN, ^ref, :process, ^a, _}, 1_000
      assert [:disc] == for({:tx, b} <- drain(), do: elem(Frame.decode(b), 1).type)
    end

    test "disconnect_all/2 sends DISC and returns once the UA is in" do
      # a peer that answers a DISC with UA
      peer =
        spawn(fn ->
          receive do
            {:link, a} -> peer_loop(a)
          end
        end)

      {:ok, a} =
        Link.start_link(
          local: "A",
          remote: "B",
          owner: self(),
          tx: fn b -> send(peer, {:tx, b}) end
        )

      send(peer, {:link, a})
      sabm = %{Frame.sabm(true) | dest: Address.parse("A"), src: Address.parse("B")}
      Link.deliver(a, Frame.encode(sabm))
      assert_receive {:l2, ^a, :connected}, 500
      assert :ok == Link.disconnect_all([a, nil], 1_000)
      assert Link.state(a) == :disconnected
      # nothing to do for a link that is not up
      assert :ok == Link.disconnect_all([a], 100)
    end
  end

  describe "notify_tx: true (FlexNet l2_stat func 1, func 0 bits 0x18)" do
    test "reports the backlog and the peer-busy flag when they change" do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5, notify_tx: true)
      a = bring_up(a)
      Link.send_data(a, "one")
      assert_receive {:l2, ^a, {:tx_status, 1, 0}}, 500
      Link.send_data(a, "two")
      assert_receive {:l2, ^a, {:tx_status, 2, 0}}, 500
      from_peer(a, Frame.rnr(2, false, false))
      assert_receive {:l2, ^a, {:tx_status, 0, 0x10}}, 500
      from_peer(a, Frame.rr(2, false, false))
      assert_receive {:l2, ^a, {:tx_status, 0, 0}}, 500
      from_peer(a, Frame.rr(2, false, false))
      refute_receive {:l2, ^a, {:tx_status, _, _}}, 100
    end

    test "is off by default" do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
      a = bring_up(a)
      Link.send_data(a, "x")
      refute_receive {:l2, ^a, {:tx_status, _, _}}, 200
    end
  end

  describe "disconnect(link, :flush | :discard) and abort/1 (FlexNet l2_bef func 4 / 5 / 3)" do
    setup do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 5)
      %{a: bring_up(a)}
    end

    test "with nothing outstanding, DISC goes out at once", %{a: a} do
      Link.disconnect(a, :flush)
      assert %Frame{type: :disc} = next_tx()
      from_peer(a, Frame.ua(true))
      assert_receive {:l2, ^a, {:disconnected, :local}}, 500
    end

    test "waits for unacknowledged data, then DISC", %{a: a} do
      Link.send_data(a, "bye")
      assert %Frame{type: :i, ns: 0, info: "bye"} = next_tx()
      Link.disconnect(a, :flush)
      # still connected: the I-frame is not acked yet (synchronous state call
      # = the cast above has been handled)
      assert Link.state(a) == :connected
      assert drain_tx() == []

      from_peer(a, Frame.rr(1, false, false))
      assert %Frame{type: :disc} = next_tx()
      assert Link.state(a) == :awaiting_release
    end

    test "queued data held by a busy peer is sent first", %{a: a} do
      from_peer(a, Frame.rnr(0, false, false))
      Link.send_data(a, "one")
      Link.disconnect(a, :flush)
      assert Link.state(a) == :connected
      assert drain_tx() == [], "peer busy: nothing sent, no DISC"

      from_peer(a, Frame.rr(0, false, false))
      assert %Frame{type: :i, info: "one"} = next_tx()
      from_peer(a, Frame.rr(1, false, false))
      assert %Frame{type: :disc} = next_tx()
    end

    test ":discard drops unsent and unacknowledged data and sends DISC at once", %{a: a} do
      Link.send_data(a, "sent, not acked")
      assert %Frame{type: :i, info: "sent, not acked"} = next_tx()
      from_peer(a, Frame.rnr(0, false, false))
      Link.send_data(a, "queued")
      Link.disconnect(a, :discard)
      assert %Frame{type: :disc} = next_tx()
      assert Link.state(a) == :awaiting_release
      from_peer(a, Frame.ua(true))
      assert_receive {:l2, ^a, {:disconnected, :local}}, 500
      assert drain_tx() == [], "neither I-frame went out (again)"
    end

    test "abort sends DM and drops the link, discarding queued data", %{a: a} do
      from_peer(a, Frame.rnr(0, false, false))
      Link.send_data(a, "never")
      Link.abort(a)
      assert %Frame{type: :dm} = next_tx()
      assert_receive {:l2, ^a, {:disconnected, :abort}}, 500
      assert Link.state(a) == :disconnected
    end
  end
end
