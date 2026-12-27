defmodule FluxCore.PortHeard do
  @moduledoc """
  On which port each station was last heard **directly**: what the node and the
  cross-port digipeater use to reach a station no route names.

  The station heard directly is the one that actually transmitted: the last
  digipeater that has repeated the frame, else its source. A source heard only
  through a digipeater is not recorded. Kept in memory only (port numbers may
  change with the configuration).

  ## Options
    * `:name`
    * `:own` — this station's calls, never recorded
    * `:limit` — most stations kept (the longest silent go first; default 500)
  """
  use GenServer
  alias FluxCore.AX25.{Address, Frame}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Note a frame received on port `port_id`."
  def record(server, port_id, %Frame{} = f),
    do: GenServer.cast(server, {:record, port_id, transmitter(f)})

  @doc "The port `call` (with SSID) was last heard on directly, or `nil`."
  def port_of(server, call), do: GenServer.call(server, {:port_of, norm(call)})

  @doc "Has `call` (with SSID) been heard directly on port `port_id` at all?"
  def heard_on?(server, call, port_id),
    do: GenServer.call(server, {:heard_on?, norm(call), port_id})

  @doc "The call of the station that transmitted `frame`."
  def transmitter(%Frame{src: src, digis: digis}) do
    (digis |> Enum.filter(&Address.repeated?/1) |> List.last() || src)
    |> Address.to_string()
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       own: opts |> Keyword.get(:own, []) |> Enum.map(&norm/1) |> MapSet.new(),
       limit: Keyword.get(opts, :limit, 500),
       seq: 0,
       # call => {last port_id, seq, every port_id}
       heard: %{}
     }}
  end

  @impl true
  def handle_cast({:record, port_id, call}, s) do
    if MapSet.member?(s.own, call) do
      {:noreply, s}
    else
      {_, _, ports} = Map.get(s.heard, call, {nil, nil, MapSet.new()})
      heard = Map.put(s.heard, call, {port_id, s.seq, MapSet.put(ports, port_id)})
      {:noreply, %{s | heard: cap(heard, s.limit), seq: s.seq + 1}}
    end
  end

  @impl true
  def handle_call({:port_of, call}, _from, s) do
    case s.heard do
      %{^call => {port_id, _, _}} -> {:reply, port_id, s}
      _ -> {:reply, nil, s}
    end
  end

  def handle_call({:heard_on?, call, port_id}, _from, s) do
    case s.heard do
      %{^call => {_, _, ports}} -> {:reply, MapSet.member?(ports, port_id), s}
      _ -> {:reply, false, s}
    end
  end

  defp cap(heard, limit) when map_size(heard) <= limit, do: heard

  defp cap(heard, _limit) do
    {oldest, _} = Enum.min_by(heard, fn {_call, {_port, seq, _ports}} -> seq end)
    Map.delete(heard, oldest)
  end

  defp norm(call), do: call |> Address.parse() |> Address.to_string()
end
