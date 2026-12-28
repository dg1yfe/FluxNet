defmodule FluxNode.Commands do
  @moduledoc """
  The node's user-facing command language (pure). Mirrors the FlexNet node's
  prefix-matched command set: the first whitespace token is upper-cased and
  matched as a prefix of a command name (so `C`, `CO`, `CONNECT` all connect).

  `parse/1` returns an action; the render helpers produce the reply text. Kept
  pure so it is exhaustively unit-testable; `FluxNode.Session` wires it to a live
  link, the router, MHeard and the users list.
  """
  alias FluxCore.AX25.Address
  alias FluxCore.L3.Route
  alias FluxCore.StaticRoute

  @commands [
    {"CONNECT", :connect},
    {"FIND", :find},
    {"NODES", :nodes},
    {"DESTINATIONS", :nodes},
    {"USERS", :users},
    {"MHEARD", :mheard},
    {"INFO", :info},
    {"HELP", :help},
    {"BYE", :bye},
    {"QUIT", :bye}
  ]

  @type action ::
          :ignore
          | :convers
          | :info
          | :nodes
          | :users
          | :mheard
          | :help
          | :bye
          | {:connect, String.t()}
          | {:find, String.t()}
          | {:error, String.t()}

  @doc "Parse one input line into an action."
  @spec parse(binary()) :: action()
  def parse(line), do: parse(line, false)

  @doc "With conversation channels enabled, a bare connect requests a channel."
  @spec parse(binary(), boolean()) :: action()
  def parse(line, convers?) do
    case line |> to_string() |> String.trim() |> String.split(~r/\s+/, parts: 2) do
      [""] -> :ignore
      ["?"] -> :help
      [word] -> build(word, "", convers?)
      [word, rest] -> build(word, String.trim(rest), convers?)
    end
  end

  defp build(word, rest, convers?) do
    key = String.upcase(word)
    action = if convers? and String.starts_with?("CONVERS", key), do: :connect, else: match(key)

    case action do
      :connect when convers? and rest == "" -> :convers
      :connect -> if rest == "", do: {:error, "connect to?"}, else: {:connect, rest}
      :find -> if rest == "", do: {:error, "find what?"}, else: {:find, rest}
      nil -> {:error, "invalid command (try HELP)"}
      action -> action
    end
  end

  defp match(""), do: nil

  defp match(key) do
    Enum.find_value(@commands, fn {name, action} ->
      if String.starts_with?(name, key), do: action
    end)
  end

  @doc """
  The arguments of `CONNECT`: `<call>` or `<call> via <digi> [<digi> …]`
  (`v` will do, digipeaters separated by spaces or commas). Returns normalised
  calls. Other words after the target are ignored.
  """
  @spec connect_args(String.t()) :: {:ok, String.t(), [String.t()]} | {:error, String.t()}
  def connect_args(rest) do
    case rest |> String.upcase() |> String.split(~r/[\s,]+/, trim: true) do
      [] -> {:error, "connect to?"}
      [call, v | digis] when v in ["V", "VIA"] -> checked(call, digis)
      [call | _] -> checked(call, [])
    end
  end

  @doc "The argument of `FIND`: its first word, a callsign (returned normalised)."
  @spec find_args(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def find_args(rest) do
    case String.split(rest, ~r/[\s,]+/, trim: true) do
      [] -> {:error, "find what?"}
      [call | _] -> with {:ok, call, []} <- checked(call, []), do: {:ok, call}
    end
  end

  defp checked(call, digis) do
    case Enum.reject([call | digis], &StaticRoute.call?/1) do
      [] -> {:ok, norm(call), Enum.map(digis, &norm/1)}
      [bad | _] -> {:error, "invalid callsign #{bad}"}
    end
  end

  defp norm(call), do: call |> Address.parse() |> Address.to_string()

  # ---- renderers --------------------------------------------------------------
  @doc "Help text."
  def help(convers? \\ false) do
    convers = if convers?, do: "  C / CONVERS       enter a conversation channel\n", else: ""

    """
    Commands (abbreviations ok):
      C(onnect) <call>   connect to a station (routed)
      C <call> via <digi> [<digi>...]   ... through digipeaters
    #{convers}  F(ind) <call>      locate a station (route, else flood a search)
      N(odes)            known destinations
      U(sers)            connected users
      MH(eard)           stations heard
      I(nfo)             node information
      H(elp) / ?         this text
      B(ye)              disconnect
    """
  end

  @doc "Render a `FIND` result from the listener's search."
  def find_result({:found, dest, :local}), do: "*** #{dest} found here\r"
  def find_result({:found, dest, next_hop}), do: "*** #{dest} found via #{next_hop}\r"

  def find_result({:searching, dest, n}),
    do: "*** searching for #{dest} (#{n} neighbour#{if n == 1, do: "", else: "s"})\r"

  def find_result({:no_route, dest}), do: "*** no route to #{dest}\r"
  def find_result({:invalid, dest}), do: "*** invalid callsign #{dest}\r"

  @doc "Node info block."
  def info(node_call, ssid_lo, ssid_hi, uptime_s) do
    "FluxNet node #{node_call}  SSIDs: #{ssid_lo}-#{ssid_hi}\r" <>
      "uptime: #{format_uptime(uptime_s)}\r"
  end

  @doc "Destinations from the route table (`[%Route{}]`) and the static routes."
  def nodes(routes, static \\ [])
  def nodes([], []), do: "no destinations\r"

  def nodes(routes, static) do
    learned =
      Enum.map(routes, fn %Route{} = r -> "  #{r.dest} via #{via(r.next_hop)} (#{r.cost})" end)

    "Destinations:\r" <> Enum.join(Enum.map(static, &static_line/1) ++ learned, "\r") <> "\r"
  end

  defp static_line(%StaticRoute{} = r) do
    dest = if r.ssid == nil, do: r.call, else: "#{r.call}-#{r.ssid}"
    via = if r.via == [], do: "", else: " via #{Enum.join(r.via, " ")}"
    "  #{dest} port #{r.port}#{via} (static)"
  end

  @doc "Connected users (`[{call, _}]`)."
  def users([]), do: "no users\r"

  def users(list),
    do: "Users:\r" <> Enum.map_join(list, "\r", fn {call, _} -> "  #{call}" end) <> "\r"

  @doc "Heard stations (`[{call, count, _last}]`)."
  def mheard([]), do: "nothing heard\r"

  def mheard(list) do
    "Heard:\r" <> Enum.map_join(list, "\r", fn {call, n, _} -> "  #{call} (#{n})" end) <> "\r"
  end

  defp via(:local), do: "local"
  defp via(next_hop), do: next_hop

  defp format_uptime(s) do
    "#{div(s, 86_400)}d #{rem(div(s, 3600), 24)}h #{rem(div(s, 60), 60)}m"
  end
end
