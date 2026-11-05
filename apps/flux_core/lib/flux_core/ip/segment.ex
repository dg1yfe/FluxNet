defmodule FluxCore.IP.Segment do
  @moduledoc """
  AX.25 v2.2 segmentation (PID `0x08`) of a datagram for connected (VC) mode,
  with the same on-air shape as FlexNet/32's IP coupler:

    * `L ≤ 256`: one I-field, the datagram itself under its own PID (`0xCC`,
      or `0x06`/`0x07` for Van Jacobson);
    * otherwise `n = ⌊L/255⌋ + 1` segments, the bytes spread evenly:
      the first is `[0x80 | (n-1)] [inner PID] [⌊L/n⌋ bytes]`; with `r`
      segments still to send, each continuation is `[(r-1)] [⌈left/r⌉ bytes]`.
      Every I-field is ≤ 256 bytes. The header byte is AX.25 v2.2's
      "first-segment flag + segments remaining".

  Reassembly (`new_rx/0`, `rx/3`) accepts a continuation only if its counter
  is one less than the last; it discards a datagram that would exceed 1515
  bytes; a first segment restarts it. `rx/3` takes the time so a caller can
  expire a stalled reassembly (FluxNet hardening; no effect on the wire).
  """
  import Bitwise

  @pid_seg 0x08
  @max_field 256
  @max_total 1515

  @doc "The I-fields for a datagram `data` under PID `pid`: `[{pid, info}]`."
  @spec segment(binary(), byte()) :: [{byte(), binary()}]
  def segment(data, pid) when byte_size(data) <= @max_field, do: [{pid, data}]

  def segment(data, pid) do
    l = byte_size(data)
    n = div(l, 255) + 1
    first = div(l, n)
    <<head::binary-size(^first), rest::binary>> = data
    [{@pid_seg, <<0x80 ||| n - 1, pid>> <> head} | continuations(rest, n - 1)]
  end

  defp continuations(<<>>, 0), do: []

  defp continuations(rest, r) do
    k = div(byte_size(rest) + r - 1, r)
    <<chunk::binary-size(^k), more::binary>> = rest
    [{@pid_seg, <<r - 1 &&& 0x7F>> <> chunk} | continuations(more, r - 1)]
  end

  @type rx :: %{remaining: non_neg_integer() | nil, buf: binary(), at: integer() | nil}

  @doc "A fresh reassembly state."
  @spec new_rx() :: rx()
  def new_rx, do: %{remaining: nil, buf: <<>>, at: nil}

  @doc """
  Feed one PID `0x08` I-field. `{:done, inner_pid, datagram, state}` when the
  datagram is complete, `{:more, state}` otherwise, `{:drop, reason, state}`
  when a segment is out of sequence or the datagram too long.
  """
  @spec rx(rx(), binary(), integer()) ::
          {:done, byte(), binary(), rx()} | {:more, rx()} | {:drop, atom(), rx()}
  def rx(_st, <<b, rest::binary>>, now) when (b &&& 0x80) != 0 do
    complete(%{remaining: b &&& 0x7F, buf: rest, at: now})
  end

  def rx(%{remaining: r} = st, <<b, rest::binary>>, now) when is_integer(r) and r > 0 do
    if b == r - 1 do
      complete(%{st | remaining: b, buf: st.buf <> rest, at: now})
    else
      {:drop, :out_of_sequence, new_rx()}
    end
  end

  def rx(_st, _field, _now), do: {:drop, :unexpected, new_rx()}

  defp complete(%{buf: buf}) when byte_size(buf) > @max_total + 1,
    do: {:drop, :too_long, new_rx()}

  defp complete(%{remaining: 0, buf: <<pid, data::binary>>}), do: {:done, pid, data, new_rx()}
  defp complete(%{remaining: 0}), do: {:drop, :empty, new_rx()}
  defp complete(st), do: {:more, st}

  @doc "Is a reassembly in progress, started or last fed before `before`?"
  @spec stale?(rx(), integer()) :: boolean()
  def stale?(%{remaining: r, at: at}, before), do: is_integer(r) and r > 0 and at < before
end
