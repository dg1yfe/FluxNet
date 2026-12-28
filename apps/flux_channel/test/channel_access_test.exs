defmodule FluxChannel.ChannelAccessTest do
  @moduledoc """
  `FluxChannel.ChannelAccess` against the original kernel's channel-access
  behaviour, and `FluxChannel.TxQueue` draining
  through it.
  """
  use ExUnit.Case, async: true
  alias FluxChannel.ChannelAccess, as: CA
  alias FluxChannel.TxQueue
  alias FluxCore.AX25.{Address, Frame}

  defp frame(src, dest, type \\ :i, digis \\ []) do
    %Frame{
      Frame.ui("x")
      | type: type,
        src: Address.parse(src),
        dest: Address.parse(dest),
        digis: digis
    }
  end

  defp heard(ca, calls, now) do
    Enum.reduce(calls, ca, fn c, acc -> CA.on_rx(acc, frame(c, "QST", :ui), now, 0) end)
  end

  describe "parameters" do
    test "scale from baud: 6144 / (baud/100); 64 at 9600, base wait 1384 ms" do
      assert CA.scale_for_baud(9600) == 64
      assert CA.scale_for_baud(1200) == 512
      ca = CA.new(baud: 9600)
      assert CA.base_wait(ca) == 0, "no station heard yet"
      assert CA.base_wait(heard(ca, ["N0AAA"], 0)) == 1384
    end

    test "base wait is capped at 2550, busy wait at 2500" do
      ca = CA.new(scale: 512, txd: 100) |> heard(~w(A1 A2 A3 A4 A5), 0)
      assert CA.base_wait(ca) == 2550
      assert CA.busy_wait(ca, 0) == 2500
    end

    test "busy wait = slot x (n - 1)" do
      ca = CA.new(txd: 12) |> heard(~w(N0AAA N0BBB N0CCC), 0)
      assert CA.heard_count(ca, 0) == 3
      assert CA.busy_wait(ca, 0) == 240
    end

    test "duplex halves the scale" do
      assert CA.new(scale: 64, duplex: true).scale == 32
    end
  end

  describe "the random-backoff flag (+0x19)" do
    test "the half-duplex backoff sets it; the duplex one does not" do
      assert CA.backoff(CA.new(txd: 10), 0, 0).rand_backoff
      refute CA.backoff(CA.new(txd: 10, duplex: true), 0, 0).rand_backoff
    end

    test "the backoff pauses while DCD is up and resumes after" do
      # 100 ms slot, nothing heard: backoff 100 ms (rand 0), deadline 100.
      ca = CA.backoff(CA.new(txd: 10), 0, 0)
      assert ca.backoff_until == 100
      # DCD for 300 ms from t = 50: the timer stands still.
      ca = CA.update(ca, [dcd: true], 50)
      assert {:wait, _, ca} = CA.permit(ca, 200, 0)
      ca = CA.update(ca, [dcd: false], 350)
      # 50 ms were left at t = 50, so the wait ends at 400.
      assert ca.backoff_until == 400
      assert {:wait, 50, _} = CA.permit(ca, 350, 0)
      assert {:ok, _} = CA.permit(ca, 400, 0)
    end

    test "a duplex or non-random backoff does not pause" do
      ca = CA.new(txd: 10, duplex: true) |> CA.backoff(0, 0) |> CA.update([dcd: true], 50)
      assert ca.paused_at == nil
    end

    test "a received frame clears it and cuts the wait to the busy wait" do
      # Two stations heard: busy wait = slot x 1 = 100; base active (1000).
      ca = CA.new(txd: 10) |> heard(~w(N0AAA N0BBB), 0)
      ca = CA.backoff(ca, 0, 3)
      assert ca.backoff_until == 400 + 1000 and ca.rand_backoff
      ca = CA.on_rx(ca, frame("N0AAA", "QST", :ui), 10, 0)
      refute ca.rand_backoff
      assert ca.backoff_until == 10 + 100
      # Not lengthened when the busy wait is longer than what is left.
      ca = CA.new(txd: 10) |> heard(~w(A1 A2 A3 A4), 0) |> CA.backoff(0, 0)
      left = ca.backoff_until - 1000
      assert CA.on_rx(ca, frame("A1", "QST", :ui), 1000, 0).backoff_until == 1000 + min(left, 300)
    end

    test "the gate's busy-wait path clears it" do
      ca = CA.new(txd: 10) |> CA.backoff(0, 0)
      ca = %{ca | backoff_until: nil} |> CA.update([dcd: true], 0)
      assert {:wait, _, ca} = CA.permit(ca, 0, 0)
      refute ca.rand_backoff
    end
  end

  describe "heard list" do
    test "the base wait stays once a station has been heard, even after it ages out" do
      ca = CA.new(baud: 9600) |> heard(["N0AAA"], 0)
      assert CA.heard_count(ca, 200_000) == 0
      assert CA.base_wait(ca) == 1384
      # ... while the busy wait follows the live count.
      assert CA.busy_wait(%{ca | slot_ms: 100}, 200_000) == 0
    end

    test "by 6-character call, SSID ignored; ages out after 180 s" do
      ca = CA.new() |> heard(["N0AAA-1", "N0AAA-7"], 0)
      assert CA.heard_count(ca, 0) == 1
      assert CA.heard_count(ca, 179_999) == 1
      assert CA.heard_count(ca, 180_000) == 0
    end

    test "heard-from is the last repeating digi; next hop skipped for SABM/DISC/UI and own calls" do
      digi = %Address{Address.parse("DIGI") | command: true}
      ca = CA.new(own_calls: ["N0ME-3"])
      # I frame N0AAA -> N0BBB via DIGI*: heard from DIGI, next hop N0BBB.
      ca1 = CA.on_rx(ca, frame("N0AAA", "N0BBB", :i, [digi]), 0, 0)
      assert Map.keys(ca1.heard) |> Enum.sort() == ["DIGI", "N0BBB"]
      # SABM: no next hop.
      ca2 = CA.on_rx(ca, frame("N0AAA", "N0BBB", :sabm), 0, 0)
      assert Map.keys(ca2.heard) == ["N0AAA"]
      # Addressed to us: our call is not a heard station.
      ca3 = CA.on_rx(ca, frame("N0AAA", "N0ME-5", :i), 0, 0)
      assert Map.keys(ca3.heard) == ["N0AAA"]
    end
  end

  describe "a DAMA burst (no CSMA)" do
    test "passes the backoff and DCD; frames keep going; ending it starts the post-burst wait" do
      ca = CA.new(baud: 9600, txd: 12) |> heard(["N0AAA"], 0) |> CA.sent(50) |> CA.end_burst(0, 0)
      ca = CA.update(ca, [dcd: true], 0)
      assert {:wait, _, ca} = CA.permit(ca, 10, 0)

      ca = CA.dama_now(ca, true, 10, 0)
      assert {:ok, ca} = CA.permit(ca, 10, 0)
      ca = CA.sent(ca, 50)
      # between the burst's frames: no backoff
      assert CA.end_burst(ca, 11, 0).backoff_until == nil
      assert {:ok, ca} = CA.permit(ca, 12, 0)

      ca = CA.dama_now(ca, false, 20, 0)
      refute ca.dama_now
      assert ca.backoff_until == 20 + 120 + 1384
    end

    test "DAMA's scale: halved only on a port configured duplex (d)" do
      assert CA.new(baud: 9600).scale == 64
      assert CA.new(baud: 9600, duplex: true).scale == 32
    end
  end

  describe "the gate" do
    test "a clear channel with nothing heard: send at once" do
      assert {:ok, _} = CA.permit(CA.new(baud: 9600, txd: 12), 0, 0)
    end

    test "DCD or RX announced denies, with the busy wait; duplex skips the carrier test" do
      ca = CA.new(txd: 10) |> heard(~w(N0AAA N0BBB), 0) |> CA.update([dcd: true], 0)
      assert {:wait, 100, ca} = CA.permit(ca, 0, 0)
      assert ca.backoff_until == 100
      assert {:wait, _, _} = CA.new() |> CA.update([rx_announced: true], 0) |> CA.permit(0, 0)
      assert {:ok, _} = CA.new(duplex: true) |> CA.update([dcd: true], 0) |> CA.permit(0, 0)
    end

    test "calibrating (ch_state & 0x04) denies" do
      assert {:wait, _, _} = CA.new() |> CA.update([calibrating: true], 0) |> CA.permit(0, 0)
    end

    test "after a burst: half duplex waits slot x (1..4) + base; duplex slot x 2 + 100" do
      ca = CA.new(baud: 9600, txd: 12) |> heard(["N0AAA"], 0) |> CA.sent(50)
      # rand 0 -> 1 slot; rand 3 -> 4 slots
      assert CA.end_burst(ca, 0, 0).backoff_until == 120 + 1384
      assert CA.end_burst(ca, 0, 3).backoff_until == 480 + 1384
      d = CA.new(baud: 9600, txd: 12, duplex: true) |> CA.sent(50)
      assert CA.end_burst(d, 0, 0).backoff_until == 340
      # The gate holds until then.
      b = CA.end_burst(ca, 0, 0)
      assert {:wait, 1504, _} = CA.permit(b, 0, 0)
      assert {:ok, _} = CA.permit(b, 1504, 0)
    end

    test "foreign carrier during our burst abandons it and backs off" do
      ca = CA.new(txd: 10) |> CA.sent(20) |> CA.update([dcd: true], 0)
      # Nothing heard: base 0, so 1 slot (100 ms) for rand 0. It is a random
      # backoff and DCD is up, so it stands still (look again in 10 ms).
      assert {:wait, 10, ca} = CA.permit(ca, 0, 0)
      refute ca.in_burst
      assert ca.backoff_until == 100 and ca.paused_at == 0
      # Our own PTT with DCD is our own carrier: no abandon.
      ca = CA.new(txd: 10) |> CA.sent(20) |> CA.update([dcd: true, ptt: true], 0)
      assert {:wait, _, ca} = CA.permit(ca, 0, 0)
      assert ca.in_burst
    end

    test "DCD without PTT right after our TX started: back off, then resume (no stall, no loop)" do
      ca = CA.new(txd: 10) |> CA.sent(20) |> CA.update([dcd: true], 0)
      assert {:wait, 10, ca} = CA.permit(ca, 0, 0)
      # Polled again while DCD stays up: still waiting, burst not re-abandoned.
      assert {:wait, 10, ca} = CA.permit(ca, 50, 0)
      refute ca.in_burst
      # The carrier goes: the remaining 100 ms backoff runs, then TX may go.
      ca = CA.update(ca, [dcd: false], 500)
      assert {:wait, 100, ca} = CA.permit(ca, 500, 0)
      assert {:ok, _} = CA.permit(ca, 600, 0)
    end

    test "a frame heard while our half-duplex burst has started backs off" do
      ca = CA.new(txd: 10) |> CA.sent(20)
      # N0AAA is now heard, so the base wait applies: 100 ms x 2 (rand 1) + 1000.
      assert CA.on_rx(ca, frame("N0AAA", "QST", :ui), 0, 1).backoff_until == 1200

      assert CA.on_rx(
               CA.new(txd: 10, duplex: true) |> CA.sent(20),
               frame("N0AAA", "QST", :ui),
               0,
               1
             ).backoff_until == nil
    end

    test "a long burst is cut: sent x (scale >> 4) / 480 >= 0x6F" do
      ca = CA.new(scale: 512) |> CA.sent(1664)
      assert {:ok, _} = CA.permit(ca, 0, 0)
      assert {:wait, _, ca} = ca |> CA.sent(1) |> CA.permit(0, 0)
      refute ca.in_burst
    end
  end

  describe "TxQueue" do
    test "node forwarding stops above 5000 queued bytes and resumes after eviction or clear" do
      alias FluxChannel.PortMode
      q = TxQueue.new([txd: 0], max: 2)
      q = TxQueue.enqueue(q, :binary.copy("a", 5000))
      assert PortMode.forward?(self())
      q = TxQueue.enqueue(q, "b")
      refute PortMode.forward?(self())
      q = TxQueue.enqueue(q, "c")
      assert PortMode.forward?(self())
      q = TxQueue.enqueue(q, :binary.copy("a", 5000))
      refute PortMode.forward?(self())
      TxQueue.clear(q)
      assert PortMode.forward?(self())
    end

    defp collect(tag) do
      me = self()

      fn f ->
        send(me, {tag, f})
        :sent
      end
    end

    test "frames drain at once on a clear channel; the queue keeps them while DCD holds" do
      tq = TxQueue.new([txd: 0], rand: fn -> 0 end)
      tq = TxQueue.push(tq, "a", collect(:tx))
      assert_received {:tx, "a"}
      tq = TxQueue.set_state(tq, dcd: true) |> TxQueue.push("b", collect(:tx))
      refute_received {:tx, "b"}
      assert TxQueue.len(tq) == 1
      assert_receive {:tx_queue, :tick}, 100
      tq = TxQueue.update(%{tq | timer: nil}, [dcd: false], collect(:tx))
      assert_received {:tx, "b"}
      assert TxQueue.len(tq) == 0
    end

    test "after a burst the next frame waits the post-burst backoff" do
      tq = TxQueue.new([txd: 2, scale: 0], rand: fn -> 0 end)
      tq = TxQueue.push(tq, "a", collect(:tx))
      assert_received {:tx, "a"}
      # Queue ran dry: burst over, backoff = 20 ms x 1 + base 0.
      tq = TxQueue.push(tq, "b", collect(:tx))
      refute_received {:tx, "b"}
      assert_receive {:tx_queue, :tick}, 200
      TxQueue.tick(tq, collect(:tx))
      assert_received {:tx, "b"}
    end

    test "async sends keep one frame in flight; retry puts it back" do
      async = fn f ->
        send(self(), {:tx, f})
        :async
      end

      tq = TxQueue.new([txd: 0], rand: fn -> 0 end)
      tq = tq |> TxQueue.push("a", async) |> TxQueue.push("b", async)
      assert_received {:tx, "a"}
      refute_received {:tx, "b"}
      tq = TxQueue.retry(tq, 5)
      assert TxQueue.len(tq) == 2
      assert_receive {:tx_queue, :tick}, 100
      tq = TxQueue.tick(tq, async)
      assert_received {:tx, "a"}
      TxQueue.done(tq, async)
      assert_received {:tx, "b"}
    end
  end
end
