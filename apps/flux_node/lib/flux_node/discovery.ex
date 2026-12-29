defmodule FluxNode.Discovery do
  @moduledoc """
  Mode a discovery for a node with port SSIDs. One process scans all ports,
  including those whose mode may change while the station runs. Configured
  neighbours reserve their slots and take precedence over discovery.

  An announcement is an unauthenticated UI frame, and the call in it may belong
  to a user. Until a discovered call has completed the routing greeting it is
  therefore held loosely:

    * it is forgotten 30 s (or three announcement intervals) after its last
      announcement, or at once when it sends ordinary text; its connects are
      then a user's again,
    * with all slots taken it gives way to the next new call.
  """
  use GenServer
  alias FluxChannel.{PortMode, Rejoin}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxCore.L3.{Peer, Router}

  @first_scan 21
  @scan_period 101
  @tick_ms 100
  @setup_ms 60_000
  # Allow the peer to allocate its routing link after the discovery response.
  @initial_dial_delay_ms 250
  @slots 20
  # how long a call that never greeted is kept after its last announcement
  @unproven_ms 30_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def receive_announcement(
        %Frame{type: :ui, pid: 0xCE, dest: %Address{call: "FLXNET", ssid: 0}, src: src},
        port
      ) do
    if Address.valid?(Address.to_string(src)) do
      GenServer.cast(__MODULE__, {:heard, port, src})
    end
  end

  def receive_announcement(_, _), do: :ok

  def member?(port, call) do
    GenServer.call(__MODULE__, {:member, port, call})
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    reach = Keyword.fetch!(opts, :reach)
    local = %Address{call: reach.node.call, ssid: reach.node.lo}
    ports = Keyword.fetch!(opts, :ports)
    schedule(@first_scan)

    {:ok,
     %{
       ports: ports,
       reach: reach,
       local: local,
       dynamic: %{},
       timing: Keyword.fetch!(opts, :link_opts),
       unproven_ms: Keyword.get(opts, :unproven_ms, @unproven_ms),
       last: Map.new(ports, fn {id, _} -> {id, -1080} end),
       tick: @first_scan
     }}
  end

  defp schedule(ticks), do: Process.send_after(self(), :scan, ticks * @tick_ms)

  @impl true
  def handle_call({:member, id, call}, _from, s) do
    {:reply, match?(%{id: ^id}, s.dynamic[call]), s}
  end

  @impl true
  def handle_cast({:heard, id, src}, s) do
    port = Map.fetch!(s.ports, id)
    call = Address.to_string(src)
    configured = s.reach.neighbor_port

    cond do
      not enabled?(port) or Address.same?(s.local, src) or Map.has_key?(configured, call) ->
        {:noreply, s}

      match?(%{id: ^id}, s.dynamic[call]) ->
        entry = %{s.dynamic[call] | chances: 3, heard: now()}
        {:noreply, put_in(s.dynamic[call], entry)}

      Map.has_key?(s.dynamic, call) ->
        {:noreply, s}

      true ->
        case make_room(s, map_size(configured)) do
          {:ok, s} ->
            announce(port, s.local)
            {:noreply, add(s, id, port, src)}

          :full ->
            {:noreply, s}
        end
    end
  end

  # a free slot, else that of the oldest call that never greeted
  defp make_room(s, configured) do
    if configured + map_size(s.dynamic) < @slots do
      {:ok, s}
    else
      s.dynamic
      |> Enum.reject(fn {_, entry} -> negotiated?(entry.pid) end)
      |> Enum.min_by(fn {_, entry} -> entry.added end, fn -> nil end)
      |> case do
        nil -> :full
        {call, entry} -> {:ok, forget(s, call, entry.pid)}
      end
    end
  end

  defp negotiated?(pid) do
    Peer.negotiated?(pid)
  catch
    :exit, _ -> false
  end

  defp forget(s, call, pid) do
    stop_peer(pid)
    remove(s, call)
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp enabled?(port) do
    FluxCore.PortMode.set?(PortMode.get(port.channel), FluxCore.PortMode.discovery())
  end

  defp announce(port, local) do
    f = %{Frame.ui("", 0xCE) | src: local, dest: Address.parse("FLXNET")}
    port.mod.send_frame(port.channel, Frame.encode(f))
  end

  defp order(a), do: {String.pad_trailing(a.call, 6), a.ssid}

  defp add(s, id, port, src) do
    call = Address.to_string(src)
    local = Address.to_string(s.local)

    opts = [
      neighbor: call,
      local: local,
      ssid_hi: s.reach.node.hi,
      port_id: id,
      router: s.reach.router,
      passive: order(s.local) > order(src),
      initial_dial_delay_ms: @initial_dial_delay_ms,
      link_opts: s.timing,
      tx: fn b -> port.mod.send_frame(port.channel, b) end,
      on_link: fn link -> Rejoin.attach(port.mod, port.channel, local, call, link) end,
      on_foreign: foreign(call)
    ]

    case Peer.start_link(opts) do
      {:ok, pid} ->
        Process.send_after(self(), {:check, call, pid}, @setup_ms)
        Process.send_after(self(), {:unproven, call, pid}, unproven_ms(s, port))
        entry = %{id: id, pid: pid, link: Peer.link(pid), chances: 3, added: now(), heard: now()}
        put_in(s, [:dynamic, call], entry)

      {:error, _} ->
        s
    end
  end

  defp foreign(call) do
    discovery = self()
    fn -> send(discovery, {:foreign, call, self()}) end
  end

  # slow channels announce rarely: allow three intervals there
  defp unproven_ms(s, port) do
    pid = GenServer.whereis(port.channel)
    ticks = 6 * ((is_pid(pid) && PortMode.scale(pid)) || 0)
    max(s.unproven_ms, 3 * ticks * @tick_ms)
  end

  @impl true
  def handle_info({:foreign, call, pid}, s) do
    case s.dynamic[call] do
      %{pid: ^pid} -> {:noreply, forget(s, call, pid)}
      _ -> {:noreply, s}
    end
  end

  def handle_info({:unproven, call, pid}, s) do
    with %{pid: ^pid, id: id, heard: heard} <- s.dynamic[call],
         false <- negotiated?(pid) do
      left = heard + unproven_ms(s, s.ports[id]) - now()

      if left > 0 do
        Process.send_after(self(), {:unproven, call, pid}, left)
        {:noreply, s}
      else
        {:noreply, forget(s, call, pid)}
      end
    else
      _ -> {:noreply, s}
    end
  end

  def handle_info(:scan, s) do
    last =
      for {id, port} <- s.ports, into: %{} do
        pid = GenServer.whereis(port.channel)

        if is_pid(pid) and s.tick - s.last[id] >= 6 * (PortMode.scale(pid) || 0) do
          if enabled?(port), do: announce(port, s.local)
          {id, s.tick}
        else
          {id, s.last[id]}
        end
      end

    schedule(@scan_period)
    {:noreply, %{s | last: last, tick: s.tick + @scan_period}}
  end

  def handle_info({:check, call, pid}, s) do
    case s.dynamic[call] do
      %{pid: ^pid} = entry ->
        connected = connected?(entry.link)

        if connected or entry.chances > 1 do
          Process.send_after(self(), {:check, call, pid}, @setup_ms)
          chances = if connected, do: 3, else: entry.chances - 1
          {:noreply, put_in(s, [:dynamic, call, :chances], chances)}
        else
          stop_peer(pid)
          {:noreply, remove(s, call)}
        end

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:EXIT, pid, _}, s) do
    case Enum.find(s.dynamic, fn {_, entry} -> entry.pid == pid end) do
      {call, _} -> {:noreply, remove(s, call)}
      nil -> {:noreply, s}
    end
  end

  defp connected?(link) do
    Link.state(link) in [:connected, :timer_recovery]
  catch
    :exit, _ -> false
  end

  defp remove(s, call) do
    Router.peer_remove(s.reach.router, call)
    %{s | dynamic: Map.delete(s.dynamic, call)}
  end

  defp stop_peer(pid) do
    GenServer.stop(pid, :shutdown)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def terminate(_, s) do
    for {_, entry} <- s.dynamic, do: stop_peer(entry.pid)
    :ok
  end
end
