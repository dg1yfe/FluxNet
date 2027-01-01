defmodule FluxCore.L3.Protocol.FlexNet do
  @moduledoc """
  Helpers for the original FluxNet route-list mode, selected on stations
  without port SSIDs. The simple list codec and legacy control names below
  represent only part of the neighbour protocol. In a negotiated exchange,
  type 4 is a cost ceiling and turn controls are suffixes of type 3 frames.

  ## Route entry (inside a `3` message)
  Fixed 8-byte head + ASCII-decimal cost + one space separator:

      <6-byte callsign, space-padded><0x30|ssid><0x30|maxssid><decimal cost>" "

  `maxssid` lets one entry cover an SSID range; when encoding a single route we set
  `maxssid = ssid`. Route selection and metrics are handled by the router.

  ## On-demand search (`FIND`)
  `find_frame/3` builds an unpolled UI with the searched station as destination
  and the 14 bytes `FlexNet-Search` as information. In port-SSID mode the node
  sets P, includes the requesting user in the path and processes returning DM
  frames. A result can then be printed on the user's existing connection.
  """
  import Bitwise
  alias FluxCore.AX25.{Address, Frame}

  @pid 0xCE
  @find_pid 0xF0
  @find_marker "FlexNet-Search"
  @cr "\r"

  @doc "Inter-node routing PID (I-frames carrying `0/1/2/3/4` messages)."
  def pid, do: @pid
  @doc "PID for the on-demand `FIND` UI flood."
  def find_pid, do: @find_pid
  @doc "The `FIND` info marker."
  def find_marker, do: @find_marker

  # ---- drop-in interface (matches FluxCore.L3.Protocol) ------------------------
  @doc "Encode an advertisement (`[{dest, cost}]`) as one `3` routing-table message."
  @spec encode_advert([{String.t(), non_neg_integer()}]) :: binary()
  def encode_advert([]), do: ""
  def encode_advert(routes), do: "3" <> Enum.map_join(routes, &entry_from_route/1)

  @doc "Extract `[{dest, cost}]` from a `3` message (empty for any other message)."
  @spec decode_advert(binary()) :: [{String.t(), non_neg_integer()}]
  def decode_advert(bin) do
    case decode(bin) do
      {:routes, entries} -> Enum.map(entries, fn {dest, _max, cost} -> {dest, cost} end)
      _ -> []
    end
  end

  # ---- message builders --------------------------------------------------------
  @doc "A route entry: `dest` (`\"CALL-SSID\"`), `maxssid`, `cost`."
  @spec entry(String.t(), 0..15, non_neg_integer()) :: binary()
  def entry(dest, maxssid, cost) do
    a = Address.parse(dest)

    String.pad_trailing(a.call, 6) <>
      <<0x30 ||| (a.ssid &&& 0x0F), 0x30 ||| (maxssid &&& 0x0F)>> <>
      Integer.to_string(cost) <> " "
  end

  @doc ~S(Hello/ident message `"0" <ssid> "  " <flags> CR`.)
  def hello(ssid, flags), do: <<?0, 0x30 ||| (ssid &&& 0x0F), ?\s, ?\s, flags>> <> @cr
  @doc ~S(Single-metric message `"1" <cost> CR`.)
  def metric(cost), do: "1" <> Integer.to_string(cost) <> @cr
  @doc "Keepalive/ack message."
  def keepalive, do: "2"
  @doc ~S(Poll-window message `"4" <window> <flag> CR`.)
  def poll_window(window, flag), do: "4" <> Integer.to_string(window) <> <<flag>> <> @cr
  @doc "Full-sync terminator `\"3-\" CR`."
  def full_sync_end, do: "3-" <> @cr
  @doc "A single-char full-sync flow-control token (`-` `+` `:` `;`)."
  def flow(char) when char in [?-, ?+, ?:, ?;], do: <<char>>

  # ---- decode ------------------------------------------------------------------
  @doc """
  Decode one message. Returns one of `{:hello, ssid, flags}` | `{:metric, cost}`
  | `:keepalive` | `{:routes, [{dest, maxssid, cost}]}` | `:full_sync_end` |
  `{:poll_window, window, flag}` | `{:flow, <<char>>}` | `{:relay, kind, rest}` |
  `:unknown`.
  """
  @spec decode(binary()) :: term()
  def decode(<<?3, ?-, _::binary>>), do: :full_sync_end
  def decode(<<?3, rest::binary>>), do: {:routes, parse_entries(strip_cr(rest), [])}
  def decode(<<?0, _::binary>> = bin), do: greeting(bin)

  def decode(<<?1, rest::binary>>) do
    case take_int(rest) do
      {"", _} -> :unknown
      {digits, _} -> {:metric, String.to_integer(digits)}
    end
  end

  def decode(<<?2, _::binary>>), do: :keepalive

  def decode(<<?4, rest::binary>>) do
    case take_int(rest) do
      {"", _} -> :unknown
      # without the flag character
      {digits, <<?\r, _::binary>>} -> {:poll_window, String.to_integer(digits), ?\s}
      {digits, <<flag, ?\r, _::binary>>} -> {:poll_window, String.to_integer(digits), flag}
      _ -> :unknown
    end
  end

  def decode(<<c, _::binary>>) when c in [?-, ?+, ?:, ?;], do: {:flow, <<c>>}
  def decode(<<c, rest::binary>>) when c in [?6, ?7], do: {:relay, c, rest}
  def decode(_), do: :unknown

  @doc """
  Decode a greeting: `"0"`, `0x30 + highest SSID`, any further bytes, CR. The
  fifth byte names capabilities, unless it is that closing CR. A greeting of
  five bytes or fewer therefore names none (`nil`); its third and fourth byte are
  software id and version. Returns `{:hello, ssid, flags | nil}` or `:unknown`.
  """
  @spec greeting(binary()) :: {:hello, 0..15, byte() | nil} | :unknown
  # the six-byte form with two spaces, whatever follows it
  def greeting(<<?0, high, ?\s, ?\s, flags, _::binary>>)
      when high in 0x30..0x3F and flags != ?\r,
      do: {:hello, high - 0x30, flags}

  def greeting(<<?0, high, rest::binary>>) when high in 0x30..0x3F and rest != "" do
    if :binary.last(rest) == ?\r,
      do: {:hello, high - 0x30, capability_byte(rest)},
      else: :unknown
  end

  def greeting(_), do: :unknown

  # `rest` starts at the third byte and ends with the closing CR
  defp capability_byte(<<_id, _version, flags, _, _::binary>>) when flags != ?\r, do: flags
  defp capability_byte(_), do: nil

  @doc "True if `info` is a `FlexNet-Search` frame (first 10 bytes, as the legacy gate)."
  @spec find?(binary()) :: boolean()
  def find?(info) when is_binary(info) do
    byte_size(info) >= 10 and binary_part(info, 0, 10) == binary_part(@find_marker, 0, 10)
  end

  def find?(_), do: false

  @doc """
  Build a `FIND` UI frame searching for `searched` (`"CALL-SSID"`), from `own`,
  flooded via `path` (digipeater callsigns). The searched call is the frame's
  **destination**; the info is the bare `FlexNet-Search` marker.
  """
  @spec find_frame(String.t(), String.t(), [String.t()]) :: Frame.t()
  def find_frame(searched, own, path \\ []) do
    %{
      Frame.ui(@find_marker, @find_pid)
      | dest: Address.parse(searched),
        src: Address.parse(own),
        digis: Enum.map(path, &Address.parse/1)
    }
  end

  @doc """
  If `frame` is a `FlexNet-Search` UI frame (PID `0xF0`, marker info), return
  `{:ok, searched_call}` (its destination); otherwise `:error`.
  """
  @spec find_target(Frame.t()) :: {:ok, String.t()} | :error
  def find_target(%Frame{type: :ui, pid: @find_pid, info: info, dest: %Address{} = dest}) do
    if find?(info), do: {:ok, Address.to_string(dest)}, else: :error
  end

  def find_target(_), do: :error

  # ---- internals ---------------------------------------------------------------
  defp entry_from_route({dest, cost}) do
    ssid = Address.parse(dest).ssid
    entry(dest, ssid, cost)
  end

  defp entry_from_route({dest, max_ssid, cost}), do: entry(dest, max_ssid, cost)

  # Parse space-separated route entries: 6 call + ssid + maxssid + ASCII cost + " ".
  defp parse_entries(<<call::binary-6, ssidb, maxb, rest::binary>>, acc)
       when ssidb >= 0x30 and maxb >= 0x30 do
    case take_int(rest) do
      {"", _} ->
        Enum.reverse(acc)

      {digits, rest2} ->
        name = String.trim_trailing(call)
        dest = Address.to_string(%Address{call: name, ssid: ssidb &&& 0x0F})
        entry = {dest, maxb &&& 0x0F, String.to_integer(digits)}

        # an entry that names no callsign is left out
        acc =
          if Address.valid?(name) and not String.contains?(name, "-"),
            do: [entry | acc],
            else: acc

        parse_entries(skip_space(rest2), acc)
    end
  end

  defp parse_entries(_, acc), do: Enum.reverse(acc)

  defp take_int(bin), do: take_int(bin, "")

  defp take_int(<<d, rest::binary>>, acc) when d >= ?0 and d <= ?9,
    do: take_int(rest, acc <> <<d>>)

  defp take_int(rest, acc), do: {acc, rest}

  defp skip_space(<<?\s, rest::binary>>), do: rest
  defp skip_space(rest), do: rest

  defp strip_cr(bin), do: String.trim_trailing(bin, @cr)
end
