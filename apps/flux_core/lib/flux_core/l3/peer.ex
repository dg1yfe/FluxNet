defmodule FluxCore.L3.Peer do
  @moduledoc """
  An ordinary connected routing neighbour. A link negotiates a hello, measures
  its round trip in ticks, and exchanges route changes in permitted turns.
  The router retains the routes and their last advertised versions.

  A neighbour may keep its changes until it is asked for the turn (a live
  FlexNet node does). So the turn is asked for (`3+`) although there is nothing
  to send: once after every greeting, after our own routes; and when the
  neighbour has taken the turn and no route has followed, unless such a request
  has already brought nothing within the last 1800 ticks. A request unanswered
  for 600 ticks is repeated once; at 3000 ticks the link is set up again.

  Options follow `FluxCore.L3.Neighbor`. After a failed link the peer waits
  1800 ticks before it calls again, and accepts the neighbour's call at any
  time meanwhile. `:ssid_hi` is the highest local
  SSID; `:port_id` identifies the neighbour's port. `:passive` accepts an
  incoming SABM without initiating connections. `:channel_status` supplies
  the channel status word (or a zero-argument function returning it).
  `:initial_dial_delay_ms` postpones the first outgoing attempt while still
  accepting an incoming SABM.
  """
  use GenServer
  require Logger
  import Bitwise
  alias FluxCore.AX25.Address
  alias FluxCore.L2.Link
  alias FluxCore.L3.{PeerMessage, Router}

  @pid 0xCE
  @setup_ticks 600
  @retry_ticks 1800
  @probe_timeout 3000
  @turn_timeout 3000
  # ask for the turn: this long after it became possible, and once more if
  # nothing came back
  @ask_ticks 50
  @reask_ticks 600
  # a request that brought no route keeps the next one of its kind away
  @ask_gap_ticks 1800
  # Short route batches have time to gather entries without a full-table dump.
  @batch_ticks 10
  @tick_ms 100

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  def link(peer), do: GenServer.call(peer, :link)
  @doc "Has this neighbour ever completed the routing greeting?"
  def negotiated?(peer), do: GenServer.call(peer, :negotiated?)

  @doc "The capability byte for this callsign and channel."
  def capabilities(call, status, compression_available? \\ false) do
    digits = Regex.scan(~r/\d/, Address.parse(call).call, return: :index) |> List.flatten()

    extended =
      case List.last(digits) do
        {i, _} -> if i < 3, do: 0, else: 2
        nil -> 2
      end

    compression = if compression_available? and (status &&& 2) == 0, do: 1, else: 0
    0x20 ||| extended ||| compression
  end

  @doc "The rounded mean of the last probe samples (zero before sampling)."
  def mean([]), do: 0
  def mean(samples), do: div(Enum.sum(samples) + div(length(samples), 2), length(samples))

  @doc "The direct link cost, in 100 ms ticks."
  def cost(mean, peer_mean) when peer_mean < 1, do: max(1, mean)
  def cost(mean, peer_mean), do: max(1, div(mean + peer_mean + 1, 2))

  @doc "Delay before the next ping; the elapsed time must exceed this value."
  def ping_delay(cost) when cost < 96, do: 32 * (cost + 4)
  def ping_delay(_cost), do: 3200

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    local = opts |> Keyword.fetch!(:local) |> normalized()
    neighbor = opts |> Keyword.fetch!(:neighbor) |> normalized()

    link_opts =
      Keyword.merge(Link.routing_timing(Keyword.get(opts, :link_opts, [])),
        local: local,
        remote: neighbor,
        tx: Keyword.fetch!(opts, :tx),
        owner: self(),
        pid: @pid,
        paclen: :infinity,
        data_pid: true,
        notify_role: true,
        notify_reset: true
      )

    {:ok, link} = Link.start_link(link_opts)
    if on_link = opts[:on_link], do: on_link.(link)

    s = %{
      local: local,
      neighbor: neighbor,
      ssid_hi: Keyword.get(opts, :ssid_hi, Address.parse(local).ssid),
      router: Keyword.fetch!(opts, :router),
      router_ref: nil,
      port: opts[:port_id],
      link: link,
      passive: opts[:passive] == true,
      dial_not_before_ms:
        System.monotonic_time(:millisecond) + Keyword.get(opts, :initial_dial_delay_ms, 0),
      status: Keyword.get(opts, :channel_status, 0),
      tick_ms: Keyword.get(opts, :tick_ms, @tick_ms),
      phase: :registering,
      deadline: nil,
      role: nil,
      hello_sent: false,
      peer_flags: nil,
      samples: [],
      setup_started: nil,
      ping_at: nil,
      ping_due: nil,
      reply_due: false,
      turn: nil,
      turn_due: nil,
      ending_visits: 0,
      final_batches: nil,
      batch_due: nil,
      initial_ceiling: nil,
      # a metric has come in: the neighbour can be asked for its routes
      measured: false,
      # why we will ask for the turn (:connect | :followup | nil), and when
      ask: nil,
      ask_at: nil,
      asked_at: nil,
      reasked: false,
      # the turn is ending because the neighbour asked, and it has asked before
      answering: false,
      granted: false,
      said_plain: false,
      # a greeting was exchanged at least once: this is a routing node
      negotiated: false,
      on_foreign: opts[:on_foreign]
    }

    s = register(s)
    schedule(s)
    {:ok, s}
  end

  @impl true
  def handle_call(:link, _from, s), do: {:reply, s.link, s}
  def handle_call(:negotiated?, _from, s), do: {:reply, s.negotiated, s}

  @impl true
  def handle_info(:tick, s) do
    s = drive(s)
    schedule(s)
    {:noreply, s}
  end

  def handle_info({:l2, link, {:connected, role}}, %{link: link} = s) do
    {:noreply, connected(s, role)}
  end

  # the neighbour's own call came in after it had answered ours: it greets as
  # the one called, and may be waiting for our greeting too
  def handle_info({:l2, link, :crossed}, %{link: link, phase: :hello} = s),
    do: {:noreply, drive(%{s | role: :incoming})}

  def handle_info({:l2, link, :reset}, %{link: link} = s) do
    reset_routes(s)
    {:noreply, connected(s, :incoming)}
  end

  # A route list before any greeting, without the closing CR, is what a FluxNet
  # node without port SSIDs sends. It cannot take part in this exchange, and it
  # calls again 2 s after every disconnect, so refusing or dropping its link
  # only loads the channel. Keep the link, say nothing on it.
  def handle_info(
        {:l2, link, {:data, <<?3, rest::binary>>, @pid}},
        %{link: link, phase: :hello} = s
      )
      when binary_part(rest, byte_size(rest), -1) != "\r" do
    unless s.said_plain do
      Logger.warning(
        "routing neighbour #{s.neighbor} on port #{s.port} has no node_ssid (it sends the " <>
          "plain route list): no routes are exchanged with it. Either set node_ssid on a " <>
          "[[port]] of that node, or remove node_ssid from this one."
      )
    end

    {:noreply, %{s | phase: :plain, deadline: nil, said_plain: true}}
  end

  def handle_info({:l2, link, {:data, bytes, @pid}}, %{link: link, phase: phase} = s)
      when phase in [:hello, :ready] do
    {:noreply, receive_message(s, PeerMessage.decode(bytes)) |> drive()}
  end

  def handle_info({:l2, link, {:data, _, pid}}, %{link: link, phase: phase} = s)
      when phase in [:hello, :ready] and pid != @pid do
    # ordinary text: whoever discovered this neighbour may want to forget it
    if s.on_foreign && not s.negotiated, do: s.on_foreign.()
    {:noreply, retry(s)}
  end

  def handle_info({:l2, link, {:disconnected, _}}, %{link: link, phase: phase} = s)
      when phase not in [:registering, :retry, :idle] do
    {:noreply, retry(s)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{router_ref: ref} = s) do
    Link.accept_incoming(s.link, false)
    Link.disconnect(s.link)
    {:noreply, %{clear(s) | phase: :registering, router_ref: nil}}
  end

  def handle_info({:EXIT, link, reason}, %{link: link} = s), do: {:stop, reason, s}

  def handle_info(_event, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s), do: reset_routes(s)

  defp reset_routes(s) do
    if s.router_ref, do: Router.peer_reset(s.router, s.neighbor)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp register(s) do
    case GenServer.whereis(s.router) do
      nil ->
        s

      pid ->
        :ok = Router.peer_register(pid, s.neighbor, s.port)
        s = %{s | router_ref: Process.monitor(pid)}
        begin(s)
    end
  end

  defp begin(s) do
    Link.accept_incoming(s.link, true)

    if s.passive do
      %{clear(s) | phase: :idle}
    else
      dial_when_ready(%{clear(s) | phase: :waiting_to_dial})
    end
  end

  defp dial_when_ready(s) do
    if System.monotonic_time(:millisecond) >= s.dial_not_before_ms and
         link_state(s.link) == :disconnected do
      Link.connect(s.link)
      %{s | phase: :dialing, deadline: now(s) + @setup_ticks, setup_started: now(s)}
    else
      s
    end
  end

  defp clear(s),
    do: %{
      s
      | role: nil,
        hello_sent: false,
        peer_flags: nil,
        samples: [],
        setup_started: nil,
        ping_at: nil,
        ping_due: nil,
        reply_due: false,
        turn: nil,
        turn_due: nil,
        ending_visits: 0,
        final_batches: nil,
        batch_due: nil,
        initial_ceiling: nil,
        deadline: nil,
        measured: false,
        ask: nil,
        ask_at: nil,
        asked_at: nil,
        reasked: false,
        answering: false,
        granted: false
    }

  defp connected(s, role) do
    if s.router_ref do
      samples =
        if role == :outgoing and is_integer(s.setup_started),
          do: [sample(2 * (now(s) - s.setup_started))],
          else: []

      s = %{
        clear(s)
        | phase: :hello,
          role: role,
          samples: samples,
          deadline: now(s) + @setup_ticks
      }

      if role == :incoming, do: send_hello(s), else: s
    else
      Link.disconnect(s.link)
      s
    end
  end

  # The wait only holds back our own next call. The neighbour's call is
  # accepted: when both sides refused while waiting, each called during the
  # other's wait and the link never came back.
  defp retry(s) do
    reset_routes(s)
    Link.disconnect(s.link, :discard)
    %{clear(s) | phase: :retry, deadline: now(s) + if(s.passive, do: 0, else: @retry_ticks)}
  end

  defp drive(%{phase: :registering} = s) do
    if link_state(s.link) == :disconnected, do: register(s), else: s
  end

  defp drive(%{phase: :waiting_to_dial} = s), do: dial_when_ready(s)

  defp drive(%{phase: :dialing} = s), do: if(now(s) >= s.deadline, do: retry(s), else: s)

  defp drive(%{phase: :hello} = s) do
    cond do
      now(s) > s.deadline -> retry(s)
      s.role == :incoming and not s.hello_sent -> s |> send_hello() |> send_pending_reply()
      true -> send_pending_reply(s)
    end
  end

  defp drive(%{phase: :retry} = s) do
    if now(s) >= s.deadline and link_state(s.link) == :disconnected do
      if s.router_ref, do: begin(s), else: register(s)
    else
      s
    end
  end

  defp drive(%{phase: :ready} = s) do
    cond do
      s.ping_at != nil and now(s) - s.ping_at > @probe_timeout ->
        retry(s)

      s.turn == :waiting and now(s) > s.turn_due ->
        retry(s)

      true ->
        s |> send_hello() |> send_ceiling() |> send_pending_reply() |> send_ping() |> drive_turn()
    end
  end

  defp drive(s), do: s

  defp receive_message(s, {:hello, hi, flags}) do
    local_flags = flags(s)

    # a greeting that names no capabilities is not held to ours
    if flags != nil and (local_flags &&& 2) != 0 and (flags &&& 2) == 0 do
      retry(s)
    else
      # An accepted hello renegotiates the exchange, including the peer's
      # advertised range. Unsent route text from the old exchange is obsolete.
      Link.drop_queued(s.link, @pid, "3")
      ceiling = Router.peer_hello(s.router, s.neighbor, hi)
      turn = if order(s.local) < order(s.neighbor), do: :accumulate, else: :need

      %{
        s
        | phase: :ready,
          negotiated: true,
          peer_flags: flags && (flags &&& (local_flags ||| 0xFE)),
          initial_ceiling: if(ceiling < 3000, do: ceiling, else: nil),
          ping_at: nil,
          ping_due: now(s) + if(s.role == :incoming, do: 0, else: 50),
          reply_due: false,
          turn: turn,
          turn_due: nil,
          ending_visits: 0,
          final_batches: nil,
          batch_due: nil,
          measured: false,
          ask: :connect,
          ask_at: nil,
          asked_at: nil,
          reasked: false,
          answering: false,
          granted: false
      }
    end
  end

  defp receive_message(s, :ping), do: %{s | reply_due: true}

  defp receive_message(s, {:metric, peer_mean}) do
    # Unsolicited metrics are accepted. Without a recorded ping there is no
    # local RTT sample to add to the mean.
    samples =
      if s.ping_at == nil,
        do: s.samples,
        else: Enum.take(s.samples ++ [sample(now(s) - s.ping_at)], -16)

    cost = cost(mean(samples), peer_mean)
    :ok = Router.peer_metric(s.router, s.neighbor, cost)
    %{s | samples: samples, ping_at: nil, ping_due: now(s) + ping_delay(cost) + 1, measured: true}
  end

  defp receive_message(s, {:ceiling, value, refresh}) do
    :ok = Router.peer_ceiling(s.router, s.neighbor, value, refresh)
    s
  end

  defp receive_message(%{phase: :ready, turn: turn} = s, {:routes, entries, suffix}) do
    if entries != [] and turn in [:accumulate, :ending] do
      retry(s)
    else
      s =
        if entries != [] do
          Router.peer_learn(s.router, s.neighbor, entries)
          # it does send: what a request of ours was for is here
          %{s | ask: if(s.ask == :followup, do: nil, else: s.ask), asked_at: nil}
        else
          s
        end

      route_control(s, suffix)
    end
  end

  defp receive_message(s, _), do: s

  defp route_control(s, nil), do: s
  defp route_control(s, ?:), do: pause(s, false)
  defp route_control(s, ?;), do: pause(s, true)

  defp route_control(%{turn: :accumulate} = s, ?+) do
    updates = updates(s)

    %{
      s
      | turn: :ending,
        ending_visits: updates.destinations + 10,
        batch_due: nil,
        answering: true
    }
  end

  defp route_control(%{turn: :waiting} = s, ?-), do: %{s | turn: :accumulate, turn_due: nil}

  defp route_control(%{turn: :need} = s, ?-),
    do: %{s | turn: :ending, ending_visits: 0, answering: false}

  # the request repeated, our minus not yet with the neighbour
  defp route_control(%{turn: :ending, answering: true} = s, ?+), do: s
  defp route_control(%{turn: :need, granted: true} = s, ?+), do: s
  defp route_control(s, _), do: retry(s)

  defp pause(s, paused) do
    :ok = Router.peer_pause(s.router, s.neighbor, paused)
    s
  end

  defp send_hello(%{hello_sent: true} = s), do: s

  defp send_hello(s) do
    if queue(s, PeerMessage.hello(s.ssid_hi, flags(s))), do: %{s | hello_sent: true}, else: s
  end

  defp send_ceiling(%{hello_sent: false} = s), do: s

  defp send_ceiling(%{initial_ceiling: n} = s) when is_integer(n) do
    if queue(s, PeerMessage.ceiling(n, ?\s)), do: %{s | initial_ceiling: nil}, else: s
  end

  defp send_ceiling(s) do
    case Router.peer_ceiling_offer(s.router, s.neighbor) do
      {n, flag} ->
        if queue(s, PeerMessage.ceiling(n, flag)),
          do: Router.peer_ceiling_sent(s.router, s.neighbor, n, flag)

        s

      nil ->
        s
    end
  end

  defp send_pending_reply(%{reply_due: true} = s) do
    if queue(s, PeerMessage.metric(mean(s.samples))), do: %{s | reply_due: false}, else: s
  end

  defp send_pending_reply(s), do: s

  defp send_ping(%{ping_at: nil, ping_due: due, hello_sent: true} = s) when is_integer(due) do
    if now(s) >= due and queue(s, PeerMessage.ping()),
      do: %{s | ping_at: now(s), ping_due: nil},
      else: s
  end

  defp send_ping(s), do: s

  defp drive_turn(%{turn: :ending, final_batches: batches} = s) when is_list(batches),
    do: finish_turn(s, batches)

  defp drive_turn(%{turn: turn} = s) when turn in [:need, :accumulate, :ending] do
    if room?(s) do
      updates = updates(s)
      s = turn_updates(s, updates)
      if updates.destinations > 0, do: Router.peer_scan_done(s.router)
      ask_when_due(s)
    else
      s
    end
  end

  defp drive_turn(%{turn: :waiting, reasked: false} = s) do
    waited = now(s) - (s.turn_due - @turn_timeout)

    if waited >= @reask_ticks and room?(s) and queue(s, PeerMessage.routes([], ?+)),
      do: %{s | reasked: true},
      else: s
  end

  defp drive_turn(s), do: s

  defp updates(s) do
    Router.peer_updates(s.router, s.neighbor,
      allow_new: s.ping_at == nil and Link.queued(s.link) == 0,
      allow_improvements: s.ping_at == nil
    )
  end

  defp turn_updates(%{turn: :need} = s, %{entries: []}), do: s

  defp turn_updates(%{turn: :need} = s, _updates), do: ask_turn(s)

  defp turn_updates(%{turn: :accumulate} = s, %{entries: []}), do: %{s | batch_due: nil}

  defp turn_updates(%{turn: :accumulate} = s, %{entries: entries}) do
    due = s.batch_due || now(s) + @batch_ticks
    batches = PeerMessage.batches(entries)
    ready = if now(s) >= due, do: batches, else: Enum.drop(batches, -1)
    complete? = queue_batches(s, ready, nil) == []
    %{s | batch_due: if(complete? and ready == batches, do: nil, else: due)}
  end

  defp turn_updates(%{turn: :ending} = s, %{entries: entries, destinations: count}) do
    remaining = max(0, s.ending_visits - count)
    batches = PeerMessage.batches(entries)

    if remaining == 0 or count == 0 do
      batches = if batches == [], do: [[]], else: batches

      finish_turn(s, batches)
    else
      queue_batches(s, Enum.drop(batches, -1), nil)
      %{s | ending_visits: remaining}
    end
  end

  defp ask_turn(s) do
    if queue(s, PeerMessage.routes([], ?+)) do
      %{
        s
        | turn: :waiting,
          turn_due: now(s) + @turn_timeout,
          ask: nil,
          ask_at: nil,
          reasked: false
      }
    else
      s
    end
  end

  # ask for the turn although there is nothing to send
  defp ask_when_due(%{turn: :need, ask: why, measured: true} = s) when why != nil do
    cond do
      s.ask_at == nil ->
        %{s | ask_at: now(s) + @ask_ticks}

      now(s) >= s.ask_at ->
        case ask_turn(s) do
          %{turn: :waiting} = asked -> %{asked | asked_at: now(s)}
          unsent -> unsent
        end

      true ->
        s
    end
  end

  defp ask_when_due(s), do: s

  defp finish_turn(s, batches) do
    case queue_batches(s, batches, ?-) do
      [] -> gave_turn(%{s | turn: :need, ending_visits: 0, final_batches: nil})
      pending -> %{s | ending_visits: 0, final_batches: pending}
    end
  end

  # the neighbour asked and has the turn now: whatever it asked for should follow
  defp gave_turn(%{answering: false} = s), do: s

  defp gave_turn(s) do
    s = %{s | answering: false, granted: true}

    cond do
      s.ask != nil -> %{s | ask_at: nil}
      s.asked_at != nil and now(s) - s.asked_at < @ask_gap_ticks -> s
      true -> %{s | ask: :followup, ask_at: nil}
    end
  end

  defp queue_batches(_s, [], _suffix), do: []

  defp queue_batches(s, [entries | rest] = batches, suffix) do
    flag = if rest == [], do: suffix

    if room?(s) and queue(s, PeerMessage.routes(entries, flag)) do
      if entries != [], do: Router.peer_sent(s.router, s.neighbor, entries)
      queue_batches(s, rest, suffix)
    else
      batches
    end
  end

  defp queue(s, bytes), do: Link.queue_data(s.link, bytes, @pid) == :ok
  defp room?(s), do: Link.queued(s.link) in 0..6
  defp sample(n), do: n |> max(1) |> min(4095)

  defp flags(s),
    do: capabilities(s.local, if(is_function(s.status, 0), do: s.status.(), else: s.status))

  defp now(s), do: div(System.monotonic_time(:millisecond), s.tick_ms)
  defp schedule(s), do: Process.send_after(self(), :tick, s.tick_ms)

  defp order(call) do
    addr = Address.parse(call)
    String.pad_trailing(addr.call, 6) <> <<0x30 + addr.ssid>>
  end

  defp normalized(call), do: call |> Address.parse() |> Address.to_string()

  defp link_state(link) do
    Link.state(link)
  catch
    :exit, _ -> :gone
  end
end
