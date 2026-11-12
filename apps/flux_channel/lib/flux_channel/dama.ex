defmodule FluxChannel.Dama do
  @moduledoc """
  DAMA on one port, as FlexNet/32's kernel does it (measured on both builds,
  `test/vectors/dama-vectors.json`; constants in `FluxCore.Dama`).
  `FluxChannel.PortMode` starts one per channel and routes through it the
  frames of a master port and of a port in slave mode. Times are ticks of
  `FluxCore.Dama.tick_ms/0`.

  ## Master (port mode `m`, also set at run time)
    * Every frame the port originates is marked (bit `0x20` of the source
      SSID octet cleared): SABM, UA, DISC, RR, I, UI (measured). Digipeated
      frames (a digipeater with its H bit set) pass unchanged: whether the
      original marks them is not established (provisional).
    * The poll scheduler. Each link has a credit (0..12: data queued by the
      application sets 12, an in-sequence I-frame from the station +6, a poll
      without I-frames -1), capped at 12 / n for the n links with credit to
      the same next hop (recomputed every 15 ticks), and a selection
      countdown (12; a new link starts at 0, so it is polled at once). When
      the pass timer runs out, each link's countdown drops by 3, and every
      link whose countdown is below its credit is polled (countdown back to
      12): this polls a link every pass at credit 12-10, every 2nd at 9-7,
      3rd at 6-4, 4th at 3-1, 5th at 0 (as measured).
    * The pass timer: 6 ticks after a selection, and again when the poll
      leaves (one tick after the selection); 6 + scale x 10 / 512 after a
      pass that selected nobody; zeroed by any response with F (a UA too),
      so a pass runs on the next tick. One fitted value remains: every
      measured poll interval is 5 ticks longer than these rules give, so
      after each poll sent the next pass waits longer
      (`FluxCore.Dama.after_poll_ticks/0`, fitted, not derived).
    * After a command with P has gone out the pass timer is 6 ticks and the
      port holds its other commands for up to 10 ticks; an F from the station
      or the next poll lifts that. Responses (an answer to a station's poll)
      are never held: they leave at once (measured).
    * The pass timer counts only while the channel is quiet (no DCD, PTT or
      receiving, from channel access; ports without it are always quiet).
    * On ports with channel access (KISS serial, 6PACK, AS296) a poll goes
      without CSMA: the selection starts a DAMA burst in the port's queue
      (`{:dama_now, true}` to the channel), the command with P ends it.
    * With `u` as well: more than 2 commands with P from a station since our
      last response, and the link gets `*** too many polls` and DISC. As
      responses are never held this cannot happen in practice; the original
      did not show it either (code-only, unverified).

  ## Slave (a port without `m` and `u`)
    * A link whose peer sends marked frames is a slave link (it tells us).
      The port is in slave mode while it has one; after the last one it stays
      blocked 10 ticks plus a final block of 10 ticks (≈ 2 s, measured).
    * In slave mode the port's frames are held, and slave links keep their
      I-frames queued. A marked command with P to a link of the port opens the
      port. The opening ends when the transmission counts as over: 1 tick
      after its first frame (a port without PTT reporting, measured). The
      polled link's answer goes first, then what was held, then the slave
      links' I-frames that make it in time. A channel-access port sends the
      opening without CSMA.
    * An SABM sent in slave mode has its P bit cleared (measured).
    * An unmarked poll opens nothing (measured).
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

  @doc "The port's mode word changed: route its frames accordingly at once."
  def refresh(coord), do: GenServer.call(coord, :refresh)

  @doc "One kernel tick, when the tick is driven from outside (see `init/1`)."
  def tick(coord), do: send(coord, :tick)

  @doc "The scheduler's view, for tests and the console."
  def info(coord), do: GenServer.call(coord, :info)

  # ---- state ----------------------------------------------------------------------
  @impl true
  def init({channel, _opts}) do
    Process.monitor(channel)
    # the tick: the kernel's 100 ms timer, or driven from outside (`tick/1`,
    # `config :flux_core, :dama, tick: :external`, deterministic tests)
    if D.tick_source() == :timer, do: :timer.send_interval(D.tick_ms(), :tick)

    {:ok,
     publish(%{
       channel: channel,
       links: %{},
       order: [],
       last: nil,
       pass_timer: D.pass_ticks(),
       # the fitted ticks still to wait before the next pass (FluxCore.Dama.after_poll_ticks/0)
       extra: 0,
       # polls of this pass still to go: [{link, ticks before it}]
       pending: [],
       # UI frames wait for the next poll (+ ui_release ticks)
       ui: :queue.new(),
       ui_release: nil,
       cap: %{},
       cap_tick: 0,
       block: 0,
       held: :queue.new(),
       # ticks left of the slave port's exit hold, or nil
       slave_hold: nil,
       open: nil,
       polls_rx: %{}
     })}
  end

  defp word(s), do: FluxChannel.PortMode.get(s.channel)
  defp master?(s), do: M.set?(word(s), M.dama_master())
  defp refuse?(s), do: M.set?(word(s), M.refuse_dama())
  defp scale(s), do: FluxChannel.PortMode.scale(s.channel) || 0

  # ports with channel access: a DAMA burst skips CSMA
  defp burst(s, on?) do
    if FluxChannel.PortMode.scale(s.channel) != nil, do: send(s.channel, {:dama_now, on?})
    s
  end

  # DCD, PTT or receiving: the master's pass timer stands still
  defp busy?(s), do: (FluxChannel.PortMode.l1(s.channel) &&& 0x70) != 0

  defp slaves(s), do: for({l, %{kind: :slave}} <- s.links, do: l)

  defp slave_mode?(s) do
    not master?(s) and not refuse?(s) and
      (slaves(s) != [] or (s.slave_hold != nil and s.slave_hold > 0))
  end

  # PortMode's fast path: route frames here only while it matters.
  defp publish(s) do
    FluxChannel.PortMode.put_dama_route(s.channel, master?(s) or slave_mode?(s))
    s
  end

  @impl true
  def handle_call(:refresh, _from, s), do: {:reply, :ok, publish(s)}

  def handle_call(:info, _from, s) do
    {:reply,
     %{
       master: master?(s),
       slave_mode: slave_mode?(s),
       pass_timer: s.pass_timer,
       blocked: s.block > 0,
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
      Map.get(s.links, link, %{credit: 0, countdown: D.countdown_start()})
      |> Map.merge(%{kind: kind, up: up?, hop: hop})

    order = if link in s.order, do: s.order, else: s.order ++ [link]
    {:noreply, publish(%{s | links: Map.put(s.links, link, e), order: order})}
  end

  def handle_info({:dama_leave, link}, s), do: {:noreply, s |> drop(link) |> publish()}

  # a new link is polled soon: 2 ticks on (measured: 0.13-0.2 s after its UA
  # on the 2002 build, 0.2-0.7 s on the 2000 one; _inferred_)
  def handle_info({:dama_up, link}, s),
    do: {:noreply, update_link(s, link, &%{&1 | up: true, countdown: 0})}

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

  def handle_info(:tick, s) do
    s = if s.slave_hold, do: %{s | slave_hold: max(s.slave_hold - 1, 0)}, else: s

    s =
      cond do
        master?(s) -> master_tick(s)
        slave_mode?(s) -> slave_tick(s)
        # not (or no longer) DAMA: nothing is held
        true -> s |> flush() |> Map.merge(%{block: 0, open: nil, ui_release: 0}) |> release_ui()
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

    # the 10-tick hold, then the final block
    if was_slave and slaves(s) == [],
      do: %{s | slave_hold: D.slave_hold_ticks() + D.block_ticks()},
      else: s
  end

  # ---- master -----------------------------------------------------------------------
  defp master_tx(s, bytes, fun) do
    bytes = if digipeated?(bytes), do: bytes, else: D.mark(bytes)

    cond do
      # an answer to a station leaves at once
      not command?(bytes) ->
        s |> go(bytes, fun) |> responded(bytes)

      # a UI frame leaves just after the next poll (measured: 0.2 s after it)
      ui?(bytes) ->
        %{s | ui: :queue.in({bytes, fun}, s.ui)}

      s.block > 0 ->
        %{s | held: :queue.in({bytes, fun}, s.held)}

      pf?(bytes) and poll_frame?(bytes) ->
        # a poll (I, RR, RNR, REJ with P; not SABM or DISC) went out: the pass timer starts again, the port holds its
        # other commands for a while; on a channel-access port the burst ends
        s = s |> go(bytes, fun) |> burst(false)

        # a link that just sent its poll (its I-frames after the station's
        # own, measured) needs no selected poll on top (D7: the next poll
        # came a full pass later)
        to = dest_call(bytes)
        pending = Enum.reject(s.pending, fn {l, _} -> match?(%{hop: ^to}, s.links[l]) end)

        %{
          s
          | pending: pending,
            pass_timer: D.pass_ticks(),
            extra: D.after_poll_ticks(),
            block: D.block_ticks()
        }

      true ->
        go(s, bytes, fun)
    end
  end

  # our response to a station: its count of polls starts again
  defp responded(s, bytes), do: %{s | polls_rx: Map.delete(s.polls_rx, dest_call(bytes))}

  defp master_rx(s, bytes, link) do
    # any frame from the station stops its link's T1
    s = update_link(s, link, &Map.put(&1, :t1, nil))

    # any response with F (a UA too) zeroes the pass timer: a pass runs on
    # the next tick; an answer to a poll also lifts the block
    s = if not command?(bytes) and pf?(bytes), do: %{s | pass_timer: 0}, else: s
    s = if not command?(bytes) and pf?(bytes) and supervisory?(bytes), do: unblock(s), else: s

    # counted here, judged at the tick: our answers leave within milliseconds
    if refuse?(s) and command?(bytes) and pf?(bytes) do
      call = src_call(bytes)
      {n, _} = Map.get(s.polls_rx, call, {0, link})
      %{s | polls_rx: Map.put(s.polls_rx, call, {n + 1, link})}
    else
      s
    end
  end

  defp too_many_polls(s) do
    Enum.reduce(s.polls_rx, s, fn {call, {n, link}}, s ->
      if n > D.max_polls_received() do
        FluxCore.L2.Link.refuse(link, D.too_many_polls_text())
        %{s | polls_rx: Map.delete(s.polls_rx, call)}
      else
        s
      end
    end)
  end

  defp release_ui(%{ui_release: nil} = s), do: s

  defp release_ui(%{ui_release: n} = s) when n > 1, do: %{s | ui_release: n - 1}

  defp release_ui(s) do
    Enum.each(:queue.to_list(s.ui), fn {b, f} -> f.(b) end)
    %{s | ui: :queue.new(), ui_release: nil}
  end

  # the master links' T1, in ticks: running out drops the link
  defp count_t1(s) do
    Enum.reduce(s.links, s, fn
      {l, %{t1: t} = e}, s when is_integer(t) and t <= 1 ->
        :gen_statem.cast(l, :dama_t1)
        put_in(s.links[l], %{e | t1: nil})

      {l, %{t1: t} = e}, s when is_integer(t) ->
        put_in(s.links[l], %{e | t1: t - 1})

      _, s ->
        s
    end)
  end

  defp master_tick(s) do
    s = count_t1(s)
    s = if s.block > 0, do: %{s | block: s.block - 1}, else: s
    s = if s.block == 0, do: flush(s), else: s
    s = if s.cap_tick <= 0, do: %{recompute_cap(s) | cap_tick: D.cap_ticks()}, else: s
    s = %{s | cap_tick: s.cap_tick - 1} |> too_many_polls() |> release_ui()

    cond do
      busy?(s) ->
        s

      s.pending != [] ->
        [{link, n} | rest] = s.pending

        if n <= 1,
          do: poll(%{s | pending: rest}, link),
          else: %{s | pending: [{link, n - 1} | rest]}

      true ->
        s = %{s | pass_timer: max(s.pass_timer - 1, 0)}

        cond do
          s.pass_timer > 0 -> s
          s.extra > 0 -> %{s | extra: s.extra - 1}
          true -> pass(s)
        end
    end
  end

  defp unblock(s), do: %{s | block: 0} |> flush()

  defp recompute_cap(s) do
    cap =
      s.links
      |> Map.values()
      |> Enum.filter(&(&1.kind == :master and &1.credit > 0))
      |> Enum.frequencies_by(& &1.hop)

    %{s | cap: cap}
  end

  defp credit(s, e), do: min(e.credit, div(D.credit_max(), max(Map.get(s.cap, e.hop, 1), 1)))

  # One pass: each link's countdown drops by 3; every link whose countdown is
  # below its credit is due (its countdown back to 12) and polled, from after
  # the last polled link round to it: the first one tick later (when its poll
  # leaves), the others 2 ticks apart (measured: two idle links alternate
  # 0.8 s apart; a busy and an idle one due in the same pass go 0.2 s apart;
  # _inferred_). The countdown gives the measured "every n-th pass" by credit.
  defp pass(s) do
    candidates = for l <- s.order, e = s.links[l], e.kind == :master and e.up, do: l

    s =
      Enum.reduce(candidates, s, fn l, s ->
        update_link(s, l, &%{&1 | countdown: &1.countdown - D.countdown_step()})
      end)

    order =
      case s.last && Enum.find_index(candidates, &(&1 == s.last)) do
        nil -> candidates
        i -> Enum.drop(candidates, i + 1) ++ Enum.take(candidates, i + 1)
      end

    due = for l <- order, e = s.links[l], e.countdown < credit(s, e), do: l

    case due do
      [] ->
        # nobody to poll: a waiting UI frame goes now; the timer is re-armed
        s = if :queue.is_empty(s.ui), do: s, else: %{s | ui_release: 0} |> release_ui()
        %{s | pass_timer: D.idle_ticks(scale(s))}

      _ ->
        s =
          Enum.reduce(due, s, fn l, s ->
            update_link(s, l, &%{&1 | countdown: D.countdown_start()})
          end)

        pending =
          due |> Enum.with_index() |> Enum.map(fn {l, i} -> {l, if(i == 0, do: 1, else: 2)} end)

        %{s | last: List.last(due), pass_timer: D.pass_ticks(), pending: pending}
    end
  end

  defp poll(s, l) do
    s = s |> burst(true) |> unblock()
    # T1 starts at a poll when it is not running
    s =
      update_link(
        s,
        l,
        &Map.update(&1, :t1, D.t1_ticks(scale(s)), fn t -> t || D.t1_ticks(scale(s)) end)
      )

    :gen_statem.cast(l, {:dama_poll, scale(s)})
    s = if :queue.is_empty(s.ui), do: s, else: %{s | ui_release: 2}
    %{s | pass_timer: D.pass_ticks()}
  end

  # ---- slave ------------------------------------------------------------------------
  # open: nil (closed) | :waiting (polled, nothing sent yet) | ticks left
  defp slave_tx(s, bytes, fun) do
    case s.open do
      nil ->
        %{s | held: :queue.in({bytes, fun}, s.held)}

      :waiting ->
        # the first frame of the opening (the answer), then what was held;
        # the transmission counts as over 1 tick after it
        %{s | open: D.opening_ticks()} |> go(bytes, fun) |> flush_held_after_answer()

      _ ->
        go(s, bytes, fun)
    end
  end

  # A marked poll: the port may send. The other slave links send what they
  # have ready.
  defp open(s, polled) do
    for l <- slaves(s), l != polled, do: :gen_statem.cast(l, :dama_open)
    %{s | open: :waiting} |> burst(true)
  end

  defp slave_tick(s) do
    case s.open do
      nil -> s
      # polled but nothing came: what was held goes, then close
      :waiting -> %{s | open: D.opening_ticks()} |> flush_held_after_answer()
      n when n <= 1 -> %{s | open: nil} |> burst(false)
      n -> %{s | open: n - 1}
    end
  end

  # In slave mode a connect goes without P (measured).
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

  # Held supervisory responses without F are dropped here: the answer just
  # sent carries the newer N(R), and theirs would go back behind it
  # (FluxNet: its links build frames when they hand them over).
  defp flush_held_after_answer(s) do
    keep = s.held |> :queue.to_list() |> Enum.reject(fn {b, _} -> stale_ack?(b) end)
    flush(%{s | held: :queue.from_list(keep)})
  end

  # I and S frames: control bit 0 clear (I) or bits 01 (S)
  defp poll_frame?(bytes) do
    case ctrl(bytes) do
      {_, c, _} -> (c &&& 0x01) == 0 or (c &&& 0x03) == 0x01
      nil -> false
    end
  end

  # UI: control 0x03 (P/F aside)
  defp ui?(bytes) do
    case ctrl(bytes) do
      {_, c, _} -> (c &&& 0xEF) == 0x03
      nil -> false
    end
  end

  defp supervisory?(bytes) do
    case ctrl(bytes) do
      {_, c, _} -> (c &&& 0x03) == 0x01
      nil -> false
    end
  end

  defp stale_ack?(bytes) do
    case ctrl(bytes) do
      # RR / RNR / REJ (S frames: low bits 01), response, no F
      {_, c, _} -> (c &&& 0x03) == 0x01 and not command?(bytes) and (c &&& 0x10) == 0
      nil -> false
    end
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
