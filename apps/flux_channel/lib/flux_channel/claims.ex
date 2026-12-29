defmodule FluxChannel.Claims do
  @moduledoc """
  The links that carry this station's own call as an already-passed digipeater:
  the node's onward connects, `USER > TARGET via NODE*`. Their answers come back
  as `TARGET > USER via NODE`, so three parties have to know about them:

    * the channel gives such a link only frames that have reached our hop
      (`accepts?/2`, asked by `FluxChannel.PortMode.deliver/3`),
    * the digipeater does not repeat those frames as well (`claimed?/1`),
    * the DAMA master marks our frames as originated here, although an H bit is
      set (`originated?/1`).

  A claim is also what refuses the same user a second onward connect to the same
  target. A released claim (the link disconnected or ended) no longer blocks, but
  keeps the digipeater off late frames for a short linger time.
  """
  use GenServer
  alias FluxCore.AX25.{Address, Frame}

  @table __MODULE__
  @through_table FluxChannel.ThroughClaims
  @linger_ms 15_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "How long a released claim still keeps the digipeater off (ms)."
  def linger_ms, do: @linger_ms

  @doc """
  Claim the onward connection of `user` to `target` for `link`, with `node` as
  the passed digipeater. `{:error, :taken}` while the same user already has one
  to the same target through this node (any SSID of the node).
  """
  @spec claim(pid(), String.t(), String.t(), String.t()) :: :ok | {:error, :taken}
  def claim(link, user, target, node),
    do: GenServer.call(__MODULE__, {:claim, link, norm(user), norm(target), norm(node), nil})

  @doc "Claim an onward link, also reserving its exact outbound path and channel."
  def claim(link, user, target, node, channel, path) do
    frame = %Frame{src: Address.parse(user), dest: Address.parse(target), digis: path}
    channel = channel_key(channel)
    reply_path = Enum.reverse(path) |> Enum.map(&%{&1 | command: not Address.repeated?(&1)})
    reply = %{frame | src: frame.dest, dest: frame.src, digis: reply_path}
    paths = {{:tx, channel, signature(frame)}, {:rx, channel, signature(reply)}}
    GenServer.call(__MODULE__, {:claim, link, norm(user), norm(target), norm(node), paths})
  end

  @doc "The connection is over (see the moduledoc on lingering)."
  @spec release(pid()) :: :ok
  def release(link), do: GenServer.call(__MODULE__, {:release, link})

  @doc "May `link` take this received frame? Always true for unclaimed links."
  @spec accepts?(pid(), binary()) :: boolean()
  def accepts?(link, bytes) do
    case rows({link, :_, :_, :_, :_, :_}) do
      [] ->
        true

      [{_, _, {user, target}, node, _, paths}] ->
        case Frame.decode(bytes) do
          {:ok, f} ->
            addresses(f) == {user, target} and next_digi(f) == node and
              reply_matches?(paths, f, nil)

          {:error, _} ->
            false
        end
    end
  end

  @doc """
  Is this received frame for one of the claimed links? A UI frame never is: it
  is no part of a connection and is digipeated as usual.
  """
  @spec claimed?(Frame.t()) :: boolean()
  def claimed?(%Frame{} = f), do: onward_claimed?(f, nil)

  @doc "The same check, including exact incoming claims for joined links on this channel."
  def claimed?(%Frame{} = f, channel),
    do: onward_claimed?(f, channel_key(channel)) or through_claim(:rx, channel, f) != nil

  defp onward_claimed?(%Frame{type: :ui}, _channel), do: false

  defp onward_claimed?(f, channel) do
    now = now_ms()

    case next_digi(f) do
      nil ->
        false

      node ->
        Enum.any?(rows({:_, :_, addresses(f), node, :_, :_}), fn {_, _, _, _, expires, paths} ->
          (expires == nil or expires > now) and reply_matches?(paths, f, channel)
        end)
    end
  end

  defp reply_matches?(nil, _f, _channel), do: true

  defp reply_matches?({_tx, {:rx, expected_channel, expected}}, f, channel),
    do: (channel == nil or channel == expected_channel) and signature(f) == expected

  @doc "Whether the proposed repeated frame would use a link already held on this port."
  def through_outgoing?(%Frame{} = f, channel), do: through_claim(:tx, channel, f) != nil

  @doc "Reserve both sides of a joined link atomically. Each entry supplies its two paths."
  def claim_through(owner, sides) do
    entries =
      Enum.flat_map(sides, fn {channel, side, incoming, outgoing} ->
        channel = channel_key(channel)

        [
          {{:rx, channel, signature(incoming)}, owner, side},
          {{:tx, channel, signature(outgoing)}, owner, side}
        ]
      end)

    GenServer.call(__MODULE__, {:claim_through, owner, entries})
  end

  def release_through(owner), do: GenServer.call(__MODULE__, {:release_through, owner})

  @doc "Deliver a frame of a joined connection to its owner; true when consumed."
  def deliver_through(channel, %Frame{} = f, bytes) do
    case through_claim(:rx, channel, f) do
      {link, :onward} ->
        FluxChannel.PortMode.deliver(link, bytes, channel)
        true

      {owner, side} ->
        send(owner, {:through_rx, side, bytes})
        true

      nil ->
        false
    end
  end

  defp through_claim(_direction, _channel, %Frame{type: :ui}), do: nil

  defp through_claim(direction, channel, f) do
    channel = channel_key(channel)

    case :ets.lookup(@through_table, {direction, channel, signature(f)}) do
      [{_, owner, side}] -> if Process.alive?(owner), do: {owner, side}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # A channel is known by its registered name, which its restart keeps, else by
  # its pid.
  defp channel_key(name) when is_atom(name), do: name

  defp channel_key(pid) when is_pid(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> name
      _ -> pid
    end
  end

  defp channel_key(other), do: GenServer.whereis(other)

  defp signature(f) do
    {addresses(f), Enum.map(f.digis, &{Address.to_string(&1), Address.repeated?(&1)})}
  end

  @doc "Is this frame (on-air bytes) one that a claimed link sends?"
  @spec originated?(binary()) :: boolean()
  def originated?(bytes) do
    with {:ok, f} <- Frame.decode(bytes),
         %Address{} = d <- f.digis |> Enum.filter(&Address.repeated?/1) |> List.last() do
      {target, user} = addresses(f)
      live?({:_, :_, {user, target}, Address.to_string(d), :_, :_}) or through_originated?(f)
    else
      _ -> false
    end
  end

  defp through_originated?(%Frame{type: :ui}), do: false

  defp through_originated?(f) do
    :ets.match_object(@through_table, {{:tx, :_, signature(f)}, :_, :_})
    |> Enum.any?(fn {_, owner, _} -> Process.alive?(owner) end)
  rescue
    ArgumentError -> false
  end

  defp addresses(f), do: {Address.to_string(f.dest), Address.to_string(f.src)}

  defp next_digi(%Frame{digis: digis}) do
    case Enum.find(digis, &(not Address.repeated?(&1))) do
      nil -> nil
      d -> Address.to_string(d)
    end
  end

  defp live?(pattern) do
    now = now_ms()
    Enum.any?(rows(pattern), fn {_, _, _, _, expires, _} -> expires == nil or expires > now end)
  end

  defp rows(pattern) do
    :ets.match_object(@table, pattern)
  rescue
    ArgumentError -> []
  end

  # ---- GenServer --------------------------------------------------------------
  # rows: {link, key, {user, target}, node, expires (nil = active), exact paths or nil}
  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    :ets.new(@through_table, [:named_table, :protected, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def handle_call({:claim, link, user, target, node, paths}, _from, s) do
    prune()
    key = {Address.parse(node).call, user, target}

    if :ets.match_object(@table, {:_, key, :_, :_, nil, :_}) == [] and reserve_onward(link, paths) do
      Process.monitor(link)
      :ets.insert(@table, {link, key, {user, target}, node, nil, paths})
      {:reply, :ok, s}
    else
      {:reply, {:error, :taken}, s}
    end
  end

  def handle_call({:release, link}, _from, s) do
    expire(link)
    :ets.match_delete(@through_table, {:_, link, :onward})
    {:reply, :ok, s}
  end

  def handle_call({:claim_through, owner, entries}, _from, s) do
    if :ets.insert_new(@through_table, entries) do
      Process.monitor(owner)
      {:reply, :ok, s}
    else
      {:reply, {:error, :taken}, s}
    end
  end

  def handle_call({:release_through, owner}, _from, s) do
    :ets.match_delete(@through_table, {:_, owner, :_})
    {:reply, :ok, s}
  end

  @impl true
  def handle_info({:DOWN, _, :process, link, _}, s) do
    expire(link)
    :ets.match_delete(@through_table, {:_, link, :_})
    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  defp reserve_onward(_link, nil), do: true

  defp reserve_onward(link, {tx, rx}),
    do: :ets.insert_new(@through_table, [{tx, link, :onward}, {rx, link, :onward}])

  defp expire(link) do
    case :ets.lookup(@table, link) do
      [{^link, key, pair, node, nil, paths}] ->
        :ets.insert(@table, {link, key, pair, node, now_ms() + @linger_ms, paths})

      _ ->
        :ok
    end
  end

  # a row goes once its linger time is over and its link has ended
  defp prune do
    now = now_ms()

    for {link, _, _, _, expires, _} <- :ets.tab2list(@table),
        expires != nil and expires <= now and not Process.alive?(link),
        do: :ets.delete(@table, link)
  end

  defp norm(call), do: call |> Address.parse() |> Address.to_string()
  defp now_ms, do: System.monotonic_time(:millisecond)
end
