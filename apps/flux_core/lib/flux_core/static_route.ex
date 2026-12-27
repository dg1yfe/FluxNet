defmodule FluxCore.StaticRoute do
  @moduledoc """
  The `[[route]]` entries of `station.toml`: destinations reached on a port the
  sysop names, optionally through digipeaters. They win over learned routes and
  stay local (never advertised to routing neighbours).

      [[route]]
      dest = "DL1XYZ"          # without an SSID: all SSIDs
      port = 2                 # the port's id
      via  = ["DB0ABC"]        # optional digipeaters
  """
  alias FluxCore.AX25.Address

  @enforce_keys [:call, :port]
  # ssid nil = any
  defstruct call: nil, ssid: nil, port: 0, via: []

  @type t :: %__MODULE__{}

  @call ~r/^[A-Z0-9]{1,6}(-([0-9]|1[0-5]))?$/
  # AX.25 takes 8 digipeaters; one is the node itself
  @max_via 7

  @doc "Is `text` a callsign, with or without SSID?"
  def call?(text) when is_binary(text), do: Regex.match?(@call, String.upcase(text))
  def call?(_), do: false

  @doc """
  Parse the decoded `[[route]]` list: `{routes, warnings}`. An invalid entry is
  skipped with a warning. `port_ids` are the station's ports.
  """
  @spec parse(term(), [non_neg_integer()]) :: {[t()], [String.t()]}
  def parse(nil, _port_ids), do: {[], []}

  def parse(list, port_ids) when is_list(list) do
    results = Enum.map(Enum.with_index(list, 1), fn {m, i} -> {i, entry(m, port_ids)} end)

    {for({_, {:ok, r}} <- results, do: r),
     for({i, {:error, why}} <- results, do: "[[route]] entry #{i}: #{why}; skipped")}
  end

  def parse(_, _), do: {[], ["[route]: write [[route]], one per destination; ignored"]}

  defp entry(%{} = m, port_ids) do
    dest = Map.get(m, "dest")
    port = Map.get(m, "port")
    via = Map.get(m, "via", [])

    cond do
      not call?(dest) ->
        {:error, "dest #{inspect(dest)} is not a callsign"}

      port not in port_ids ->
        {:error, "port #{inspect(port)} is not one of the ports #{inspect(port_ids)}"}

      not (is_list(via) and length(via) <= @max_via and Enum.all?(via, &call?/1)) ->
        {:error, "via must be a list of at most #{@max_via} callsigns"}

      true ->
        a = Address.parse(dest)
        ssid = if String.contains?(dest, "-"), do: a.ssid

        {:ok, %__MODULE__{call: a.call, ssid: ssid, port: port, via: Enum.map(via, &norm/1)}}
    end
  end

  defp entry(_, _), do: {:error, "not a table"}

  @doc "The route for `call`: one naming its SSID first, else one for all SSIDs."
  @spec find([t()], String.t()) :: t() | nil
  def find(routes, call) do
    %Address{call: base, ssid: ssid} = Address.parse(call)

    Enum.find(routes, &(&1.call == base and &1.ssid == ssid)) ||
      Enum.find(routes, &(&1.call == base and &1.ssid == nil))
  end

  defp norm(call), do: call |> Address.parse() |> Address.to_string()
end
