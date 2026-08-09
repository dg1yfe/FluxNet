defmodule FluxCore.L3.Relay do
  @moduledoc """
  Splices two connected-mode L2 links into one relayed path — the mechanism
  behind a routed `CONNECT` (a node accepts a user, resolves the destination to a
  next hop, and relays the two connections).

  The relay owns both links (so it receives their `{:l2, …}` events) and forwards
  connected data each way; if either side disconnects, it releases the other and
  stops.

    * `:a` — an *already-started* inbound link whose `:owner` is this relay
      (typically the user's session link, handed over), **or** omit and pass
      `:a_spec` to have the relay start it.
    * `:b_spec` — opts to start the outbound link to the destination (the relay is
      its owner): `[local:, remote:, tx:, path:, …]`.

  For the common node case, start the relay with the inbound link (a) and a spec
  for the outbound (b); the relay connects `b` and begins forwarding once both are
  connected.
  """
  use GenServer
  alias FluxCore.L2.Link

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @impl true
  def init(opts) do
    a = start_side(Keyword.fetch!(opts, :a))
    b = start_side(Keyword.fetch!(opts, :b))
    Link.connect(b)
    {:ok, %{a: a, b: b}}
  end

  # A side is either an existing link pid or a spec to start one owned by us.
  # A spec may carry an `:on_link` hook (run after start) to wire channel routing.
  defp start_side(pid) when is_pid(pid), do: pid

  defp start_side(spec) when is_list(spec) do
    {on_link, spec} = Keyword.pop(spec, :on_link)
    {:ok, link} = Link.start_link(Keyword.put(spec, :owner, self()))
    if on_link, do: on_link.(link)
    link
  end

  @impl true
  def handle_info({:l2, from, {:data, data}}, s) do
    forward_to = other(s, from)
    if forward_to, do: Link.send_data(forward_to, data)
    {:noreply, s}
  end

  def handle_info({:l2, from, {:disconnected, _reason}}, s) do
    case other(s, from) do
      nil -> :ok
      peer -> Link.disconnect(peer)
    end

    {:stop, :normal, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  defp other(%{a: a, b: b}, a), do: b
  defp other(%{a: a, b: b}, b), do: a
  defp other(_s, _from), do: nil
end
