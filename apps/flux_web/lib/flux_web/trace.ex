defmodule FluxWeb.Trace do
  @moduledoc """
  Live AX.25 frame trace — the FluxNet analog of FlexNet's `flxtrace`.

  Taps the running station's channel monitor: every frame *heard* on the air
  arrives here as `{:ax25_monitor, %FluxCore.AX25.Frame{}}`. Each is formatted
  into a compact trace entry, kept in a bounded ring buffer (for subscribers that
  join late), and fanned out over `Phoenix.PubSub` (topic `"trace"`, as
  `{:trace, entry}`) to `FluxWeb.TraceLive`.

  The channel is referenced only by atom (`FluxStation.Channel`), and we tap it by
  registering into the channel monitor's `Registry` by name
  (`FluxChannel.MonitorRegistry`, a documented cross-app contract — see
  `FluxChannel.Monitor`) keyed by the channel's pid. So `flux_web` keeps no
  compile-time dependency on `flux_channel`/the station. When no channel is up the
  trace is simply quiet, and it re-taps automatically if the channel (re)starts.

  Both directions are shown, like FlexNet's Trace and any packet monitor: received
  frames arrive as `{:ax25_monitor, frame}` (tagged `dir: :rx`) and transmitted
  ones as `{:ax25_monitor_tx, frame}` (`dir: :tx`).
  """
  use GenServer
  alias FluxCore.AX25.{Address, Frame}

  @topic "trace"
  @max 500
  @resubscribe_ms 3_000
  # The channel monitor registry (flux_channel), joined by name to avoid a dep.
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

  @doc """
  Format a heard frame into a trace entry (pure — the server adds `:id`/`:at`).
  Public so it can be unit-tested without a running channel.
  """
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
      channel: Keyword.get(opts, :channel, FluxStation.Channel),
      chan_pid: nil,
      pubsub: Keyword.get(opts, :pubsub, FluxWeb.PubSub),
      topic: Keyword.get(opts, :topic, @topic)
    }

    {:ok, state, {:continue, :subscribe}}
  end

  @impl true
  def handle_continue(:subscribe, state), do: {:noreply, ensure_subscribed(state)}

  @impl true
  def handle_call({:recent, limit}, _from, state),
    do: {:reply, Enum.take(state.buffer, limit), state}

  @impl true
  def handle_info({:ax25_monitor, %Frame{} = f}, state), do: {:noreply, record(:rx, f, state)}

  def handle_info({:ax25_monitor_tx, %Frame{} = f}, state), do: {:noreply, record(:tx, f, state)}

  def handle_info(:resubscribe, state), do: {:noreply, ensure_subscribed(state)}

  # The tapped channel died — drop our stale registry entry and re-tap when it
  # comes back.
  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{chan_pid: pid} = state) do
    Registry.unregister(@monitor_registry, pid)
    Process.send_after(self(), :resubscribe, @resubscribe_ms)
    {:noreply, %{state | chan_pid: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Tap the channel by joining its monitor registry, keyed by the channel pid.
  # Retry on a timer until it's up; monitor the pid so a restart re-taps.
  defp ensure_subscribed(state) do
    case Process.whereis(state.channel) do
      nil ->
        Process.send_after(self(), :resubscribe, @resubscribe_ms)
        %{state | chan_pid: nil}

      pid when pid == state.chan_pid ->
        state

      pid ->
        try do
          {:ok, _} = Registry.register(@monitor_registry, pid, self())
          Process.monitor(pid)
          %{state | chan_pid: pid}
        catch
          _, _ ->
            Process.send_after(self(), :resubscribe, @resubscribe_ms)
            %{state | chan_pid: nil}
        end
    end
  end

  # Buffer + broadcast one frame, tagged with its direction (:rx heard / :tx sent).
  defp record(dir, %Frame{} = f, state) do
    seq = state.seq + 1
    entry = format(f) |> Map.merge(%{id: "f#{seq}", at: now(), dir: dir})
    Phoenix.PubSub.broadcast(state.pubsub, state.topic, {:trace, entry})
    %{state | buffer: Enum.take([entry | state.buffer], @max), seq: seq}
  end

  # ---- formatting -------------------------------------------------------------

  defp now, do: Time.utc_now() |> Time.truncate(:second) |> Time.to_string()

  defp via([]), do: ""

  defp via(digis) do
    digis
    |> Enum.map(fn %Address{} = d ->
      # For a digipeater address the C-bit position carries the has-been-repeated
      # (H) flag, which Address stores in :command — show "*" once repeated.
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

  # P on a command poll, F on a response final.
  defp pf(%Frame{pf: true, command: true}), do: " P"
  defp pf(%Frame{pf: true, command: false}), do: " F"
  defp pf(%Frame{pf: false}), do: ""

  defp pid_label(%Frame{type: t, pid: pid}) when t in [:i, :ui] do
    case pid do
      # 0xF0 = no layer 3 (plain text); anything else is a protocol (NET/ROM, IP…).
      0xF0 -> "—"
      p -> "0x" <> (p |> Integer.to_string(16) |> String.upcase() |> String.pad_leading(2, "0"))
    end
  end

  defp pid_label(_), do: ""

  # Render info bytes on one line: printable ASCII kept, everything else dotted.
  defp printable(bin) when is_binary(bin) do
    for <<b <- bin>>, into: "", do: <<if(b in 32..126, do: b, else: ?.)>>
  end
end
