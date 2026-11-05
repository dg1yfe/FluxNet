defmodule Mix.Tasks.Flux.ImportFlexnet do
  @shortdoc "Import a FlexNet install's registry config into a FluxNet station.toml"
  @moduledoc """
  Read an existing FlexNet install's config from the Windows registry
  (`HKLM\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32`, the 32-bit view FlexNet/32 writes
  on 64-bit Windows, else `HKLM\\SOFTWARE\\FlexNet\\Drv32`) and render a FluxNet `station.toml` — one
  `[[port]]` per FlexNet channel. Run it **on the FlexNet PC** (it reads that
  machine's registry).

      mix flux.import_flexnet                 # print the station.toml to stdout
      mix flux.import_flexnet --out station.toml

  Review the result before use (set your callsign, add any AXUDP/AXIP peers).
  See `FluxCore.FlexNetImport` for the driver→transport mapping.
  """
  use Mix.Task

  @impl Mix.Task
  def run(argv) do
    {opts, _rest, _invalid} = OptionParser.parse(argv, strict: [out: :string])

    case FluxCore.FlexNetImport.run() do
      {:ok, toml, source} ->
        case opts[:out] do
          nil ->
            IO.puts(toml)

          path ->
            File.write!(path, toml)
            Mix.shell().info("Wrote #{path} (from #{source})")
        end

      {:error, :not_windows} ->
        Mix.raise(
          "Registry import is Windows-only — it reads HKLM\\Software\\FlexNet. Run it on the FlexNet PC."
        )

      {:error, :no_flexnet} ->
        searched = Enum.map_join(FluxCore.FlexNetImport.registry_paths(), ", ", &elem(&1, 0))
        Mix.raise("No FlexNet config found in the registry (checked #{searched}).")

      {:error, reason} ->
        Mix.raise("Import failed: #{inspect(reason)}")
    end
  end
end
