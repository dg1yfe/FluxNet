defmodule FluxChannel.DigipeaterNode do
  @moduledoc """
  An AX.25 digipeater for one port. It subscribes to its channel's monitor stream
  (every heard frame), and for any frame whose next un-repeated digipeater is
  `mycall` it marks that hop repeated and retransmits it: on the port of the
  next station if that is known to be another digipeating port (`out_port/4`,
  provisional), else on the same channel. A frame goes out once, on one port.

  Frames for one of the node's onward links (`FluxChannel.Claims`) are not
  repeated: they are for this station.

  Works over any transport exposing `monitor/2` + `send_frame/2`
  (`KISS.TCP`, `KISS.Serial`, `BusChannel`), so the same code digipeats on a real
  radio or in a test bus.

  ## Options
    * `:mod` — the channel module (e.g. `FluxChannel.KISS.TCP`)
    * `:channel` — the channel pid/name
    * `:mycall` — this digipeater's callsign, e.g. `"DB0REL-1"`
    * `:port_id` — the port this channel is (default 0)
    * `:ports` — `%{port_id => %{mod, channel}}` of the ports with digipeating
      (default none: always the same channel)
    * `:reach` — `FluxCore.Reach`, the lookup of the next station's port
  """
  use GenServer
  alias FluxChannel.Claims
  alias FluxCore.AX25.{Address, Digipeater, Frame}
  alias FluxCore.{PortHeard, Reach}

  def start_link(opts) do
    {gen, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen)
  end

  @impl true
  def init(opts) do
    mod = Keyword.fetch!(opts, :mod)
    channel = Keyword.fetch!(opts, :channel)
    mycall = Keyword.fetch!(opts, :mycall)
    :ok = mod.monitor(channel, self())

    {:ok,
     %{
       mod: mod,
       channel: channel,
       mycall: mycall,
       port_id: Keyword.get(opts, :port_id, 0),
       ports: Keyword.get(opts, :ports, %{}),
       reach: Keyword.get(opts, :reach, %Reach{})
     }}
  end

  @impl true
  def handle_info({:ax25_monitor, %Frame{} = frame}, s) do
    if s.reach.heard, do: PortHeard.record(s.reach.heard, s.port_id, frame)

    with {:repeat, repeated} <- Digipeater.repeat(frame, s.mycall),
         # a frame for one of the node's onward links ends here
         false <- Claims.claimed?(frame) do
      port = out_port(repeated, s.port_id, s.ports, s.reach)
      %{mod: mod, channel: channel} = Map.get(s.ports, port, s)
      mod.send_frame(channel, Frame.encode(repeated))
    end

    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  @doc """
  The port a repeated frame goes out on. PROVISIONAL: how FlexNet chooses it is
  not confirmed, so the whole decision is here, to be changed in one place.

  The next station is the next un-repeated digipeater, else the destination. If
  it is found (`FluxCore.Reach`: static route, routing table, heard list) on
  another port that has digipeating on, that port; in every other case (unknown,
  same port, digipeating off there) the receiving port. `ports` are the
  digipeating ports; the path is not changed.
  """
  def out_port(%Frame{} = repeated, rx_port, ports, %Reach{} = reach) do
    next = Enum.find(repeated.digis, repeated.dest, &(not Address.repeated?(&1)))

    with {:ok, %{port: port}} <- Reach.locate(reach, Address.to_string(next)),
         true <- Map.has_key?(ports, rx_port) and Map.has_key?(ports, port) do
      port
    else
      _ -> rx_port
    end
  end
end
