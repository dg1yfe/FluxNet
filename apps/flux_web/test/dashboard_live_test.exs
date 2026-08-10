defmodule FluxWeb.DashboardLiveTest do
  use ExUnit.Case, async: true
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint FluxWeb.Endpoint

  setup do
    %{conn: Phoenix.ConnTest.build_conn()}
  end

  test "mounts and renders the station snapshot (demo source)", %{conn: conn} do
    {:ok, view, html} = live(conn, "/")

    assert html =~ "FluxNet Console"
    assert html =~ "Channels"
    # demo channel + a live link + a monitored frame
    assert html =~ "Direwolf"
    assert html =~ "DB0FBB"
    assert render(view) =~ "DB0XYZ"
  end

  test "a refresh tick re-renders from the source", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    send(view.pid, :refresh)
    assert render(view) =~ "FluxNet Console"
  end
end
