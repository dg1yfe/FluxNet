Code.require_file("../../version.exs", __DIR__)

defmodule FluxWeb.MixProject do
  use Mix.Project

  # flux_web — the FluxNet operator console: a Phoenix LiveView dashboard showing
  # live station state (channels, links/QSOs, monitor stream, node/router). This is
  # the cross-platform UI (any browser); on Windows the native tray app fronts it.
  def project do
    [
      app: :flux_web,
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
      mod: {FluxWeb.Application, []}
    ]
  end

  defp deps do
    [
      {:flux_core, in_umbrella: true},
      {:phoenix, "~> 1.7"},
      {:phoenix_live_view, "~> 1.0"},
      {:phoenix_html, "~> 4.1"},
      {:bandit, "~> 1.5"},
      {:jason, "~> 1.4"},
      # LiveView 1.2's test DOM parser (precompiled NIFs; test-only).
      {:lazy_html, ">= 0.1.0", only: :test}
    ]
  end
end
