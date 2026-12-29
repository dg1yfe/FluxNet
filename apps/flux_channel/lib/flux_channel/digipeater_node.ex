defmodule FluxChannel.DigipeaterNode do
  @moduledoc """
  An AX.25 digipeater for one port. It subscribes to its channel's monitor stream
  (every heard frame), and for any frame whose next un-repeated digipeater is
  `mycall` it marks that hop repeated and retransmits it: on the port of the
  next station if that is known to be another digipeating port (`out_port/4`,
  provisional), else on the same channel. A frame goes out once, on one port.

  With port SSIDs configured, node traffic uses `FluxCore.NodePath`. A through
  SABM starts a pair of links. Only enabled ports participate in either role.

  Otherwise with a `:node_call` it does the same for **connected-mode** frames naming that
  call: the path a neighbour node sends a connect over. Both calls require
  digipeating to be enabled on the receiving and transmitting ports.

  A node with port SSIDs shortens the path behind it, so the digipeater limit
  does not end a loop between nodes. Its UI frames pass a `FluxChannel.LoopGuard`,
  which is also told what the station sends as the node's own.

  Frames for one of the node's onward links (`FluxChannel.Claims`) are not
  repeated: they are for this station.

  Works over any transport exposing `monitor/2` + `send_frame/2`
  (`KISS.TCP`, `KISS.Serial`, `BusChannel`), so the same code digipeats on a real
  radio or in a test bus.

  ## Options
    * `:mod` — the channel module (e.g. `FluxChannel.KISS.TCP`)
    * `:channel` — the channel pid/name
    * `:mycall` — the station callsign, e.g. `"DB0REL-1"` (default none)
    * `:node_call` — the running node's call (default none)
    * `:port_id` — the port this channel is (default 0)
    * `:ports` — `%{port_id => %{mod, channel}}` of the ports with digipeating
      (default none: always the same channel)
    * `:reach` — `FluxCore.Reach`, where the next station is (`out_port/4`)
    * `:loop_guard` — the station's `FluxChannel.LoopGuard` (default none)

  Start this process only on ports that have digipeating enabled.
  """
  use GenServer
  alias FluxChannel.{Claims, LoopGuard, Through}
  alias FluxCore.AX25.{Address, Digipeater, Frame}
  alias FluxCore.{NodePath, PortHeard, PortMode, Reach}

  # the frames of a connection; unproto frames are the digipeater's job only
  @connected_mode [:sabm, :disc, :ua, :dm, :frmr, :i, :rr, :rnr, :rej]

  def start_link(opts) do
    {gen, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen)
  end

  @impl true
  def init(opts) do
    mod = Keyword.fetch!(opts, :mod)
    channel = Keyword.fetch!(opts, :channel)
    reach = Keyword.get(opts, :reach, %Reach{})

    if reach.node do
      :ok = FluxChannel.Monitor.subscribe(channel, self(), through: true)
    else
      :ok = mod.monitor(channel, self())
    end

    {:ok,
     %{
       mod: mod,
       channel: channel,
       mycall: Keyword.get(opts, :mycall),
       node_call: Keyword.get(opts, :node_call),
       port_id: Keyword.get(opts, :port_id, 0),
       ports: Keyword.get(opts, :ports, %{}),
       reach: reach,
       loop_guard: Keyword.get(opts, :loop_guard)
     }}
  end

  @impl true
  def handle_info({:ax25_monitor, %Frame{} = frame}, s) do
    # In port-SSID mode the listener records each transmitter once, including
    # frames that the monitor has already assigned to a joined link.
    if s.reach.heard && is_nil(s.reach.node),
      do: PortHeard.record(s.reach.heard, s.port_id, frame)

    unless Claims.claimed?(frame, s.channel) do
      case select(frame, s) do
        :ignore -> ordinary(frame, s)
        :drop -> :ok
        {:ok, id, rewritten} -> forward(frame, rewritten, id, s)
      end
    end

    {:noreply, s}
  end

  # What the station sends itself as one of the node's calls, to know it again
  # if it comes back. What it passes on has the node's hop marked as passed.
  def handle_info(
        {:ax25_monitor_tx, %Frame{type: :ui} = frame},
        %{reach: %Reach{node: node}, loop_guard: guard} = s
      )
      when node != nil and guard != nil do
    if own_source?(node, frame.src) and not Enum.any?(frame.digis, &Address.repeated?/1),
      do: LoopGuard.sent(guard, content(frame))

    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  defp select(_frame, %{reach: %Reach{node: nil}}), do: :ignore

  defp select(frame, s) do
    # Mode letters can change while the station is running.
    mode = FluxChannel.PortMode.get(s.channel)
    node = s.reach.node

    direct =
      if PortMode.set?(mode, PortMode.direct_input()),
        do: MapSet.put(node.direct, s.port_id),
        else: node.direct

    reach = %{s.reach | node: %{node | direct: direct}}

    if NodePath.find_reply?(reach, frame),
      do: :drop,
      else: NodePath.forward(reach, s.port_id, frame)
  end

  # A port chosen by the node must itself permit repeating. Never use the
  # ingress as a substitute for a disabled output, even for numeric hops.
  defp forward(frame, rewritten, id, s) do
    with {:ok, rx} <- Map.fetch(s.ports, s.port_id),
         {:ok, tx} <- Map.fetch(s.ports, id),
         true <- FluxChannel.PortMode.forward?(tx.channel),
         false <- Claims.through_outgoing?(rewritten, tx.channel),
         true <- first_pass?(frame, id, s) do
      if frame.type == :sabm do
        if Through.start(
             Map.put(rx, :port_id, s.port_id),
             Map.put(tx, :port_id, id),
             frame,
             rewritten
           ) == :fallback do
          tx.mod.send_frame(tx.channel, Frame.encode(%{rewritten | info: <<>>}))
        end
      else
        tx.mod.send_frame(tx.channel, Frame.encode(rewritten))
      end
    end
  end

  defp first_pass?(%Frame{type: :ui} = frame, out_id, %{loop_guard: guard} = s)
       when guard != nil do
    previous = frame.digis |> Enum.take_while(&Address.repeated?/1) |> List.last(frame.src)

    # our own frame handed back by another station has been round already
    not returned?(s, frame, previous) and
      LoopGuard.pass?(
        guard,
        {content(frame), out_id},
        {s.port_id, Address.to_string(previous)}
      )
  end

  defp first_pass?(_frame, _out_id, _s), do: true

  defp content(%Frame{} = f),
    do: {Address.to_string(f.src), Address.to_string(f.dest), f.pid, f.info}

  defp returned?(%{reach: %Reach{node: node}, loop_guard: guard}, frame, previous),
    do:
      own_source?(node, frame.src) and not Address.same?(frame.src, previous) and
        LoopGuard.sent?(guard, content(frame))

  defp own_source?(node, src),
    do: src.call == Address.parse(node.call).call and src.ssid in node.lo..node.hi

  defp ordinary(frame, s) do
    with {:repeat, repeated} <- repeat(frame, s) do
      port = out_port(repeated, s.port_id, s.ports, s.reach)
      %{mod: mod, channel: channel} = Map.get(s.ports, port, s)
      mod.send_frame(channel, Frame.encode(repeated))
    end
  end

  # Try the node call first, then the station call, using the same port map.
  defp repeat(frame, s) do
    with :ignore <- as_node(frame, s), do: as_digipeater(frame, s)
  end

  defp as_node(_frame, %{reach: %Reach{node: node}}) when not is_nil(node), do: :ignore

  defp as_node(%Frame{type: type} = f, %{node_call: call})
       when is_binary(call) and type in @connected_mode,
       do: Digipeater.repeat(f, call)

  defp as_node(_frame, _s), do: :ignore

  defp as_digipeater(_frame, %{mycall: nil}), do: :ignore
  defp as_digipeater(frame, s), do: Digipeater.repeat(frame, s.mycall)

  @doc """
  The port a repeated frame goes out on. PROVISIONAL: how FlexNet chooses it is
  not confirmed, so the whole decision is here, to be changed in one place.

  The next station is the next un-repeated digipeater, else the destination.
  The frame changes port only if that station is reached **directly** on another
  port (`FluxCore.Reach.direct_port/2`: a static route without `via`, or heard
  there) and has not been heard directly on the receiving port. In every other
  case it is repeated on the receiving port: the path is not changed, so a
  station that needs a digipeater the frame does not name would be missed on
  another port. `ports` are the ports a frame may go to.
  """
  def out_port(%Frame{} = repeated, rx_port, ports, %Reach{} = reach) do
    next =
      repeated.digis
      |> Enum.find(repeated.dest, &(not Address.repeated?(&1)))
      |> Address.to_string()

    with port when port not in [nil, rx_port] <- Reach.direct_port(reach, next),
         false <- Reach.heard_on?(reach, next, rx_port),
         true <- Map.has_key?(ports, rx_port) and Map.has_key?(ports, port) do
      port
    else
      _ -> rx_port
    end
  end
end
