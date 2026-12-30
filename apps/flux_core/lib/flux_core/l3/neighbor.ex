defmodule FluxCore.L3.Neighbor do
  @moduledoc """
  On-air binding between a `FluxCore.L3.Router` and one neighbour: it owns a
  **permanent connected L2 link** to that neighbour (on the inter-node PID `0xCE`)
  and bridges the distance-vector exchange over it.

    * Registers itself with the router (`add_neighbor` with a `send` that pushes an
      encoded advertisement over the link).
    * On the link's data, decodes the advertisement and feeds it to the router
      (`Router.learn`).
    * On connect, triggers an immediate advertisement round (fast convergence);
      on disconnect, retries the link.
    * Registers again when a restarted router is back (`:router` given by name).

  The caller supplies the link's `:tx` (channel send) and an `:on_link` hook to
  wire the channel's RX routing to the link (e.g. `KISS.TCP.attach/4`).

  The advertisement wire format is pluggable via `:protocol` — FluxNet's native
  `FluxCore.L3.Protocol` by default, or `FluxCore.L3.Protocol.FlexNet` for
  bit-exact interop with legacy FlexNet nodes (both expose `encode_advert/1` +
  `decode_advert/1`).

  ## Options
    * `:router`, `:local`, `:neighbor` (callsigns), `:tx` (fun/1) — required
    * `:cost` — base link cost fed to the router's metric: a fixed integer
      (default 1), or `:rtt` to track the **measured link SRTT in 100 ms units**
      (as FlexNet does) — sampled every `:rtt_sample_ms` and pushed to the router
    * `:rtt_sample_ms` — sampling interval for `cost: :rtt` (default 30 000)
    * `:protocol` — advertisement codec module (default `FluxCore.L3.Protocol`)
    * `:on_link` — `fun(link_pid)` run after the link starts (wire channel routing)
    * `:link_opts` — extra opts for the L2 link (`:t1`, `:n2`, …)
    * `:name`
  """
  use GenServer
  require Logger
  alias FluxCore.L2.Link
  alias FluxCore.L3.{Protocol, Router}

  @inter_node_pid 0xCE
  @reconnect_ms 2_000
  @register_retry_ms 100
  @default_rtt_sample_ms 30_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "The underlying L2 link pid."
  def link(neighbor), do: GenServer.call(neighbor, :link)

  @impl true
  def init(opts) do
    router = Keyword.fetch!(opts, :router)
    local = Keyword.fetch!(opts, :local)
    neighbor = Keyword.fetch!(opts, :neighbor)
    tx = Keyword.fetch!(opts, :tx)
    protocol = Keyword.get(opts, :protocol, Protocol)
    rtt? = Keyword.get(opts, :cost, 1) == :rtt
    base_cost = if rtt?, do: 1, else: Keyword.get(opts, :cost, 1)
    sample_ms = Keyword.get(opts, :rtt_sample_ms, @default_rtt_sample_ms)

    {:ok, link} =
      Link.start_link(
        # No segmentation: splitting an L3 message would cut a routing record.
        # _TODO_: the FlexNet L3 encoder must size its frames to <= 256 (N1).
        [
          local: local,
          remote: neighbor,
          owner: self(),
          tx: tx,
          pid: @inter_node_pid,
          paclen: :infinity
        ] ++
          Link.routing_timing(Keyword.get(opts, :link_opts, []))
      )

    if cb = Keyword.get(opts, :on_link), do: cb.(link)

    s =
      register(%{
        router: router,
        router_ref: nil,
        neighbor: neighbor,
        link: link,
        protocol: protocol,
        cost: base_cost,
        rtt?: rtt?,
        rtt_sample_ms: sample_ms,
        said_greeting: false
      })

    Link.connect(link)
    if rtt?, do: Process.send_after(self(), :sample_rtt, sample_ms)

    {:ok, s}
  end

  # tell the router about this neighbour, and notice when the router goes
  defp register(%{link: link, protocol: protocol} = s) do
    ref = Process.monitor(s.router)

    :ok =
      Router.add_neighbor(s.router, s.neighbor,
        cost: s.cost,
        ranges: protocol == Protocol.FlexNet,
        send: fn adv -> push(link, protocol, adv) end
      )

    %{s | router_ref: ref}
  end

  @impl true
  def handle_call(:link, _from, s), do: {:reply, s.link, s}

  @impl true
  def handle_info({:l2, link, :connected}, %{link: link} = s) do
    # push our table to the neighbour right away
    if s.router_ref, do: Router.advertise_now(s.router)
    {:noreply, s}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{router_ref: ref} = s) do
    Process.send_after(self(), :register, @register_retry_ms)
    {:noreply, %{s | router_ref: nil}}
  end

  # the router is back (its supervisor restarted it): it knows no neighbours
  def handle_info(:register, s) do
    if GenServer.whereis(s.router) do
      s = register(s)
      if Link.state(s.link) in [:connected, :timer_recovery], do: Router.advertise_now(s.router)
      {:noreply, s}
    else
      Process.send_after(self(), :register, @register_retry_ms)
      {:noreply, s}
    end
  end

  def handle_info({:l2, link, {:data, bytes}}, %{link: link} = s) do
    s = note_greeting(s, bytes)
    Router.learn(s.router, s.neighbor, decode_routes(s.protocol, bytes))
    {:noreply, s}
  end

  def handle_info({:l2, link, {:disconnected, _reason}}, %{link: link} = s) do
    Process.send_after(self(), :reconnect, @reconnect_ms)
    {:noreply, s}
  end

  def handle_info(:reconnect, s) do
    Link.connect(s.link)
    {:noreply, s}
  end

  # cost: :rtt — re-cost the neighbour from the link's smoothed SRTT (100 ms units).
  def handle_info(:sample_rtt, %{rtt?: true} = s) do
    ticks = max(1, div(Link.srtt(s.link) + 50, 100))
    if s.router_ref, do: Router.set_neighbor_cost(s.router, s.neighbor, ticks)
    Process.send_after(self(), :sample_rtt, s.rtt_sample_ms)
    {:noreply, %{s | cost: ticks}}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # A greeting comes from a neighbour with port SSIDs (or from a FlexNet node):
  # it exchanges no routes with this simple list.
  defp note_greeting(%{protocol: Protocol.FlexNet, said_greeting: false} = s, bytes) do
    case Protocol.FlexNet.decode(bytes) do
      {:hello, _, _} ->
        Logger.warning(
          "routing neighbour #{s.neighbor} greets as a node with port SSIDs: no routes are " <>
            "exchanged with it while this station has no node_ssid. Set node_ssid on a " <>
            "[[port]] here, or remove it there."
        )

        %{s | said_greeting: true}

      _ ->
        s
    end
  end

  defp note_greeting(s, _bytes), do: s

  defp decode_routes(Protocol.FlexNet, bytes) do
    case Protocol.FlexNet.decode(bytes) do
      {:routes, routes} -> routes
      _ -> []
    end
  end

  defp decode_routes(protocol, bytes), do: protocol.decode_advert(bytes)

  defp push(_link, _protocol, []), do: :ok
  defp push(link, protocol, adv), do: Link.send_data(link, protocol.encode_advert(adv))
end
