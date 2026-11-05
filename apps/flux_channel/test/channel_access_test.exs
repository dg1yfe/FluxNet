defmodule FluxChannel.ChannelAccessTest do
  @moduledoc """
  `FluxChannel.ChannelAccess` against the 2002 kernel's model (analysis repo
  `l2-engine.md` "Channel access (L1)"), and `FluxChannel.TxQueue` draining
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
      assert CA.base_wait(ca, 0) == 0, "no station heard yet"
      assert CA.base_wait(heard(ca, ["N0AAA"], 0), 0) == 1384
    end

    test "base wait is capped at 2550, busy wait at 2500" do
      ca = CA.new(scale: 512, txd: 100) |> heard(~w(A1 A2 A3 A4 A5), 0)
      assert CA.base_wait(ca, 0) == 2550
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

  describe "heard list" do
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

  describe "the gate" do
    test "a clear channel with nothing heard: send at once" do
      assert {:ok, _} = CA.permit(CA.new(baud: 9600, txd: 12), 0, 0)
    end

    test "DCD or RX announced denies, with the busy wait; duplex skips the carrier test" do
      ca = CA.new(txd: 10) |> heard(~w(N0AAA N0BBB), 0) |> CA.update(dcd: true)
      assert {:wait, 100, ca} = CA.permit(ca, 0, 0)
      assert ca.backoff_until == 100
      assert {:wait, _, _} = CA.new() |> CA.update(rx_announced: true) |> CA.permit(0, 0)
      assert {:ok, _} = CA.new(duplex: true) |> CA.update(dcd: true) |> CA.permit(0, 0)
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
      ca = CA.new(txd: 10) |> CA.sent(20) |> CA.update(dcd: true)
      # Nothing heard: base 0, so 1 slot (100 ms) for rand 0.
      assert {:wait, 100, ca} = CA.permit(ca, 0, 0)
      refute ca.in_burst
      # Our own PTT with DCD is our own carrier: no abandon.
      ca = CA.new(txd: 10) |> CA.sent(20) |> CA.update(dcd: true, ptt: true)
      assert {:wait, _, ca} = CA.permit(ca, 0, 0)
      assert ca.in_burst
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
