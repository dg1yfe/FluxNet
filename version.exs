defmodule FluxNetVersion do
  @moduledoc """
  The release version, from the `VERSION` file at the umbrella root (the one
  place a release changes it). Scheme: `YY-MM-NN[-pre]`, e.g. `26-12-01-rc.1`
  (year, month, the release's number in that month; `-rc.N` for a release
  candidate). That string is what users see. Mix needs SemVer, so the apps get
  `YY.MM.N[-pre]` without leading zeros (`26.12.1-rc.1`); see dist/README.md.
  """
  @file_path Path.expand("VERSION", __DIR__)

  @doc "The version as users see it, e.g. 26-12-01-rc.1."
  def display, do: @file_path |> File.read!() |> String.trim()

  @doc "The SemVer form for Mix, e.g. 26.12.1-rc.1."
  def semver do
    case Regex.run(~r/^(\d{2})-(\d{2})-(\d{2})(?:-(.+))?$/, display()) do
      [_, y, m, n] -> "#{int(y)}.#{int(m)}.#{int(n)}"
      [_, y, m, n, pre] -> "#{int(y)}.#{int(m)}.#{int(n)}-#{pre}"
      nil -> raise "VERSION #{inspect(display())} is not YY-MM-NN[-pre]"
    end
  end

  defp int(s), do: String.to_integer(s)
end
