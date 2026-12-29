defmodule FluxNode.Discovery do
  @moduledoc """
  Mode a discovery for a node with port SSIDs. One process scans all ports,
  including those whose mode may change while the station runs. Configured
  neighbours reserve their slots and take precedence over discovery.
  """
  use GenServer
  alias FluxChannel.PortMode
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
        {:noreply, put_in(s, [:dynamic, call, :chances], 3)}

      Map.has_key?(s.dynamic, call) or map_size(configured) + map_size(s.dynamic) >= @slots ->
        {:noreply, s}

      true ->
        announce(port, s.local)
        {:noreply, add(s, id, port, src)}
    end
  end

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
      on_link: fn link -> port.mod.attach(port.channel, local, call, link) end
    ]

    case Peer.start_link(opts) do
      {:ok, pid} ->
        Process.send_after(self(), {:check, call, pid}, @setup_ms)
        put_in(s, [:dynamic, call], %{id: id, pid: pid, link: Peer.link(pid), chances: 3})

      {:error, _} ->
        s
    end
  end

  @impl true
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
