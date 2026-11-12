defmodule FluxWeb.IpLive do
  @moduledoc """
  IP over AX.25 in the console: the gateway's addresses and host side, its
  counters and connected-mode settings, the route table (configured, changed
  at runtime and learned), the learn and routed tables, the IP links and the
  datagrams waiting for one. Routes can be added, changed and deleted here
  (`FluxChannel.IP.Gateway.put_route/2`; kept across restarts), and the
  runtime changes dropped again; the other tables are read-only.
  """
  use Phoenix.LiveView
  alias FluxWeb.Source

  @refresh_ms 1000

  @blank %{
    "dest" => "",
    "via" => "",
    "digis" => "",
    "port" => "0",
    "mode" => "ui",
    "kind" => "permanent",
    "vj" => "false"
  }

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :refresh, @refresh_ms)
    {:ok, assign(socket, ip: Source.ip(), form: @blank, msg: nil)}
  end


  @impl true
  def handle_event("save", params, socket) do
    form = Map.merge(@blank, Map.take(params, Map.keys(@blank)))

    route = %{
      "dest" => String.trim(form["dest"]),
      "via" => String.trim(form["via"]),
      "digis" => String.split(form["digis"]),
      "port" => int(form["port"]),
      "mode" => form["mode"],
      "kind" => form["kind"],
      "vj" => form["vj"] == "true"
    }

    case Source.put_route(route) do
      {:ok, warnings} ->
        msg = Enum.join(["route #{route["dest"]} saved" | warnings], "; ")
        {:noreply, assign(socket, ip: Source.ip(), form: @blank, msg: {:ok, msg})}

      {:error, why} ->
        {:noreply, assign(socket, form: form, msg: {:error, why})}
    end
  end

  def handle_event("edit", %{"dest" => dest}, socket) do
    case Enum.find((socket.assigns.ip || %{routes: []}).routes, &(&1.dest == dest)) do
      nil ->
        {:noreply, socket}

      r ->
        form = %{
          "dest" => dest,
          "via" => r.via,
          "digis" => Enum.join(r.digis, " "),
          "port" => to_string(r.port),
          "mode" => to_string(r.mode),
          "kind" => if(r.kind == :manual, do: "manual", else: "permanent"),
          "vj" => to_string(Map.get(r, :vj, false))
        }

        {:noreply, assign(socket, form: form, msg: nil)}
    end
  end

  def handle_event("delete", %{"dest" => dest}, socket) do
    msg =
      case Source.delete_route(dest) do
        :ok -> {:ok, "route #{dest} deleted"}
        {:error, why} -> {:error, why}
      end

    {:noreply, assign(socket, ip: Source.ip(), msg: msg)}
  end

  def handle_event("reset", _params, socket) do
    msg =
      case Source.reset_routes() do
        :ok -> {:ok, "routes are station.toml's again"}
        {:error, why} -> {:error, why}
      end

    {:noreply, assign(socket, ip: Source.ip(), form: @blank, msg: msg)}
  end

  defp int(s) do
    case Integer.parse(to_string(s)) do
      {n, ""} -> n
      _ -> s
    end
  end

  defp source(r), do: Map.get(r, :source, if(r.kind == :learned, do: :learned, else: :config))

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
        <p :if={@msg} class={["msg", elem(@msg, 0) == :error && "error"]}>{elem(@msg, 1)}</p>
        <table>
          <thead>
            <tr>
              <th>Destination</th><th>Via</th><th>Digipeaters</th><th>Port</th><th>Mode</th><th>VJ</th><th>Kind</th><th>From</th><th></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={r <- @ip.routes}>
              <td>{r.dest}</td>
              <td>{r.via}</td>
              <td>{digis(r.digis)}</td>
              <td>{r.port}</td>
              <td>{r.mode}</td>
              <td>{if Map.get(r, :vj), do: "yes", else: ""}</td>
              <td>{r.kind}</td>
              <td>{source(r)}</td>
              <td>
                <button phx-click="edit" phx-value-dest={r.dest}>edit</button>
                <button phx-click="delete" phx-value-dest={r.dest} data-confirm={"Delete the route for #{r.dest}?"}>delete</button>
              </td>
            </tr>
            <tr :if={@ip.routes == []}><td colspan="9" class="empty">no routes</td></tr>
          </tbody>
        </table>

        <form id="route-form" phx-submit="save" class="route-form">
          <input name="dest" value={@form["dest"]} placeholder="44.130.20.78, 44.130.0.0/16 or default" />
          <input name="via" value={@form["via"]} placeholder="via (callsign)" />
          <input name="digis" value={@form["digis"]} placeholder="digipeaters" />
          <input name="port" value={@form["port"]} size="3" />
          <select name="mode">
            <option value="ui" selected={@form["mode"] == "ui"}>ui</option>
            <option value="vc" selected={@form["mode"] == "vc"}>vc</option>
          </select>
          <select name="kind">
            <option value="permanent" selected={@form["kind"] == "permanent"}>permanent</option>
            <option value="manual" selected={@form["kind"] == "manual"}>manual</option>
          </select>
          <label><input type="checkbox" name="vj" value="true" checked={@form["vj"] == "true"} /> VJ</label>
          <button type="submit">save route</button>
          <button type="button" phx-click="reset" data-confirm="Drop every route change made here and use station.toml's routes?">use station.toml</button>
        </form>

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
