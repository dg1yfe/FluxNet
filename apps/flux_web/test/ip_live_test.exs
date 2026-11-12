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

  # The demo's IP state, with route changes going to the test process.
  defmodule Editable do
    @behaviour FluxWeb.Source
    @impl true
    def snapshot, do: FluxWeb.Source.Demo.snapshot()
    @impl true
    def ip, do: FluxWeb.Source.Demo.ip()
    @impl true
    def put_route(%{"via" => "BAD"}), do: {:error, "no valid destination or via"}

    def put_route(r) do
      send(:ip_live_test, {:put, r})
      {:ok, []}
    end

    @impl true
    def delete_route(d), do: send(:ip_live_test, {:delete, d}) && :ok
    @impl true
    def reset_routes, do: send(:ip_live_test, :reset) && :ok
  end

  setup do
    %{conn: Phoenix.ConnTest.build_conn()}
  end

  defp with_source(mod) do
    prev = Application.get_env(:flux_web, :source)
    Application.put_env(:flux_web, :source, mod)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:flux_web, :source, prev),
        else: Application.delete_env(:flux_web, :source)
    end)
  end

  test "routes: save, edit, delete, reset", %{conn: conn} do
    Process.register(self(), :ip_live_test)
    with_source(Editable)
    {:ok, view, _html} = live(conn, "/ip")

    html =
      view
      |> form("#route-form", %{
        "dest" => "44.1.0.0/16",
        "via" => "N0AAA-1",
        "digis" => "DB0X DB0Y",
        "port" => "1",
        "mode" => "vc",
        "kind" => "manual",
        "vj" => "true"
      })
      |> render_submit()

    assert_received {:put, r}

    assert r == %{
             "dest" => "44.1.0.0/16",
             "via" => "N0AAA-1",
             "digis" => ["DB0X", "DB0Y"],
             "port" => 1,
             "mode" => "vc",
             "kind" => "manual",
             "vj" => true
           }

    assert html =~ "route 44.1.0.0/16 saved"

    html = view |> form("#route-form", %{"dest" => "44.2.0.0/16", "via" => "BAD"}) |> render_submit()
    assert html =~ "no valid destination or via"

    # edit fills the form from the row
    html = view |> element(~s(button[phx-click="edit"][phx-value-dest="44.130.20.78/32"])) |> render_click()
    assert html =~ ~s(value="DB0BM-8")
    assert html =~ ~s(value="DB0TTM")

    view |> element(~s(button[phx-click="delete"][phx-value-dest="0.0.0.0/0"])) |> render_click()
    assert_received {:delete, "0.0.0.0/0"}

    assert view |> element(~s(button[phx-click="reset"])) |> render_click() =~ "station.toml"
    assert_received :reset
  end

  test "the demo source cannot change routes, and says so", %{conn: conn} do
    with_source(FluxWeb.Source.Demo)
    {:ok, view, _html} = live(conn, "/ip")
    html = view |> form("#route-form", %{"dest" => "default", "via" => "N0X"}) |> render_submit()
    assert html =~ "cannot change routes"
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
