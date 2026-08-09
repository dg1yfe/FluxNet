defmodule FluxChannel.MixProject do
  use Mix.Project

  # flux_channel — the channel-driver layer: the transport behaviour plus KISS
  # (serial/TCP) and AXUDP/AXIP drivers (ADR-0011). KISS framing reuses the
  # flux_native primitive; the loopback channel is a dev/test transport.
  def project do
    [
      app: :flux_channel,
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
      {:flux_native, in_umbrella: true},
      {:flux_core, in_umbrella: true}
    ]
  end
end
