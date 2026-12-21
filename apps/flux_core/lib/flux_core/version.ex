defmodule FluxCore.Version do
  @moduledoc """
  FluxNet's version as users see it (`YY-MM-NN[-pre]`, e.g. `26-12-01-rc.1`),
  read from the umbrella's `VERSION` file when this module is compiled. The
  apps' own (Mix) versions are its SemVer form; see `version.exs`.
  """
  @path Path.expand("../../../../VERSION", __DIR__)
  @external_resource @path
  @version @path |> File.read!() |> String.trim()

  @doc "The version, e.g. 26-12-01-rc.1."
  def display, do: @version
end
