defmodule FluxChannel.Dama do
  @moduledoc """
  DAMA on one port (FlexNet/32's kernel behaviour; constants in
  `FluxCore.Dama`). `FluxChannel.PortMode` starts one per channel and routes
  through it the frames of a master port and of a port in slave mode.

  ## Master (port mode `m`)
    * Every frame the port originates is marked (bit `0x20` of the source
      SSID octet cleared). Digipeated frames (a digipeater with its H bit set)
      pass unchanged: whether the original marks them is not established, so
      FluxNet takes the conservative reading (provisional).
    * The poll scheduler: each link has a credit (0..12; data queued by the
      application: 12; an in-sequence I-frame received: +6; a poll without
      I-frames: -1), capped at 12 / n for n links with credit to the same next
      hop (recomputed every 1.5 s), and a selection countdown (12). When the
      poll timer runs out, the scan continues after the last polled link:
      each link passed counts down by 3 and is selected when its countdown
      is below its credit (countdown back to 12). The scan wraps round to the
      last polled link itself: a lone link with fresh data is polled on the
      next tick after its F (vector V3); the spec's "continuing after the last
      polled one" does not say whether the scan wraps (_inferred_ from V3). A selected link is polled
      at once (`{:dama_poll, scale}`), the TX block is lifted, the poll timer
      is 6 ticks. A pass without a selection: 6 + scale x 10 / 512 ticks,
      and the next scan starts at the top. A response with F sets the timer
      to 0.
    * After a command with P has gone out: the poll timer is 6 ticks and the
      port's TX is blocked (frames are held) for up to 1 s; the next
      selection lifts the block.
    * With `u` as well: more than 2 commands with P from a station since our
      last response to it, and the link gets `*** too many polls` and DISC.
    * The poll timer counts only while the channel is quiet: no DCD, no PTT,
      nothing being received (the L1 state channel access reports; ports
      without channel access are always quiet).
    * On ports with channel access (KISS serial, 6PACK, AS296) the poll
      burst goes without CSMA: the selection starts a DAMA burst in the
      port's queue (`{:dama_now, true}` to the channel), the command with P
      ends it. A slave's opening does the same until the gate closes.
    * `scale` is the port's channel-access scale (`FluxChannel.PortMode.scale/1`,
      the driver's value, not halved for duplex: _inferred_); 0 without
      channel access (UDP).

  ## Slave (a port without `m` and `u`)
    * A link whose peer sends marked frames is a slave link (it tells us).
      The port is in slave mode while it has one, and for 1 s after the last
      is gone.
    * In slave mode every frame of the port is held, and slave links keep
      their I-frames queued. A marked command with P to a link of the port
      opens the port: what was held goes first, then the polled link's F
      response and its I-frames (with the current N(R)), the other slave
      links' ready I-frames, and whatever follows within 50 ms (FluxNet's
      stand-in for "until the transmission ends"); then the port is closed
      again. An SABM sent in slave mode has its P bit cleared.
    * DISC keeps its P bit: whether the original clears it in slave mode is
      not established (provisional, the standard behaviour).
    * When slave mode ends, everything held goes out.
  """
  use GenServer
  import Bitwise
  alias FluxCore.Dama, as: D
  alias FluxCore.PortMode, as: M

  def start(channel, opts \\ []), do: GenServer.start(__MODULE__, {channel, opts})

  @doc "A frame to send through `fun` (called by `FluxChannel.PortMode.send/3`)."
  def tx(coord, bytes, fun), do: GenServer.cast(coord, {:tx, bytes, fun})

  @doc "A received frame for `link` (called by `FluxChannel.PortMode.deliver/3`)."
  def rx(coord, bytes, link), do: GenServer.cast(coord, {:rx, bytes, link})

  @doc "The scheduler's view, for tests and the console."
  def info(coord), do: GenServer.call(coord, :info)

  # ---- state ----------------------------------------------------------------------
  @impl true
  def init({channel, _opts}) do
    Process.monitor(channel)
    :timer.send_interval(D.tick_ms(), :tick)

    {:ok,
     publish(%{
       channel: channel,
       links: %{},
       order: [],
       last: nil,
       poll_timer: D.poll_ticks(),
       cap: %{},
       cap_tick: 0,
       block_until: nil,
       held: :queue.new(),
       slave_until: nil,
       open: false,
       open_ref: nil,
       polls_rx: %{}
     })}
  end

  defp word(s), do: FluxChannel.PortMode.get(s.channel)
  defp master?(s), do: M.set?(word(s), M.dama_master())
  defp refuse?(s), do: M.set?(word(s), M.refuse_dama())
  defp now, do: System.monotonic_time(:millisecond)
  defp scale(s), do: FluxChannel.PortMode.scale(s.channel) || 0

  # ports with channel access: a DAMA burst skips CSMA
  defp burst(s, on?) do
    if FluxChannel.PortMode.scale(s.channel) != nil, do: send(s.channel, {:dama_now, on?})
    s
  end

  # DCD, PTT or receiving: the master's poll timer stands still
  defp busy?(s), do: (FluxChannel.PortMode.l1(s.channel) &&& 0x70) != 0

  defp slaves(s), do: for({l, %{kind: :slave}} <- s.links, do: l)

  defp slave_mode?(s) do
    not master?(s) and not refuse?(s) and
      (slaves(s) != [] or (s.slave_until != nil and now() < s.slave_until))
  end

  # PortMode's fast path: route frames here only while it matters.
  defp publish(s) do
    FluxChannel.PortMode.put_dama_route(s.channel, master?(s) or slave_mode?(s))
    s
  end

  @impl true
  def handle_call(:info, _from, s) do
    {:reply,
     %{
       master: master?(s),
       slave_mode: slave_mode?(s),
       poll_timer: s.poll_timer,
       blocked: s.block_until != nil,
       held: :queue.len(s.held),
       links:
         for l <- s.order, e = s.links[l], e != nil do
           Map.merge(%{link: l}, Map.take(e, [:kind, :up, :hop, :credit, :countdown]))
         end
     }, s}
  end

  # ---- frames ---------------------------------------------------------------------
  @impl true
  def handle_cast({:tx, bytes, fun}, s) do
    cond do
      master?(s) -> {:noreply, master_tx(s, bytes, fun)}
      slave_mode?(s) -> {:noreply, slave_tx(s, sabm_without_p(bytes), fun)}
      true -> {:noreply, s |> flush() |> go(bytes, fun)}
    end
  end

  def handle_cast({:rx, bytes, link}, s) do
    {:noreply,
     cond do
       master?(s) -> master_rx(s, bytes, link)
       not refuse?(s) and D.marked?(bytes) and command?(bytes) and pf?(bytes) -> open(s, link)
       true -> s
     end}
  end

  # ---- links ----------------------------------------------------------------------
  @impl true
  def handle_info({:dama_join, link, kind, up?, hop}, s) do
    unless Map.has_key?(s.links, link), do: Process.monitor(link)

    e =
      Map.get(s.links, link, %{credit: 0, countdown: D.countdown_start(), polled: false})
      |> Map.merge(%{kind: kind, up: up?, hop: hop})

    order = if link in s.order, do: s.order, else: s.order ++ [link]
    {:noreply, publish(%{s | links: Map.put(s.links, link, e), order: order})}
  end

  def handle_info({:dama_leave, link}, s), do: {:noreply, s |> drop(link) |> publish()}

  def handle_info({:dama_up, link}, s),
    do: {:noreply, update_link(s, link, &%{&1 | up: true})}

  # a slave link that ends leaves slave mode's count
  def handle_info({:dama_down, link}, s) do
    case s.links[link] do
      %{kind: :slave} -> {:noreply, s |> drop(link) |> publish()}
      _ -> {:noreply, update_link(s, link, &%{&1 | up: false})}
    end
  end

  def handle_info({:dama_credit, link, ev}, s) do
    top = D.credit_max()

    f =
      case ev do
        :queued -> fn _ -> top end
        :i_rx -> &min(&1 + D.credit_per_i_rx(), top)
        :empty_poll -> &max(&1 - D.credit_per_empty_poll(), 0)
      end

    {:noreply, update_link(s, link, &%{&1 | credit: f.(&1.credit)})}
  end

  def handle_info({:DOWN, _, :process, pid, _}, %{channel: pid} = s), do: {:stop, :normal, s}
  def handle_info({:DOWN, _, :process, link, _}, s), do: {:noreply, s |> drop(link) |> publish()}

  def handle_info(:close_gate, s), do: {:noreply, close(s)}

  def handle_info(:tick, s) do
    s =
      cond do
        master?(s) -> master_tick(s)
        slave_mode?(s) -> s
        # not (or no longer) DAMA: nothing is held
        true -> s |> flush() |> Map.merge(%{block_until: nil, open: false})
      end

    {:noreply, publish(s)}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  defp update_link(s, link, fun) do
    case s.links[link] do
      nil -> s
      e -> %{s | links: Map.put(s.links, link, fun.(e))}
    end
  end

  defp drop(s, link) do
    was_slave = match?(%{kind: :slave}, s.links[link])
    s = %{s | links: Map.delete(s.links, link), order: List.delete(s.order, link)}
    s = if s.last == link, do: %{s | last: nil}, else: s

    if was_slave and slaves(s) == [],
      do: %{s | slave_until: now() + D.slave_exit_ms()},
      else: s
  end

  # ---- master -----------------------------------------------------------------------
  defp master_tx(s, bytes, fun) do
    bytes = if digipeated?(bytes), do: bytes, else: D.mark(bytes)

    if s.block_until != nil and now() < s.block_until do
      %{s | held: :queue.in({bytes, fun}, s.held)}
    else
      s = %{s | block_until: nil} |> flush() |> go(bytes, fun)
      s = if command?(bytes), do: s, else: responded(s, bytes)

      if command?(bytes) and pf?(bytes) do
        # a poll went out: the station answers within the block
        links = Map.new(s.links, fn {l, e} -> {l, %{e | polled: false}} end)
        s = burst(s, false)
        %{s | links: links, poll_timer: D.poll_ticks(), block_until: now() + D.block_ms()}
      else
        s
      end
    end
  end

  # our response to a station: its count of polls starts again
  defp responded(s, bytes), do: %{s | polls_rx: Map.delete(s.polls_rx, dest_call(bytes))}

  defp master_rx(s, bytes, link) do
    s = if not command?(bytes) and pf?(bytes), do: %{s | poll_timer: 0}, else: s

    if refuse?(s) and command?(bytes) and pf?(bytes) do
      call = src_call(bytes)
      n = Map.get(s.polls_rx, call, 0) + 1

      if n > D.max_polls_received() do
        FluxCore.L2.Link.refuse(link, D.too_many_polls_text())
        %{s | polls_rx: Map.delete(s.polls_rx, call)}
      else
        %{s | polls_rx: Map.put(s.polls_rx, call, n)}
      end
    else
      s
    end
  end

  defp master_tick(s) do
    s = if s.block_until != nil and now() >= s.block_until, do: unblock(s), else: s
    s = if s.cap_tick <= 0, do: %{recompute_cap(s) | cap_tick: D.cap_ticks()}, else: s
    s = %{s | cap_tick: s.cap_tick - 1}
    s = if busy?(s), do: s, else: %{s | poll_timer: s.poll_timer - 1}
    if s.poll_timer <= 0, do: select(s), else: s
  end

  defp unblock(s), do: %{s | block_until: nil} |> flush()

  defp recompute_cap(s) do
    cap =
      s.links
      |> Map.values()
      |> Enum.filter(&(&1.kind == :master and &1.credit > 0))
      |> Enum.frequencies_by(& &1.hop)

    %{s | cap: cap}
  end

  defp credit(s, e), do: min(e.credit, div(D.credit_max(), max(Map.get(s.cap, e.hop, 1), 1)))

  # One scan, from after the last polled link to the end of the list.
  defp select(s) do
    candidates =
      for l <- s.order, e = s.links[l], e.kind == :master and e.up, do: l

    # from after the last polled link, round to it (see the moduledoc)
    rest =
      case s.last && Enum.find_index(candidates, &(&1 == s.last)) do
        nil -> candidates
        i -> Enum.drop(candidates, i + 1) ++ Enum.take(candidates, i + 1)
      end

    scan(s, rest)
  end

  defp scan(s, []), do: %{s | poll_timer: D.idle_ticks(scale(s)), last: nil}

  defp scan(s, [l | rest]) do
    e = s.links[l]
    countdown = e.countdown - D.countdown_step()

    if countdown < credit(s, e) do
      s = put_in(s.links[l], %{e | countdown: D.countdown_start(), polled: true})
      s = %{s | last: l, poll_timer: D.poll_ticks()} |> burst(true) |> unblock()
      :gen_statem.cast(l, {:dama_poll, scale(s)})
      s
    else
      scan(put_in(s.links[l], %{e | countdown: countdown}), rest)
    end
  end

  # ---- slave ------------------------------------------------------------------------
  defp slave_tx(s, bytes, fun) do
    if s.open do
      s |> go(bytes, fun) |> flush() |> keep_open()
    else
      %{s | held: :queue.in({bytes, fun}, s.held)}
    end
  end

  # A marked poll: the port may send. What was held goes first (in order,
  # so the N(R)s a link put in its frames stay in sequence), then the polled
  # link's response, then whatever the other slave links have ready; the gate
  # closes after a quiet gap.
  defp open(s, polled) do
    for l <- slaves(s), l != polled, do: :gen_statem.cast(l, :dama_open)
    %{s | open: true} |> burst(true) |> flush() |> keep_open()
  end

  defp keep_open(s) do
    if s.open_ref, do: Process.cancel_timer(s.open_ref)
    %{s | open_ref: Process.send_after(self(), :close_gate, D.slave_gap_ms())}
  end

  defp close(s) do
    s = if s.open, do: s |> flush() |> burst(false), else: s
    s = %{s | open: false, open_ref: nil}
    if slave_mode?(s), do: s, else: flush(s)
  end

  # In slave mode a connect goes without P (FlexNet: the SABM is no poll).
  defp sabm_without_p(bytes) do
    case ctrl(bytes) do
      {pre, c, post} when (c &&& 0xEF) == 0x2F -> <<pre::binary, c &&& 0xEF, post::binary>>
      _ -> bytes
    end
  end

  # ---- helpers ------------------------------------------------------------------------
  defp go(s, bytes, fun) do
    fun.(bytes)
    s
  end

  defp flush(s) do
    Enum.each(:queue.to_list(s.held), fn {b, f} -> f.(b) end)
    %{s | held: :queue.new()}
  end

  # the address field ends at the first octet with bit 0 set (7-octet steps)
  defp ctrl(bytes), do: ctrl(bytes, 0)

  defp ctrl(bytes, off) when byte_size(bytes) > off + 7 do
    <<_::binary-size(^off), _::binary-6, o, _::binary>> = bytes

    if (o &&& 1) == 1 do
      <<pre::binary-size(^off + 7), c, post::binary>> = bytes
      {pre, c, post}
    else
      ctrl(bytes, off + 7)
    end
  end

  defp ctrl(_bytes, _off), do: nil

  defp pf?(bytes) do
    case ctrl(bytes) do
      {_, c, _} -> (c &&& 0x10) != 0
      nil -> false
    end
  end

  # v2: the destination's C bit set (and the source's clear) is a command
  defp command?(<<_::binary-6, d, _::binary-6, src, _::binary>>),
    do: (d &&& 0x80) != 0 and (src &&& 0x80) == 0

  defp command?(_), do: false

  defp digipeated?(bytes), do: digis(bytes) |> Enum.any?(&((&1 &&& 0x80) != 0))

  defp digis(<<_::binary-13, o, rest::binary>>) when (o &&& 1) == 0, do: digi_octets(rest)
  defp digis(_), do: []

  defp digi_octets(<<_::binary-6, o, rest::binary>>) do
    if (o &&& 1) == 1, do: [o], else: [o | digi_octets(rest)]
  end

  defp digi_octets(_), do: []

  defp src_call(<<_::binary-7, a::binary-6, o, _::binary>>), do: call(a, o)
  defp dest_call(<<a::binary-6, o, _::binary>>), do: call(a, o)

  defp call(a, o) do
    c = for(<<x <- a>>, into: "", do: <<x >>> 1>>) |> String.trim_trailing()
    ssid = o >>> 1 &&& 0x0F
    if ssid == 0, do: c, else: "#{c}-#{ssid}"
  end
end
