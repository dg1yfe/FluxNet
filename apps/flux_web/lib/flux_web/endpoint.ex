defmodule FluxWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :flux_web

  @session_options [
    store: :cookie,
    key: "_flux_web_key",
    signing_salt: "fluxWebSs",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]]

  # Prebuilt Phoenix/LiveView JS is served straight from the deps (no bundler);
  # app.css/app.js live in this app's priv/static.
  plug Plug.Static, at: "/js/phoenix", from: :phoenix, gzip: false, only: ["phoenix.min.js"]

  plug Plug.Static,
    at: "/js/live_view",
    from: :phoenix_live_view,
    gzip: false,
    only: ["phoenix_live_view.min.js"]

  plug Plug.Static, at: "/assets", from: :flux_web, gzip: false, only: ["app.css", "app.js", "favicon.svg", "favicon.png", "apple-touch-icon.png"]

  plug Plug.Session, @session_options
  plug FluxWeb.Router
end
