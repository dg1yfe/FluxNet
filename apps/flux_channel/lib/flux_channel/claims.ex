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
    do: GenServer.call(__MODULE__, {:claim, link, norm(user), norm(target), norm(node)})

  @doc "The connection is over (see the moduledoc on lingering)."
  @spec release(pid()) :: :ok
  def release(link), do: GenServer.call(__MODULE__, {:release, link})

  @doc "May `link` take this received frame? Always true for unclaimed links."
  @spec accepts?(pid(), binary()) :: boolean()
  def accepts?(link, bytes) do
    case rows({link, :_, :_, :_, :_}) do
      [] ->
        true

      [{_, _, {user, target}, node, _}] ->
        case Frame.decode(bytes) do
          {:ok, f} -> addresses(f) == {user, target} and next_digi(f) == node
          {:error, _} -> false
        end
    end
  end

  @doc """
  Is this received frame for one of the claimed links? A UI frame never is: it
  is no part of a connection and is digipeated as usual.
  """
  @spec claimed?(Frame.t()) :: boolean()
  def claimed?(%Frame{type: :ui}), do: false

  def claimed?(%Frame{} = f) do
    case next_digi(f) do
      nil -> false
      node -> live?({:_, :_, addresses(f), node, :_})
    end
  end

  @doc "Is this frame (on-air bytes) one that a claimed link sends?"
  @spec originated?(binary()) :: boolean()
  def originated?(bytes) do
    with {:ok, f} <- Frame.decode(bytes),
         %Address{} = d <- f.digis |> Enum.filter(&Address.repeated?/1) |> List.last() do
      {target, user} = addresses(f)
      live?({:_, :_, {user, target}, Address.to_string(d), :_})
    else
      _ -> false
    end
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
    Enum.any?(rows(pattern), fn {_, _, _, _, expires} -> expires == nil or expires > now end)
  end

  defp rows(pattern) do
    :ets.match_object(@table, pattern)
  rescue
    ArgumentError -> []
  end

  # ---- GenServer --------------------------------------------------------------
  # rows: {link, key, {user, target}, node, expires (nil = active)}
  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def handle_call({:claim, link, user, target, node}, _from, s) do
    prune()
    key = {Address.parse(node).call, user, target}

    if :ets.match_object(@table, {:_, key, :_, :_, nil}) == [] do
      Process.monitor(link)
      :ets.insert(@table, {link, key, {user, target}, node, nil})
      {:reply, :ok, s}
    else
      {:reply, {:error, :taken}, s}
    end
  end

  def handle_call({:release, link}, _from, s) do
    expire(link)
    {:reply, :ok, s}
  end

  @impl true
  def handle_info({:DOWN, _, :process, link, _}, s) do
    expire(link)
    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  defp expire(link) do
    case :ets.lookup(@table, link) do
      [{^link, key, pair, node, nil}] ->
        :ets.insert(@table, {link, key, pair, node, now_ms() + @linger_ms})

      _ ->
        :ok
    end
  end

  # a row goes once its linger time is over and its link has ended
  defp prune do
    now = now_ms()

    for {link, _, _, _, expires} <- :ets.tab2list(@table),
        expires != nil and expires <= now and not Process.alive?(link),
        do: :ets.delete(@table, link)
  end

  defp norm(call), do: call |> Address.parse() |> Address.to_string()
  defp now_ms, do: System.monotonic_time(:millisecond)
end
