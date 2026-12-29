defmodule FluxChannel.SixPack.Ring do
  @moduledoc """
  The 6PACK address assignment on one serial line (ring auto-config). It belongs
  to the line, not to a radio channel: a `SixPack.Serial` port with its own line
  runs it, and so does a `FluxChannel.Line` shared by several ports.

  The functions work on the line owner's state map: the `FluxChannel.SerialPort`
  keys plus `fields/0`. The owner handles `:ring_tick` with `tick/1` while the
  port is open.
  """
  require Logger
  alias FluxChannel.SerialPort

  @ring_ms 1_000
  @ring_silent_ms 4_000

  @doc "The state keys kept here: `:ring` is `:waiting`, `:answered` or `:silent`."
  def fields,
    do: %{ring: :waiting, ring_tncs: nil, ring_since: 0, ring_reply_at: nil, ring_timer: nil}

  @doc "The port is open: send `0xE8` now and then every second."
  def start(s) do
    s = stop(s)
    send_ring(%{s | ring: :waiting, ring_tncs: nil, ring_since: now(), ring_reply_at: nil})
  end

  @doc "The port is gone: stop sending."
  def stop(s) do
    if s.ring_timer, do: Process.cancel_timer(s.ring_timer)
    %{s | ring_timer: nil}
  end

  @doc "One second has passed: warn once when the TNC stays silent, send again."
  def tick(s), do: s |> check() |> send_ring()

  @doc """
  The TNC answered `0xE8 | n`. Returns `{fresh?, s}`; `fresh?` means it had not
  been answering, so whatever it reported before no longer holds.
  """
  def answered(s, n) do
    if s.ring != :answered or s.ring_tncs != n do
      Logger.info("6PACK #{s.device}: TNC answered the address assignment (#{n} on the ring)")
    end

    {s.ring != :answered, %{s | ring: :answered, ring_tncs: n, ring_reply_at: now()}}
  end

  defp send_ring(s) do
    SerialPort.write(s, <<0xE8>>)
    %{s | ring_timer: Process.send_after(self(), :ring_tick, @ring_ms)}
  end

  defp check(s) do
    silent_for = now() - (s.ring_reply_at || s.ring_since)

    if s.ring != :silent and silent_for >= @ring_silent_ms do
      Logger.warning(
        "6PACK #{s.device}: no answer to the address assignment (0xE8) for " <>
          "#{div(silent_for, 1000)} s; the TNC is not connected, off, or not running 6PACK " <>
          "firmware. Nothing can be sent to it until it answers."
      )

      %{s | ring: :silent}
    else
      s
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
