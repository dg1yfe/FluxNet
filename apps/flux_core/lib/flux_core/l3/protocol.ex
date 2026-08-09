defmodule FluxCore.L3.Protocol do
  @moduledoc """
  Serialisation for the inter-node routing exchange — so a `FluxCore.L3.Router`'s
  advertisements and searches can travel over a real connected link (as the
  info field of an AX.25 frame with the inter-node routing PID).

  This is FluxNet's **native** line-oriented format (one record per line):

      R <dest> <cost>\\n     a route advertisement entry (dest reachable at cost)
      F <dest>\\n            an on-demand search ("find")
      V <dest> <via>\\n      a search answer ("found via")

  An advertisement encodes as a block of `R` lines. Decoding is tolerant: unknown
  lines are ignored.

  > Interop note: this native format follows the FlexNet auto-router *model*
  > (distance-vector exchange + on-demand search). Bit-exact compatibility with
  > the legacy on-air inter-node protocol is a separate wire-compat task (it would
  > swap this module's `encode/1`/`decode/1` for the legacy grammar); the rest of
  > the L3 engine is unaffected.
  """

  @type advert :: [{String.t(), non_neg_integer()}]

  @doc "Encode an advertisement (`[{dest, cost}]`) to a line block."
  @spec encode_advert(advert()) :: binary()
  def encode_advert(routes) do
    Enum.map_join(routes, fn {dest, cost} -> "R #{dest} #{cost}\n" end)
  end

  @doc "Encode a search request for `dest`."
  @spec encode_find(String.t()) :: binary()
  def encode_find(dest), do: "F #{dest}\n"

  @doc "Encode a search answer: `dest` is reachable `via`."
  @spec encode_found(String.t(), String.t()) :: binary()
  def encode_found(dest, via), do: "V #{dest} #{via}\n"

  @doc """
  Decode a block into a list of terms:
  `{:route, dest, cost}` | `{:find, dest}` | `{:found, dest, via}`.
  Unrecognised lines are dropped.
  """
  @spec decode(binary()) :: [tuple()]
  def decode(bin) when is_binary(bin) do
    bin
    |> String.split("\n", trim: true)
    |> Enum.flat_map(&decode_line/1)
  end

  @doc "Convenience: decode a block and keep only route entries as `[{dest, cost}]`."
  @spec decode_advert(binary()) :: advert()
  def decode_advert(bin) do
    for {:route, dest, cost} <- decode(bin), do: {dest, cost}
  end

  defp decode_line(line) do
    case String.split(line, " ", trim: true) do
      ["R", dest, cost] -> int(cost, fn c -> {:route, dest, c} end)
      ["F", dest] -> [{:find, dest}]
      ["V", dest, via] -> [{:found, dest, via}]
      _ -> []
    end
  end

  defp int(str, wrap) do
    case Integer.parse(str) do
      {n, ""} when n >= 0 -> [wrap.(n)]
      _ -> []
    end
  end
end
