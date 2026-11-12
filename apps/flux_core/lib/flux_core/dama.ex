defmodule FluxCore.Dama do
  @moduledoc """
  DAMA (master `m` and slave) as FlexNet/32's kernel does it: the constants
  in one place, and the frame mark.

  A frame is **DAMA-marked** when bit `0x20` of its source address's SSID
  octet is clear (normal stations send it set). A master port marks every
  frame it originates; a port without `m` and `u` becomes a slave port while
  it has links whose peer sends marked frames.

  The values come from the original's behaviour, measured on both builds
  (`test/vectors/dama-vectors.json`) where it could be, otherwise
  established from its logic. Times are in **ticks** of 100 ms, as the
  kernel counts them; `tick_ms/0` can be lowered for tests
  (`config :flux_core, :dama, tick_ms: 10` runs everything ten times as
  fast). Values marked FluxNet or _inferred_ are this implementation's.
  """
  import Bitwise

  # ---- the mark ------------------------------------------------------------------
  @mark_bit 0x20

  @doc "Is the frame (on-air bytes, standard AX.25) DAMA-marked?"
  def marked?(<<_dest::binary-7, _call::binary-6, ssid, _::binary>>),
    do: (ssid &&& @mark_bit) == 0

  def marked?(_), do: false

  @doc "Mark a frame (clear bit 0x20 of the source SSID octet)."
  def mark(<<head::binary-13, ssid, rest::binary>>),
    do: <<head::binary, ssid &&& bnot(@mark_bit) &&& 0xFF, rest::binary>>

  def mark(other), do: other

  # ---- time ----------------------------------------------------------------------
  @doc "The kernel tick, ms (100; lower for tests)."
  def tick_ms, do: env(:tick_ms, 100)

  @doc "Where the tick comes from: `:timer` (default) or `:external` (tests drive it)."
  def tick_source, do: env(:tick, :timer)

  @doc "`n` ticks in ms."
  def ticks(n), do: n * tick_ms()

  # ---- master ------------------------------------------------------------------
  @doc "The master's DAMA value: the burst-load limit (also the `s` turn length, ticks)."
  def value, do: 30

  @doc "Credit: set to 12 when data is queued, +6 per in-sequence I-frame, -1 per empty poll."
  def credit_max, do: 12
  def credit_per_i_rx, do: 6
  def credit_per_empty_poll, do: 1

  @doc """
  The selection countdown: it starts at 12 (0 for a new link, polled at
  once), drops by 3 per pass, and a link is due when it is below the credit.
  This polls a link every pass at credit 12-10, every 2nd at 9-7, 3rd at
  6-4, 4th at 3-1, 5th at 0 (measured).
  """
  def countdown_start, do: 12
  def countdown_step, do: 3

  @doc "Ticks between recomputing the per-next-hop credit cap (about 1.5 s)."
  def cap_ticks, do: 15

  @doc """
  The pass timer, ticks: 6 after a selection and again when the poll leaves;
  6 + scale x 10 / 512 after a pass without one (scale is the port's
  configured one: 0 on UDP, so 6). Any response with F zeroes it.
  """
  def pass_ticks, do: 6
  def idle_ticks(scale), do: 6 + div(scale * 10, 512)

  @doc """
  **Fitted, not derived.** Every measured poll interval is 5 ticks longer
  than the pass-timer rules give (unanswered 3.7 s for 3.2 s, answered at
  once 3.2 s for 2.7 s, the decay steps 0.8/1.4/2.0/2.6/3.2 s for
  0.3/0.9/1.5/2.1/2.7 s), the first poll after a UA excepted. The cause is
  not established (a response delay, channel access or emulator timing are
  candidates). FluxNet holds the next pass after each poll sent this long:
  6 ticks in its tick loop, where a pass runs on the very tick its timer
  runs out (the rules above count that tick one later, hence their 5); the
  result is the measured intervals (3.7 s, 3.2 s, 0.8 s ... 3.2 s).
  """
  def after_poll_ticks, do: 6

  @doc "The master's TX block after a command with P, ticks (an F lifts it)."
  def block_ticks, do: 10

  @doc "The adaptive send window of a master link: start, ceiling."
  def window_start, do: 2
  def window_max, do: 7

  @doc "T1 on DAMA links: scale / 16 x 128 + 900 ticks."
  def t1_ticks(scale), do: div(scale, 16) * 128 + 900
  def t1_ms(scale), do: ticks(t1_ticks(scale))

  @doc "Port `m` + `u`: commands with P from a station since our last response, at most."
  def max_polls_received, do: 2

  @doc "Port `m` + `u`: the I-frame sent to a station that polls too often."
  def too_many_polls_text, do: <<0x0D, 0x07, "*** too many polls", 0x0D>>

  # ---- slave ---------------------------------------------------------------------
  @doc """
  Leaving slave mode: the port stays blocked this many ticks after the last
  slave link, then a final block of `block_ticks/0` (≈ 2 s, measured).
  """
  def slave_hold_ticks, do: 10

  @doc """
  A slave's poll opening ends when the transmission counts as over: on a
  port without PTT reporting, this many ticks after its first frame (measured).
  """
  def opening_ticks, do: 1

  defp env(key, default),
    do: :flux_core |> Application.get_env(:dama, []) |> Keyword.get(key, default)
end
