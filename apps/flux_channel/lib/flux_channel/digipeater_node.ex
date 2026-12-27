defmodule FluxChannel.DigipeaterNode do
  @moduledoc """
  An AX.25 digipeater for one port. It subscribes to its channel's monitor stream
  (every heard frame), and for any frame whose next un-repeated digipeater is
  `mycall` it marks that hop repeated and retransmits it: on the port of the
  next station if that is known to be another digipeating port (`out_port/4`,
  provisional), else on the same channel. A frame goes out once, on one port.

  With a `:node_call` it does the same for **connected-mode** frames naming that
  call: the path a neighbour node sends a connect over. That needs no
  digipeater to be enabled, and may leave on any port (`:node_ports`).

  Frames for one of the node's onward links (`FluxChannel.Claims`) are not
  repeated: they are for this station.

  Works over any transport exposing `monitor/2` + `send_frame/2`
  (`KISS.TCP`, `KISS.Serial`, `BusChannel`), so the same code digipeats on a real
  radio or in a test bus.

  ## Options
    * `:mod` — the channel module (e.g. `FluxChannel.KISS.TCP`)
    * `:channel` — the channel pid/name
    * `:mycall` — this digipeater's callsign, e.g. `"DB0REL-1"` (default none:
      no digipeater on this port)
    * `:node_call` — the running node's call (default none)
    * `:node_ports` — like `:ports`, the ports a frame naming the node may go to
    * `:port_id` — the port this channel is (default 0)
    * `:ports` — `%{port_id => %{mod, channel}}` of the ports with digipeating
      (default none: always the same channel)
    * `:reach` — `FluxCore.Reach`, where the next station is (`out_port/4`)
  """
  use GenServer
  alias FluxChannel.Claims
  alias FluxCore.AX25.{Address, Digipeater, Frame}
  alias FluxCore.{PortHeard, Reach}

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
    :ok = mod.monitor(channel, self())

    {:ok,
     %{
       mod: mod,
       channel: channel,
       mycall: Keyword.get(opts, :mycall),
       node_call: Keyword.get(opts, :node_call),
       port_id: Keyword.get(opts, :port_id, 0),
       ports: Keyword.get(opts, :ports, %{}),
       node_ports: Keyword.get(opts, :node_ports, %{}),
       reach: Keyword.get(opts, :reach, %Reach{})
     }}
  end

  @impl true
  def handle_info({:ax25_monitor, %Frame{} = frame}, s) do
    if s.reach.heard, do: PortHeard.record(s.reach.heard, s.port_id, frame)

    with {:repeat, repeated, ports} <- repeat(frame, s),
         # a frame for one of the node's onward links ends here
         false <- Claims.claimed?(frame) do
      port = out_port(repeated, s.port_id, ports, s.reach)
      %{mod: mod, channel: channel} = Map.get(ports, port, s)
      mod.send_frame(channel, Frame.encode(repeated))
    end

    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # the repeated frame and the ports it may go to: as the node, else as digipeater
  defp repeat(frame, s) do
    with :ignore <- as_node(frame, s), do: as_digipeater(frame, s)
  end

  defp as_node(%Frame{type: type} = f, %{node_call: call} = s)
       when is_binary(call) and type in @connected_mode,
       do: hop(f, call, s.node_ports)

  defp as_node(_frame, _s), do: :ignore

  defp as_digipeater(_frame, %{mycall: nil}), do: :ignore
  defp as_digipeater(frame, s), do: hop(frame, s.mycall, s.ports)

  defp hop(frame, call, ports) do
    with {:repeat, repeated} <- Digipeater.repeat(frame, call), do: {:repeat, repeated, ports}
  end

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
