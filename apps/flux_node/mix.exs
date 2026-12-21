Code.require_file("../../version.exs", __DIR__)

defmodule FluxNode.MixProject do
  use Mix.Project

  # flux_node — the OPTIONAL node/BBS personality (the FluxNet analogue of
  # FLXNOD32.DLL). Omit this app from a release and you have a plain station
  # (L2/L3/channels/client), exactly like a FlexNet install without flxnod32.dll.
  # Include it and enable it in config and the station answers connects to its
  # SSID range with a command node.
  def project do
    [
      app: :flux_node,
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
