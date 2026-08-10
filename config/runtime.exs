import Config

# Runtime configuration — evaluated at release boot (and by mix at runtime).
#
# If FLUXNET_CONFIG points at a TOML station file, load it and hand it to the
# flux_station daemon; its Application then starts the station automatically. When
# unset (dev/test, or the interactive client), the daemon starts empty and opens
# no channel.
if path = System.get_env("FLUXNET_CONFIG") do
  case FluxCore.Config.load(path) do
    {:ok, station} ->
      config :flux_station, station: station

    {:error, reason} ->
      raise "FLUXNET_CONFIG (#{path}) could not be loaded: #{inspect(reason)}"
  end
end

# In the packaged release the console reads the *running* station (config.exs
# defaults to the Demo source so a standalone `mix` console is still populated).
# RELEASE_NAME is set only when booting a release, not under plain `mix`.
if System.get_env("RELEASE_NAME") do
  config :flux_web, :source, FluxWeb.Source.Station

  # Optional: expose/relocate the console. Defaults stay 127.0.0.1:8080.
  if port = System.get_env("FLUX_WEB_PORT") do
    config :flux_web, FluxWeb.Endpoint, http: [port: String.to_integer(port)]
  end
end
