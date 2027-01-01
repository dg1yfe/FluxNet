defmodule FluxCore.L2.LinkRxHoldTest do
  @moduledoc """
  `rx_hold`: the link counts the I-frames its owner has not taken, so the limit
  holds however late the owner gets to its messages.
  """
  use ExUnit.Case, async: true
  import FluxCore.LinkHelper
  alias FluxCore.AX25.Frame
  alias FluxCore.L2.{Link, Relay}

  defp up(opts) do
    {:ok, a} = start(Keyword.merge([t1: 400, t3: 60_000, n2: 20], opts))
    bring_up(a)
  end

  describe "rx_hold: the link counts what its owner has not taken" do
    test "busy with the frame that reaches the limit, ready again at the low mark" do
      a = up(rx_hold: {3, 1}, t1: 5_000)
      for n <- 0..5, do: from_peer(a, Frame.info(n, 0, "d#{n}"))
      sent = drain_tx()
      assert Enum.map(sent, &{&1.type, &1.nr}) |> Enum.take(3) == [rr: 1, rr: 2, rnr: 3]
      assert Enum.all?(Enum.drop(sent, 3), &(&1.type == :rnr and &1.nr == 3))

      for n <- 0..2, do: assert_received({:l2, ^a, {:data, "d" <> _}}, "frame #{n}")
      refute_received {:l2, ^a, {:data, _}}

      Link.took(a)
      assert drain_tx() == []
      Link.took(a)
      assert [%Frame{type: :rej, nr: 3, command: true, pf: true}] = drain_tx()
    end
  end

  defp held(link), do: elem(:sys.get_state(link), 1).held

  describe "Relay: handed on to another link" do
    test "taken when the last piece is acknowledged there; held while that link is down" do
      a = up(rx_hold: {3, 1}, t1: 5_000)
      {:ok, b} = start(t1: 5_000, paclen: 4)
      from_peer(a, Frame.info(0, 0, "one"))
      from_peer(a, Frame.info(1, 0, "two"))
      assert held(a) == 2

      # nobody received it: it stays counted until the owner releases it
      nowhere = Relay.hand_on(Relay.new(), a, b, "nowhere")
      assert Relay.settle(nowhere, b) == nowhere
      assert held(a) == 2
      assert Relay.drop(nowhere) == Relay.new()
      assert held(a) == 1

      drain_tx()
      bring_up(b)
      frames = Relay.hand_on(Relay.new(), a, b, "12345678")
      from_peer(b, Frame.rr(1, false, false))
      frames = Relay.settle(frames, b)
      assert held(a) == 1
      from_peer(b, Frame.rr(2, false, false))
      assert Relay.settle(frames, b) == Relay.new()
      assert held(a) == 0
    end
  end
end
