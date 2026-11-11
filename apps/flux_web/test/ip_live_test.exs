defmodule FluxWeb.IpLiveTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint FluxWeb.Endpoint

  defmodule NoIp do
    @behaviour FluxWeb.Source
    @impl true
    def snapshot, do: FluxWeb.Source.Demo.snapshot()
  end

  setup do
    %{conn: Phoenix.ConnTest.build_conn()}
  end

  test "shows the gateway, its routes, links, tables and counters (demo source)", %{conn: conn} do
    {:ok, view, html} = live(conn, "/ip")
    assert html =~ "DL1ABC-10"
    assert html =~ "44.130.63.47"
    # a configured vc route with a digipeater, a learned one, the default
    assert html =~ "44.130.20.78/32" and html =~ "DB0TTM" and html =~ "learned"
    assert html =~ "0.0.0.0/0"
    assert html =~ "44.128.0.0/10"
    assert html =~ "forwards nowhere"
    assert html =~ "vc_connects"
    assert html =~ "vc_idle"
    send(view.pid, :refresh)
    assert render(view) =~ "IP links"
  end

  test "a source without an IP gateway says so", %{conn: conn} do
    prev = Application.get_env(:flux_web, :source)
    Application.put_env(:flux_web, :source, NoIp)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:flux_web, :source, prev),
        else: Application.delete_env(:flux_web, :source)
    end)

    {:ok, _view, html} = live(conn, "/ip")
    assert html =~ "no IP gateway"
  end

  test "the live source reads nil when the station runs no IP gateway" do
    assert FluxWeb.Source.Station.ip() == nil
  end

  test "the dashboard links to the IP page", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/")
    assert html =~ ~s(href="/ip")
  end
end
