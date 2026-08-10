defmodule FluxChannel.FlexApi.Backend do
  @moduledoc """
  The operations a FlexNet-API shim gateway backend must provide. The gateway
  decodes each bridge op (see `FluxChannel.FlexApi.Protocol`) and calls the
  matching callback, threading an opaque backend `state`.

  Two backends ship:
    * `FluxChannel.FlexApi.LoopbackBackend` — a simulated peer (connect always
      succeeds; sent data echoes back as receive data). Lets a real FlexNet
      client round-trip through the whole shim without RF.
    * a live `L2.Link` backend over a station channel — future work.

  `handle_l2/2` is optional: backends that own `L2.Link`s implement it to fold
  `{:l2, link, event}` notifications into their state; others omit it.
  """

  @type state :: term()
  @type qso :: non_neg_integer()

  @callback init(keyword()) :: {:ok, state()}
  @callback ax_init(state()) :: {:ok, state()}
  @callback ax_exit(state()) :: {:ok, state()}
  @callback connect(path :: String.t(), state()) ::
              {:ok, qso(), state()} | {:error, state()}
  @callback send(qso(), data :: binary(), state()) :: {:ok, state()} | {:error, state()}
  @callback send_ui(path :: String.t(), pid :: byte(), data :: binary(), state()) ::
              {:ok, state()} | {:error, state()}
  @callback poll_rx(qso(), state()) :: {:ok, binary(), state()}
  @callback ch_state(chan :: byte(), state()) :: {:ok, byte(), state()}
  @callback ch_active(chan :: byte(), state()) :: {:ok, byte(), state()}
  @callback monitor_set(on? :: boolean(), state()) :: {:ok, state()}
  @callback monitor_poll(state()) :: {:ok, binary(), state()}
  @callback handle_l2(msg :: term(), state()) :: {:ok, state()}

  @optional_callbacks handle_l2: 2
end
