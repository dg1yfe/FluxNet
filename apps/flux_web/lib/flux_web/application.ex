defmodule FluxWeb.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # The console is an add-on of the station (FluxCore.AddOn): a port in use or
    # a fault in it is a warning, and the station runs on.
    console = %{
      id: FluxWeb.Console,
      start: {__MODULE__, :start_console, []},
      type: :supervisor
    }

    children = [
      {Phoenix.PubSub, name: FluxWeb.PubSub},
      FluxCore.AddOn.wrap(console, what: "the web console", explain: &console_failure/1)
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: FluxWeb.Supervisor)
    |> FluxCore.StartError.check()
  end

  @doc false
  def start_console do
    # A port that cannot be had is found out first: the web server would log an
    # error at every try.
    with :ok <- port_free(Application.get_env(:flux_web, FluxWeb.Endpoint, [])) do
      # Trace taps the station channel and fans heard frames out on PubSub for TraceLive.
      Supervisor.start_link([FluxWeb.Trace, FluxWeb.Endpoint], strategy: :one_for_one)
    end
  end

  defp port_free(config) do
    with true <- config[:server],
         port when is_integer(port) <- config[:http][:port] do
      options = [reuseaddr: true] ++ Keyword.take(config[:http], [:ip])

      case :gen_tcp.listen(port, options) do
        {:ok, socket} -> :gen_tcp.close(socket)
        error -> error
      end
    else
      _ -> :ok
    end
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
