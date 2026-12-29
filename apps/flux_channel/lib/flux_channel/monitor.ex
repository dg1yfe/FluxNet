defmodule FluxChannel.Monitor do
  @moduledoc """
  The channel monitor tap — one implementation for every transport.

  Subscribers register interest in a channel; the channel's frames are then fanned
  out to them by direction: received frames as `{:ax25_monitor, frame}`, transmitted
  ones as `{:ax25_monitor_tx, frame}`. Consumers that must act only on what was
  *heard* — the router listener, the digipeater — match the former and ignore TX; a
  full packet monitor (the web trace view, the `flxtrace` shim, the CLI) handles
  both. This mirrors FlexNet's Trace, which shows transmitted frames as well.

  Subscriptions live in a single **duplicate-key `Registry`**
  (`FluxChannel.MonitorRegistry`, started by `FluxChannel.Application`) keyed by the
  channel's registered name, so that they outlive a restart of the channel (its
  pid for a channel without a name) — not in each transport's state. A transport therefore keeps only
  its wire I/O and calls `rx/1` on receive and `tx/1` on send; both fan out to
  whoever is watching *this* channel (`self()`), a no-op when nobody is. Entries
  clear automatically when a subscriber process dies.

  ## Subscribing from another app without a compile-time dependency
  The registry **name is a public contract**: a subscriber may
  `Registry.register(FluxChannel.MonitorRegistry, channel_pid, notify_pid)`
  directly (as `flux_web`'s trace does, which subscribes anew after a restart) to avoid depending on this module. Prefer
  `subscribe/2` when a dependency is acceptable.
  """
  alias FluxCore.AX25.Frame

  @registry FluxChannel.MonitorRegistry

  @doc "The monitor registry name (a public cross-app contract; see the moduledoc)."
  def registry, do: @registry

  @doc """
  Subscribe `pid` (default the caller) to `channel`'s frames. `channel` may be a
  pid or a registered name. Call from `pid`'s own process so the subscription is
  cleaned up when it dies. Returns `:ok`, or `{:error, :no_channel}` if the channel
  isn't running.
  """
  @spec subscribe(GenServer.server(), pid()) :: :ok | {:error, :no_channel}
  def subscribe(channel, pid \\ self(), opts \\ []) do
    case whereis(channel) do
      chan when is_pid(chan) ->
        value = if opts[:through], do: {pid, :through}, else: pid
        key = key(chan)

        unless {self(), value} in Registry.lookup(@registry, key),
          do: {:ok, _} = Registry.register(@registry, key, value)

        :ok

      _ ->
        {:error, :no_channel}
    end
  end

  @doc "Remove the caller's subscription to `channel` (pid or name)."
  @spec unsubscribe(GenServer.server()) :: :ok
  def unsubscribe(channel) do
    case whereis(channel) do
      chan when is_pid(chan) -> Registry.unregister(@registry, key(chan))
      _ -> :ok
    end

    :ok
  end

  @doc "Fan a received (already-decoded) frame out to this channel's subscribers."
  @spec rx(Frame.t()) :: :ok
  def rx(%Frame{} = frame, through_claimed? \\ false) do
    FluxChannel.PortMode.count(:rx)

    Enum.each(subscribers(), fn
      {_owner, {pid, :through}} when through_claimed? ->
        send(pid, {:ax25_monitor_claimed, frame})

      {_owner, {pid, :through}} ->
        send(pid, {:ax25_monitor, frame})

      {_owner, pid} ->
        send(pid, {:ax25_monitor, frame})
    end)
  end

  @doc """
  Fan a transmitted frame (its on-air AX.25 bytes) out to this channel's
  subscribers. Decoded here, once, and only when someone is watching.
  """
  @spec tx(binary()) :: :ok
  def tx(ax25) when is_binary(ax25) do
    FluxChannel.PortMode.count(:tx)

    case subscribers() do
      [] ->
        :ok

      subs ->
        case Frame.decode(ax25) do
          {:ok, frame} ->
            Enum.each(subs, fn
              {_owner, {pid, :through}} -> send(pid, {:ax25_monitor_tx, frame})
              {_owner, pid} -> send(pid, {:ax25_monitor_tx, frame})
            end)

          {:error, _} ->
            :ok
        end
    end
  end

  # those of the calling channel: by its name, and any that used its pid
  defp subscribers do
    case key(self()) do
      name when is_atom(name) ->
        Registry.lookup(@registry, name) ++ Registry.lookup(@registry, self())

      pid ->
        Registry.lookup(@registry, pid)
    end
  end

  defp key(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> name
      _ -> pid
    end
  end

  defp whereis(pid) when is_pid(pid), do: pid
  defp whereis(name), do: GenServer.whereis(name)
end
