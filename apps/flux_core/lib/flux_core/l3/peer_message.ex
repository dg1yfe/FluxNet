defmodule FluxCore.L3.PeerMessage do
  @moduledoc "Messages carried by an ordinary connected routing peer (PID 0xCE)."
  alias FluxCore.AX25.Address
  alias FluxCore.L3.Protocol.FlexNet

  def hello(high, flags), do: FlexNet.hello(high, flags)
  def metric(mean), do: FlexNet.metric(mean)
  def ping, do: "2" <> String.duplicate(" ", 199) <> "\r"
  def ceiling(value, flag), do: FlexNet.poll_window(value, flag)

  def routes(entries, suffix \\ nil) do
    "3" <>
      Enum.map_join(entries, fn {dest, hi, cost} -> FlexNet.entry(dest, hi, cost) end) <>
      if(suffix, do: <<suffix, ?\r>>, else: "\r")
  end

  @doc "Divide a route scan into intact records; flush after the buffer exceeds 202 bytes."
  def batches(entries) do
    {batches, current, _size} =
      Enum.reduce(entries, {[], [], 1}, fn {dest, hi, cost} = entry, {batches, current, size} ->
        n = byte_size(FlexNet.entry(dest, hi, cost))

        if size > 202 do
          {[Enum.reverse(current) | batches], [entry], 1 + n}
        else
          {batches, [entry | current], size + n}
        end
      end)

    Enum.reverse(if current == [], do: batches, else: [Enum.reverse(current) | batches])
  end

  @doc """
  Decode one message: `{:hello, ssid, flags | nil}` (see
  `FluxCore.L3.Protocol.FlexNet.greeting/1`), `:ping`, `{:metric, ticks}`,
  `{:ceiling, value, refresh?}`, `{:routes, entries, suffix}` or `:unknown`.
  """
  def decode(<<?0, _::binary>> = bytes), do: FlexNet.greeting(bytes)
  def decode(<<?2, _::binary>>), do: :ping

  def decode(<<?1, rest::binary>>) do
    case decimal(rest) do
      {value, <<?\r>>} -> {:metric, value}
      _ -> :unknown
    end
  end

  def decode(<<?4, rest::binary>>) do
    case decimal(rest) do
      # the flag character may be left out
      {value, <<?\r>>} -> {:ceiling, value, false}
      {value, <<flag, ?\r>>} when flag in [?\s, ?!] -> {:ceiling, value, flag == ?!}
      _ -> :unknown
    end
  end

  def decode(<<?3, rest::binary>>), do: decode_routes(rest, [])
  def decode(_), do: :unknown

  @doc """
  Is `bytes` exactly a link time report or a probe? Some nodes send these two
  with PID F0.
  """
  def link_time?(<<?1, _::binary>> = bytes), do: match?({:metric, _}, decode(bytes))
  def link_time?(<<?2, rest::binary>>), do: Regex.match?(~r/\A *\r?\z/, rest)
  def link_time?(_), do: false

  defp decode_routes(<<?\r>>, acc), do: {:routes, Enum.reverse(acc), nil}

  defp decode_routes(<<suffix, ?\r>>, acc) when suffix in [?+, ?-, ?:, ?;],
    do: {:routes, Enum.reverse(acc), suffix}

  defp decode_routes(<<padded::binary-6, low, high, rest::binary>>, acc) do
    case decimal(rest) do
      {cost, <<?\s, tail::binary>>} ->
        call = String.trim_trailing(padded, " ")

        entries =
          if low in 0x30..0x3F and high in low..0x3F and String.valid?(call) and
               Address.valid?(call) and
               call == String.upcase(call) and not String.contains?(call, "-") do
            dest = Address.to_string(%Address{call: call, ssid: low - 0x30})
            [{dest, high - 0x30, cost} | acc]
          else
            acc
          end

        decode_routes(tail, entries)

      _ ->
        :unknown
    end
  end

  defp decode_routes(_, _), do: :unknown

  defp decimal(<<digit, _::binary>> = bytes) when digit in ?0..?9 do
    case Integer.parse(bytes) do
      {n, rest} when n >= 0 -> {n, rest}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp decimal(_), do: :error
end
