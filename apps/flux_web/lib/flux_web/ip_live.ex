defmodule FluxWeb.IpLive do
  @moduledoc """
  IP over AX.25 in the console (read-only): the gateway's addresses and host
  side, its counters and connected-mode settings, the route table (configured
  and learned), the learn and routed tables, the IP links and the datagrams
  waiting for one. Editing the tables comes later.
  """
  use Phoenix.LiveView
  alias FluxWeb.Source

  @refresh_ms 1000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :refresh, @refresh_ms)
    {:ok, assign(socket, ip: Source.ip())}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, assign(socket, ip: Source.ip())}
  end

  defp kv(map) when is_map(map),
    do: map |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)

  defp kv(_), do: []

  defp digis([]), do: "—"
  defp digis(d), do: Enum.join(d, " ")

  defp note(nil), do: ""
  defp note(n), do: n

  @impl true
  def render(assigns) do
    ~H"""
    <main class="console">
      <header>
        <h1>FluxNet Console</h1>
        <nav class="nav">
          <a href="/">Dashboard</a>
          <a href="/ip" class="active">IP</a>
          <a href="/trace">Trace</a>
        </nav>
      </header>

      <p :if={@ip == nil} class="empty">no IP gateway (no [ip] section in station.toml)</p>

      <div :if={@ip}>
        <div class="status status-line">
          <span class={["dot", @ip.tun == :up && "up"]}></span>
          <strong>{@ip.call}</strong> — host {Enum.join(@ip.addresses, ", ")} — TUN {@ip.tun}
        </div>

        <h2>Routes</h2>
        <table>
          <thead>
            <tr>
              <th>Destination</th><th>Via</th><th>Digipeaters</th><th>Port</th><th>Mode</th><th>Kind</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={r <- @ip.routes}>
              <td>{r.dest}</td>
              <td>{r.via}</td>
              <td>{digis(r.digis)}</td>
              <td>{r.port}</td>
              <td>{r.mode}</td>
              <td>{r.kind}</td>
            </tr>
            <tr :if={@ip.routes == []}><td colspan="6" class="empty">no routes</td></tr>
          </tbody>
        </table>

        <h2>IP links</h2>
        <table>
          <thead>
            <tr><th>Peer</th><th>Port</th><th>State</th><th>Queued</th></tr>
          </thead>
          <tbody>
            <tr :for={v <- @ip.vcs}>
              <td>{v.peer}</td>
              <td>{v.port}</td>
              <td><span class={["state", to_string(v.state)]}>{v.state}</span></td>
              <td>{v.queued}</td>
            </tr>
            <tr :if={@ip.vcs == []}><td colspan="4" class="empty">no IP links</td></tr>
          </tbody>
        </table>

        <h2>Waiting for a link</h2>
        <table>
          <thead>
            <tr><th>Destination</th><th>Peer</th><th>Datagrams</th></tr>
          </thead>
          <tbody>
            <tr :for={q <- @ip.queues}>
              <td>{q.dest}</td>
              <td>{q.peer}</td>
              <td>{q.queued}</td>
            </tr>
            <tr :if={@ip.queues == []}><td colspan="3" class="empty">nothing queued</td></tr>
          </tbody>
        </table>

        <h2>Learn table</h2>
        <table>
          <thead>
            <tr><th>Prefix</th><th>Note</th></tr>
          </thead>
          <tbody>
            <tr :for={l <- @ip.learn}>
              <td>{l.prefix}</td>
              <td>{note(l.note)}</td>
            </tr>
            <tr :if={@ip.learn == []}><td colspan="2" class="empty">learning off</td></tr>
          </tbody>
        </table>

        <h2>Forwarding scope ([[ip.routed]])</h2>
        <table>
          <thead>
            <tr><th>Prefix</th><th>Note</th></tr>
          </thead>
          <tbody>
            <tr :for={l <- @ip.routed}>
              <td>{l.prefix}</td>
              <td>{note(l.note)}</td>
            </tr>
            <tr :if={@ip.routed == []}><td colspan="2" class="empty">forwards nowhere</td></tr>
          </tbody>
        </table>

        <h2>Counters</h2>
        <table>
          <tbody>
            <tr :for={{k, v} <- kv(@ip.stats)}><td>{k}</td><td>{v}</td></tr>
            <tr :for={{k, v} <- kv(@ip.tun_stats)}><td>tun {k}</td><td>{v}</td></tr>
          </tbody>
        </table>

        <h2>Settings</h2>
        <table>
          <tbody>
            <tr :for={{k, v} <- kv(@ip.settings)}><td>{k}</td><td>{v}</td></tr>
          </tbody>
        </table>
      </div>
    </main>
    """
  end
end
