defmodule FluxCore.L2.LinkDamaRejTest do
  @moduledoc """
  A DAMA master link has no T1: a REJ of its that is lost must be asked again
  by its polls, else the station never sends the frame again.
  """
  use ExUnit.Case, async: true
  import FluxCore.LinkHelper
  alias FluxCore.AX25.Frame
  alias FluxCore.L2.Link

  describe "DAMA master (polls instead of T1)" do
    defp from_slave(a, frame) do
      bytes =
        Frame.encode(%{
          frame
          | dest: FluxCore.AX25.Address.parse("AAA-1"),
            src: FluxCore.AX25.Address.parse("BBB-2")
        })

      Link.deliver(a, bytes, %{role: :master, coord: self(), scale: 16})
    end

    defp master do
      {:ok, a} = start(t1: 5_000, t3: 60_000, n2: 10)
      from_slave(a, Frame.sabm(true))
      assert %Frame{type: :ua} = next_tx()
      a
    end

    defp poll(a), do: :gen_statem.cast(a, {:dama_poll, 16})

    test "the REJ sent after being busy is lost: the next poll is a REJ again" do
      a = master()
      Link.set_busy(a, true)
      from_slave(a, Frame.info(0, 0, "discarded"))
      drain_tx()
      Link.set_busy(a, false)
      assert [%Frame{type: :rej, nr: 0}] = drain_tx()
      poll(a)
      assert [%Frame{type: :rej, nr: 0, command: true, pf: true}] = drain_tx()
      # it arrives: from then on the polls are RR again
      from_slave(a, Frame.info(0, 0, "again"))
      drain_tx()
      poll(a)
      assert [%Frame{type: :rr, command: true, pf: true}] = drain_tx()
    end

    test "with data of our own to send, the REJ goes ahead of it" do
      a = master()
      from_slave(a, Frame.info(1, 0, "the one before is lost"))
      assert [%Frame{type: :rej}] = drain_tx()
      Link.send_data(a, "ours")
      poll(a)
      assert [%Frame{type: :rej, nr: 0, pf: false}, %Frame{type: :i, pf: true}] = drain_tx()
    end
  end
end
