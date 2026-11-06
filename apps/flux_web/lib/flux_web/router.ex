defmodule FluxWeb.Router do
  use Phoenix.Router
  import Plug.Conn
  import Phoenix.Controller
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :put_root_layout, html: {FluxWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  scope "/", FluxWeb do
    pipe_through :browser

    live "/", DashboardLive, :index
    live "/ip", IpLive, :index
    live "/trace", TraceLive, :index
  end
end
