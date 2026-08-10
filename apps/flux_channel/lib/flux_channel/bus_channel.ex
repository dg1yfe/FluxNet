defmodule FluxChannel.BusChannel do
  @moduledoc """
  A `FluxChannel` transport over a `FluxChannel.SharedBus` (dev/test). Same
  contract as `KISS.TCP` — `send_frame/2`, `attach/4`, `monitor/2` — but the
  medium is an in-memory bus with a reachability topology, so multi-node and
  digipeater scenarios can be tested without audio or sockets.
  """
  @behaviour FluxChannel
  use GenServer
  alias FluxChannel.SharedBus
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  def start_link(opts) do
    {gen, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen)
  end

  @impl FluxChannel
  def send_frame(channel, ax25) when is_binary(ax25), do: GenServer.cast(channel, {:tx, ax25})

  @impl FluxChannel
  def attach(channel, local, remote, link),
    do: GenServer.call(channel, {:attach, key(local, remote), link})

  @doc """
  Subscribe `pid` to this channel's frames: `{:ax25_monitor, frame}` for received,
  `{:ax25_monitor_tx, frame}` for transmitted.
  """
  def monitor(channel, pid), do: GenServer.call(channel, {:monitor, pid})

  @doc "This channel's SharedBus ref (for declaring topology with `SharedBus.link/3`)."
  def ref(channel), do: GenServer.call(channel, :ref)

  @impl GenServer
  def init(opts) do
    bus = Keyword.fetch!(opts, :bus)
    me = self()
    ref = SharedBus.join(bus, fn bytes -> GenServer.cast(me, {:rx, bytes}) end)
    {:ok, %{bus: bus, ref: ref, routes: %{}, monitors: []}}
  end

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call({:monitor, pid}, _from, s),
    do: {:reply, :ok, %{s | monitors: [pid | s.monitors]}}

  def handle_call(:ref, _from, s), do: {:reply, s.ref, s}

  @impl GenServer
  def handle_cast({:tx, ax25}, s) do
    SharedBus.tx(s.bus, s.ref, ax25)
    FluxChannel.Monitor.tx(s.monitors, ax25)
    {:noreply, s}
  end

  def handle_cast({:rx, bytes}, s) do
    case Frame.decode(bytes) do
      {:ok, f} ->
        Enum.each(s.monitors, &send(&1, {:ax25_monitor, f}))

        case Map.get(s.routes, key(Address.to_string(f.dest), Address.to_string(f.src))) do
          nil -> :ok
          link -> Link.deliver(link, bytes)
        end

      {:error, _} ->
        :ok
    end

    {:noreply, s}
  end

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()
end
