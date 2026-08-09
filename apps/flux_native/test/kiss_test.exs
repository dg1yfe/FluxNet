defmodule FluxNative.KissTest do
  @moduledoc "KISS framing + RMNC / SMACK link CRCs — golden vectors (FD-7)."
  use ExUnit.Case, async: true
  import FluxNet.VectorHelpers

  @external_resource FluxNet.VectorHelpers.path("kiss.json")
  @vectors FluxNet.VectorHelpers.load("kiss.json")

  @crc_mode %{"none" => 0, "rmnc" => 1, "smack" => 2}

  describe "KISS golden vectors" do
    for {vector, idx} <- Enum.with_index(@vectors) do
      @vector vector
      test "##{idx} #{vector["func"]}: #{vector["name"]}" do
        v = @vector

        case v["func"] do
          "kiss_crc" ->
            assert FluxNative.kiss_crc(unhex(v["in"]["data_hex"])) == parse_hex(v["out"]["crc"])

          "smack_crc" ->
            assert FluxNative.smack_crc(unhex(v["in"]["data_hex"])) == parse_hex(v["out"]["crc"])

          "kiss_frame" ->
            got =
              FluxNative.kiss_frame(
                v["in"]["cmd"],
                unhex(v["in"]["payload_hex"]),
                Map.fetch!(@crc_mode, v["in"]["crc"])
              )

            assert got == unhex(v["out"]["frame_hex"])
        end
      end
    end
  end
end
