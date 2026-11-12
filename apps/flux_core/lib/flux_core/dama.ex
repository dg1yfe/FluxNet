defmodule FluxCore.Dama do
  @moduledoc """
  DAMA (master `m` and slave) as FlexNet/32's kernel does it: the constants
  in one place, and the frame mark.

  A frame is **DAMA-marked** when bit `0x20` of its source address's SSID
  octet is clear (normal stations send it set). A master port marks every
  frame it originates; a port without `m` and `u` becomes a slave port while
  it has links whose peer sends marked frames.

  The values come from a behaviour spec of the original kernel (established
  from its logic; measurements may still adjust them). They are kept here so
  a measured value changes in one place. The values marked FluxNet are this
  implementation's own. The times can be overridden (tests) with
  `config :flux_core, :dama, t1_base_ms: …, max_unanswered_ms: …,
  max_unanswered_polls: …, block_ms: …, slave_exit_ms: …`.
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

  # ---- timing and policy (the original's) ---------------------------------------
  @doc "The scheduler tick, ms."
  def tick_ms, do: 100

  @doc "The master's DAMA value: the per-poll burst-load limit (also the `s` turn length, ticks)."
  def value, do: 30

  @doc "Credit bounds and steps of the master's poll scheduler."
  def credit_max, do: 12
  def credit_per_i_rx, do: 6
  def credit_per_empty_poll, do: 1

  @doc "The selection countdown: start value and the step per pass."
  def countdown_start, do: 12
  def countdown_step, do: 3

  @doc "Ticks between recomputing the per-next-hop credit cap (about 1.5 s)."
  def cap_ticks, do: 15

  @doc "The poll timer after a selection or a command with P, ticks."
  def poll_ticks, do: 6

  @doc "The poll timer when a pass selected nothing: 6 + scale * 10 / 512 ticks."
  def idle_ticks(scale), do: 6 + div(scale * 10, 512)

  @doc "How long the master blocks its port's TX after a command with P, ms."
  def block_ms, do: env(:block_ms, 1_000)

  @doc "T1 on master and slave links: 90 s + scale * 12.8 s, ms."
  def t1_ms(scale), do: env(:t1_base_ms, 90_000) + scale * 12_800

  @doc "A station that stops answering: more than this many polls unanswered ..."
  def max_unanswered_polls, do: env(:max_unanswered_polls, 10)

  @doc "... and more than this long since the first, ms."
  def max_unanswered_ms, do: env(:max_unanswered_ms, 90_000)

  @doc "Port `m` + `u`: commands with P from a station since our last response, at most."
  def max_polls_received, do: 2

  @doc "Port `m` + `u`: the I-frame sent to a station that polls too often."
  def too_many_polls_text, do: <<0x0D, 0x07, "*** too many polls", 0x0D>>

  @doc "A slave port stays in slave mode this long after its last slave link, ms."
  def slave_exit_ms, do: env(:slave_exit_ms, 1_000)

  defp env(key, default),
    do: :flux_core |> Application.get_env(:dama, []) |> Keyword.get(key, default)

  # ---- FluxNet's own -------------------------------------------------------------
  @doc """
  FluxNet: a slave port's TX opening ends after this long without a frame
  passing (the original closes it when its transmission ends; FluxNet's links
  hand their frames over one by one).
  """
  def slave_gap_ms, do: 50
end
