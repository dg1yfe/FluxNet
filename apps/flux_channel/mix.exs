Code.require_file("../../version.exs", __DIR__)

defmodule FluxChannel.MixProject do
  use Mix.Project

  # flux_channel — the channel-driver layer: the transport behaviour plus KISS
  # (serial/TCP) and AXUDP/AXIP drivers (ADR-0011). KISS framing reuses the
  # flux_native primitive; the loopback channel is a dev/test transport.
  def project do
    [
      app: :flux_channel,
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

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def application do
    [extra_applications: [:logger], mod: {FluxChannel.Application, []}]
  end

  defp deps do
    [
      {:flux_native, in_umbrella: true},
      {:flux_core, in_umbrella: true},
      {:circuits_uart, "~> 1.5"}
    ]
  end
end
