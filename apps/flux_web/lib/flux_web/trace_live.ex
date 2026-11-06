defmodule FluxWeb.TraceLive do
  @moduledoc """
  Live AX.25 frame trace: every frame heard on the channel, newest first, pushed
  over `Phoenix.PubSub` from `FluxWeb.Trace`. Pause freezes the view (counting
  what it skips); Clear empties it. Rendered with LiveView streams so a busy
  channel doesn't grow the socket's assigns.
  """
  use Phoenix.LiveView
  alias FluxWeb.Trace

  @limit 500

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(FluxWeb.PubSub, Trace.topic())
    recent = Trace.recent(@limit)

    socket =
      socket
      |> assign(paused: false, missed: 0, count: length(recent), empty?: recent == [])
      # recent/1 is newest-first; the stream renders in insertion order, so the
      # top row is the newest. New frames are prepended at :at 0.
      |> stream(:frames, recent, limit: @limit)

    {:ok, socket}
  end

  @impl true
  def handle_info({:trace, _entry}, %{assigns: %{paused: true}} = socket),
    do: {:noreply, update(socket, :missed, &(&1 + 1))}

  def handle_info({:trace, entry}, socket) do
    {:noreply,
     socket
     |> stream_insert(:frames, entry, at: 0, limit: @limit)
     |> update(:count, &(&1 + 1))
     |> assign(empty?: false)}
  end

  @impl true
  def handle_event("toggle_pause", _params, socket) do
    paused = not socket.assigns.paused

    socket =
      if paused do
        assign(socket, paused: true)
      else
        # Resuming: reload from the buffer so nothing skipped is missing.
        recent = Trace.recent(@limit)

        socket
        |> assign(paused: false, missed: 0, empty?: recent == [])
        |> stream(:frames, recent, reset: true, limit: @limit)
      end

    {:noreply, socket}
  end

  def handle_event("clear", _params, socket) do
    {:noreply,
     socket
     |> stream(:frames, [], reset: true, limit: @limit)
     |> assign(empty?: true, missed: 0)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <main class="console">
      <header>
        <h1>FluxNet Console</h1>
        <nav class="nav">
          <a href="/">Dashboard</a>
          <a href="/ip">IP</a>
          <a href="/trace" class="active">Trace</a>
        </nav>
      </header>

      <div class="trace-bar">
        <h2>Trace <span class="muted">— frames heard on the channel (UTC)</span></h2>
        <div class="controls">
          <span class="muted">
            <%= @count %> seen<%= if @paused and @missed > 0, do: " · #{@missed} while paused" %>
          </span>
          <button phx-click="toggle_pause"><%= if @paused, do: "Resume", else: "Pause" %></button>
          <button phx-click="clear">Clear</button>
        </div>
      </div>

      <table class="trace">
        <thead>
          <tr>
            <th>Time</th><th>Port</th><th></th><th>From</th><th>To</th><th>Via</th><th>Type</th><th>PID</th><th>Info</th>
          </tr>
        </thead>
        <tbody id="frames" phx-update="stream">
          <tr :for={{dom_id, f} <- @streams.frames} id={dom_id} class={"dir-#{f.dir}"}>
            <td class="ts"><%= f.at %></td>
            <td class="port-id"><%= f.port %></td>
            <td class={["dir", to_string(f.dir)]}><%= if f.dir == :tx, do: "TX »", else: "« RX" %></td>
            <td class="call"><%= f.from %></td>
            <td class="call"><%= f.to %></td>
            <td class="via"><%= f.via %></td>
            <td class="type"><%= f.type %></td>
            <td class="pid"><%= f.pid %></td>
            <td class="info"><%= f.info %></td>
          </tr>
        </tbody>
      </table>

      <p :if={@empty?} class="empty">no frames heard yet — waiting for the channel.</p>
    </main>
    """
  end
end
