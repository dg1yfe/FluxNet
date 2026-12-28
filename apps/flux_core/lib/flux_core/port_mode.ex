defmodule FluxCore.PortMode do
  @moduledoc """
  FlexNet's per-port mode word (16 bits) and its letters, as `FSET mode`
  shows and takes them. Letters print in the order `x y a s m u c p|d t r z`
  (`p` instead of `d` when both are set); a port that is off (bit `0x0001`)
  prints as `---`.

  | letter | bit | FluxNet |
  |---|---|---|
  | `x` | `0x8000` | TX off, RX on |
  | `-` | `0x0001` | port off: no TX, received frames dropped |
  | `s` | `0x0800` | shared transmitter turns |
  | `u` | `0x0008` | refuse a DAMA master |
  | `m` | `0x0400` | DAMA master (`FluxChannel.Dama`) |
  | `d` | `0x0080` | full duplex (channel access) |
  | `c` | `0x0002` | KISS with the RMNC CRC |
  | `y` | `0x0200` | accept direct frames on a node input without a port SSID |
  | `a` | `0x0100` | automatic neighbour discovery on nodes with port SSIDs |
  | `p` | `0x0004` | stored and shown, no effect |
  | `t`, `r`, `z` | `0x0020`, `0x0040`, `0x0010` | stored and shown, no effect |

  Bits `0x1000`, `0x2000` and `0x4000` are kept but print nothing.
  """
  import Bitwise

  # letter => bit (one table: a mapping change is one line here)
  @bits %{
    "x" => 0x8000,
    "y" => 0x0200,
    "a" => 0x0100,
    "s" => 0x0800,
    "m" => 0x0400,
    "u" => 0x0008,
    "c" => 0x0002,
    "p" => 0x0004,
    "d" => 0x0080,
    "t" => 0x0020,
    "r" => 0x0040,
    "z" => 0x0010
  }
  @order ~w(x y a s m u c p d t r z)
  @no_effect ~w(p t r z)

  def discovery, do: @bits["a"]
  def direct_input, do: @bits["y"]
  def tx_off, do: 0x8000
  def off, do: 0x0001
  def shared, do: 0x0800
  def refuse_dama, do: 0x0008
  def dama_master, do: 0x0400
  def duplex, do: 0x0080
  def rmnc_crc, do: 0x0002

  @doc "Is `bit` set in `word`?"
  def set?(word, bit), do: (word &&& bit) != 0

  @doc """
  Letters → `{word, warnings}`. `-` or `---` alone is "port off". Unknown
  letters and the letters without an effect are warned about.
  """
  @spec parse(String.t() | nil) :: {non_neg_integer(), [String.t()]}
  def parse(nil), do: {0, []}
  def parse(s) when s in ["-", "---"], do: {off(), []}

  def parse(s) when is_binary(s) do
    s
    |> String.graphemes()
    |> Enum.reject(&(&1 in [" ", "|"]))
    |> Enum.reduce({0, []}, fn l, {w, warn} ->
      case Map.fetch(@bits, l) do
        {:ok, bit} -> {w ||| bit, warn ++ letter_warning(l)}
        :error -> {w, warn ++ ["port mode #{inspect(l)}: unknown letter; ignored"]}
      end
    end)
  end

  def parse(other), do: {0, ["port mode #{inspect(other)}: not a string; ignored"]}

  defp letter_warning("a"),
    do: [
      "port mode a can send automatic announcements and connect to new neighbours on nodes with port SSIDs"
    ]

  defp letter_warning(l) when l in @no_effect,
    do: ["port mode #{l} has no effect in FluxNet; stored only"]

  defp letter_warning(_), do: []

  @doc "The word → its letters (`---` for a port that is off)."
  @spec format(non_neg_integer()) :: String.t()
  def format(word) do
    if set?(word, off()) do
      "---"
    else
      @order
      |> Enum.filter(fn l -> (b = @bits[l]) && set?(word, b) end)
      |> then(fn ls -> if "p" in ls, do: List.delete(ls, "d"), else: ls end)
      |> Enum.join()
    end
  end
end
