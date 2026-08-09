defmodule FluxCore.L2.TimingTest do
  use ExUnit.Case, async: true
  import FluxCore.LinkHelper
  alias FluxCore.AX25.Frame
  alias FluxCore.L2.Link

  describe "SRTT smoothing (pure)" do
    test "moves 1/8 of the way toward each sample" do
      assert Link.update_srtt(1000, 200) == div(1000 * 7 + 200, 8)
      assert Link.update_srtt(1000, 200) == 900
    end

    test "converges toward a steady sample" do
      srtt = Enum.reduce(1..40, 1000, fn _, s -> Link.update_srtt(s, 100) end)
      assert_in_delta srtt, 100, 5
    end
  end

  describe "RTO backoff (pure)" do
    test "equals SRTT on the first try, doubles per retry" do
      assert Link.rto(1000, 0, 30_000) == 1000
      assert Link.rto(1000, 1, 30_000) == 2000
      assert Link.rto(1000, 2, 30_000) == 4000
    end

    test "is capped at t1_max" do
      assert Link.rto(1000, 10, 30_000) == 30_000
    end

    test "is floored so it never retransmits absurdly fast" do
      assert Link.rto(5, 0, 30_000) == 100
    end
  end

  describe "SRTT adapts on a live link" do
    test "a fast ack pulls SRTT below the initial T1" do
      {:ok, a} = start(t1: 1_000, t3: 60_000, n2: 5)
      bring_up(a)

      {_state, before} = :sys.get_state(a)
      assert before.srtt == 1_000

      Link.send_data(a, "x")
      assert %Frame{type: :i, ns: 0} = next_tx()
      # peer acks almost immediately → measured RTT ~ a few ms
      from_peer(a, Frame.rr(1, false, false))
      Process.sleep(20)

      {_state, after_ack} = :sys.get_state(a)
      assert after_ack.srtt < 1_000
      assert after_ack.sent_at == nil
    end
  end
end
