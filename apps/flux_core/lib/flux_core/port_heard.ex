defmodule FluxCore.PortHeard do
  @moduledoc """
  On which port each station was last heard **directly**: what the node and the
  cross-port digipeater use to reach a station no route names.

  The station heard directly is the one that actually transmitted: the last
  digipeater that has repeated the frame, else its source. A source heard only
  through a digipeater is not recorded. Normally kept in memory only; when
  persistence is enabled, entries from ports no longer configured are discarded.

  ## Options
    * `:name`
    * `:own` — this station's calls, never recorded
    * `:limit` — most stations kept (the longest silent go first; default 500)
    * `:persist_ports` — configured port IDs, enables persistence on shutdown
    * `:dir` — state directory (defaults to `FluxCore.Store.data_dir/0`)
  """
  use GenServer
  require Logger
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.Store

  @persist_file "port_heard.json"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Note a frame received on port `port_id`."
  def record(server, port_id, %Frame{} = f) do
    remaining = Enum.drop_while(f.digis, &Address.repeated?/1)

    unless Enum.any?(remaining, &Address.repeated?/1),
      do: GenServer.cast(server, {:record, port_id, transmitter(f)})

    :ok
  end

  @doc "The port `call` (with SSID) was last heard on directly, or `nil`."
  def port_of(server, call), do: GenServer.call(server, {:port_of, norm(call)})

  @doc "Prefer the exact SSID, else the port where any SSID of the call was most recently heard."
  def port_of_call(server, call), do: GenServer.call(server, {:port_of_call, norm(call)})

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
    persistence =
      case Keyword.get(opts, :persist_ports) do
        nil -> nil
        ports -> %{ports: MapSet.new(ports), dir: Keyword.get_lazy(opts, :dir, &Store.data_dir/0)}
      end

    state = %{
      own: opts |> Keyword.get(:own, []) |> Enum.map(&norm/1) |> MapSet.new(),
      limit: Keyword.get(opts, :limit, 500),
      persistence: persistence,
      seq: 0,
      # call => {last port_id, seq, every port_id}
      heard: %{}
    }

    if persistence, do: Process.flag(:trap_exit, true)
    {:ok, restore(state)}
  end

  @impl true
  def handle_cast({:record, port_id, call}, s) do
    if not valid_entry?(s, call, port_id) do
      {:noreply, s}
    else
      call = norm(call)
      {_, _, ports} = Map.get(s.heard, call, {nil, nil, MapSet.new()})
      {:noreply, put_entry(s, call, port_id, MapSet.put(ports, port_id))}
    end
  end

  @impl true
  def handle_call({:port_of, call}, _from, s) do
    case s.heard do
      %{^call => {port_id, _, _}} -> {:reply, port_id, s}
      _ -> {:reply, nil, s}
    end
  end

  def handle_call({:port_of_call, call}, _from, s) do
    case s.heard do
      %{^call => {port_id, _, _}} ->
        {:reply, port_id, s}

      _ ->
        base = Address.parse(call).call

        port =
          s.heard
          |> Enum.filter(fn {station, _} -> Address.parse(station).call == base end)
          |> Enum.max_by(fn {_station, {_port, seq, _ports}} -> seq end, fn -> nil end)
          |> case do
            {_station, {port, _, _}} -> port
            nil -> nil
          end

        {:reply, port, s}
    end
  end

  def handle_call({:heard_on?, call, port_id}, _from, s) do
    case s.heard do
      %{^call => {_, _, ports}} -> {:reply, MapSet.member?(ports, port_id), s}
      _ -> {:reply, false, s}
    end
  end

  @impl true
  def terminate(_reason, %{persistence: nil}), do: :ok

  def terminate(_reason, s) do
    data =
      s.heard
      |> Enum.sort_by(fn {_call, {_port, seq, _ports}} -> seq end)
      |> Enum.map(fn {call, {port, _seq, ports}} ->
        %{"call" => call, "port" => port, "ports" => Enum.sort(ports)}
      end)

    case Store.save(@persist_file, data, s.persistence.dir) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Could not save heard list: #{inspect(reason)}")
    end
  end

  defp restore(%{persistence: nil} = s), do: s

  defp restore(s) do
    case Store.load(@persist_file, [], s.persistence.dir) do
      {:ok, entries} when is_list(entries) -> Enum.reduce(entries, s, &restore_entry/2)
      _ -> s
    end
  rescue
    JSON.DecodeError -> s
  end

  defp restore_entry(%{"call" => call, "port" => port, "ports" => ports}, s)
       when is_list(ports) do
    if valid_entry?(s, call, port) and call == norm(call) do
      valid_ports = MapSet.intersection(MapSet.new(ports), s.persistence.ports)
      put_entry(s, call, port, MapSet.put(valid_ports, port))
    else
      s
    end
  end

  defp restore_entry(_, s), do: s

  defp valid_entry?(s, call, port) do
    Address.valid?(call) and not MapSet.member?(s.own, norm(call)) and
      (is_nil(s.persistence) or MapSet.member?(s.persistence.ports, port))
  end

  defp put_entry(s, call, port, ports) do
    heard = Map.put(s.heard, call, {port, s.seq, ports})
    %{s | heard: cap(heard, s.limit), seq: s.seq + 1}
  end

  defp cap(heard, limit) when map_size(heard) <= limit, do: heard

  defp cap(heard, _limit) do
    {oldest, _} = Enum.min_by(heard, fn {_call, {_port, seq, _ports}} -> seq end)
    Map.delete(heard, oldest)
  end

  defp norm(call), do: call |> Address.parse() |> Address.to_string()
end
