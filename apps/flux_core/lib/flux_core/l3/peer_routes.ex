defmodule FluxCore.L3.PeerRoutes do
  @moduledoc """
  Connected-neighbour routing state. Each destination retains its individual
  peer candidates, and each peer retains the last offers actually queued to it.
  Time arguments are monotonic ticks of 100 ms. The connection protocol handles
  turn-taking and message queues; this module selects eligible route changes.
  """
  alias FluxCore.AX25.Address
  alias FluxCore.L3.Route

  @capacity 2000
  @default_ceiling 3000

  defstruct own: nil,
            peers: %{},
            destinations: %{},
            local_ceiling: @default_ceiling,
            ceiling_tick: 0,
            capacity_failed: false

  @doc "Create state with the local call and its SSID range."
  def new(own, now), do: %__MODULE__{own: own, ceiling_tick: now}

  @doc "Allocate a peer slot, or update the port of an existing peer."
  def register(s, id, port) do
    call = norm(id)

    if Map.has_key?(s.peers, call) do
      update_peer(s, call, &%{&1 | port: port || &1.port})
    else
      used = s.peers |> Map.values() |> Enum.map(& &1.slot) |> MapSet.new()
      slot = Enum.find(0..map_size(s.peers), &(not MapSet.member?(used, &1)))

      peer = %{
        slot: slot,
        port: port,
        hi: Address.parse(call).ssid,
        active: false,
        cost: nil,
        ceiling: @default_ceiling,
        paused: false,
        sent: %{},
        notice: nil
      }

      %{s | peers: Map.put(s.peers, call, peer)}
    end
  end

  @doc "A new hello reinitialises the peer's exchange while preserving its slot."
  def hello(s, id, hi, now) do
    s = reset(s, id, now)
    low = Address.parse(id).ssid
    hi = if is_integer(hi) and hi in low..15, do: hi, else: low
    update_peer(s, id, &%{&1 | hi: hi, active: true})
  end

  @doc "Use the measured link metric as this peer's direct route."
  def metric(s, id, cost, now) when is_integer(cost) and cost >= 0 do
    case Map.get(s.peers, norm(id)) do
      %{active: true, hi: hi} ->
        s
        |> update_peer(id, &%{&1 | cost: cost})
        |> update_candidate(norm(id), norm(id), hi, cost, now)

      _ ->
        s
    end
  end

  @doc "Remove a peer's route candidates and advertisements, keeping its allocated slot."
  def reset(s, id, now) do
    call = norm(id)

    s =
      update_peer(s, call, fn peer ->
        %{
          peer
          | active: false,
            cost: nil,
            ceiling: @default_ceiling,
            paused: false,
            sent: %{},
            notice: nil
        }
      end)

    s.destinations
    |> Map.keys()
    |> Enum.reduce(s, fn dest, acc ->
      if Map.has_key?(acc.destinations[dest].candidates, call) do
        update_candidate(acc, call, dest, Address.parse(dest).ssid, 0, now)
      else
        acc
      end
    end)
    |> prune(now)
  end

  def remove(s, id, now) do
    s = reset(s, id, now)
    %{s | peers: Map.delete(s.peers, norm(id))}
  end

  @doc "Apply the received costs verbatim, removing that peer's candidate on withdrawal."
  def learn(s, id, entries, now) do
    peer = norm(id)

    if match?(%{active: true}, s.peers[peer]) do
      Enum.reduce(entries, prune(s, now), fn entry, acc -> learn_entry(acc, peer, entry, now) end)
    else
      s
    end
  end

  defp learn_entry(s, peer, {dest, hi, cost}, now) do
    if valid_range?(dest, hi) and is_integer(cost) and cost >= 0 do
      dest = norm(dest)

      if own_low?(s, dest) do
        s
      else
        cost = if cost > min(10_000, s.local_ceiling), do: 0, else: cost
        update_candidate(s, peer, dest, hi, cost, now)
      end
    else
      s
    end
  end

  defp learn_entry(s, _peer, _entry, _now), do: s

  defp update_candidate(s, peer, dest, hi, cost, now) do
    case Map.get(s.destinations, dest) do
      nil when cost == 0 ->
        s

      nil when map_size(s.destinations) >= @capacity ->
        %{s | capacity_failed: true}

      old ->
        old = old || %{candidates: %{}, selected: nil, hi: hi, hold_until: nil}

        candidates =
          if cost == 0,
            do: Map.delete(old.candidates, peer),
            else: Map.put(old.candidates, peer, %{hi: hi, cost: cost})

        selected = select(s, dest, candidates, now)
        hold_until = hold_deadline(old, selected, now)

        entry = %{
          old
          | candidates: candidates,
            selected: selected,
            hi: if(selected, do: selected.max_ssid, else: old.hi),
            hold_until: hold_until
        }

        s = %{s | destinations: Map.put(s.destinations, dest, entry)}

        if old.selected && selected && old.hi != entry.hi,
          do: refresh_announced(s, dest),
          else: s
    end
  end

  defp refresh_announced(s, dest) do
    peers =
      Map.new(s.peers, fn {id, peer} ->
        case Map.fetch(peer.sent, dest) do
          {:ok, sent} -> {id, %{peer | sent: Map.put(peer.sent, dest, %{sent | refresh: true})}}
          :error -> {id, peer}
        end
      end)

    %{s | peers: peers}
  end

  defp select(s, dest, candidates, now) do
    case Enum.min_by(
           candidates,
           fn {peer, candidate} -> {candidate.cost, s.peers[peer].slot} end,
           fn -> nil end
         ) do
      nil ->
        nil

      {peer, candidate} ->
        %Route{
          dest: dest,
          max_ssid: candidate.hi,
          next_hop: peer,
          cost: candidate.cost,
          updated_at: now * 100
        }
    end
  end

  defp hold_deadline(%{selected: %Route{cost: old}}, nil, now) when old > 0, do: now + 1800

  defp hold_deadline(%{selected: %Route{cost: old}}, %Route{cost: new}, now)
       when old > 0 and new > old do
    now + if(new <= 600, do: 600 + 2 * new, else: 1800)
  end

  defp hold_deadline(entry, _selected, _now), do: entry.hold_until

  @doc "Select the exact low SSID first, otherwise a covering range."
  def resolve(s, dest) do
    if Address.valid?(dest) do
      case Map.get(s.destinations, norm(dest)) do
        %{selected: %Route{} = route} ->
          route

        _ ->
          s.destinations
          |> matching_ranges(dest)
          |> Enum.map(fn {_key, entry} -> entry.selected end)
          |> Enum.reject(&is_nil/1)
          |> Enum.min_by(&{&1.cost, &1.dest}, fn -> nil end)
      end
    end
  end

  def destination?(s, dest) do
    Address.valid?(dest) and
      (Map.has_key?(s.destinations, norm(dest)) or matching_ranges(s.destinations, dest) != [])
  end

  defp matching_ranges(destinations, dest) do
    address = Address.parse(dest)

    Enum.filter(destinations, fn {key, entry} ->
      low = Address.parse(key)
      low.call == address.call and address.ssid >= low.ssid and address.ssid <= entry.hi
    end)
  end

  def routes(s) do
    for {_dest, %{selected: %Route{} = route}} <- s.destinations, do: route
  end

  @doc "The physical port of an active exact peer or a peer serving the requested SSID."
  def peer_port(s, dest) do
    case peer_match(s, dest) do
      {_id, peer} -> peer.port
      nil -> nil
    end
  end

  @doc "The registered address of an active peer by exact/range lookup."
  def peer_address(s, dest) do
    case peer_match(s, dest) do
      {id, _peer} -> id
      nil -> nil
    end
  end

  defp peer_match(s, dest) do
    if Address.valid?(dest) do
      address = Address.parse(dest)
      call = norm(dest)

      case Map.get(s.peers, call) do
        %{active: true} = peer ->
          {call, peer}

        _ ->
          s.peers
          |> Enum.filter(fn {id, peer} ->
            low = Address.parse(id)

            peer.active and low.call == address.call and address.ssid >= low.ssid and
              address.ssid <= peer.hi
          end)
          |> Enum.min_by(fn {_id, peer} -> peer.slot end, fn -> nil end)
      end
    end
  end

  def set_ceiling(s, id, ceiling, refresh?) when is_integer(ceiling) and ceiling >= 0 do
    update_peer(s, id, fn peer ->
      sent =
        if refresh?,
          do: Map.new(peer.sent, fn {dest, offer} -> {dest, %{offer | refresh: true}} end),
          else: peer.sent

      %{peer | ceiling: ceiling, sent: sent}
    end)
  end

  def pause(s, id, paused?), do: update_peer(s, id, &%{&1 | paused: paused?})

  @doc "Return eligible changes without committing them to the peer's sent history."
  def updates(s, id, now, opts \\ []) do
    id = norm(id)

    entries =
      case s.peers[id] do
        %{active: true} = peer ->
          direct? =
            match?(%Route{next_hop: ^id}, resolve(s, id)) and is_integer(peer.cost) and
              peer.cost > 0

          s.destinations
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.flat_map(fn {dest, entry} ->
            case offer(s, id, peer, dest, entry, now, direct?, opts) do
              nil -> []
              proposed -> [proposed]
            end
          end)

        _ ->
          []
      end

    %{entries: entries, destinations: map_size(s.destinations)}
  end

  defp offer(s, id, peer, dest, entry, now, direct?, opts) do
    previous = peer.sent[dest]
    raw = raw_cost(s, id, peer, dest, entry.selected)
    hold? = is_integer(entry.hold_until) and now <= entry.hold_until

    case {raw, previous} do
      {nil, nil} ->
        nil

      {nil, sent} ->
        {dest, sent.hi, 0}

      {raw, nil} ->
        if direct? and not peer.paused and not hold? and Keyword.get(opts, :allow_new, true) and
             improves?(raw, entry.candidates[id], nil),
           do: {dest, entry.hi, padded(raw)}

      {raw, sent} ->
        cond do
          sent.refresh or sent.hi != entry.hi or raw > sent.cost ->
            {dest, entry.hi, padded(raw)}

          padded(raw) == sent.cost ->
            nil

          direct? and not hold? and Keyword.get(opts, :allow_improvements, true) and
              improves?(raw, entry.candidates[id], sent) ->
            {dest, entry.hi, padded(raw)}

          true ->
            nil
        end
    end
  end

  defp raw_cost(_s, _id, _peer, _dest, nil), do: nil
  defp raw_cost(_s, id, _peer, _dest, %Route{next_hop: id}), do: nil

  defp raw_cost(_s, _id, %{cost: cost}, _dest, _selected) when not is_integer(cost) or cost < 1,
    do: nil

  defp raw_cost(s, _id, peer, dest, selected) do
    raw = selected.cost + peer.cost + 1
    if not own_range?(s, dest) and raw <= peer.ceiling, do: raw
  end

  defp improves?(raw, %{cost: offered}, _old), do: div(5 * raw, 4) < offered
  defp improves?(raw, nil, %{cost: sent}), do: div(5 * raw, 4) < sent
  defp improves?(_raw, nil, nil), do: true
  defp padded(raw), do: raw + div(raw, 8)

  @doc "Record the entries actually queued, allowing later scans to withdraw or change them."
  def sent(s, id, entries, now) do
    s =
      update_peer(s, id, fn peer ->
        sent =
          Enum.reduce(entries, peer.sent, fn
            {dest, _hi, 0}, acc ->
              Map.delete(acc, norm(dest))

            {dest, hi, cost}, acc ->
              Map.put(acc, norm(dest), %{hi: hi, cost: cost, refresh: false})
          end)

        %{peer | sent: sent}
      end)

    prune(s, now)
  end

  @doc "Reconsider local receive ceiling at the end of a nonempty destination scan."
  def scan_done(s, now) do
    s = prune(s, now)
    count = map_size(s.destinations)
    elapsed = now - s.ceiling_tick

    if count > 0 and (elapsed > 1200 or (s.capacity_failed and elapsed > 300)) do
      ceiling = next_ceiling(s, count)
      flag = if s.capacity_failed, do: ?!, else: ?\s

      peers =
        if ceiling != s.local_ceiling or s.capacity_failed do
          Map.new(s.peers, fn {id, peer} ->
            flag = if match?({_old, ?!}, peer.notice), do: ?!, else: flag
            {id, %{peer | notice: {ceiling, flag}}}
          end)
        else
          s.peers
        end

      %{s | peers: peers, local_ceiling: ceiling, ceiling_tick: now, capacity_failed: false}
    else
      s
    end
  end

  defp next_ceiling(s, count) when count < 1950,
    do: min(@default_ceiling, s.local_ceiling + 1 + div(s.local_ceiling, 16))

  defp next_ceiling(s, count) when count > 1990 do
    largest = s |> routes() |> Enum.map(& &1.cost) |> Enum.max(fn -> s.local_ceiling end)
    ceiling = min(s.local_ceiling, largest)
    max(16, ceiling - div(ceiling, 8))
  end

  defp next_ceiling(s, _count), do: s.local_ceiling

  def ceiling_offer(s, id) do
    case s.peers[norm(id)] do
      %{active: true, notice: notice} -> notice
      _ -> nil
    end
  end

  def ceiling_sent(s, id, ceiling, flag) do
    update_peer(s, id, fn peer ->
      if peer.notice == {ceiling, flag}, do: %{peer | notice: nil}, else: peer
    end)
  end

  defp prune(s, now) do
    announced = s.peers |> Map.values() |> Enum.flat_map(&Map.keys(&1.sent)) |> MapSet.new()

    destinations =
      Map.reject(s.destinations, fn {dest, entry} ->
        map_size(entry.candidates) == 0 and not MapSet.member?(announced, dest) and
          (is_nil(entry.hold_until) or now > entry.hold_until)
      end)

    %{s | destinations: destinations}
  end

  defp update_peer(s, id, fun) do
    id = norm(id)

    case Map.fetch(s.peers, id) do
      {:ok, peer} -> %{s | peers: Map.put(s.peers, id, fun.(peer))}
      :error -> s
    end
  end

  defp valid_range?(dest, hi) do
    Address.valid?(dest) and dest == String.upcase(dest) and is_integer(hi) and
      hi in Address.parse(dest).ssid..15
  end

  defp own_low?(%{own: nil}, _dest), do: false
  defp own_low?(s, dest), do: dest == norm("#{s.own.call}-#{s.own.lo}")

  defp own_range?(%{own: nil}, _dest), do: false

  defp own_range?(s, dest) do
    address = Address.parse(dest)
    address.call == Address.parse(s.own.call).call and address.ssid in s.own.lo..s.own.hi
  end

  defp norm(call), do: call |> Address.parse() |> Address.to_string()
end
