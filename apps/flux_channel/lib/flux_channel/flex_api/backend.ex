defmodule FluxChannel.FlexApi.Backend do
  @moduledoc """
  The core-side logic behind the FlexNet-API shim. The gateway decodes each
  action from the sidecar and calls `handle_action/2`; the backend drives the
  FluxNet stack and returns any **pushes** to send back toward the sidecar's read
  mirror. Async notifications the backend subscribes to (e.g. `{:l2, link,
  event}` from an `L2.Link`) arrive via `handle_info/2`, which likewise returns
  pushes.

  Backends:
    * `FluxChannel.FlexApi.LoopbackBackend` — a simulated peer (connect →
      connected; send → echoed back as RX). Round-trips a real client through the
      whole shim with no RF.
    * a live `L2.Link` backend over a station channel — future work; it will use
      `handle_info/2` to turn link events into `:rx`/`:link_state` pushes.
  """

  @type state :: term()

  @callback init(keyword()) :: {:ok, state()}
  @callback handle_action(FluxChannel.FlexApi.Protocol.action(), state()) ::
              {[FluxChannel.FlexApi.Protocol.push()], state()}
  @callback handle_info(msg :: term(), state()) ::
              {[FluxChannel.FlexApi.Protocol.push()], state()}

  @doc "The gateway is stopping: close what the backend holds (optional)."
  @callback shutdown(state()) :: :ok

  @optional_callbacks handle_info: 2, shutdown: 1
end
