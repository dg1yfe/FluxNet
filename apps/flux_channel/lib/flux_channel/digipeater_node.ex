defmodule FluxChannel.DigipeaterNode do
  @moduledoc """
  A standalone AX.25 digipeater. It subscribes to a channel's monitor stream
  (every heard frame), and for any frame whose next un-repeated digipeater is
  `mycall` it marks that hop repeated and retransmits it on the same channel.

  Works over any transport exposing `monitor/2` + `send_frame/2`
  (`KISS.TCP`, `KISS.Serial`, `BusChannel`), so the same code digipeats on a real
  radio or in a test bus.

  ## Options
    * `:mod` — the channel module (e.g. `FluxChannel.KISS.TCP`)
    * `:channel` — the channel pid/name
    * `:mycall` — this digipeater's callsign, e.g. `"DB0REL-1"`
  """
  use GenServer
  alias FluxChannel.Claims
  alias FluxCore.AX25.{Digipeater, Frame}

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
    {:ok, %{mod: mod, channel: channel, mycall: mycall}}
  end

  @impl true
  def handle_info({:ax25_monitor, %Frame{} = frame}, s) do
    with {:repeat, repeated} <- Digipeater.repeat(frame, s.mycall),
         # a frame for one of the node's onward links ends here
         false <- Claims.claimed?(frame) do
      s.mod.send_frame(s.channel, Frame.encode(repeated))
    end

    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}
end
