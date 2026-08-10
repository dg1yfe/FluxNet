defmodule FluxChannel.Monitor do
  @moduledoc """
  Fan a channel's frames out to its monitor subscribers, by direction.

  Received frames reach subscribers as `{:ax25_monitor, frame}` (the historical
  tap); transmitted frames as `{:ax25_monitor_tx, frame}`. Consumers that must act
  only on what was *heard* — the router listener, the digipeater — match the
  former and ignore TX; a full packet monitor (the web trace view, the `flxtrace`
  shim, the CLI monitor) handles both. This mirrors FlexNet's Trace, which shows
  transmitted frames as well as received ones.

  Received frames are already decoded by the transport, so they're sent inline;
  this module carries the transmit side, decoding the on-air bytes once (a no-op
  when nobody is monitoring) so the six transports don't each repeat it.
  """
  alias FluxCore.AX25.Frame

  @doc "Notify `monitors` of a transmitted frame, given its on-air AX.25 bytes."
  @spec tx([pid()], binary()) :: :ok
  def tx([], _ax25), do: :ok

  def tx(monitors, ax25) when is_binary(ax25) do
    case Frame.decode(ax25) do
      {:ok, frame} -> Enum.each(monitors, &send(&1, {:ax25_monitor_tx, frame}))
      {:error, _} -> :ok
    end
  end
end
