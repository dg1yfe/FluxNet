import Config

# FluxNet umbrella configuration. Per-environment / per-app config is added as
# the apps grow (flux_core service lifecycle, flux_channel transports, …).

# ---- flux_web: the operator console (Phoenix LiveView) ----------------------
config :flux_web, FluxWeb.Endpoint,
  # Serve with Bandit (the dep), not the Phoenix-default Cowboy adapter.
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  http: [ip: {127, 0, 0, 1}, port: 8080],
  # bind a port everywhere except tests (which drive the endpoint in-process)
  server: config_env() != :test,
  secret_key_base: String.duplicate("fluxnet0", 8),
  live_view: [signing_salt: "fluxWebLvSalt"],
  pubsub_server: FluxWeb.PubSub,
  render_errors: [formats: [html: FluxWeb.ErrorHTML], layout: false]

# The station-state source the console polls (Demo ships canned data; Station
# reads a running FluxNet station).
config :flux_web, :source, FluxWeb.Source.Demo

config :phoenix, :json_library, Jason
