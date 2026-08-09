defmodule FluxNode.Listener do
  @moduledoc """
  The node's incoming-connect demux — the FlexNet "listen for the node's SSID
  range" behaviour. It subscribes to a channel's monitor stream and, for each
  heard SABM whose **destination is this node's call within its SSID range** (and
  which isn't already in a session), spins up a `FluxNode.Session` to answer it.
  Every heard frame's source is also fed to MHeard.

  This is why a node and a user terminal coexist on one station: the node claims
  connects to its SSID range; connects to any other SSID are simply not picked up
  here and are handled by whichever client owns that call.

  ## Options
    * `:mod` / `:channel` — the channel module + pid (must expose `monitor/2`,
      `attach/4`, `send_frame/2`)
    * `:router` — the L3 router used to resolve CONNECT targets
    * `:node_call` — the node's base callsign; `:ssid_lo`/`:ssid_hi` — served range
    * `:mheard` — MHeard process (optional); `:session_sup` — a DynamicSupervisor
      for sessions; `:link_opts`; `:name`
  """
  use GenServer
  alias FluxCore.AX25.{Address, Frame}
  alias FluxNode.{MHeard, Session}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Connected users: `[{remote_call, since_unix}]`."
  def users(listener), do: GenServer.call(listener, :users)

  @impl true
  def init(opts) do
    mod = Keyword.fetch!(opts, :mod)
    channel = Keyword.fetch!(opts, :channel)
    :ok = mod.monitor(channel, self())

    {:ok,
     %{
       mod: mod,
       channel: channel,
       router: Keyword.fetch!(opts, :router),
       node_call: opts |> Keyword.fetch!(:node_call) |> up(),
       lo: Keyword.get(opts, :ssid_lo, 0),
       hi: Keyword.get(opts, :ssid_hi, 15),
       mheard: Keyword.get(opts, :mheard),
       session_sup: Keyword.get(opts, :session_sup),
       started_at: System.monotonic_time(:second),
       link_opts: Keyword.get(opts, :link_opts, []),
       sessions: %{}
     }}
  end

  @impl true
  def handle_call(:users, _from, s) do
    {:reply, Enum.map(s.sessions, fn {call, %{since: since}} -> {call, since} end), s}
  end

  @impl true
  def handle_info({:ax25_monitor, %Frame{} = f}, s) do
    if s.mheard, do: MHeard.record(s.mheard, Address.to_string(f.src))
    {:noreply, maybe_accept(f, s)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, s) do
    {:noreply, %{s | sessions: drop_pid(s.sessions, pid)}}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # ---- accept an incoming connect to our SSID range ---------------------------
  defp maybe_accept(%Frame{type: :sabm, dest: dest, src: src} = f, s) do
    remote = Address.to_string(src)

    if for_us?(dest, s) and not Map.has_key?(s.sessions, remote) do
      me = self()

      spec =
        {Session,
         node_call: Address.to_string(dest),
         remote: remote,
         sabm: Frame.encode(f),
         tx: fn b -> s.mod.send_frame(s.channel, b) end,
         attach: fn link, local, rem -> s.mod.attach(s.channel, local, rem, link) end,
         router: s.router,
         mheard: s.mheard,
         users_fun: fn -> users(me) end,
         node_info: %{call: s.node_call, ssid_lo: s.lo, ssid_hi: s.hi, started_at: s.started_at},
         link_opts: s.link_opts}

      {:ok, pid} = start_session(s.session_sup, spec)
      Process.monitor(pid)

      %{
        s
        | sessions: Map.put(s.sessions, remote, %{pid: pid, since: System.system_time(:second)})
      }
    else
      s
    end
  end

  defp maybe_accept(_frame, s), do: s

  defp start_session(nil, spec), do: Supervisor.child_spec(spec, []) |> start_unsupervised()
  defp start_session(sup, spec), do: DynamicSupervisor.start_child(sup, spec)

  defp start_unsupervised(%{start: {mod, fun, args}}), do: apply(mod, fun, args)

  defp for_us?(%Address{call: call, ssid: ssid}, s),
    do: up(call) == s.node_call and ssid >= s.lo and ssid <= s.hi

  defp drop_pid(sessions, pid),
    do: sessions |> Enum.reject(fn {_c, v} -> v.pid == pid end) |> Map.new()

  # Uppercased call *part* only (ignore SSID) so "DB0XYZ" matches "DB0XYZ-1".
  defp up(call), do: call |> Address.parse() |> Map.fetch!(:call) |> String.upcase()
end
