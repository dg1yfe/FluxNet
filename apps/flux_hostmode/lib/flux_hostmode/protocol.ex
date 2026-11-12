defmodule FluxHostmode.Protocol do
  @moduledoc """
  WA8DED host mode on the wire (pure).

  Host frame (host -> TNC): `channel, kind, count, payload[count + 1]`; kind 0
  is data, 1 a command. Response (TNC -> host): `channel, code, …`, the code
  alone determining the rest: 0 nothing more; 1, 2, 3, 4, 5 a text ending in
  0; 6 and 7 `count, payload[count + 1]` (binary). Frames are read strictly by
  length, with no timeout.
  """

  @doc "Take one host frame off `buf`: `{:frame, ch, kind, payload, rest}` or `:more`."
  def take(<<ch, kind, count, rest::binary>>) when byte_size(rest) >= count + 1 do
    <<payload::binary-size(^count + 1), rest::binary>> = rest
    {:frame, ch, kind, payload, rest}
  end

  def take(_buf), do: :more

  @doc "A response without payload (code 0)."
  def ok(ch), do: <<ch, 0>>

  @doc "A text response (codes 1-5)."
  def text(ch, code, text) when code in 1..5, do: <<ch, code>> <> text <> <<0>>

  @doc "A binary response (codes 6 and 7): 1-256 bytes."
  def bin(ch, code, data) when code in [6, 7] and byte_size(data) in 1..256,
    do: <<ch, code, byte_size(data) - 1>> <> data

  @doc "A byte as `INVALID COMMAND` shows it: control characters as `^X`."
  def show(c) when c < 0x20, do: <<?^, c + 0x40>>
  def show(0x7F), do: "^?"
  def show(c), do: <<c>>
end
