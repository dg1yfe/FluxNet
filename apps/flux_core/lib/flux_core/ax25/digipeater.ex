defmodule FluxCore.AX25.Digipeater do
  @moduledoc """
  AX.25 digipeater (store-and-forward) logic.

  A digipeater repeats a frame when it is the **next un-repeated station** in the
  frame's digipeater path: it sets that address's has-been-repeated (H) bit and
  retransmits verbatim. Because the H bit is then set, the same digipeater won't
  repeat the frame again — natural loop prevention.

  This is pure logic over a decoded `FluxCore.AX25.Frame`; a node wires it to a
  channel (hear every frame → `repeat/2` → transmit the result).
  """
  alias FluxCore.AX25.{Address, Frame}

  @doc """
  If `mycall` is the next un-repeated digipeater in `frame`, return
  `{:repeat, frame'}` with that hop marked repeated; otherwise `:ignore`.
  """
  @spec repeat(Frame.t(), String.t()) :: {:repeat, Frame.t()} | :ignore
  def repeat(%Frame{digis: digis} = frame, mycall) do
    want = Address.parse(mycall)

    case next_unrepeated(digis) do
      {i, digi} ->
        if Address.same?(digi, want) do
          {:repeat, %{frame | digis: List.replace_at(digis, i, Address.mark_repeated(digi))}}
        else
          :ignore
        end

      nil ->
        :ignore
    end
  end

  # {index, address} of the first digipeater whose H bit is not yet set.
  defp next_unrepeated(digis) do
    digis
    |> Enum.with_index()
    |> Enum.find_value(fn {digi, i} ->
      if Address.repeated?(digi), do: false, else: {i, digi}
    end)
  end
end
