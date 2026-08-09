defmodule FluxNative.KissTest do
  @moduledoc "KISS framing + FlexNet/SMACK checksum — golden vectors (FD-7)."
  use ExUnit.Case, async: true
  import FluxNet.VectorHelpers

  @external_resource FluxNet.VectorHelpers.path("kiss.json")
  @vectors FluxNet.VectorHelpers.load("kiss.json")

  describe "KISS golden vectors" do
    for {vector, idx} <- Enum.with_index(@vectors) do
      @vector vector
      test "##{idx} #{vector["func"]}: #{vector["name"]}" do
        v = @vector

        case v["func"] do
          "kiss_crc" ->
            assert FluxNative.kiss_crc(unhex(v["in"]["data_hex"])) == parse_hex(v["out"]["crc"])

          "kiss_frame" ->
            expected = unhex(v["out"]["frame_hex"])

            got =
              FluxNative.kiss_frame(
                v["in"]["cmd"],
                unhex(v["in"]["payload_hex"]),
                v["in"]["checksum"]
              )

            assert got == expected
        end
      end
    end
  end
end
