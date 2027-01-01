defmodule FluxChannel.TxQueue do
  @moduledoc """
  A port's TX queue, released through `FluxChannel.ChannelAccess`: like
  FlexNet's per-port queue, drained **only while the gate is open**. A functional value kept in a
  transport's state; the transport

    * calls `push/3` for each frame from L2,
    * calls `on_rx/3` for each received, decoded frame and `update/3` when the
      modem reports DCD/PTT/RX-announced,
    * handles `{:tx_queue, :tick}` (a timer this module arms) with `tick/3`,
    * passes a `send` function `(frame -> :sent | :async)`: `:sent` when the
      frame is written (KISS, 6PACK), `:async` when the transport learns later
      (AS296's TX_DONE), followed by `done/3` or `retry/3`.

  The queue holds at most `:max` frames (default 64); beyond that the oldest is
  dropped (L2 retransmits).
  """

  import Bitwise, only: [<<<: 2]
  alias FluxChannel.ChannelAccess, as: CA

  defstruct ca: nil, q: nil, bytes: 0, timer: nil, in_flight: nil, max: 64, rand: nil, busy: nil

  @type t :: %__MODULE__{}
  @type send_fun :: (binary() -> :sent | :async)

  @doc """
  `ca_opts` go to `ChannelAccess.new/1`. Options: `:max`, `:rand` (a 0-arity
  fun giving a non-negative integer; tests inject it).
  """
  @spec new(keyword(), keyword()) :: t()
  def new(ca_opts, opts \\ []) do
    ca = CA.new(ca_opts)
    # DAMA's formulas use the port's scale (FluxChannel.Dama)
    FluxChannel.PortMode.put_scale(ca.scale)
    FluxChannel.PortMode.put_queued(0)

    %__MODULE__{
      ca: ca,
      q: :queue.new(),
      max: Keyword.get(opts, :max, 64),
      rand: Keyword.get(opts, :rand, fn -> :rand.uniform(1 <<< 20) end)
    }
  end

  defp now, do: System.monotonic_time(:millisecond)

  @spec push(t(), binary(), send_fun()) :: t()
  def push(tq, frame, send), do: tq |> enqueue(frame) |> drain(send)

  @doc "Queue a frame without trying to send (the transport cannot send now)."
  @spec enqueue(t(), binary()) :: t()
  def enqueue(tq, frame) do
    q = :queue.in(frame, tq.q)

    if :queue.len(q) > tq.max do
      {{:value, old}, q} = :queue.out(q)
      set_bytes(%{tq | q: q}, tq.bytes + byte_size(frame) - byte_size(old))
    else
      set_bytes(%{tq | q: q}, tq.bytes + byte_size(frame))
    end
  end

  defp set_bytes(tq, bytes) do
    FluxChannel.PortMode.put_queued(bytes)
    %{tq | bytes: bytes}
  end

  @doc "Handle a received frame without trying to send."
  @spec heard(t(), FluxCore.AX25.Frame.t()) :: t()
  def heard(tq, frame), do: %{tq | ca: CA.on_rx(tq.ca, frame, now(), tq.rand.())}

  @doc "Update the channel state without trying to send."
  @spec set_state(t(), keyword()) :: t()
  def set_state(tq, flags), do: report_busy(%{tq | ca: CA.update(tq.ca, flags, now())})

  @doc "Frames waiting (including one in flight)."
  @spec len(t()) :: non_neg_integer()
  def len(tq), do: :queue.len(tq.q) + if(tq.in_flight, do: 1, else: 0)

  @spec update(t(), keyword(), send_fun()) :: t()
  def update(tq, flags, send),
    do: drain(report_busy(%{tq | ca: CA.update(tq.ca, flags, now())}), send)

  @doc "Inside / outside the port's transmitter turn (port mode `s`)."
  def set_turn(tq, blocked, send), do: drain(turn(tq, blocked), send)

  @doc "`set_turn/3` without trying to send."
  @spec turn(t(), boolean()) :: t()
  def turn(tq, blocked), do: %{tq | ca: %{tq.ca | turn_blocked: blocked}}

  # The channel's L1 state, on every change: the transmitter-turn machine needs
  # to know when it is busy (DCD, PTT or receiving), the FlexNet-API's
  # ch_state reports the bits.
  defp report_busy(tq) do
    ca = tq.ca

    l1 =
      Enum.reduce(
        [{ca.duplex, 0x08}, {ca.dcd, 0x10}, {ca.ptt, 0x20}, {ca.rx_announced, 0x40}],
        0,
        fn {on, bit}, acc -> if on, do: Bitwise.bor(acc, bit), else: acc end
      )

    if l1 != tq.busy do
      FluxChannel.PortMode.put_l1(l1)
      FluxChannel.Turns.busy(self(), Bitwise.band(l1, 0x70) != 0)
      %{tq | busy: l1}
    else
      tq
    end
  end

  @doc "A DAMA burst starts or ends (`ChannelAccess.dama_now/4`)."
  @spec dama_now(t(), boolean(), send_fun()) :: t()
  def dama_now(tq, on?, send) do
    tq = %{tq | ca: CA.dama_now(tq.ca, on?, now(), tq.rand.())}
    # a waiting backoff timer must not hold the burst back
    if on? and tq.timer, do: Process.cancel_timer(tq.timer)
    drain(if(on?, do: %{tq | timer: nil}, else: tq), send)
  end

  @spec set_txd(t(), non_neg_integer()) :: t()
  def set_txd(tq, txd), do: %{tq | ca: CA.set_txd(tq.ca, txd)}

  @spec on_rx(t(), FluxCore.AX25.Frame.t(), send_fun()) :: t()
  def on_rx(tq, frame, send),
    do: drain(%{tq | ca: CA.on_rx(tq.ca, frame, now(), tq.rand.())}, send)

  @doc "The armed timer fired."
  @spec tick(t(), send_fun()) :: t()
  def tick(tq, send), do: drain(%{tq | timer: nil}, send)

  @doc "The in-flight frame went out (async transports)."
  @spec done(t(), send_fun()) :: t()
  def done(tq, send) do
    remaining = tq.bytes - byte_size(tq.in_flight || <<>>)
    drain(set_bytes(%{tq | in_flight: nil}, remaining), send)
  end

  @doc """
  The in-flight frame did not go out: put it back at the head and look again
  after `ms` (async transports; e.g. AS296 "not ready").
  """
  @spec retry(t(), pos_integer()) :: t()
  def retry(%{in_flight: nil} = tq, ms), do: arm(tq, ms)

  def retry(tq, ms),
    do: arm(%{tq | q: :queue.in_r(tq.in_flight, tq.q), in_flight: nil}, ms)

  @doc "Drop everything (the device went away)."
  @spec clear(t()) :: t()
  def clear(tq), do: set_bytes(%{tq | q: :queue.new(), in_flight: nil}, 0)

  @spec drain(t(), send_fun()) :: t()
  def drain(%{in_flight: f} = tq, _send) when f != nil, do: tq
  def drain(%{timer: t} = tq, _send) when t != nil, do: tq

  def drain(tq, send) do
    case :queue.peek(tq.q) do
      :empty ->
        %{tq | ca: CA.end_burst(tq.ca, now(), tq.rand.())}

      {:value, frame} ->
        case CA.permit(tq.ca, now(), tq.rand.()) do
          {:ok, ca} ->
            tq = %{tq | ca: CA.sent(ca, byte_size(frame)), q: :queue.drop(tq.q)}

            case send.(frame) do
              :sent -> drain(set_bytes(tq, tq.bytes - byte_size(frame)), send)
              :async -> %{tq | in_flight: frame}
            end

          {:wait, ms, ca} ->
            arm(%{tq | ca: ca}, ms)
        end
    end
  end

  defp arm(%{timer: nil} = tq, ms),
    do: %{tq | timer: Process.send_after(self(), {:tx_queue, :tick}, ms)}

  defp arm(tq, _ms), do: tq
end
