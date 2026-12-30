defmodule FluxCore.L2.LinkRecoveryTest do
  @moduledoc """
  Two links, the test being the air between them: every single frame of a
  transfer lost in turn, and every two in a row, also around a busy time.
  Whatever is lost, everything arrives once and in order.

  On a DAMA pair the test is the master's poll scheduler too, so recovery is
  counted in polls and nothing depends on timers: the station repeats a frame
  when a poll's N(R) shows it missing (as a FlexNet station does), one per
  poll, and a master sends no second REJ.
  """
  use ExUnit.Case, async: true
  alias FluxCore.AX25.Frame
  alias FluxCore.L2.Link

  @lines 6

  defp pair(kind, opts \\ []) do
    test = self()

    for {tag, local, remote} <- [{:m, "N0MST", "N0SLV"}, {:s, "N0SLV", "N0MST"}], into: %{} do
      {:ok, link} =
        Link.start_link(
          Keyword.merge(
            [
              local: local,
              remote: remote,
              owner: test,
              tx: fn bytes -> send(test, {:air, tag, bytes}) end,
              t1: 60_000,
              t3: 60_000,
              n2: 20
            ],
            opts
          )
        )

      {tag, link}
    end
    |> Map.merge(%{kind: kind, n: 0, lose: [], sent: [], got: %{m: [], s: []}})
  end

  defp deliver(%{kind: :plain} = p, from, bytes), do: Link.deliver(p[other(from)], bytes)

  defp deliver(%{kind: :dama} = p, :m, bytes),
    do: Link.deliver(p.s, FluxCore.Dama.mark(bytes), %{role: :auto, coord: self(), scale: 16})

  defp deliver(%{kind: :dama} = p, :s, bytes),
    do: Link.deliver(p.m, bytes, %{role: :master, coord: self(), scale: 16})

  defp other(:m), do: :s
  defp other(:s), do: :m

  # carry frames until none has come for `quiet` ms
  defp carry(p, quiet \\ 0) do
    receive do
      {:air, from, bytes} ->
        {:ok, f} = Frame.decode(bytes)
        n = p.n + 1

        if n not in p.lose do
          deliver(p, from, bytes)
          # handled, and what it sent in answer is in our mailbox
          Link.state(p[other(from)])
        end

        carry(%{p | n: n, sent: [{from, f} | p.sent]}, quiet)

      {:l2, link, {:data, data}} ->
        tag = if link == p.m, do: :m, else: :s
        carry(update_in(p.got[tag], &(&1 ++ [data])), quiet)

      {:l2, _, {:disconnected, why}} ->
        flunk("disconnected: #{why}")
    after
      quiet -> p
    end
  end

  defp connect(p) do
    Link.connect(p.s)
    Link.state(p.s)
    p = carry(p)
    assert Link.state(p.m) == :connected and Link.state(p.s) == :connected
    %{p | n: 0, sent: []}
  end

  defp send_lines(p, tag) do
    for i <- 1..@lines, do: Link.send_data(p[tag], "#{tag}#{i}")
    Link.state(p[tag])
    p
  end

  defp lines(tag), do: for(i <- 1..@lines, do: "#{tag}#{i}")

  defp done?(p),
    do:
      length(p.got.s) >= @lines and length(p.got.m) >= @lines and
        Link.queued(p.m) == 0 and Link.queued(p.s) == 0

  defp set_busy(p, {who, at, clear}, round) do
    if round in [at, clear] do
      Link.set_busy(p[who], round == at)
      Link.state(p[who])
    end

    p
  end

  defp set_busy(p, nil, _), do: p

  defp check!(p, label) do
    assert {label, p.got.s} == {label, lines(:m)}
    assert {label, p.got.m} == {label, lines(:s)}
  end

  # DAMA: the number of polls until everything is in and acknowledged
  defp polls(p, busy, round \\ 1) do
    p = set_busy(p, busy, round)
    p = carry(p)
    :gen_statem.cast(p.m, {:dama_poll, 16})
    Link.state(p.m)
    p = carry(p)

    cond do
      done?(p) and (busy == nil or round >= elem(busy, 2)) -> {p, round}
      round >= 60 -> flunk("stalled: #{inspect({p.lose, busy, p.got})}")
      true -> polls(p, busy, round + 1)
    end
  end

  defp dama_run(lose, busy) do
    p = pair(:dama) |> connect()
    p = %{p | lose: lose} |> send_lines(:s) |> send_lines(:m)
    {p, rounds} = polls(p, busy)
    check!(p, {lose, busy})
    for link <- [p.m, p.s], do: GenServer.stop(link)
    flush()
    {p, rounds}
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  # the data frames each side put on the air
  defp i_frames(p, tag),
    do: for({^tag, %Frame{type: :i, info: info}} <- Enum.reverse(p.sent), do: info)

  @busy [nil, {:m, 2, 4}, {:s, 2, 4}]

  describe "DAMA" do
    test "with nothing lost, neither side sends a line twice" do
      {p, _} = dama_run([], nil)
      assert i_frames(p, :s) == lines(:s)
      assert i_frames(p, :m) == lines(:m)
    end

    test "a FlexNet master (no REJ): the poll alone brings a lost line back, one per poll" do
      p = pair(:dama) |> connect() |> send_lines(:s)

      poll = fn frame ->
        deliver(p, :m, rewrite(frame))
        Link.state(p.s)
        air_of(:s)
      end

      rr = fn nr -> poll.(Frame.rr(nr, true, true)) end
      # the first poll opens the window (2 on DAMA links); both are lost
      assert [%{type: :rr}, %{ns: 0}, %{ns: 1}] = rr.(0)
      # the next poll still says N(R)=0: RR F, then the oldest alone
      assert [%{type: :rr, pf: true}, %{type: :i, ns: 0, pf: false}] = rr.(0)
      # RNR: answered, nothing sent until the next RR
      assert [%{type: :rr, pf: true}] = poll.(Frame.rnr(0, true, true))
      assert [%{type: :rr}, %{type: :i, ns: 0}] = rr.(0)
      assert [%{type: :rr}, %{type: :i, ns: 1}] = rr.(1)
      # all through: the lines still waiting go, a window of them again
      assert [%{type: :rr}, %{type: :i, ns: 2}, %{type: :i, ns: 3} | _] = rr.(2)
    end

    for busy <- @busy do
      test "every frame lost in turn, and every two in a row (busy: #{inspect(busy)})" do
        busy = unquote(Macro.escape(busy))
        {clean, base} = dama_run([], busy)
        total = clean.n + 2
        single = for k <- 1..total, do: {[k], elem(dama_run([k], busy), 1)}
        double = for k <- 1..total, do: {[k, k + 1], elem(dama_run([k, k + 1], busy), 1)}
        {worst, rounds} = Enum.max_by(single ++ double, &elem(&1, 1))

        IO.puts(
          "\nDAMA busy=#{inspect(busy)}: #{total} frames, #{base} polls clean, " <>
            "worst #{rounds} polls (lost #{inspect(worst)})"
        )

        assert rounds <= base + 3 * @lines
      end
    end
  end

  # a frame as the master would send it to the station, marked
  defp rewrite(f) do
    Frame.encode(%{
      f
      | dest: FluxCore.AX25.Address.parse("N0SLV"),
        src: FluxCore.AX25.Address.parse("N0MST")
    })
  end

  defp air_of(tag, acc \\ []) do
    receive do
      {:air, ^tag, bytes} ->
        {:ok, f} = Frame.decode(bytes)
        air_of(tag, [f | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "ordinary links (T1 = 100 ms)" do
    defp timed(p, t0, busy_until) do
      p = carry(p, 50)
      ms = System.monotonic_time(:millisecond) - t0

      p =
        case busy_until do
          {who, at} when ms >= at -> set_busy(p, {who, 0, 1}, 1) |> then(fn p -> p end)
          _ -> p
        end

      busy? = match?({_, at} when ms < at, busy_until)

      cond do
        done?(p) and not busy? -> {p, ms}
        ms > 60_000 -> flunk("stalled: #{inspect({p.lose, busy_until, p.got})}")
        true -> timed(p, t0, if(busy?, do: busy_until))
      end
    end

    defp plain_run(lose, who) do
      p = pair(:plain, t1: 100) |> connect()
      p = %{p | lose: lose}
      if who, do: Link.set_busy(p[who], true)
      p = p |> send_lines(:s) |> send_lines(:m)
      t0 = System.monotonic_time(:millisecond)
      {p, ms} = timed(p, t0, who && {who, 300})
      check!(p, {lose, who})
      for link <- [p.m, p.s], do: GenServer.stop(link)
      flush()
      {p, ms}
    end

    for who <- [nil, :m] do
      @tag timeout: 600_000
      test "every frame lost in turn, and every two in a row (busy: #{inspect(who)})" do
        who = unquote(who)
        {clean, _} = plain_run([], who)
        total = clean.n + 2

        runs =
          for k <- 1..total, lose <- [[k], [k, k + 1]], do: {lose, elem(plain_run(lose, who), 1)}

        {worst, ms} = Enum.max_by(runs, &elem(&1, 1))

        IO.puts(
          "\nplain busy=#{inspect(who)}: #{total} frames, worst #{ms} ms (lost #{inspect(worst)})"
        )
      end
    end
  end
end
