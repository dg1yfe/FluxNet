Code.require_file("../../version.exs", __DIR__)

defmodule FluxClient.MixProject do
  use Mix.Project

  # flux_client — a reference terminal for FluxNet: connect to a station over a
  # KISS channel, type to send, see received data, monitor heard frames. The
  # modern equivalent of flextalk / a console TNC.
  def project do
    [
      app: :flux_client,
      version: FluxNetVersion.semver(),
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:flux_core, in_umbrella: true},
      {:flux_channel, in_umbrella: true}
    ]
  end
end
