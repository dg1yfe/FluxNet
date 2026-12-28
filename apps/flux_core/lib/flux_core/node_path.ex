defmodule FluxCore.NodePath do
  @moduledoc """
  Select a through route for the node's SSID range and prepare the digipeater
  path. A result identifies one port. The caller checks whether that port can
  transmit and handles link allocation for forwarded SABMs separately.
  """
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L3.{RouteTable, Router}
  alias FluxCore.L3.Protocol.FlexNet
  alias FluxCore.{PortHeard, Reach, StaticRoute}

  @max_digis 8

  @doc "Select and rewrite a received frame whose next hop is this node."
  def forward(%Reach{} = reach, rx_id, %Frame{} = frame), do: forward(reach, rx_id, frame, false)

  @doc "Select a locally generated FIND frame using port zero and no receive guard."
  def search(%Reach{} = reach, %Frame{} = frame), do: forward(reach, 0, frame, true)

  @doc "A FIND reply with two remaining hops belongs to the local node handler."
  def find_reply?(%Reach{node: node}, %Frame{type: :dm, dest: dest, digis: digis})
      when not is_nil(node) do
    case Enum.drop_while(digis, &Address.repeated?/1) do
      [our, requester] ->
        own?(node, dest) and own?(node, our) and not Address.repeated?(requester)

      _ ->
        false
    end
  end

  def find_reply?(%Reach{}, %Frame{}), do: false

  @doc "Select a route for an established command session's onward connection."
  def connect(reach, rx_id, user, addressed_node, incoming, target, explicit_digis \\ [])

  def connect(
        %Reach{node: nil},
        _rx_id,
        _user,
        _addressed_node,
        _incoming,
        _target,
        _explicit_digis
      ),
      do: :drop

  def connect(%Reach{} = reach, rx_id, user, addressed_node, incoming, target, explicit_digis) do
    if Enum.all?([user, addressed_node, target | explicit_digis], &Address.valid?/1) do
      frame = %{
        Frame.sabm()
        | src: Address.parse(user),
          dest: Address.parse(target),
          digis:
            incoming ++
              [Address.parse(addressed_node) | Enum.map(explicit_digis, &Address.parse/1)]
      }

      case forward(reach, rx_id, frame, true) do
        {:ok, port, out} -> {:ok, port, out.digis}
        _ -> :drop
      end
    else
      :drop
    end
  end

  defp forward(%Reach{node: nil}, _rx_id, _frame, _local), do: :ignore

  defp forward(%Reach{node: node} = reach, rx_id, frame, local) do
    {previous, remaining} = Enum.split_while(frame.digis, &Address.repeated?/1)

    case remaining do
      [our | tail] ->
        if own?(node, our) do
          route_frame(reach, rx_id, frame, previous, our, tail, local)
        else
          :ignore
        end

      [] ->
        :ignore
    end
  end

  defp route_frame(reach, rx_id, frame, previous, our, tail, local) do
    node = reach.node
    transmitter = List.last(previous, frame.src)

    valid =
      length(frame.digis) <= @max_digis and
        is_binary(frame.info) and byte_size(frame.info) <= 300 and
        Enum.all?(tail, &(not Address.repeated?(&1))) and
        Enum.all?([frame.src, frame.dest | frame.digis], &valid_address?/1)

    with true <- valid,
         true <- local or accepted?(reach, rx_id, transmitter, previous == []),
         {:ok, tx_id, next} <- select(reach, frame, our, tail),
         true <- Map.has_key?(node.ports, tx_id),
         true <- length(previous) + 1 + length(next) <= @max_digis,
         false <-
           frame.type == :sabm and
             same_neighbor_link?(reach, rx_id, transmitter, tx_id, List.first(next, frame.dest)) do
      prefix = trim_previous(reach, frame.src, previous)
      our = %{our | command: true, ssid: Map.get(node.ports, rx_id) || node.lo}
      {:ok, tx_id, %{frame | digis: prefix ++ [our | next]}}
    else
      _ -> :drop
    end
  end

  defp accepted?(reach, rx_id, transmitter, direct) do
    node = reach.node

    case direct_neighbor(reach, transmitter, rx_id) do
      nil ->
        assigned = is_integer(Map.get(node.ports, rx_id))
        waived = direct and MapSet.member?(node.direct, rx_id)
        (assigned or waived) and is_nil(route_entry(reach, transmitter))

      _ ->
        true
    end
  end

  defp select(reach, frame, our, tail) do
    hop = List.first(tail, frame.dest)
    call = Address.to_string(hop)

    cond do
      static = StaticRoute.find(reach.routes, call) ->
        {:ok, static.port, Enum.map(static.via, &Address.parse/1) ++ tail}

      routed = route(reach, hop) ->
        through_route(reach, routed, hop, tail)

      neighbor = neighbor(reach, hop) ->
        through_neighbor(reach, neighbor, tail)

      port = numeric_port(tail) ->
        {:ok, port, tl(tail)}

      true ->
        choose_user_port(reach, frame, our, hop, tail)
    end
  end

  defp through_route(reach, %{next_hop: via}, hop, tail) do
    address = Address.parse(via)

    case neighbor(reach, address) do
      nil ->
        :drop

      {key, _} = next ->
        tail =
          if Address.same?(address, hop) or neighbor_key(reach, hop) == key,
            do: tail,
            else: [address | tail]

        through_neighbor(reach, next, tail)
    end
  end

  defp through_neighbor(reach, entry, tail) do
    case expand_neighbor(reach, entry, MapSet.new()) do
      {:ok, port, path} -> {:ok, port, Enum.map(path, &Address.parse/1) ++ tail}
      :drop -> :drop
    end
  end

  defp expand_neighbor(reach, {key, %{port: port, via: via}}, seen) do
    cond do
      MapSet.member?(seen, key) or MapSet.size(seen) >= @max_digis ->
        :drop

      via == [] ->
        {:ok, port, []}

      true ->
        case neighbor(reach, Address.parse(hd(via))) do
          nil ->
            {:ok, port, via}

          intermediate ->
            case expand_neighbor(reach, intermediate, MapSet.put(seen, key)) do
              {:ok, physical_port, path} -> {:ok, physical_port, path ++ via}
              :drop -> :drop
            end
        end
    end
  end

  defp choose_user_port(reach, frame, our, hop, tail) do
    node = reach.node
    addressed_port = assigned_port(node.ports, our.ssid)
    heard = if skip_heard?(frame), do: nil, else: heard_port(reach, hop)

    case {addressed_port, own_route(reach, our, addressed_port)} do
      {nil, %{next_hop: via} = routed} when is_binary(via) ->
        through_route(reach, routed, our, [%{our | command: false} | tail])

      _ ->
        case heard || addressed_port do
          nil -> :drop
          port -> {:ok, port, tail}
        end
    end
  end

  defp own_route(reach, our, nil) do
    case route(reach, our) do
      %{dest: dest, next_hop: hop} = result when is_binary(hop) ->
        if Address.parse(dest).ssid == our.ssid or our.ssid != reach.node.lo, do: result

      _ ->
        nil
    end
  end

  defp own_route(_reach, _our, _assigned_port), do: nil

  defp assigned_port(ports, ssid) do
    ports
    |> Enum.filter(fn {_port, assigned} -> assigned == ssid end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.min(fn -> nil end)
  end

  defp heard_port(%Reach{heard: nil}, _), do: nil

  defp heard_port(reach, address) do
    port = PortHeard.port_of_call(reach.heard, Address.to_string(address))
    if is_integer(Map.get(reach.node.ports, port)), do: port
  catch
    :exit, _ -> nil
  end

  defp skip_heard?(%Frame{type: :ui, pf: true, info: info, digis: [_, _ | _]}),
    do: FlexNet.find?(info)

  defp skip_heard?(_), do: false

  defp numeric_port([%Address{call: call} | _]) do
    case Integer.parse(call) do
      {port, ""} when port in 0..15 -> port
      _ -> nil
    end
  end

  defp numeric_port([]), do: nil

  defp trim_previous(reach, source, previous),
    do: trim_previous_rev(reach, source, Enum.reverse(previous))

  defp trim_previous_rev(_reach, _source, []), do: []

  defp trim_previous_rev(reach, source, [_last | rest] = reversed) do
    predecessor = List.first(rest, source)

    if neighbor(reach, predecessor) || route(reach, predecessor) do
      trim_previous_rev(reach, source, rest)
    else
      Enum.reverse(reversed)
    end
  end

  defp direct_neighbor(reach, address, port) do
    case neighbor(reach, address) do
      {key, %{port: ^port, via: []}} -> key
      _ -> nil
    end
  end

  defp same_neighbor_link?(reach, rx_id, transmitter, tx_id, next) do
    incoming = direct_neighbor(reach, transmitter, rx_id)
    rx_id == tx_id and not is_nil(incoming) and incoming == direct_neighbor(reach, next, tx_id)
  end

  defp neighbor_key(reach, address) do
    case neighbor(reach, address) do
      {key, _} -> key
      nil -> nil
    end
  end

  defp neighbor(reach, address) do
    configured =
      Map.new(reach.neighbor_port, fn {call, port} -> {call, %{port: port, via: [], hi: nil}} end)

    entries = Map.merge(configured, reach.neighbor_paths)
    call = Address.to_string(address)

    case Map.fetch(entries, call) do
      {:ok, entry} ->
        {call, entry}

      :error ->
        configured_range =
          entries
          |> Enum.filter(fn {key, entry} ->
            lower = Address.parse(key)

            lower.call == address.call and is_integer(entry.hi) and address.ssid >= lower.ssid and
              address.ssid <= entry.hi
          end)
          |> Enum.min_by(fn {key, entry} -> {entry.port, key} end, fn -> nil end)

        configured_range || active_neighbor(reach.router, call, entries)
    end
  end

  defp active_neighbor(nil, _call, _entries), do: nil

  defp active_neighbor(router, call, entries) do
    with key when is_binary(key) <- Router.peer_address(router, call),
         port when is_integer(port) <- Router.peer_port(router, key) do
      {key, Map.get(entries, key, %{port: port, via: [], hi: nil})}
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp route(reach, address) do
    case route_entry(reach, address) do
      %{next_hop: :local} -> nil
      result -> result
    end
  end

  defp route_entry(%Reach{router: nil}, _address), do: nil

  defp route_entry(reach, address) do
    case Router.resolve(reach.router, Address.to_string(address)) do
      {:ok, result} -> if result.cost < RouteTable.infinity(), do: result
      :no_route -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp own?(node, address) do
    address.call == Address.parse(node.call).call and address.ssid >= node.lo and
      address.ssid <= node.hi
  end

  defp valid_address?(%Address{} = address) do
    address.ssid in 0..15 and Address.valid?(address.call) and
      not String.contains?(address.call, "-")
  end
end
