defmodule FluxWeb.Trace do
  @moduledoc """
  Live AX.25 frame trace — the FluxNet analog of FlexNet's `flxtrace`.

  Taps **every** station port: it discovers the channels `FluxStation.Channel0`,
  `Channel1`, … and, for each, runs a tiny **tap** process that joins the channel
  monitor's `Registry` (`FluxChannel.MonitorRegistry`) and forwards heard/sent
  frames back here tagged with the **port id**. Each frame is formatted into a
  compact entry, kept in a bounded ring buffer, and fanned out over
  `Phoenix.PubSub` (topic `"trace"`, as `{:trace, entry}`) to `FluxWeb.TraceLive`.

  Both directions are shown, like FlexNet's Trace: received frames (`dir: :rx`) and
  transmitted ones (`dir: :tx`), each carrying `port`. The station is referenced
  only by atom, so `flux_web` keeps no compile-time dependency on it; when no
  channels are up the trace is simply quiet, and new ports are picked up as they
  start.
  """
  use GenServer
  alias FluxCore.AX25.{Address, Frame}

  @topic "trace"
  @max 500
  @rediscover_ms 3_000
  @max_ports 32
  @monitor_registry FluxChannel.MonitorRegistry

  # ---- API --------------------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "PubSub topic new entries are published on, as `{:trace, entry}`."
  def topic, do: @topic

  @doc "Most recent trace entries, newest first (defaults to the whole buffer)."
  def recent(limit \\ @max) do
    GenServer.call(__MODULE__, {:recent, limit})
  catch
    :exit, _ -> []
  end

  @doc "Format a heard/sent frame into a trace entry (pure; the server adds id/at/dir/port)."
  def format(%Frame{} = f) do
    %{
      from: Address.to_string(f.src),
      to: Address.to_string(f.dest),
      via: via(f.digis),
      type: type_label(f),
      pid: pid_label(f),
      info: printable(f.info),
      len: byte_size(f.info)
    }
  end

  # ---- server -----------------------------------------------------------------

  @impl true
  def init(opts) do
    state = %{
      buffer: [],
      seq: 0,
      taps: %{},
      pubsub: Keyword.get(opts, :pubsub, FluxWeb.PubSub),
      topic: Keyword.get(opts, :topic, @topic),
      station: Keyword.get(opts, :station, FluxStation),
      max_ports: Keyword.get(opts, :max_ports, @max_ports)
    }

    {:ok, state, {:continue, :discover}}
  end

  @impl true
  def handle_continue(:discover, state), do: {:noreply, discover(state)}

  @impl true
  def handle_call({:recent, limit}, _from, state),
    do: {:reply, Enum.take(state.buffer, limit), state}

  @impl true
  def handle_info(:rediscover, state), do: {:noreply, discover(state)}

  def handle_info({:heard, port_id, dir, %Frame{} = f}, state),
    do: {:noreply, record(dir, port_id, f, state)}

  def handle_info({:tap_down, port_id}, state) do
    Process.send_after(self(), :rediscover, @rediscover_ms)
    {:noreply, %{state | taps: Map.delete(state.taps, port_id)}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Discover live station channels (FluxStation.ChannelN) and tap any not yet
  # tapped; reschedule so ports that start later are picked up.
  defp discover(state) do
    taps =
      Enum.reduce(0..(state.max_ports - 1), state.taps, fn i, acc ->
        pid = Process.whereis(Module.concat(state.station, "Channel#{i}"))

        cond do
          is_nil(pid) -> acc
          Map.has_key?(acc, i) -> acc
          true -> Map.put(acc, i, spawn_tap(self(), i, pid))
        end
      end)

    Process.send_after(self(), :rediscover, @rediscover_ms)
    %{state | taps: taps}
  end

  defp record(dir, port_id, %Frame{} = f, state) do
    seq = state.seq + 1
    entry = format(f) |> Map.merge(%{id: "f#{seq}", at: now(), dir: dir, port: port_id})
    Phoenix.PubSub.broadcast(state.pubsub, state.topic, {:trace, entry})
    %{state | buffer: Enum.take([entry | state.buffer], @max), seq: seq}
  end

  # A per-channel tap: joins the monitor registry under the channel pid and relays
  # each monitored frame to the trace, tagged with this port. Linked, so it dies
  # with the trace; monitors the channel so a restart re-discovers.
  defp spawn_tap(trace, port_id, chan_pid) do
    pid =
      spawn_link(fn ->
        {:ok, _} = Registry.register(@monitor_registry, chan_pid, self())
        ref = Process.monitor(chan_pid)
        tap_loop(trace, port_id, chan_pid, ref)
      end)

    {pid, chan_pid}
  end

  defp tap_loop(trace, port_id, chan_pid, ref) do
    receive do
      {:ax25_monitor, %Frame{} = f} ->
        send(trace, {:heard, port_id, :rx, f})
        tap_loop(trace, port_id, chan_pid, ref)

      {:ax25_monitor_tx, %Frame{} = f} ->
        send(trace, {:heard, port_id, :tx, f})
        tap_loop(trace, port_id, chan_pid, ref)

      {:DOWN, ^ref, :process, ^chan_pid, _} ->
        send(trace, {:tap_down, port_id})

      _ ->
        tap_loop(trace, port_id, chan_pid, ref)
    end
  end

  # ---- formatting -------------------------------------------------------------

  defp now, do: Time.utc_now() |> Time.truncate(:second) |> Time.to_string()

  defp via([]), do: ""

  defp via(digis) do
    digis
    |> Enum.map(fn %Address{} = d ->
      Address.to_string(d) <> if(d.command, do: "*", else: "")
    end)
    |> Enum.join(",")
  end

  defp type_label(%Frame{type: :i, ns: ns, nr: nr} = f), do: "I s#{ns} r#{nr}" <> pf(f)

  defp type_label(%Frame{type: t, nr: nr} = f) when t in [:rr, :rnr, :rej],
    do: "#{upcase(t)} r#{nr}" <> pf(f)

  defp type_label(%Frame{type: t} = f) when t in [:sabm, :disc, :ua, :dm, :ui, :frmr],
    do: upcase(t) <> pf(f)

  defp type_label(%Frame{type: nil}), do: "?"
  defp type_label(%Frame{type: t}), do: upcase(t)

  defp upcase(t), do: t |> Atom.to_string() |> String.upcase()

  defp pf(%Frame{pf: true, command: true}), do: " P"
  defp pf(%Frame{pf: true, command: false}), do: " F"
  defp pf(%Frame{pf: false}), do: ""

  defp pid_label(%Frame{type: t, pid: pid}) when t in [:i, :ui] do
    case pid do
      0xF0 -> "—"
      p -> "0x" <> (p |> Integer.to_string(16) |> String.upcase() |> String.pad_leading(2, "0"))
    end
  end

  defp pid_label(_), do: ""

  defp printable(bin) when is_binary(bin) do
    for <<b <- bin>>, into: "", do: <<if(b in 32..126, do: b, else: ?.)>>
  end
end
