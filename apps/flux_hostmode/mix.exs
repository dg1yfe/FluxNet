Code.require_file("../../version.exs", __DIR__)

defmodule FluxHostmode.MixProject do
  use Mix.Project

  # flux_hostmode — the WA8DED host-mode interface ("JHOST1") on a FluxNet
  # port, so terminal programs written for a TNC (TNT, …) attach to FluxNet.
  def project do
    [
      app: :flux_hostmode,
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

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:flux_core, in_umbrella: true},
      {:flux_channel, in_umbrella: true}
    ]
  end
end
