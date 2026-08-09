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
