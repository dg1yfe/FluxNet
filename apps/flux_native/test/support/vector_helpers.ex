defmodule FluxNet.VectorHelpers do
  @moduledoc """
  Shared loaders for the golden-vector JSON files (`fluxnet/test/vectors/`), the
  acceptance gate (FD-7). Used by the flux_native test suites.
  """

  # test/support → up 4 → fluxnet root, then test/vectors/<name>
  @vectors_dir Path.join([__DIR__, "..", "..", "..", "..", "test", "vectors"])

  @doc "Load the `vectors` list from a vector file by basename."
  def load(name) do
    @vectors_dir
    |> Path.join(name)
    |> File.read!()
    |> JSON.decode!()
    |> Map.fetch!("vectors")
  end

  @doc "Absolute path of a vector file (for `@external_resource`)."
  def path(name), do: Path.join(@vectors_dir, name)

  @doc ~S(Parse a hex integer string like "0x906e".)
  def parse_hex("0x" <> h), do: String.to_integer(h, 16)
  def parse_hex(h) when is_binary(h), do: String.to_integer(h, 16)

  @doc "Decode a lowercase hex string to bytes (empty string → empty binary)."
  def unhex(""), do: <<>>
  def unhex(h) when is_binary(h), do: Base.decode16!(h, case: :lower)
end
