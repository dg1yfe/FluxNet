defmodule FluxHostmode.Monitor do
  @moduledoc """
  Monitor headers (codes 4 and 5) and the `M` filter.

      "fm " SRC " to " DST [" via" (" " DIGI ["*"])…] " ctl " CTL [" pid " HH] [" [DAMA]"] [" - " STAMP]

  CTL is `I` + N(R) + N(S), `RR`/`RNR`/`REJ` + N(R), `UI`/`DM`/`SABM`/`DISC`/`UA`,
  `FRMR` + its info as hex, or `?` + the control byte in hex + `H`, followed
  by the P/F flag: set `+` (v2 command), `-` (v2 response), `!` (v1); clear
  `^` (v2 command), `v` (v2 response), nothing (v1). v2 = the destination and
  source C bits differ. The `*` marks the last digipeater that has repeated.
  ` [DAMA]` is shown for a DAMA-marked frame (bit `0x20` of the source SSID
  octet clear).
  """
  alias FluxCore.AX25.{Address, Frame}

  @doc "The header text of `f`; `stamp` is appended as ` - stamp` when given."
  def header(%Frame{} = f, stamp \\ nil) do
    "fm " <>
      call(f.src) <>
      " to " <>
      call(f.dest) <>
      via(f.digis) <>
      " ctl " <>
      ctl(f) <>
      flag(f) <>
      pid(f) <> if(f.dama, do: " [DAMA]", else: "") <> if(stamp, do: " - " <> stamp, else: "")
  end

  @doc "A call as host mode shows it: `CALL` or `CALL-n`, control characters as `^X`."
  def call(%Address{call: c, ssid: s}) do
    text = c |> String.trim_trailing() |> :binary.bin_to_list() |> Enum.map_join(&printable/1)
    if s == 0, do: text, else: "#{text}-#{s}"
  end

  defp printable(c) when c < 0x20, do: <<?^, c + 0x40>>
  defp printable(c), do: <<c>>

  defp via([]), do: ""

  defp via(digis) do
    last = digis |> Enum.with_index() |> Enum.filter(fn {d, _} -> Address.repeated?(d) end)
    star = if last == [], do: -1, else: last |> List.last() |> elem(1)

    " via" <>
      (digis
       |> Enum.with_index()
       |> Enum.map_join(fn {d, i} -> " " <> call(d) <> if(i == star, do: "*", else: "") end))
  end

  defp ctl(%Frame{type: :i, nr: nr, ns: ns}), do: "I#{nr}#{ns}"
  defp ctl(%Frame{type: :rr, nr: nr}), do: "RR#{nr}"
  defp ctl(%Frame{type: :rnr, nr: nr}), do: "RNR#{nr}"
  defp ctl(%Frame{type: :rej, nr: nr}), do: "REJ#{nr}"

  defp ctl(%Frame{type: t}) when t in [:ui, :dm, :sabm, :disc, :ua],
    do: t |> to_string() |> String.upcase()

  defp ctl(%Frame{type: :frmr, info: info}), do: "FRMR" <> Base.encode16(info)
  defp ctl(%Frame{ctrl: c}) when is_integer(c), do: "?" <> Base.encode16(<<c>>) <> "H"
  defp ctl(_), do: "?"

  defp flag(%Frame{command: d, src_c: s, pf: pf}) do
    v2? = s != nil and d != s

    case {pf, v2?, d} do
      {true, true, true} -> "+"
      {true, true, false} -> "-"
      {true, false, _} -> "!"
      {false, true, true} -> "^"
      {false, true, false} -> "v"
      {false, false, _} -> ""
    end
  end

  defp pid(%Frame{type: t, pid: p}) when t in [:i, :ui], do: " pid " <> Base.encode16(<<p>>)
  defp pid(_), do: ""

  @doc "Code 5 (info follows) or 4: I and UI frames with at least one info byte."
  def code(%Frame{type: t, info: info}) when t in [:i, :ui] and byte_size(info) > 0, do: 5
  def code(_), do: 4

  @doc """
  Does `f` pass the filter `%{kinds, calls_mode, calls}`: kinds a set of
  `:i`, `:u` (UI), `:s` (S frames and the other U frames); calls_mode `:+`
  (only these calls) or `:-` (not these), calls compared without SSID.
  """
  def pass?(%Frame{} = f, %{kinds: kinds, calls_mode: mode, calls: calls}) do
    kind =
      case f.type do
        :i -> :i
        :ui -> :u
        _ -> :s
      end

    MapSet.member?(kinds, kind) and calls_ok?(f, mode, calls)
  end

  defp calls_ok?(_f, nil, _), do: true
  defp calls_ok?(_f, _mode, []), do: true

  defp calls_ok?(f, mode, calls) do
    hit = Enum.any?([f.src, f.dest], &(String.trim(&1.call) in calls))
    if mode == :+, do: hit, else: not hit
  end
end
