defmodule FluxWeb.DashboardLive do
  @moduledoc "The FluxNet operator console: live channels, links/QSOs, monitor, node."
  use Phoenix.LiveView
  alias FluxWeb.Source

  @refresh_ms 1000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :refresh, @refresh_ms)
    {:ok, assign(socket, snapshot: Source.snapshot())}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, assign(socket, snapshot: Source.snapshot())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <main class="console">
      <header>
        <h1>FluxNet Console</h1>
        <nav class="nav">
          <a href="/" class="active">Dashboard</a>
          <a href="/ip">IP</a>
          <a href="/trace">Trace</a>
        </nav>
      </header>

      <div class="status status-line">
        <span class={["dot", @snapshot.station.up && "up"]}></span>
        <strong><%= @snapshot.station.name %></strong>
      </div>

      <h2>Channels</h2>
      <table>
        <thead>
          <tr><th>Name</th><th>Transport</th><th>Mode</th><th>Status</th><th>Peer</th></tr>
        </thead>
        <tbody>
          <tr :for={ch <- @snapshot.channels}>
            <td><%= ch.name %></td>
            <td><%= ch.transport %></td>
            <td><%= Map.get(ch, :mode, "") %></td>
            <td><%= ch.status %></td>
            <td><%= ch.peer %></td>
          </tr>
        </tbody>
      </table>

      <h2>Links / QSOs</h2>
      <table>
        <thead>
          <tr><th>Local</th><th></th><th>Remote</th><th>State</th><th>Since (UTC)</th></tr>
        </thead>
        <tbody>
          <tr :for={l <- @snapshot.links}>
            <td><%= l.local %></td>
            <td>&rarr;</td>
            <td><%= l.remote %></td>
            <td><span class={["state", to_string(l.state)]}><%= l.state %></span></td>
            <td><%= l.since %></td>
          </tr>
          <tr :if={@snapshot.links == []}>
            <td colspan="5" class="empty">no active links</td>
          </tr>
        </tbody>
      </table>

      <h2>Monitor (times in UTC) <a class="more" href="/trace">full trace &rarr;</a></h2>
      <ul class="monitor">
        <li :for={m <- @snapshot.monitor}>
          <span class="ts"><%= m.ts %></span>
          <span class="call"><%= m.from %></span> &gt; <span class="call"><%= m.to %></span>:
          <%= m.text %>
        </li>
        <li :if={@snapshot.monitor == []} class="empty">quiet</li>
      </ul>

      <h2>Node</h2>
      <p :if={@snapshot.node.enabled}>
        <strong><%= @snapshot.node.call %></strong> —
        <%= @snapshot.node.neighbors %> neighbours, <%= @snapshot.node.routes %> routes
      </p>
      <p :if={!@snapshot.node.enabled} class="empty">node disabled</p>
    </main>
    """
  end
end
