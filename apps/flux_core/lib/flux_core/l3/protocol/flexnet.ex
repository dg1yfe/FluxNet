defmodule FluxCore.L3.Protocol.FlexNet do
  @moduledoc """
  **Bit-exact wire-compatible** encoder/decoder for the legacy FlexNet inter-node
  routing protocol, so a `FluxCore.L3` router can exchange routes with real FlexNet
  nodes on the air. Drop-in for `FluxCore.L3.Protocol` (same `encode_advert/1` +
  `decode_advert/1`), selectable via `FluxCore.L3.Neighbor`'s `:protocol` option.

  This re-expresses the **on-air interoperability format** only (the bytes two
  nodes must exchange to interoperate) — no proprietary internals (FD-6).

  ## Transport
  A connected-mode AX.25 QSO per neighbour, I-frames with PID **`0xCE`** (`pid/0`).
  Each message is line-oriented **ASCII**: a leading command digit, fields, and
  (mostly) a trailing `CR` (`0x0D`).

  ## Messages
    * `0` — hello/ident: `"0" <ssid> "  " <flags> CR` (own SSID char, two spaces,
      capability-flags char)
    * `1` — single metric for the peer itself: `"1" <decimal cost> CR`
    * `2` — keepalive / ack: `"2"`
    * `3` — routing-table dump: `"3"` followed by route entries; a lone `"3-" CR`
      brackets a full sync
    * `4` — poll-window advertisement: `"4" <decimal window> <flag char> CR`
    * `-` `+` `:` `;` — single-char full-sync flow control (`+` = expect full dump)

  ## Route entry (inside a `3` message)
  Fixed 8-byte head + ASCII-decimal cost + one space separator:

      <6-byte callsign, space-padded><0x30|ssid><0x30|maxssid><decimal cost>" "

  `maxssid` lets one entry cover an SSID range; when encoding a single route we set
  `maxssid = ssid`. Cost is an additive metric in **100 ms units** (per hop:
  `link_base + 1 + downstream_cost`); the receiver applies split-horizon (skip
  entries for its own callsign) — done by the caller, not this pure codec.

  ## On-demand search (`FIND`)
  A `UI` frame (control `0x03`, PID **`0xF0`**, `find_pid/0`) whose **info is the
  bare 14-byte marker `"FlexNet-Search"`** (`find_marker/0`) — nothing appended.
  **The searched callsign rides in the AX.25 DEST address**; SRC is the searching
  node, and the digipeater path is the flood neighbour(s). Build one with
  `find_frame/3`; recover the searched call from a received frame with
  `find_target/1` (receivers gate on the first 10 marker bytes, `find?/1`). A hit
  is answered as connected-mode *text* (`*** <dest> found via <via>`) on the
  matched session — there is **no on-air reply frame**, so nothing to encode here.
  (Compatible with the behaviour of FlexNet's `flxnod32.dll` node.)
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
  def decode(<<?0, ssid, ?\s, ?\s, flags, ?\r, _::binary>>), do: {:hello, ssid &&& 0x0F, flags}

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
      {digits, <<flag, ?\r, _::binary>>} -> {:poll_window, String.to_integer(digits), flag}
      _ -> :unknown
    end
  end

  def decode(<<c, _::binary>>) when c in [?-, ?+, ?:, ?;], do: {:flow, <<c>>}
  def decode(<<c, rest::binary>>) when c in [?6, ?7], do: {:relay, c, rest}
  def decode(_), do: :unknown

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
