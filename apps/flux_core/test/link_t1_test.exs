defmodule FluxCore.L2.LinkT1Test do
  @moduledoc """
  T1 (AX.25 v2.2): started when the first I-frame goes out, restarted or stopped
  only by a frame that acknowledges outstanding I-frames or answers our enquiry.
  Anything else (more data either way, repeated N(R)) leaves it running, so a
  lost frame is made good while other traffic goes on.
  """
  use ExUnit.Case, async: true
  import FluxCore.LinkHelper
  alias FluxCore.AX25.Frame
  alias FluxCore.L2.Link

  defp up(opts \\ []) do
    {:ok, a} = start(Keyword.merge([t1: 400, t3: 60_000, n2: 20], opts))
    bring_up(a)
  end

  # something every 80 ms for up to 2 s, until we send a command with P
  defp until_poll(step, n \\ 0)
  defp until_poll(_step, 25), do: :no_poll

  defp until_poll(step, n) do
    step.(n)

    case polled(80) do
      nil -> until_poll(step, n + 1)
      poll -> poll
    end
  end

  defp polled(ms) do
    case next_tx(ms) do
      :none -> nil
      %Frame{command: true, pf: true} = f -> f
      _ -> polled(ms)
    end
  end

  test "I-frames coming in that acknowledge nothing do not restart it" do
    a = up()
    Link.send_data(a, "lost on the way")
    assert %Frame{type: :i} = next_tx()
    step = fn n -> from_peer(a, Frame.info(rem(n, 8), 0, "data #{n}")) end
    assert %Frame{type: :rr} = until_poll(step)
  end

  test "more data from our owner does not restart it" do
    a = up()
    Link.send_data(a, "lost on the way")
    assert %Frame{type: :i} = next_tx()
    assert %Frame{type: :rr} = until_poll(fn n -> Link.send_data(a, "more #{n}") end)
  end

  test "an acknowledgement of part of what is out restarts it" do
    a = up(t1: 2_000)
    for n <- 1..3, do: Link.send_data(a, "d#{n}")
    for _ <- 1..3, do: assert(%Frame{type: :i} = next_tx())
    Process.sleep(1_200)
    from_peer(a, Frame.rr(1, false, false))
    # past the first deadline, well before the new one
    assert polled(1_400) == nil
    assert %Frame{type: :rr} = polled(3_000)
  end

  test "ready again with nothing outstanding: only the answer to the REJ ends the enquiry" do
    a = up()
    Link.set_busy(a, true)
    assert %Frame{type: :rnr} = next_tx()
    from_peer(a, Frame.info(0, 0, "discarded"))
    drain_tx()
    Link.set_busy(a, false)
    assert %Frame{type: :rej, command: true, pf: true} = next_tx()
    # the REJ is lost; an RR that answers nothing must not end the wait
    from_peer(a, Frame.rr(0, false, false))
    assert %Frame{command: true, pf: true} = polled(1_500)
    from_peer(a, Frame.rr(0, false, true))
    assert Link.state(a) == :connected
  end
end
