defmodule FluxCore.L3.PeerMessage do
  @moduledoc "Messages carried by an ordinary connected routing peer (PID 0xCE)."
  alias FluxCore.AX25.Address
  alias FluxCore.L3.Protocol.FlexNet

  # the longest link time, the largest route cost (anything above withdraws)
  @max_link_time 4095
  @max_cost 10_000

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
  A route list with entries that cannot be read is
  `{:routes, entries, suffix, :damaged}`, with the entries that can.

  Numbers are cut off at the protocol's range: a link time at #{@max_link_time}
  ticks, a cost limit at #{@max_cost}, a route cost at one above that, which
  withdraws the route.
  """
  def decode(<<?0, _::binary>> = bytes), do: FlexNet.greeting(bytes)
  def decode(<<?2, _::binary>>), do: :ping

  def decode(<<?1, rest::binary>>) do
    case decimal(rest, @max_link_time) do
      {value, <<?\r>>} -> {:metric, value}
      _ -> :unknown
    end
  end

  def decode(<<?4, rest::binary>>) do
    case decimal(rest, @max_cost) do
      # the flag character may be left out
      {value, <<?\r>>} -> {:ceiling, value, false}
      {value, <<flag, ?\r>>} when flag in [?\s, ?!] -> {:ceiling, value, flag == ?!}
      _ -> :unknown
    end
  end

  def decode(<<?3, rest::binary>>) do
    size = byte_size(rest) - 1

    case rest do
      <<body::binary-size(^size), ?\r>> -> decode_routes(body)
      _ -> :unknown
    end
  end

  def decode(_), do: :unknown

  @doc """
  Is `bytes` the route list of a FluxNet node without port SSIDs: one or more
  entries, each closed by its space, and no CR? No such node greets.
  """
  def plain_list?(<<?3, list::binary>>) when list != "",
    do:
      binary_part(list, byte_size(list) - 1, 1) == " " and
        match?({_, false}, entries(list, [], false))

  def plain_list?(_), do: false

  @doc """
  Is `bytes` exactly a link time report or a probe? Some nodes send these two
  with PID F0.
  """
  def link_time?(<<?1, _::binary>> = bytes), do: match?({:metric, _}, decode(bytes))
  def link_time?(<<?2, rest::binary>>), do: Regex.match?(~r/\A *\r?\z/, rest)
  def link_time?(_), do: false

  # `body` is a route list without its "3" and CR
  defp decode_routes(body) do
    size = byte_size(body) - 1

    {list, suffix} =
      case body do
        <<list::binary-size(^size), suffix>> when suffix in [?+, ?-, ?:, ?;] -> {list, suffix}
        _ -> {body, nil}
      end

    case entries(list, [], false) do
      {entries, false} -> {:routes, entries, suffix}
      {entries, true} -> {:routes, entries, suffix, :damaged}
    end
  end

  defp entries(<<>>, acc, damaged?), do: {Enum.reverse(acc), damaged?}

  defp entries(bytes, acc, damaged?) do
    case entry(bytes) do
      {:ok, entry, rest} -> entries(rest, [entry | acc], damaged?)
      # go on after the next space: every entry ends with one
      :error -> entries(after_space(bytes), acc, true)
    end
  end

  defp entry(<<padded::binary-6, low, high, rest::binary>>)
       when low in 0x30..0x3F and high >= low and high <= 0x3F do
    call = String.trim_trailing(padded, " ")

    with {cost, <<?\s, tail::binary>>} <- decimal(rest, @max_cost + 1),
         true <- call?(call) do
      dest = Address.to_string(%Address{call: call, ssid: low - 0x30})
      {:ok, {dest, high - 0x30, cost}, tail}
    else
      _ -> :error
    end
  end

  defp entry(_), do: :error

  defp call?(call) do
    String.valid?(call) and Address.valid?(call) and call == String.upcase(call) and
      not String.contains?(call, "-")
  end

  defp after_space(bytes) do
    case :binary.split(bytes, " ") do
      [_, rest] -> rest
      [_] -> <<>>
    end
  end

  # a decimal number, counting no further than `max` however many digits it has
  defp decimal(<<digit, rest::binary>>, max) when digit in ?0..?9,
    do: digits(rest, min(digit - ?0, max), max)

  defp decimal(_, _), do: :error

  defp digits(<<digit, rest::binary>>, n, max) when digit in ?0..?9,
    do: digits(rest, min(n * 10 + digit - ?0, max), max)

  defp digits(rest, n, _max), do: {n, rest}
end
