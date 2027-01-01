defmodule FluxWeb.ConsolePortTest do
  @moduledoc "The web console's port in use: the application starts, the console comes later."
  # async: false: restarts the flux_web application
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  setup do
    endpoint = Application.get_env(:flux_web, FluxWeb.Endpoint)

    on_exit(fn ->
      capture_log(fn -> Application.stop(:flux_web) end)
      Application.put_env(:flux_web, FluxWeb.Endpoint, endpoint)
      Application.delete_env(:flux_core, :add_on)
      {:ok, _} = Application.ensure_all_started(:flux_web)
    end)

    %{endpoint: endpoint}
  end

  defp eventually(fun, tries \\ 500) do
    cond do
      value = fun.() -> value
      tries == 0 -> flunk("did not happen")
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  test "a port in use is warned of once, and the console comes up once it is free", %{
    endpoint: endpoint
  } do
    {:ok, other} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(other)

    log =
      capture_log(fn ->
        :ok = Application.stop(:flux_web)

        config =
          Keyword.merge(endpoint,
            server: true,
            http: [ip: {127, 0, 0, 1}, port: port]
          )

        Application.put_env(:flux_web, FluxWeb.Endpoint, config)
        Application.put_env(:flux_core, :add_on, first_ms: 20, max_ms: 100, stable_ms: 200)

        assert {:ok, _} = Application.ensure_all_started(:flux_web)
        # more failures than a supervisor would put up with
        Process.sleep(700)
        assert Process.whereis(FluxWeb.Supervisor)
        assert Process.whereis(FluxWeb.Endpoint) == nil

        :gen_tcp.close(other)
        eventually(fn -> Process.whereis(FluxWeb.Endpoint) end)

        eventually(fn ->
          case :gen_tcp.connect({127, 0, 0, 1}, port, [], 100) do
            {:ok, sock} -> :gen_tcp.close(sock) == :ok
            _ -> false
          end
        end)

        Process.sleep(400)
      end)

    assert length(String.split(log, "the web console is not available")) == 2
    assert log =~ "FLUX_WEB_PORT"
    # the warning says it; no error line at every try
    refute log =~ "[error]"
    assert log =~ "the web console is available again"
  end
end
