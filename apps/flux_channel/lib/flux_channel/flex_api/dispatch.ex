defmodule FluxChannel.FlexApi.Dispatch do
  @moduledoc """
  The pure core of the gateway: turn an inbound action body (or an async message)
  into a list of encoded push bodies plus the new backend state. Kept separate
  from the `Gateway` Port transport so the logic is unit-testable without
  spawning the sidecar.
  """
  alias FluxChannel.FlexApi.Protocol

  @doc "Handle one action body from the sidecar → `{push_bodies, new_state}`."
  @spec on_action(binary(), module(), term()) :: {[binary()], term()}
  def on_action(body, mod, state) do
    action = Protocol.decode_action(body)
    {pushes, state} = mod.handle_action(action, state)
    # INIT's pushes (port states, idents) end with READY: the sidecar's ax_init
    # waits for it before it replies.
    pushes = if action == :init, do: pushes ++ [:ready], else: pushes
    {Enum.map(pushes, &Protocol.encode_push/1), state}
  end

  @doc "Handle an async message (e.g. an `L2.Link` event) → `{push_bodies, new_state}`."
  @spec on_info(term(), module(), term()) :: {[binary()], term()}
  def on_info(msg, mod, state) do
    if function_exported?(mod, :handle_info, 2) do
      {pushes, state} = mod.handle_info(msg, state)
      {Enum.map(pushes, &Protocol.encode_push/1), state}
    else
      {[], state}
    end
  end
end
