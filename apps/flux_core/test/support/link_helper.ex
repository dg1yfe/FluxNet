defmodule FluxCore.LinkHelper do
  @moduledoc """
  Helpers for driving a single `FluxCore.L2.Link` in tests: a capturing `:tx`
  that forwards each transmitted frame to the test process, a builder for frames
  arriving *from the peer*, and a `bring_up/1` that connects the link as the
  answering side (receive SABM → UA).
  """
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  @local "AAA-1"
  @peer "BBB-2"

  @doc "Start a link whose TX frames are captured as `{:tx, bytes}` to the caller."
  def start(opts \\ []) do
    test = self()
    tx = fn bytes -> send(test, {:tx, bytes}) end
    Link.start_link([local: @local, remote: @peer, owner: test, tx: tx] ++ opts)
  end

  @doc "Encode a frame as if sent from the peer (B) to us (A), and deliver it."
  def from_peer(link, %Frame{} = frame) do
    bytes = Frame.encode(%{frame | dest: Address.parse(@local), src: Address.parse(@peer)})
    Link.deliver(link, bytes)
  end

  @doc "Await the next transmitted frame (decoded), or `:none` after `timeout`."
  def next_tx(timeout \\ 500) do
    receive do
      {:tx, bytes} ->
        {:ok, f} = Frame.decode(bytes)
        f
    after
      timeout -> :none
    end
  end

  @doc "Drain and count transmitted frames until quiet for `timeout` ms."
  def drain_tx(acc \\ [], timeout \\ 100) do
    case next_tx(timeout) do
      :none -> Enum.reverse(acc)
      f -> drain_tx([f | acc], timeout)
    end
  end

  @doc "Bring the link up as the answering side (deliver SABM, consume UA + notify)."
  def bring_up(link) do
    from_peer(link, Frame.sabm(true))
    %Frame{type: :ua} = next_tx()

    receive do
      {:l2, ^link, :connected} -> :ok
    after
      500 -> :timeout
    end

    link
  end
end
