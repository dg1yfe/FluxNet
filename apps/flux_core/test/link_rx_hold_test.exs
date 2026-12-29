defmodule FluxCore.L2.LinkRxHoldTest do
  @moduledoc """
  `rx_hold`: the link counts the I-frames its owner has not taken, so the limit
  holds however late the owner gets to its messages.
  """
  use ExUnit.Case, async: true
  import FluxCore.LinkHelper
  alias FluxCore.AX25.Frame
  alias FluxCore.L2.Link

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
end
