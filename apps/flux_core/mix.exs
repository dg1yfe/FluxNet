Code.require_file("../../version.exs", __DIR__)

defmodule FluxCore.MixProject do
  use Mix.Project

  # flux_core — the FluxNet protocol engine: AX.25 L2 (gen_statem per link),
  # L3 routing (later), link supervision and the service lifecycle (ADR-0005).
  def project do
    [
      app: :flux_core,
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
    [
      extra_applications: [:logger],
      mod: {FluxCore.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:toml, "~> 0.7"},
      {:stream_data, "~> 1.0", only: [:dev, :test]}
    ]
  end
end
