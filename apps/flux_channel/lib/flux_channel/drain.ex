defmodule FluxChannel.Drain do
  @moduledoc """
  End a link only after what it still holds has reached the other side: the DISC
  follows the last acknowledgement. For two joined links, when one side is gone.

  Nobody is left to receive what the link's peer still has to send, so nothing
  more is taken: while it is being served it hears RNR, and what it has waiting
  is never acknowledged. The caller must not call `Link.took/1` from then on.

  The caller owns the link, started with `notify_tx: true`. It calls `start/2`,
  passes `{:tx_status, n, _}` to `status/2` and `{:drain_check, link, n}`
  messages to `check/3`, and is told of the end by the link as usual.

  The wait is bounded: when nothing was acknowledged for a whole `ms`, the rest
  is given up and the DISC goes out. A silent peer fails the link's own
  retries, which usually comes first.
  """
  alias FluxCore.L2.Link

  @ms 60_000

  @doc "How long no progress at all is waited for (ms)."
  def default_ms, do: @ms

  def start(link, ms \\ @ms) do
    case Link.queued(link) do
      n when is_integer(n) and n > 0 ->
        Link.set_busy(link, true)
        later(link, n, ms)

      _ ->
        Link.disconnect(link)
    end
  end

  # asked again: a report of an empty queue may predate our last data
  def status(link, 0) do
    if Link.queued(link) == 0, do: Link.disconnect(link), else: :ok
  end

  def status(_link, _), do: :ok

  def check(link, last, ms \\ @ms) do
    case Link.queued(link) do
      n when is_integer(n) and n > 0 and n < last -> later(link, n, ms)
      n when is_integer(n) and n > 0 -> Link.disconnect(link, :discard)
      _ -> Link.disconnect(link)
    end
  end

  defp later(link, n, ms) do
    Process.send_after(self(), {:drain_check, link, n}, ms)
    :ok
  end
end
