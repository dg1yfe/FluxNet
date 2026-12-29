defmodule FluxStation.Lines do
  @moduledoc """
  The station's ports and the TNC connections under them.

  Ports with the same serial device (after following symbolic links) or the same
  TCP host and port are the radios of one TNC: each needs its own `channel`, and
  they share one `FluxChannel.Line`. A port that cannot be used is left out with
  a warning, and the station runs with the rest:

    * a `channel` its transport or link CRC cannot express
      (`FluxCore.Config.channel_problem/3`);
    * the channel of an earlier port on the same line;
    * another type, line speed or KISS link CRC than the earlier ports there.

  Names are compared as the station starts. Two different names of a serial
  device that is not plugged in then, or two spellings of one TCP host
  (`localhost`, `127.0.0.1`), are not recognised as the same line.
  """
  alias FluxChannel.SerialPort
  alias FluxCore.AX25.Address
  alias FluxCore.Config

  @doc """
  `{config, lines, warnings}`: `config` without the ports that cannot be used
  (and the routes naming them); `lines`, the ports of each serial device or TCP
  connection that two or more share; `warnings` for what was left out.
  """
  @spec plan(Config.t()) :: {Config.t(), [[Config.Port.t()]], [String.t()]}
  def plan(%Config{} = config) do
    {by_line, kept, warnings} =
      config |> Config.ports() |> Enum.reduce({%{}, [], []}, &place/2)

    lines =
      for({_key, [_, _ | _] = ports} <- by_line, do: ports) |> Enum.sort_by(&hd(&1).id)

    case warnings do
      [] ->
        {config, lines, []}

      _ ->
        {config, lost} = keep(config, Enum.reverse(kept))
        {config, lines, Enum.reverse(warnings) ++ lost}
    end
  end

  defp place(port, {by_line, kept, warnings}) do
    key = key(port)

    why =
      Config.channel_problem(port.transport, port.kiss_crc, port.channel) ||
        clash(port, Map.get(by_line, key, []))

    cond do
      why ->
        {by_line, kept, ["[[port]] #{port.id}: #{why}; port skipped" | warnings]}

      key ->
        {Map.update(by_line, key, [port], &(&1 ++ [port])), [port | kept], warnings}

      true ->
        {by_line, [port | kept], warnings}
    end
  end

  # why `p` cannot join the ports already on its line
  defp clash(_p, []), do: nil

  defp clash(p, [first | _] = others) do
    shared = "#{where(p)} is shared with [[port]] #{first.id}"

    cond do
      p.transport != first.transport ->
        "#{shared}, which has type \"#{type(first)}\", not \"#{type(p)}\""

      p.transport != :tcp and p.speed != first.speed ->
        "#{shared}, which has speed #{first.speed}, not #{p.speed}"

      p.transport != :sixpack and p.kiss_crc != first.kiss_crc ->
        "#{shared}, which has crc \"#{first.kiss_crc}\", not \"#{p.kiss_crc}\""

      other = Enum.find(others, &(&1.channel == p.channel)) ->
        "channel #{p.channel} of #{where(p)} is already [[port]] #{other.id}'s " <>
          "(each radio of a TNC needs its own channel)"

      true ->
        nil
    end
  end

  defp type(%{transport: :sixpack}), do: "6pack"
  defp type(%{transport: t}), do: Atom.to_string(t)

  defp where(%{transport: :tcp} = p), do: "#{p.host}:#{p.port}"
  defp where(p), do: p.serial

  # what makes ports share a line; nil for a transport that cannot
  defp key(%{transport: t, serial: s}) when t in [:serial, :sixpack] and is_binary(s),
    do: {:serial, device(s)}

  defp key(%{transport: :tcp, host: host, port: port}),
    do: {:tcp, host |> to_string() |> String.downcase(), port}

  defp key(_), do: nil

  defp device(name) do
    path =
      case SerialPort.resolve(name) do
        {:ok, path} -> path
        {:error, _} -> name
      end

    # Windows takes COM names in any case, with or without the device prefix
    if path =~ ~r/^(\\\\\.\\)?com\d+$/i,
      do: path |> String.upcase() |> String.replace_prefix("\\\\.\\", ""),
      else: path
  end

  defp keep(config, ports) do
    ids = MapSet.new(ports, & &1.id)
    {routes, gone} = Enum.split_with(config.routes, &MapSet.member?(ids, &1.port))

    warnings =
      for r <- gone do
        call = Address.to_string(%Address{call: r.call, ssid: r.ssid || 0})
        "[[route]] to #{call}: its port #{r.port} is skipped; route skipped"
      end

    config = %{
      config
      | ports: ports,
        portless: ports == [],
        routes: routes,
        node_neighbors: Enum.flat_map(ports, & &1.neighbors)
    }

    {config, warnings}
  end
end
