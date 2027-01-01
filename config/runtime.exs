import Config

# Runtime configuration — evaluated at release boot (and by mix at runtime).
#
# If FLUXNET_CONFIG points at a TOML station file, load it and hand it to the
# flux_station daemon; its Application then starts the station automatically. When
# unset (dev/test, or the interactive client), the daemon starts empty and opens
# no channel. A file that cannot be loaded aborts the boot, except for a release
# `eval`, which never starts the station (see FluxCore.Config.from_env/1).
# A station run by the tray launcher or as a service has no console: why it did
# not start also goes into last-error.txt (FluxCore.StartError).
loaded =
  try do
    FluxCore.Config.from_env()
  rescue
    error ->
      FluxCore.StartError.report(Exception.message(error))
      reraise error, __STACKTRACE__
  end

case loaded do
  {:ok, station} ->
    FluxCore.StartError.clear()
    config :flux_station, station: station

  {:skipped, path, reason} ->
    IO.puts(
      :stderr,
      "FluxNet: FLUXNET_CONFIG (#{path}) not loaded (#{inspect(reason)}); " <>
        "ignored for eval, which does not start the station."
    )

  :none ->
    :ok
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
