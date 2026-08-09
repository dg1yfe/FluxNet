defmodule FluxChannel.Loopback do
  @moduledoc """
  An in-memory two-endpoint channel for development and tests: it forwards each
  endpoint's transmitted AX.25 frame to the other endpoint, passing it through
  real KISS framing/deframing on the way (so the KISS codec sits in the datapath,
  as it would with a real TNC). No radio, no timing — just a faithful loopback.

  Endpoints are identified by `:a` / `:b`; attach the two `FluxCore.L2.Link`
  pids after starting, then wire each link's `:tx` to `tx(channel, :a | :b, _)`.
  """
  use GenServer
  alias FluxChannel.KISS
  alias FluxCore.L2.Link

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, %{}, opts)

  @doc "Register a link process under endpoint id `:a` or `:b`."
  def attach(channel, id, link) when id in [:a, :b],
    do: GenServer.call(channel, {:attach, id, link})

  @doc "Transmit on-air AX.25 bytes from endpoint `from`; delivered to its peer."
  def tx(channel, from, ax25) when from in [:a, :b] and is_binary(ax25),
    do: GenServer.cast(channel, {:tx, from, ax25})

  @impl true
  def init(_), do: {:ok, %{a: nil, b: nil}}

  @impl true
  def handle_call({:attach, id, link}, _from, state),
    do: {:reply, :ok, Map.put(state, id, link)}

  @impl true
  def handle_cast({:tx, from, ax25}, state) do
    # Simulate the wire: our TNC KISS-frames it, the peer's TNC de-KISSes it back.
    wire = KISS.frame(ax25)
    {[{_cmd, payload}], <<>>} = KISS.deframe(wire)

    case Map.get(state, peer(from)) do
      nil -> :ok
      link -> Link.deliver(link, payload)
    end

    {:noreply, state}
  end

  defp peer(:a), do: :b
  defp peer(:b), do: :a
end
