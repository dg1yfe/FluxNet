defmodule FluxChannel.Through do
  @moduledoc """
  Joins a through connect's two independently acknowledged Layer-2 links.
  The caller is accepted only after the target accepts. Each claim identifies
  the exact channel, addresses and path of its side of the connection.

    * A caller's DISC before that cancels the attempt: the caller gets DM, and a
      target that accepts after all is disconnected again.
    * What one side sent has been acknowledged to it, so it is delivered before
      the other side is disconnected (`FluxChannel.Drain`). From then on nothing
      more is taken from the side that is left: what it still has waiting stays
      unacknowledged and is discarded by it at the DISC.
    * When one side takes data more slowly than the other sends it, the sender
      is told to wait (RNR): its link holds no more I-frames than
      `FluxCore.L2.BusyLimits` says for `:node`.
  """
  use GenServer, restart: :temporary
  alias FluxChannel.{Claims, Drain, PortMode}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.{BusyLimits, Link, Relay}

  @supervisor FluxChannel.Through.Supervisor

  @doc "Start a joined connect, with its outgoing port and path already selected."
  def start(rx_port, tx_port, %Frame{type: :sabm} = incoming, %Frame{} = rewritten) do
    case DynamicSupervisor.start_child(
           @supervisor,
           {__MODULE__, {rx_port, tx_port, incoming, rewritten}}
         ) do
      {:ok, _pid} -> :ok
      :ignore -> :ok
      {:error, _reason} -> :fallback
    end
  catch
    :exit, _ -> :fallback
  end

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init({rx_port, tx_port, incoming, rewritten}) do
    Process.flag(:trap_exit, true)

    with {:ok, rx} <- resolve(rx_port),
         {:ok, tx} <- resolve(tx_port) do
      # The reversed path of a reply is passed through our hop; a frame
      # arriving from the target has reached our hop, but not passed it yet.
      in_hop = Enum.find_index(incoming.digis, &(not Address.repeated?(&1)))
      out_hop = Enum.count(rewritten.digis, &Address.repeated?/1) - 1
      caller_reply = reverse(incoming, in_hop, true)
      target_reply = reverse(rewritten, out_hop, false)

      case Claims.claim_through(self(), [
             {rx.channel, :caller, incoming, caller_reply},
             {tx.channel, :target, target_reply, rewritten}
           ]) do
        {:error, :taken} ->
          :ignore

        :ok ->
          open(rx, tx, incoming, rewritten, caller_reply, in_hop, out_hop)
      end
    else
      :error -> {:stop, :no_channel}
    end
  end

  defp resolve(port) do
    case GenServer.whereis(port.channel) do
      pid when is_pid(pid) ->
        Process.monitor(pid)
        {:ok, %{port | channel: pid}}

      _ ->
        :error
    end
  end

  defp open(rx, tx, incoming, rewritten, caller_reply, in_hop, out_hop) do
    with {:ok, caller} <- new_link(rx, caller_reply, incoming.digis |> Enum.at(in_hop), []),
         {:ok, target} <-
           new_link(tx, rewritten, rewritten.digis |> Enum.at(out_hop),
             connect_n2: 1,
             connect_t1: Map.get(tx, :through_t1, 4_000)
           ) do
      Link.connect(target)

      {:ok,
       %{
         rx: rx,
         tx: tx,
         caller: caller,
         target: target,
         incoming: incoming,
         rewritten: rewritten,
         caller_reply: caller_reply,
         phase: :connecting,
         # per link, what it delivered and the other one still has
         held: %{caller => Relay.new(), target => Relay.new()},
         drain_ms: Map.get(tx, :drain_ms, Drain.default_ms())
       }}
    else
      error -> {:stop, error}
    end
  end

  defp new_link(port, outbound, own, overrides) do
    opts = [
      local: Address.to_string(outbound.src),
      remote: Address.to_string(outbound.dest),
      owner: self(),
      tx: fn bytes -> port.mod.send_frame(port.channel, bytes) end,
      path: outbound.digis,
      own_digi: Address.to_string(own),
      data_pid: true,
      notify_tx: true,
      rx_hold: BusyLimits.limits(:node),
      t1: 4_000
    ]

    opts = Keyword.merge(opts, Map.get(port, :link_opts, []))
    opts = if port[:paclen], do: Keyword.put(opts, :paclen, port.paclen), else: opts
    Link.start_link(Keyword.merge(opts, overrides))
  end

  defp reverse(frame, own_index, passed?) do
    count = length(frame.digis) - own_index - if(passed?, do: 0, else: 1)

    digis =
      frame.digis
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.map(fn {digi, i} -> %{digi | command: i < count, last: false} end)

    %{frame | src: frame.dest, dest: frame.src, digis: digis}
  end

  @impl true
  def handle_info({:through_rx, :caller, bytes}, %{phase: phase} = s)
      when phase in [:connecting, :cancelled] do
    case Frame.decode(bytes) do
      {:ok, %Frame{type: :disc, pf: pf}} ->
        refuse_caller(s, pf)
        {:noreply, %{s | phase: :cancelled}}

      {:ok, %Frame{type: :dm}} ->
        {:noreply, %{s | phase: :cancelled}}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:through_rx, :target, bytes}, %{phase: phase} = s)
      when phase in [:connecting, :cancelled] do
    # No late or simultaneous SABM can acknowledge the caller during setup.
    case Frame.decode(bytes) do
      {:ok, %Frame{type: type}} when type != :sabm ->
        PortMode.deliver(s.target, bytes, s.tx.channel)

      _ ->
        :ok
    end

    {:noreply, s}
  end

  def handle_info({:through_rx, side, _bytes}, %{phase: {:closing, side}} = s), do: {:noreply, s}

  def handle_info({:through_rx, side, bytes}, s) do
    PortMode.deliver(Map.fetch!(s, side), bytes, channel(s, side))
    {:noreply, s}
  end

  def handle_info({:l2, link, :connected}, %{target: link, phase: :connecting} = s) do
    PortMode.deliver(s.caller, Frame.encode(s.incoming), s.rx.channel)
    {:noreply, %{s | phase: :joining}}
  end

  def handle_info({:l2, link, :connected}, %{caller: link, phase: :joining} = s),
    do: {:noreply, %{s | phase: :up}}

  def handle_info({:l2, link, {:disconnected, reason}}, %{target: link, phase: :connecting} = s) do
    if reason == :refused, do: refuse_caller(s, s.incoming.pf)
    {:stop, :normal, s}
  end

  # the caller gave up, the target accepted anyway: end that connection
  def handle_info({:l2, link, :connected}, %{target: link, phase: :cancelled} = s) do
    Link.disconnect(link)
    {:noreply, s}
  end

  # No answer in time. Its UA may only have been lost, so say goodbye once.
  def handle_info({:l2, link, {:disconnected, reason}}, %{target: link, phase: :cancelled} = s) do
    if reason == :timeout do
      disc = %{s.rewritten | type: :disc, pf: true, info: <<>>}
      s.tx.mod.send_frame(s.tx.channel, Frame.encode(disc))
    end

    {:stop, :normal, s}
  end

  def handle_info({:l2, link, {:data, data, pid}}, %{phase: phase} = s)
      when phase in [:joining, :up] do
    held = Map.update!(s.held, link, &Relay.hand_on(&1, link, other(s, link), data, pid))
    {:noreply, %{s | held: held}}
  end

  # nowhere for it to go; not taken, so that no more is asked for
  def handle_info({:l2, _, {:data, _, _}}, s), do: {:noreply, s}

  def handle_info({:l2, link, {:disconnected, reason}}, %{phase: phase} = s)
      when phase in [:joining, :up] do
    close_other(s, link, reason)
  end

  def handle_info({:l2, link, {:disconnected, _}}, %{phase: {:closing, ended}} = s) do
    if Map.fetch!(s, ended) == link, do: {:noreply, s}, else: {:stop, :normal, s}
  end

  # what one side has got rid of the other one no longer holds; while closing
  # the backlog ends the wait
  def handle_info({:l2, link, {:tx_status, _, _}}, %{phase: phase} = s)
      when phase in [:joining, :up] do
    held = Map.update!(s.held, other(s, link), &Relay.settle(&1, link))
    {:noreply, %{s | held: held}}
  end

  def handle_info({:l2, link, {:tx_status, n, _}}, %{phase: {:closing, ended}} = s) do
    if Map.fetch!(s, ended) != link, do: Drain.status(link, n)
    {:noreply, s}
  end

  def handle_info({:drain_check, link, last}, s) do
    Drain.check(link, last, s.drain_ms)
    {:noreply, s}
  end

  # Recreating a named channel must not move existing connections to it.
  def handle_info({:DOWN, _, :process, pid, _}, s)
      when pid == s.rx.channel or pid == s.tx.channel,
      do: {:stop, :normal, s}

  def handle_info({:EXIT, link, _reason}, %{phase: phase} = s) when phase in [:joining, :up],
    do: close_other(s, link, :error)

  def handle_info({:EXIT, _link, _reason}, s), do: {:stop, :normal, s}
  def handle_info(_event, s), do: {:noreply, s}

  defp close_other(s, link, reason) do
    caller? = link == s.caller
    ended = if caller?, do: :caller, else: :target
    peer = if caller?, do: s.incoming.src, else: s.incoming.dest
    other = other(s, link)

    if reason in [:timeout, :error, :abort],
      do: Link.send_data(other, "Link failure with #{Address.to_string(peer)}\r", 0xF0)

    # forgotten, not taken: a side held back stays held back until its DISC
    held = Map.new(s.held, fn {link, _} -> {link, Relay.new()} end)
    Drain.start(other, s.drain_ms)
    {:noreply, %{s | phase: {:closing, ended}, held: held}}
  end

  defp refuse_caller(s, pf) do
    dm = %{
      Frame.dm(pf)
      | src: s.caller_reply.src,
        dest: s.caller_reply.dest,
        digis: s.caller_reply.digis
    }

    s.rx.mod.send_frame(s.rx.channel, Frame.encode(dm))
  end

  defp channel(s, :caller), do: s.rx.channel
  defp channel(s, :target), do: s.tx.channel
  defp other(s, link), do: if(link == s.caller, do: s.target, else: s.caller)

  @impl true
  def terminate(_reason, s) do
    Claims.release_through(self())
    release(s.caller)
    release(s.target)
    :ok
  end

  defp release(link) do
    if Process.alive?(link), do: Link.release(link)
  catch
    :exit, _ -> :ok
  end
end
