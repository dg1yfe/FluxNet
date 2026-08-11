defmodule FluxWeb.TraceLiveTest do
  # Serial: these broadcast on the shared "trace" PubSub topic, and every mounted
  # TraceLive subscribes to it — running the cases concurrently would cross-talk.
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint FluxWeb.Endpoint

  setup do
    %{conn: Phoenix.ConnTest.build_conn()}
  end

  defp entry(info, dir \\ :rx),
    do: %{
      id: "f#{System.unique_integer([:positive])}",
      at: "12:00:00",
      dir: dir,
      port: 0,
      from: "DL1ABC",
      to: "APRS",
      via: "",
      type: "UI",
      pid: "—",
      info: info
    }

  defp push(e), do: Phoenix.PubSub.broadcast(FluxWeb.PubSub, FluxWeb.Trace.topic(), {:trace, e})

  test "mounts, shows the empty state, then renders a live frame", %{conn: conn} do
    {:ok, view, html} = live(conn, "/trace")
    assert html =~ "Trace"
    assert html =~ "waiting for the channel"

    push(entry("hello world"))
    assert render(view) =~ "hello world"
    assert render(view) =~ "DL1ABC"

    # A transmitted frame is tagged TX in the direction column.
    push(entry("beacon out", :tx))
    html = render(view)
    assert html =~ "beacon out"
    assert html =~ "TX"
  end

  test "pause suppresses new frames and counts them", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/trace")

    view |> element("button", "Pause") |> render_click()
    push(entry("while-paused-line"))

    refute render(view) =~ "while-paused-line"
    assert render(view) =~ "while paused"

    # Resuming reloads, and the control flips back.
    assert view |> element("button", "Resume") |> render_click() =~ "Pause"
  end

  test "clear empties the view", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/trace")

    push(entry("to-be-cleared"))
    assert render(view) =~ "to-be-cleared"

    html = view |> element("button", "Clear") |> render_click()
    refute html =~ "to-be-cleared"
    assert html =~ "waiting for the channel"
  end
end
