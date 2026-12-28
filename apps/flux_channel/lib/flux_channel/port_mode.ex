defmodule FluxChannel.PortMode do
  @moduledoc """
  The running port mode word of each channel (`FluxCore.PortMode`), kept in a
  public ETS table so a channel's transmit path, its receive path, the
  FlexNet-API and the console all see the same word. Every transport applies
  it the same way:

    * `x` (TX off): `send/2` reports the frame as sent and puts nothing on air;
      receiving, the L2 state and the API keep working. Clearing it restores
      TX at once.
    * `-` (port off): `send/2` refuses (`{:error, :port_off}`); `rx?/1` is false,
      so received frames are dropped.
    * `u` (refuse a DAMA master): `deliver/2` passes the frame to its link as
      usual; if it is a DAMA-marked (bit `0x20` of the source SSID octet
      clear) command with P set and the link is connected, the link sends
      `DAMA master not allowed` (one I-frame, PID 0xF0, 23 bytes, no line end;
      only when its path has no digipeater) and DISC once everything queued is
      acknowledged (`FluxCore.L2.Link.refuse/2`). The local application sees
      only the disconnect.
    * `m` (DAMA master) and DAMA slave mode (any port without `m` and `u`):
      `FluxChannel.Dama`, one per channel. `send/3` routes a frame through it
      while the port is a master or in slave mode; `deliver/3` hands the link
      its port's DAMA context (`FluxCore.L2.Link.deliver/3`).
    * `s` (shared transmitter turns): `FluxChannel.Turns`.
  """
  use GenServer
  import Bitwise
  alias FluxCore.L2.Link
  alias FluxCore.AX25.Address
  alias FluxCore.PortMode, as: M

  @table :flux_port_modes

  # The refusal text FlexNet sends a DAMA master on a `u` port.
  @dama_notice "DAMA master not allowed"

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The text a `u` port sends a DAMA master before it disconnects."
  def dama_notice, do: @dama_notice

  @doc "Set the mode word of `channel` (a channel calls this in its init)."
  @spec put(pid() | atom(), non_neg_integer()) :: :ok
  def put(name, word) when is_atom(name) do
    case Process.whereis(name) do
      nil -> :ok
      pid -> put(pid, word)
    end
  end

  def put(channel, word) when is_pid(channel) do
    :ets.insert(@table, {channel, word &&& 0xFFFF})
    GenServer.cast(__MODULE__, {:watch, channel})
    GenServer.call(__MODULE__, {:ensure_dama, channel})
  end

  @doc "The channel's DAMA coordinator (`FluxChannel.Dama`), or nil."
  def dama(channel) when is_pid(channel) do
    case :ets.lookup(@table, {channel, :dama}) do
      [{_, pid}] -> pid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def dama(name) when is_atom(name) do
    case Process.whereis(name) do
      nil -> nil
      pid -> dama(pid)
    end
  end

  @doc "Record the caller's channel-access scale (TxQueue does, for DAMA)."
  def put_scale(scale) do
    :ets.insert(@table, {{self(), :scale}, scale})
    GenServer.cast(__MODULE__, {:watch, self()})
  rescue
    ArgumentError -> :ok
  end

  @doc "The channel's channel-access scale, or nil if it has no channel access (UDP: DAMA uses 0)."
  def scale(channel) when is_pid(channel) do
    case :ets.lookup(@table, {channel, :scale}) do
      [{_, s}] -> s
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc false
  # Set by the coordinator: route the channel's frames through it?
  def put_dama_route(channel, on?), do: :ets.insert(@table, {{channel, :dama_route}, on?})

  defp dama_route?(channel) do
    case :ets.lookup(@table, {channel, :dama_route}) do
      [{_, on?}] -> on?
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc "The mode word of `channel` (0 if none was set)."
  @spec get(pid() | atom()) :: non_neg_integer()
  def get(name) when is_atom(name) do
    case Process.whereis(name) do
      nil -> 0
      pid -> get(pid)
    end
  end

  def get(channel) do
    case :ets.lookup(@table, channel) do
      [{_, w}] -> w
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc """
  Send the frame `bytes` through `fun` (given the bytes to send) unless the
  port mode says otherwise. On a DAMA master port, or a port in slave mode,
  the frame goes through the port's `FluxChannel.Dama` (marked, or held).
  """
  @spec send(pid() | atom(), binary(), (binary() -> term())) :: :ok | {:error, :port_off}
  def send(channel, bytes, fun) when is_binary(bytes) do
    w = get(channel)

    cond do
      M.set?(w, M.off()) ->
        {:error, :port_off}

      M.set?(w, M.tx_off()) ->
        :ok

      true ->
        pid = if is_atom(channel), do: Process.whereis(channel), else: channel
        coord = pid && dama_route?(pid) && dama(pid)
        if coord, do: FluxChannel.Dama.tx(coord, bytes, fun), else: fun.(bytes)
        :ok
    end
  end

  @doc "`Frame.decode/1`, or `{:error, :port_off}` when the caller's port is off."
  def decode(bytes),
    do: if(rx?(), do: FluxCore.AX25.Frame.decode(bytes), else: {:error, :port_off})

  @doc """
  The channel's L1 state bits for the FlexNet-API's `ch_state` (0x08 needs no
  CSMA, 0x10 DCD, 0x20 PTT, 0x40 RX pending), as its channel access last
  reported them; 0 if it reports none.
  """
  def l1(name) when is_atom(name) do
    case Process.whereis(name) do
      nil -> 0
      pid -> l1(pid)
    end
  end

  def l1(channel) do
    case :ets.lookup(@table, {channel, :l1}) do
      [{_, bits}] -> bits
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc "Record the caller's L1 state bits (channel access calls this)."
  def put_l1(bits) do
    :ets.insert(@table, {{self(), :l1}, bits})
    GenServer.cast(__MODULE__, {:watch, self()})
  rescue
    ArgumentError -> :ok
  end

  @doc "Publish a channel-access queue's pending byte count, including an in-flight frame."
  def put_queued(bytes) do
    :ets.insert(@table, {{self(), :queued}, bytes})
  rescue
    ArgumentError -> :ok
  end

  @doc "Can a node forward a new frame or open a through link on this channel?"
  def forward?(channel) do
    pid = GenServer.whereis(channel)
    mode = get(pid)

    is_pid(pid) and Process.alive?(pid) and
      not M.set?(mode, M.off() ||| M.tx_off()) and
      :ets.lookup_element(@table, {pid, :queued}, 2, 0) <= 5_000
  end

  @doc "Count one frame sent (`:tx`) or received (`:rx`) on the caller's channel."
  def count(dir) do
    pos = if dir == :tx, do: 2, else: 3
    :ets.update_counter(@table, {self(), :frames}, {pos, 1}, {{self(), :frames}, 0, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "`{sent, received}` frames on the channel so far."
  def frames(name) when is_atom(name) do
    case Process.whereis(name) do
      nil -> {0, 0}
      pid -> frames(pid)
    end
  end

  def frames(channel) do
    case :ets.lookup(@table, {channel, :frames}) do
      [{_, s, r}] -> {s, r}
      [] -> {0, 0}
    end
  rescue
    ArgumentError -> {0, 0}
  end

  @doc "May the channel (the caller, by default) take received frames?"
  def rx?(channel \\ self()), do: not M.set?(get(channel), M.off())

  @doc "Deliver an incoming frame to its exact joined link or the normal address-pair link."
  def dispatch(frame, bytes, routes) do
    consumed = FluxChannel.Claims.deliver_through(self(), frame, bytes)
    FluxChannel.Monitor.rx(frame, consumed)

    unless consumed do
      case Map.get(routes, {normalized(frame.dest), normalized(frame.src)}) do
        nil -> :ok
        link -> deliver(link, bytes)
      end
    end

    :ok
  end

  defp normalized(addr), do: addr |> Address.to_string() |> String.upcase()

  @doc "Hand a received frame to its link, applying `u` and DAMA (see moduledoc)."
  def deliver(link, ax25, channel \\ self()) do
    if FluxChannel.Claims.accepts?(link, ax25), do: hand_over(link, ax25, channel), else: :ok
  end

  defp hand_over(link, ax25, channel) do
    w = get(channel)

    case dama(channel) do
      nil ->
        Link.deliver(link, ax25)

      coord ->
        role =
          cond do
            M.set?(w, M.dama_master()) -> :master
            M.set?(w, M.refuse_dama()) -> :refuse
            true -> :auto
          end

        FluxChannel.Dama.rx(coord, ax25, link)
        Link.deliver(link, ax25, %{role: role, coord: coord, scale: scale(channel) || 0})
    end

    if M.set?(get(channel), M.refuse_dama()) and dama_marked?(ax25) and polled_command?(ax25) do
      try do
        if Link.state(link) == :connected, do: Link.refuse(link, @dama_notice)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  defp polled_command?(ax25) do
    case FluxCore.AX25.Frame.decode(ax25) do
      {:ok, %{command: true, pf: true}} -> true
      _ -> false
    end
  end

  @doc "DAMA-marked: bit 0x20 of the source address's SSID byte is clear."
  def dama_marked?(<<_dest::binary-7, _src::binary-6, ssid, _::binary>>), do: (ssid &&& 0x20) == 0
  def dama_marked?(_), do: false

  # ---- the table's owner ---------------------------------------------------------
  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, MapSet.new()}
  end

  @impl true
  def handle_call({:ensure_dama, channel}, _from, watched) do
    case dama(channel) do
      nil ->
        {:ok, coord} = FluxChannel.Dama.start(channel)
        :ets.insert(@table, {{channel, :dama}, coord})

      coord ->
        # a new mode word (e.g. m set at run time) routes frames at once
        FluxChannel.Dama.refresh(coord)
    end

    {:reply, :ok, watched}
  end

  @impl true
  def handle_cast({:watch, pid}, watched) do
    if MapSet.member?(watched, pid) do
      {:noreply, watched}
    else
      Process.monitor(pid)
      {:noreply, MapSet.put(watched, pid)}
    end
  end

  @impl true
  def handle_info({:DOWN, _, :process, pid, _}, watched) do
    :ets.delete(@table, pid)
    :ets.delete(@table, {pid, :l1})
    :ets.delete(@table, {pid, :queued})
    :ets.delete(@table, {pid, :frames})
    :ets.delete(@table, {pid, :dama})
    :ets.delete(@table, {pid, :dama_route})
    :ets.delete(@table, {pid, :scale})
    {:noreply, MapSet.delete(watched, pid)}
  end
end
