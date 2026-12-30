defmodule FluxHostmode.BusyTest do
  @moduledoc """
  A host-mode program that stops fetching with `G`: the channel's link goes busy
  (RNR) and nothing is lost.
  """
  use ExUnit.Case, async: true
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.L2.Link
  alias FluxHostmode.Session

  @opts [t1: 1_000, n2: 10]

  setup do
    {:ok, bus} = SharedBus.start_link()
    {:ok, g} = BusChannel.start_link(bus: bus)
    {:ok, p} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(g), BusChannel.ref(p))
    me = self()

    {:ok, s} =
      Session.start_link(
        out: &send(me, {:out, &1}),
        mod: BusChannel,
        channel: g,
        mycall: "N0TST",
        link_opts: @opts
      )

    Session.input(s, <<0x1B, "JHOST1", 0x0D>>)
    assert_receive {:out, "* "}, 1_000
    flush_out()

    {:ok, peer} =
      Link.start_link(
        [local: "N0PEER", remote: "N0TST", tx: &BusChannel.send_frame(p, &1), owner: self()] ++
          @opts
      )

    :ok = BusChannel.attach(p, "N0PEER", "N0TST", peer)
    Link.connect(peer)
    assert_receive {:l2, ^peer, :connected}, 5_000
    # the status message "connected"
    assert <<1, 3, _::binary>> = wait_for_item(s)
    %{s: s, peer: peer}
  end

  defp flush_out do
    receive do
      {:out, _} -> flush_out()
    after
      100 -> :ok
    end
  end

  # one host command on channel 1, its one response
  defp cmd(s, text) do
    Session.input(s, <<1, 1, byte_size(text) - 1>> <> text)
    assert_receive {:out, reply}, 5_000
    reply
  end

  defp wait_for_item(s, tries \\ 100) do
    case cmd(s, "G") do
      <<1, 0>> when tries > 0 ->
        Process.sleep(20)
        wait_for_item(s, tries - 1)

      reply ->
        reply
    end
  end

  # fetch until `n` data items are in
  defp fetch(s, n, acc \\ [], empty \\ 0)
  defp fetch(_s, n, acc, _) when length(acc) == n, do: Enum.reverse(acc)

  defp fetch(s, n, acc, empty) do
    case cmd(s, "G") do
      <<1, 7, _len, data::binary>> ->
        fetch(s, n, [data | acc], 0)

      <<1, 0>> when empty < 250 ->
        Process.sleep(20)
        fetch(s, n, acc, empty + 1)
    end
  end

  defp lines(n), do: Enum.map(1..n, &"line #{&1}\r")

  defp waiting(s), do: :queue.len(:sys.get_state(s).chans[1].q)

  # is the channel's link busy?
  defp busy?(s) do
    {_, link} = :sys.get_state(:sys.get_state(s).chans[1].link)
    link.local_busy
  end

  # until the session holds `n` items
  defp wait_held(c, n, tries \\ 500) do
    cond do
      waiting(c.s) >= n -> :ok
      tries == 0 -> flunk("only #{waiting(c.s)} of #{n} arrived")
      true -> Process.sleep(10) && wait_held(c, n, tries - 1)
    end
  end

  defp stall(c, n) do
    Enum.each(lines(n), &Link.send_data(c.peer, &1))
    wait_held(c, 24)
    Process.sleep(200)
    # the link counts them itself: not one more, however slow the session is
    assert waiting(c.s) == 24
    assert busy?(c.s)
  end

  test "a session too slow to look at its messages holds no more than the limit", c do
    :sys.suspend(c.s)
    Enum.each(lines(100), &Link.send_data(c.peer, &1))
    Process.sleep(1_500)
    :sys.resume(c.s)
    wait_held(c, 24)
    Process.sleep(200)
    assert waiting(c.s) == 24
    assert Link.queued(c.peer) >= 100 - 24
    assert fetch(c.s, 100) == lines(100)
  end

  test "stops fetching during a long transfer, then goes on: every line once, in order", c do
    stall(c, 300)
    assert Link.queued(c.peer) >= 300 - 24
    assert fetch(c.s, 300) == lines(300)
    assert Link.queued(c.peer) == 0
    assert cmd(c.s, "G") == <<1, 0>>
    refute busy?(c.s)
  end

  test "a program that keeps fetching never makes the link busy", c do
    # as fast as a 9600 baud channel, many times over
    spawn_link(fn ->
      for line <- lines(100) do
        Link.send_data(c.peer, line)
        Process.sleep(10)
      end
    end)

    got =
      Enum.map(lines(100), fn _ ->
        refute busy?(c.s)
        hd(fetch(c.s, 1))
      end)

    assert got == lines(100)
  end

  test "empty I-frames, which G never hands out, do not fill the limit", c do
    Enum.each(1..40, fn _ -> Link.send_data(c.peer, "") end)
    Enum.each(lines(5), &Link.send_data(c.peer, &1))
    assert fetch(c.s, 5) == lines(5)
    refute busy?(c.s)
    assert Link.queued(c.peer) == 0
  end

  test "D while busy: the link is disconnected, what had arrived can still be fetched", c do
    stall(c, 100)
    held = waiting(c.s)
    peer = c.peer
    assert cmd(c.s, "D") == <<1, 0>>
    assert_receive {:l2, ^peer, {:disconnected, :remote}}, 5_000
    assert fetch(c.s, held) == lines(held)
    assert <<1, 3, "(1) DISCONNECTED" <> _::binary>> = wait_for_item(c.s)
  end

  test "QRES while busy: disconnected, and the channel starts ready", c do
    stall(c, 100)
    peer = c.peer
    Session.input(c.s, <<1, 1, 3, "QRES">>)
    assert_receive {:l2, ^peer, {:disconnected, :remote}}, 5_000
    assert %{link: nil} = :sys.get_state(c.s).chans[1]
  end

  test "the client goes away while busy: the peer gets DISC", c do
    stall(c, 100)
    peer = c.peer
    Process.unlink(c.s)
    GenServer.stop(c.s)
    assert_receive {:l2, ^peer, {:disconnected, :remote}}, 5_000
  end
end
