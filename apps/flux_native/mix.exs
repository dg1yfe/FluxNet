defmodule FluxNative.MixProject do
  use Mix.Project

  # flux_native — Rust NIFs (via rustler) for FluxNet's pure, hot, non-blocking
  # primitives: CRC-16/X-25, callsign codec, AX.25/KISS framer (ADR-0011 / FD-4).
  def project do
    [
      app: :flux_native,
      version: "0.1.0",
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
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:rustler, "~> 0.34"}
    ]
  end
end
