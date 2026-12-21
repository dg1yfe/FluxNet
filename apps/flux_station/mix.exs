Code.require_file("../../version.exs", __DIR__)

defmodule FluxStation.MixProject do
  use Mix.Project

  # flux_station — the headless, always-on station daemon: a supervision tree that
  # brings up the KISS channel and (optionally) a digipeater from config. This is
  # the app a `mix release` runs as a service (systemd / launchd / erlsrv).
  def project do
    [
      app: :flux_station,
      version: FluxNetVersion.semver(),
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {FluxStation.Application, []}
    ]
  end

  defp deps do
    [
      {:flux_core, in_umbrella: true},
      {:flux_channel, in_umbrella: true},
      {:flux_hostmode, in_umbrella: true}
    ]
  end
end
