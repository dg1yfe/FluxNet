defmodule FluxChannel do
  @moduledoc """
  Behaviour for FluxNet channel transports.

  A channel moves on-air AX.25 frames between the L2 engine and a medium
  (KISS over TCP/serial, AXUDP, …). It KISS-frames outbound frames and, on
  receive, deframes and routes each frame to the matching `FluxCore.L2.Link`
  by its `{local, remote}` callsign pair.

  Transports: `FluxChannel.KISS.TCP`, `FluxChannel.KISS.Serial`, and the
  in-memory `FluxChannel.Loopback` (dev/test).
  """

  @doc "Transmit an on-air AX.25 frame (the channel adds KISS framing)."
  @callback send_frame(channel :: GenServer.server(), ax25 :: binary()) :: :ok

  @doc "Register a link to receive frames addressed `local` ← `remote`."
  @callback attach(
              channel :: GenServer.server(),
              local :: String.t(),
              remote :: String.t(),
              link :: pid()
            ) :: :ok
end
