defmodule FluxChannel.FlexApi.Protocol do
  @moduledoc """
  Wire codec for the FlexNet-API shim bridge (the `flux_flexapi` sidecar ⇄ this
  core gateway).

  Each message is length-prefixed: `<<len::little-32, body::binary>>`. A request
  body is `<<op, payload::binary>>`; a reply body is `<<status, payload::binary>>`
  with `status` 0 = ok, nonzero = error. The op numbers and payload shapes match
  the sidecar's `src/remote.rs`.
  """

  # Op numbers — keep in lockstep with the Rust sidecar (remote.rs `mod op`).
  @op_init 0x01
  @op_exit 0x02
  @op_connect 0x10
  @op_send 0x11
  @op_send_ui 0x12
  @op_poll_rx 0x13
  @op_ch_state 0x15
  @op_ch_active 0x16
  @op_monitor_set 0x17
  @op_monitor_poll 0x18

  @status_ok 0
  @status_error 1

  @doc "Split one framed message off the front of `buf`: `{:ok, body, rest}` or `:more`."
  @spec take_frame(binary()) :: {:ok, binary(), binary()} | :more
  def take_frame(<<len::little-32, body::binary-size(len), rest::binary>>), do: {:ok, body, rest}
  def take_frame(_), do: :more

  @doc "Frame a reply from a status (`:ok`/`:error` or 0/nonzero) and payload."
  @spec reply(:ok | :error | non_neg_integer(), binary()) :: binary()
  def reply(status, payload \\ <<>>) do
    body = <<status_byte(status), payload::binary>>
    <<byte_size(body)::little-32, body::binary>>
  end

  defp status_byte(:ok), do: @status_ok
  defp status_byte(:error), do: @status_error
  defp status_byte(n) when is_integer(n), do: n

  @doc """
  Decode a request body into a tagged op: `{:connect, path}`, `{:send, qso, data}`,
  `{:send_ui, path, pid, data}`, `{:poll_rx, qso}`, `{:ch_state, chan}`,
  `{:ch_active, chan}`, `{:monitor_set, on?}`, `:monitor_poll`, `:init`, `:exit`,
  or `{:unknown, op, payload}`.
  """
  @spec decode(binary()) :: term()
  def decode(<<@op_init, _::binary>>), do: :init
  def decode(<<@op_exit, _::binary>>), do: :exit
  def decode(<<@op_connect, payload::binary>>), do: {:connect, cstr(payload)}

  def decode(<<@op_send, qso::little-16, data::binary>>), do: {:send, qso, data}

  def decode(<<@op_send_ui, payload::binary>>) do
    {path, <<pid, data::binary>>} = split_cstr(payload)
    {:send_ui, path, pid, data}
  end

  def decode(<<@op_poll_rx, qso::little-16, _::binary>>), do: {:poll_rx, qso}
  def decode(<<@op_ch_state, chan, _::binary>>), do: {:ch_state, chan}
  def decode(<<@op_ch_active, chan, _::binary>>), do: {:ch_active, chan}
  def decode(<<@op_monitor_set, on, _::binary>>), do: {:monitor_set, on != 0}
  def decode(<<@op_monitor_poll, _::binary>>), do: :monitor_poll
  def decode(<<op, payload::binary>>), do: {:unknown, op, payload}

  @doc "Encode a u16 (little-endian) reply payload, e.g. a QSO number."
  def u16(n), do: <<n::little-16>>

  # Bytes up to (not including) the first NUL, as a String.
  defp cstr(bin) do
    {s, _} = split_cstr(bin)
    s
  end

  defp split_cstr(bin) do
    case :binary.split(bin, <<0>>) do
      [s, rest] -> {s, rest}
      [s] -> {s, <<>>}
    end
  end
end
