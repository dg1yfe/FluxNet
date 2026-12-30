defmodule FluxChannel.FlexApi.BusyTest do
  @moduledoc """
  A FlexNet application that stops reading: its link goes busy (RNR) with 200
  frames unread and is ready again at 100. The test stands in for the gateway
  (link events) and for the application (`RX_DONE`).
  """
  use ExUnit.Case, async: true
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxChannel.FlexApi.{LinkBackend, Protocol}
  alias FluxCore.L2.Link

  setup do
    {:ok, bus} = SharedBus.start_link()
    {:ok, cha} = BusChannel.start_link(bus: bus)
    {:ok, chb} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(cha), BusChannel.ref(chb))

    {:ok, bstate} =
      LinkBackend.init(
        channel: {BusChannel, cha},
        local: "DB0ME",
        link_opts: [t1: 2_000, n2: 10]
      )

    {peer, bstate} = connect(bstate, chb, "DB0PR", 1)
    %{bstate: bstate, peer: peer, chb: chb}
  end

  # a far station, and the application's QSO `qso` to it
  defp connect(bstate, chb, call, qso) do
    {:ok, peer} =
      Link.start_link(
        local: call,
        remote: "DB0ME",
        tx: &BusChannel.send_frame(chb, &1),
        owner: self(),
        t1: 2_000,
        n2: 10
      )

    :ok = BusChannel.attach(chb, call, "DB0ME", peer)
    meta = %{own: "DB0ME", mode: 1, desc_mode: 1}
    {_, bstate} = LinkBackend.handle_action({:connect, qso, 0, call, meta}, bstate)
    assert_receive {:l2, ^peer, :connected}, 5_000
    {pushes, bstate} = pump(bstate, peer)
    assert {:link_state, qso, 5} in pushes
    {peer, bstate}
  end

  # what the gateway does with the events of the backend's own links, until it
  # is quiet: the pushes to the sidecar
  defp pump(bstate, peer, acc \\ [], quiet \\ 500) do
    receive do
      {:l2, link, _} = m when link != peer ->
        {pushes, bstate} = LinkBackend.handle_info(m, bstate)
        pump(bstate, peer, acc ++ pushes, quiet)

      {:l2, ^peer, {:disconnected, reason}} ->
        pump(bstate, peer, acc ++ [{:peer_disconnected, reason}], quiet)
    after
      quiet -> {acc, bstate}
    end
  end

  defp data(pushes), do: for({:rx, 1, _, line} <- pushes, do: line)

  defp read(bstate, 0), do: bstate

  defp read(bstate, n) do
    {[], bstate} = LinkBackend.handle_action({:rx_done, 1}, bstate)
    read(bstate, n - 1)
  end

  defp lines(n), do: Enum.map(1..n, &"line #{&1}\r")

  # what the QSO's link has delivered and not yet been told is taken, and
  # whether it says busy
  defp held(bstate, qso \\ 1) do
    {_, link} = :sys.get_state(bstate.qsos[qso])
    {link.held, link.local_busy}
  end

  # until `fun` is true
  defp eventually(fun, tries \\ 1_000) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  # the application has not read anything of `n` lines the peer sends
  defp stall(c, n \\ 600) do
    Enum.each(lines(n), &Link.send_data(c.peer, &1))
    # the peer is left with all but the 200 the link takes
    assert eventually(fn -> Link.queued(c.peer) == n - 200 end)
    {pushes, bstate} = pump(c.bstate, c.peer)
    assert held(bstate) == {200, true}
    {data(pushes), bstate}
  end

  test "RX_DONE is the sidecar's report of one frame read" do
    assert Protocol.decode_action(<<0x1E, 7, 0>>) == {:rx_done, 7}
  end

  test "stops reading during a long transfer, then goes on: every line once, in order", c do
    {got, bstate} = stall(c)
    assert got == lines(200)
    assert Link.queued(c.peer) == 400

    # ready again only at 100 unread
    bstate = read(bstate, 99)
    assert held(bstate) == {101, true}
    bstate = read(bstate, 1)
    assert held(bstate) == {100, false}

    # from here on it reads as the frames come
    {got, bstate} =
      Enum.reduce_while(1..600, {got, read(bstate, 100)}, fn _, {got, bstate} ->
        {pushes, bstate} = pump(bstate, c.peer, [], 100)
        new = data(pushes)
        bstate = read(bstate, length(new))
        got = got ++ new
        if length(got) < 600, do: {:cont, {got, bstate}}, else: {:halt, {got, bstate}}
      end)

    assert got == lines(600)
    assert bstate.unread == %{}
    assert held(bstate) == {0, false}
    assert Link.queued(c.peer) == 0
  end

  test "holds no more than 200, however late the station gets to its messages", c do
    Enum.each(lines(600), &Link.send_data(c.peer, &1))
    # nothing of the link's is looked at meanwhile
    assert eventually(fn -> Link.queued(c.peer) == 400 end)
    Process.sleep(300)
    assert Link.queued(c.peer) == 400
    {pushes, bstate} = pump(c.bstate, c.peer)
    assert data(pushes) == lines(200)
    assert held(bstate) == {200, true}
  end

  test "empty I-frames, which the application never reads, do not fill the limit", c do
    Enum.each(1..300, fn _ -> Link.send_data(c.peer, "") end)
    Enum.each(lines(5), &Link.send_data(c.peer, &1))
    {got, bstate} = read_until(c, c.bstate, lines(5), [])
    assert got == lines(5)
    assert eventually(fn -> Link.queued(c.peer) == 0 end)
    assert held(bstate) == {5, false}
  end

  defp read_until(c, bstate, want, got) do
    {pushes, bstate} = pump(bstate, c.peer, [], 200)
    got = got ++ Enum.reject(data(pushes), &(&1 == ""))
    if length(got) < length(want), do: read_until(c, bstate, want, got), else: {got, bstate}
  end

  test "frames left unread by an earlier connection do not count for the next", c do
    Enum.each(lines(10), &Link.send_data(c.peer, &1))
    # acknowledged, so the station has been told of all ten
    assert eventually(fn -> Link.queued(c.peer) == 0 end)
    {pushes, bstate} = pump(c.bstate, c.peer)
    assert length(data(pushes)) == 10
    Link.disconnect(c.peer)
    {pushes, bstate} = pump(bstate, c.peer)
    assert {:link_state, 1, 1} in pushes

    # the application connects again on the same QSO and reads nothing
    {peer, bstate} = connect(bstate, c.chb, "DB0PR", 1)
    {_, bstate} = stall(%{c | bstate: bstate, peer: peer})

    # the ten it reads first are the old ones
    bstate = read(bstate, 10)
    assert held(bstate) == {200, true}
    bstate = read(bstate, 99)
    assert held(bstate) == {101, true}
    bstate = read(bstate, 1)
    assert held(bstate) == {100, false}
  end

  test "cross-connected before the partner is: released once it is", c do
    {[], bstate} = LinkBackend.handle_action({:set_link, 1, 2}, c.bstate)
    {_, bstate} = stall(%{c | bstate: bstate}, 250)
    {_other, bstate} = connect(bstate, c.chb, "DB0XY", 2)
    assert held(bstate) == {0, false}
  end

  test "an application that reads as it goes never makes the link busy", c do
    Enum.each(lines(600), &Link.send_data(c.peer, &1))
    assert read_along(c, c.bstate, 0) == 600
  end

  defp read_along(_c, _bstate, 600), do: 600

  defp read_along(c, bstate, count) do
    assert_receive {:l2, link, _} = m when link != c.peer, 5_000
    {pushes, bstate} = LinkBackend.handle_info(m, bstate)
    refute elem(held(bstate), 1)
    n = length(data(pushes))
    read_along(c, read(bstate, n), count + n)
  end

  test "the application disconnects while busy: DISC, and the QSO is gone", c do
    {_, bstate} = stall(c, 250)
    {[], bstate} = LinkBackend.handle_action({:disconnect, 1, :flush}, bstate)
    {pushes, bstate} = pump(bstate, c.peer)
    assert {:link_state, 1, 1} in pushes
    assert {:peer_disconnected, :remote} in pushes
    assert bstate.links == %{}
  end

  # what the sidecar does for a program that closed or crashed: l2_bef 6 (its
  # poll timer)
  test "the QSO is released while busy: nothing is left behind", c do
    {_, bstate} = stall(c, 250)
    {pushes, bstate} = LinkBackend.handle_action({:disconnect, 1, :release}, bstate)
    assert pushes == [{:link_state, 1, 0}]
    assert bstate.unread == %{}
    assert bstate.links == %{}
  end

  test "the sidecar restarts while busy: the station's stop sends DISC", c do
    {_, bstate} = stall(c, 250)
    assert LinkBackend.shutdown(bstate) == :ok
    # (shutdown/1 takes every link's notice out of this process's mailbox)
    assert disconnected?(c.peer)
  end

  defp disconnected?(link, tries \\ 100) do
    Link.state(link) == :disconnected or
      (tries > 0 and Process.sleep(50) == :ok and disconnected?(link, tries - 1))
  end

  test "cross-connected while busy: the data goes on to the partner", c do
    {_, bstate} = stall(c, 250)
    {other, bstate} = connect(bstate, c.chb, "DB0XY", 2)
    {[], bstate} = LinkBackend.handle_action({:set_link, 1, 2}, bstate)
    assert held(bstate) == {0, false}
    {_, bstate} = pump_splice(bstate, [c.peer, other])
    assert Link.queued(c.peer) == 0
    assert held(bstate) == {0, false}
  end

  defp pump_splice(bstate, peers) do
    receive do
      {:l2, link, _} = m ->
        if link in peers,
          do: pump_splice(bstate, peers),
          else: pump_splice(elem(LinkBackend.handle_info(m, bstate), 1), peers)
    after
      1_000 -> {[], bstate}
    end
  end
end
