defmodule Fluxnet.MixProject do
  use Mix.Project

  # FluxNet — umbrella root. Apps live under apps/ (see docs/architecture.md).
  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases()
    ]
  end

  # Deps shared across the umbrella (per-app deps live in each app's mix.exs).
  defp deps, do: []

  defp aliases do
    [
      # Run the golden-vector suite (the acceptance gate, docs/decisions.md FD-7).
      test: ["test"]
    ]
  end
end
