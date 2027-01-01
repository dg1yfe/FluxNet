defmodule FluxChannel.FlexApi.Gateway do
  @moduledoc """
  The core side of the FlexNet-API shim bridge. Spawns the `flux_flexapi` sidecar
  as a **supervised Erlang Port** and talks to it over stdin/stdout (`packet: 4`).

  The sidecar owns the Windows `FlexNet API RAM` mailbox and serves client reads
  from a local mirror; this gateway receives the sidecar's **actions**, drives a
  `FluxChannel.FlexApi.Backend`, and sends the backend's **pushes** back to keep
  that mirror fresh. Because the pipe carries only actions + state deltas (both
  radio-bounded), a client hammering the API never turns into pipe traffic.

  A sidecar that ends takes the gateway down with
  `{:shutdown, {:sidecar_exited, status}}`; the station starts it again
  (`FluxCore.AddOn`).

  Options: `:executable` (path to the built sidecar), `:backend`
  (+ `:backend_opts`), and an optional `:name`.

      {:ok, gw} = Gateway.start_link(executable: path, backend: LoopbackBackend)
  """
  use GenServer

  alias FluxChannel.FlexApi.Dispatch
  alias FluxCore.AddOn

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @impl true
  def init(opts) do
    # so terminate/2 runs on a station stop: the backend closes its links
    Process.flag(:trap_exit, true)
    exe = Keyword.fetch!(opts, :executable)
    mod = Keyword.fetch!(opts, :backend)
    {:ok, bstate} = mod.init(Keyword.get(opts, :backend_opts, []))
    refresh = Keyword.get(opts, :route_refresh_ms)

    # Name profile for the shim's Win32 objects. Default "legacy" = the bare,
    # unqualified names (+ the `FlexNet-Controller` liveness mutex) that unmodified
    # clients like Paxon and flextalk open, all in the user's session — the desktop
    # drop-in case. Override with `[flexapi] profile = "nt"` for the Global\-prefixed
    # names a service + FLEXCTL want.
    profile = Keyword.get(opts, :profile, "legacy")
    env = [{~c"FLUX_FLEXAPI_PROFILE", String.to_charlist(profile)}]

    # [flexapi] identical_strings: the shim answers the version and ident
    # queries with the original's texts.
    env =
      if Keyword.get(opts, :identical_strings, false),
        do: [{~c"FLUX_FLEXAPI_STRINGS", ~c"original"} | env],
        else: env

    port =
      Port.open(
        {:spawn_executable, exe},
        [:binary, :exit_status, :hide, {:packet, 4}, {:env, env}]
      )

    # Fill the sidecar's mirror with the port states and idents (then READY)
    # before any client's ax_init, which no longer has to fetch them.
    {push_bodies, bstate} = Dispatch.on_action(<<0x01>>, mod, bstate)
    Enum.each(push_bodies, &AddOn.command(port, &1))

    schedule_route_refresh(refresh)
    {:ok, %{port: port, mod: mod, bstate: bstate, refresh: refresh}}
  end

  defp schedule_route_refresh(nil), do: :ok
  defp schedule_route_refresh(ms), do: Process.send_after(self(), :refresh_routes, ms)

  @impl true
  # An action from the sidecar → drive the backend → send back its pushes.
  def handle_info({port, {:data, body}}, %{port: port} = s) do
    {push_bodies, bstate} = Dispatch.on_action(body, s.mod, s.bstate)
    Enum.each(push_bodies, &AddOn.command(port, &1))
    {:noreply, %{s | bstate: bstate}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = s) do
    {:stop, {:shutdown, {:sidecar_exited, status}}, s}
  end

  def handle_info({:EXIT, port, reason}, %{port: port} = s) do
    {:stop, {:shutdown, {:sidecar_exited, AddOn.exit_status(port, reason)}}, s}
  end

  # Periodic route refresh: reschedule, then let the backend emit a ROUTES push.
  def handle_info(:refresh_routes, %{port: port} = s) do
    schedule_route_refresh(s.refresh)
    {push_bodies, bstate} = Dispatch.on_info(:refresh_routes, s.mod, s.bstate)
    Enum.each(push_bodies, &AddOn.command(port, &1))
    {:noreply, %{s | bstate: bstate}}
  end

  # Any other message (e.g. {:l2, link, event} the backend subscribed to) →
  # the backend may turn it into pushes.
  def handle_info(msg, %{port: port} = s) do
    {push_bodies, bstate} = Dispatch.on_info(msg, s.mod, s.bstate)
    Enum.each(push_bodies, &AddOn.command(port, &1))
    {:noreply, %{s | bstate: bstate}}
  end

  @impl true
  def terminate(_reason, %{mod: mod, bstate: bstate}) do
    if function_exported?(mod, :shutdown, 1), do: mod.shutdown(bstate)
    :ok
  end
end
