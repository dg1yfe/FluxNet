defmodule FluxCore.L2.Relay do
  @moduledoc """
  The I-frames one link has delivered and its owner has handed on to another.
  The receiving link (`rx_hold`) counts them until the other one has got rid of
  them: acknowledged there, or dropped. The owner of both keeps one of these per
  direction. A frame given to `hand_on/5` is taken (`Link.took/1`) once it has
  left the other link, or by `drop/1`. An owner that does not want the sender to
  go on, because nobody would receive what it sends, forgets them (`new/0`).
  """
  alias FluxCore.L2.Link

  @typedoc """
  `{mark, from}` of each frame still held, the oldest first; `:gone` for one the
  other link could not take, which only `drop/1` takes.
  """
  @type t :: :queue.queue({pos_integer() | :gone, pid()})

  @spec new() :: t()
  def new, do: :queue.new()

  @doc "Send `data`, delivered by `from`, over `to`. Stays held if `to` is down."
  @spec hand_on(t(), pid(), pid(), binary(), 0..255 | nil) :: t()
  def hand_on(held, from, to, data, pid \\ nil) do
    case Link.relay(to, data, pid) do
      {:ok, mark} ->
        :queue.in({mark, from}, held)

      :not_connected ->
        :queue.in({:gone, from}, held)
    end
  end

  @doc "`to` has reported a change of its send queue: take what has left it."
  @spec settle(t(), pid()) :: t()
  def settle(held, to) do
    with false <- :queue.is_empty(held),
         done when is_integer(done) <- Link.dequeued(to) do
      take(held, done)
    else
      _ -> held
    end
  end

  @doc "One of the two links is gone: take everything."
  @spec drop(t()) :: t()
  def drop(held) do
    Enum.each(:queue.to_list(held), fn {_, from} -> Link.took(from) end)
    new()
  end

  defp take(held, done) do
    case :queue.peek(held) do
      {:value, {mark, from}} when is_integer(mark) and mark <= done ->
        Link.took(from)
        take(:queue.drop(held), done)

      _ ->
        held
    end
  end
end
