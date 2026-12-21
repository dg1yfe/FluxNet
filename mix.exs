Code.require_file("version.exs", __DIR__)

defmodule Fluxnet.MixProject do
  use Mix.Project

  # FluxNet — umbrella root. Apps live under apps/ (see docs/architecture.md).
  def project do
    [
      apps_path: "apps",
      version: FluxNetVersion.semver(),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      releases: releases()
    ]
  end

  # The always-on daemon release. Bundles the station (flux_station + its deps:
  # flux_core, flux_channel, flux_native) and the web console (flux_web, serving
  # on http://localhost:8080). Build with `MIX_ENV=prod mix release`; run/install
  # as a service per `deploy/`. Station config comes from FLUXNET_CONFIG at boot;
  # the console reads the running station (see config/runtime.exs).
  defp releases do
    [
      fluxnet: [
        # the release carries the version as users see it (YY-MM-NN[-pre])
        version: FluxNetVersion.display(),
        # flux_node is a runtime-optional library (FluxStation starts FluxNode only
        # when [node] is configured); it must be bundled so the node is available.
        applications: [flux_station: :permanent, flux_node: :permanent, flux_web: :permanent]
      ]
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
