defmodule FluxCore.IP.Prefix do
  @moduledoc """
  IPv4 addresses and CIDR prefixes. An address is a 32-bit integer; a prefix
  is `{network, len}` with the host bits cleared.
  """
  import Bitwise

  @type addr :: 0..0xFFFFFFFF
  @type t :: {addr(), 0..32}

  @doc "Parse `\"a.b.c.d\"` or `\"a.b.c.d/len\"` (a bare address is a /32)."
  @spec parse(String.t()) :: {:ok, t()} | :error
  def parse(text) when is_binary(text) do
    case String.split(String.trim(text), "/") do
      [a] ->
        with {:ok, ip} <- parse_addr(a), do: {:ok, {ip, 32}}

      [a, l] ->
        with {:ok, ip} <- parse_addr(a),
             {len, ""} when len in 0..32 <- Integer.parse(l),
             do: {:ok, {ip &&& mask(len), len}},
             else: (_ -> :error)

      _ ->
        :error
    end
  end

  def parse(_), do: :error

  @doc "Parse a dotted-quad address."
  @spec parse_addr(String.t()) :: {:ok, addr()} | :error
  def parse_addr(text) do
    case text |> String.split(".") |> Enum.map(&Integer.parse/1) do
      [{a, ""}, {b, ""}, {c, ""}, {d, ""}]
      when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255 ->
        {:ok, a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d}

      _ ->
        :error
    end
  end

  @doc "The network mask of a prefix length."
  @spec mask(0..32) :: addr()
  def mask(0), do: 0
  def mask(len), do: 0xFFFFFFFF <<< (32 - len) &&& 0xFFFFFFFF

  @doc "Is `addr` inside `prefix`?"
  @spec member?(t(), addr()) :: boolean()
  def member?({net, len}, addr), do: (addr &&& mask(len)) == net

  @doc "Dotted-quad text of an address."
  @spec to_string(addr()) :: String.t()
  def to_string(a), do: "#{a >>> 24}.#{a >>> 16 &&& 255}.#{a >>> 8 &&& 255}.#{a &&& 255}"

  @doc "Text of a prefix."
  @spec format(t()) :: String.t()
  def format({net, len}), do: "#{__MODULE__.to_string(net)}/#{len}"
end
