defmodule FluxNativeTest do
  @moduledoc """
  Drives the FluxNet native primitives against the shared golden vectors — the
  acceptance gate (FD-7). The same JSON gates a reimplementation in any language,
  so the primitive and its Elixir wrapper are held to one spec.
  """
  use ExUnit.Case, async: true
  import FluxNet.VectorHelpers

  @external_resource FluxNet.VectorHelpers.path("crc16_x25.json")
  @crc_vectors FluxNet.VectorHelpers.load("crc16_x25.json")

  describe "CRC-16/X-25 golden vectors" do
    for {vector, idx} <- Enum.with_index(@crc_vectors) do
      @vector vector
      test "##{idx} #{vector["func"]}: #{vector["name"]}" do
        v = @vector

        case v["func"] do
          "crc16_x25" ->
            assert FluxNative.crc16_x25(unhex(v["in"]["data_hex"])) == parse_hex(v["out"]["crc"])

          "fcs_append" ->
            assert FluxNative.fcs_append(unhex(v["in"]["data_hex"])) ==
                     unhex(v["out"]["frame_hex"])

          "fcs_check" ->
            assert FluxNative.fcs_check(unhex(v["in"]["frame_hex"])) == v["out"]["valid"]
        end
      end
    end
  end

  test "canonical check value: crc16_x25(\"123456789\") == 0x906E" do
    assert FluxNative.crc16_x25("123456789") == 0x906E
  end
end
