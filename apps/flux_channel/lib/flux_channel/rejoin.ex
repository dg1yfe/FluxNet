defmodule FluxChannel.Rejoin do
  @moduledoc """
  Keeps links attached to a named channel across its restarts. A channel that
  crashes is started again by its supervisor and knows none of the links that
  were attached to it, so their frames would go nowhere from then on.

  `attach/5` is `mod.attach/4` plus a note; when the channel is back under its
  name, every link still alive is attached to it again. Monitor subscriptions
  need nothing: they are kept by the channel's name (`FluxChannel.Monitor`).
  Joined through connections are not moved (`FluxChannel.Through`).
  """
  use GenServer

  @retry_ms 100

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Attach `link` for `local` <- `remote` to `channel`, now and after a restart."
  @spec attach(module(), GenServer.server(), String.t(), String.t(), pid()) :: :ok
  def attach(mod, channel, local, remote, link) do
    pid = GenServer.whereis(channel)
    :ok = mod.attach(channel, local, remote, link)

    case name_of(channel, pid) do
      nil -> :ok
      name -> GenServer.cast(__MODULE__, {:note, name, pid, mod, local, remote, link})
    end
  end

  # only a named channel comes back under the same identity
  defp name_of(name, _pid) when is_atom(name), do: name

  defp name_of(_, pid) when is_pid(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> name
      _ -> nil
    end
  end

  defp name_of(_, _), do: nil

  # links: {name, local, remote} => {mod, link, monitor}; channels: name => pid
  @impl true
  def init(nil), do: {:ok, %{links: %{}, channels: %{}}}

  @impl true
  def handle_cast({:note, name, pid, mod, local, remote, link}, s) do
    key = {name, local, remote}

    with {_, _, old} <- s.links[key], do: Process.demonitor(old, [:flush])
    s = put_in(s.links[key], {mod, link, Process.monitor(link)})

    s = watch(s, name)

    # it was replaced between the attach and now
    if s.channels[name] not in [nil, pid], do: again(mod, name, local, remote, link)
    {:noreply, s}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, s) do
    case Enum.find(s.channels, fn {_, channel} -> channel == pid end) do
      {name, _} ->
        Process.send_after(self(), {:rejoin, name}, @retry_ms)
        {:noreply, put_in(s.channels[name], nil)}

      nil ->
        links = Map.reject(s.links, fn {_, {_, _, monitor}} -> monitor == ref end)
        {:noreply, %{s | links: links}}
    end
  end

  def handle_info({:rejoin, name}, s) do
    case Process.whereis(name) do
      nil ->
        Process.send_after(self(), {:rejoin, name}, @retry_ms)
        {:noreply, s}

      pid ->
        Process.monitor(pid)

        for {{^name, local, remote}, {mod, link, _}} <- s.links,
            do: again(mod, name, local, remote, link)

        {:noreply, put_in(s.channels[name], pid)}
    end
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # a channel already watched (or being waited for) is left as it is
  defp watch(s, name) do
    if Map.has_key?(s.channels, name) do
      s
    else
      case Process.whereis(name) do
        nil ->
          Process.send_after(self(), {:rejoin, name}, @retry_ms)
          put_in(s.channels[name], nil)

        pid ->
          Process.monitor(pid)
          put_in(s.channels[name], pid)
      end
    end
  end

  # the channel may die again meanwhile: its next start is watched for anyway
  defp again(mod, name, local, remote, link) do
    mod.attach(name, local, remote, link)
  catch
    :exit, _ -> :ok
  end
end
