defmodule Mix.Tasks.Flux.Station do
  @shortdoc "Run a FluxNet station daemon (channel + optional digipeater) in the foreground"
  @moduledoc """
  Run a headless FluxNet station in the foreground (dev/testing without a release).

      mix flux.station --config station.toml
      FLUXNET_CONFIG=station.toml mix flux.station

  Reads the TOML station config (`FluxCore.Config`), starts the channel and — if
  `digipeat = true` with a callsign — a digipeater, then blocks. For always-on
  deployment build a release instead (`MIX_ENV=prod mix release`) and install it
  as a service; see `deploy/`.
  """
  use Mix.Task

  @impl Mix.Task
  def run(argv) do
    Mix.Task.run("app.start")
    {opts, _rest, _invalid} = OptionParser.parse(argv, strict: [config: :string])

    path =
      opts[:config] || System.get_env("FLUXNET_CONFIG") ||
        Mix.raise("provide --config PATH or set FLUXNET_CONFIG")

    case FluxCore.Config.load(path) do
      {:ok, config} ->
        {:ok, _pid} = FluxStation.start_link(config)
        where = describe(config)
        IO.puts("FluxNet station up: #{config.mycall} via #{where} (digipeat=#{config.digipeat})")
        IO.puts("Ctrl-C to stop.")
        Process.sleep(:infinity)

      {:error, reason} ->
        Mix.raise("config error (#{path}): #{inspect(reason)}")
    end
  end

  defp describe(%{transport: :serial} = c), do: "serial #{c.serial}@#{c.speed}"
  defp describe(c), do: "#{c.host}:#{c.port}"
end
