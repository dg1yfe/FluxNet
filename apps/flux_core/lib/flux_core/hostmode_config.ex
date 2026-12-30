defmodule FluxCore.HostmodeConfig do
  @moduledoc """
  `[[hostmode]]`: WA8DED host mode (`JHOST1`) for TNC terminal programs, one
  entry per FluxNet port it serves.

      [[hostmode]]
      port     = 0                   # the FluxNet port (its id)
      tcp      = 8100                # TCP on 127.0.0.1:8100; or "0.0.0.0:8100"
      pty      = "~/.fluxnet/tnc0"   # macOS/Linux: a pseudo-tty under this path
      channels = 10                  # host channels 1..n (TNT: tnc_channels)
      mycall   = "N0CALL-2"          # the own call (default: the station's)

  An entry needs `tcp`, `pty` or both; entries with neither are dropped with a
  warning, as is one whose `mycall` is not a callsign. `channels` is 1..254.
  """
  defstruct port: 0, tcp: nil, pty: nil, channels: 10, mycall: nil, warnings: []

  @type t :: %__MODULE__{
          port: non_neg_integer(),
          tcp: {:inet.ip_address(), :inet.port_number()} | nil,
          pty: String.t() | nil,
          channels: pos_integer(),
          mycall: String.t() | nil,
          warnings: [String.t()]
        }

  @doc "Parse the `hostmode` array; the result keeps only usable entries."
  @spec parse(term(), String.t() | nil) :: [t()]
  def parse(list, default_call) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {m, i} -> entry(m, i, default_call) end)
  end

  def parse(_other, _default_call), do: []

  defp entry(m, i, default_call) when is_map(m) do
    {tcp, w1} = tcp(Map.get(m, "tcp"))
    {chans, w2} = channels(Map.get(m, "channels", 10))
    pty = if is_binary(m["pty"]) and m["pty"] != "", do: m["pty"]
    port = if is_integer(m["port"]) and m["port"] >= 0, do: m["port"], else: 0
    given = m["mycall"]
    call = if given in [nil, ""], do: default_call, else: FluxCore.Config.Checks.call(given)
    warnings = Enum.map(w1 ++ w2, &"[[hostmode]] #{i}: #{&1}")

    skip =
      cond do
        tcp == nil and pty == nil -> "neither tcp nor pty given"
        given not in [nil, ""] and call == nil -> "mycall = #{inspect(given)} is not a callsign"
        true -> nil
      end

    if skip do
      [%__MODULE__{port: port, warnings: warnings ++ ["[[hostmode]] #{i}: #{skip}; skipped"]}]
    else
      [
        %__MODULE__{
          port: port,
          tcp: tcp,
          pty: pty,
          channels: chans,
          mycall: call,
          warnings: warnings
        }
      ]
    end
  end

  defp entry(_m, i, _), do: [%__MODULE__{warnings: ["[[hostmode]] #{i}: not a table; skipped"]}]

  @doc "Is the entry usable (has a transport)?"
  def usable?(%__MODULE__{tcp: nil, pty: nil}), do: false
  def usable?(%__MODULE__{}), do: true

  defp tcp(nil), do: {nil, []}
  defp tcp(p) when is_integer(p) and p in 1..65_535, do: {{{127, 0, 0, 1}, p}, []}

  defp tcp(s) when is_binary(s) do
    with [host, p] <- String.split(s, ":", parts: 2) |> pad(),
         {port, ""} when port in 1..65_535 <- Integer.parse(p),
         {:ok, ip} <- :inet.parse_address(String.to_charlist(host)) do
      {{ip, port}, []}
    else
      _ -> {nil, ["tcp #{inspect(s)} is not PORT or ADDRESS:PORT"]}
    end
  end

  defp tcp(other), do: {nil, ["tcp #{inspect(other)} is not PORT or ADDRESS:PORT"]}

  defp pad([p]), do: ["127.0.0.1", p]
  defp pad(parts), do: parts

  defp channels(n) when is_integer(n) and n in 1..254, do: {n, []}
  defp channels(n), do: {10, ["channels #{inspect(n)} is not 1..254; using 10"]}
end
