defmodule FluxWeb.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # The console is an add-on of the station (FluxCore.AddOn): a port in use or
    # a fault in it is a warning, and the station runs on.
    console = %{
      id: FluxWeb.Console,
      start:
        {Supervisor, :start_link,
         [
           [
             # Taps the station channel and fans heard frames out on PubSub for TraceLive.
             FluxWeb.Trace,
             FluxWeb.Endpoint
           ],
           [strategy: :one_for_one]
         ]},
      type: :supervisor
    }

    children = [
      {Phoenix.PubSub, name: FluxWeb.PubSub},
      FluxCore.AddOn.wrap(console, what: "the web console", explain: &console_failure/1)
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: FluxWeb.Supervisor)
    |> FluxCore.StartError.check()
  end

  defp console_failure(reason) do
    port = Application.get_env(:flux_web, FluxWeb.Endpoint, [])[:http][:port]

    cause =
      if inspect(reason, limit: :infinity) =~ "eaddrinuse",
        do: "TCP port #{port} is already in use",
        else: FluxCore.StartError.describe(reason)

    {cause, "For another port set the environment variable FLUX_WEB_PORT."}
  end

  @impl true
  def config_change(changed, _new, removed) do
    FluxWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
