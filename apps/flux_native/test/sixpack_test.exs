defmodule FluxNative.SixpackTest do
  @moduledoc "6PACK serial-TNC codec — golden vectors (FD-7)."
  use ExUnit.Case, async: true
  import FluxNet.VectorHelpers

  @external_resource FluxNet.VectorHelpers.path("sixpack.json")
  @vectors FluxNet.VectorHelpers.load("sixpack.json")

  describe "6PACK golden vectors" do
    for {vector, idx} <- Enum.with_index(@vectors) do
      @vector vector
      test "##{idx} #{vector["func"]}: #{vector["name"]}" do
        v = @vector

        case v["func"] do
          "sixpack_encode" ->
            payload = <<v["in"]["txd"]>> <> unhex(v["in"]["data_hex"])
            got = FluxNative.sixpack_encode(v["in"]["channel"], payload)
            assert got == unhex(v["out"]["wire_hex"])

          "sixpack_decode" ->
            expected = <<v["out"]["txd"]>> <> unhex(v["out"]["data_hex"])

            assert {:ok, {v["out"]["channel"], expected}} ==
                     FluxNative.sixpack_decode(unhex(v["in"]["wire_hex"]))
        end
      end
    end
  end

  describe "codec properties" do
    test "encode/decode round-trips arbitrary payloads on every channel" do
      for ch <- 0..7, len <- [1, 2, 3, 4, 5, 8, 33, 256] do
        payload = :crypto.strong_rand_bytes(len)
        wire = FluxNative.sixpack_encode(ch, payload)
        assert {:ok, {^ch, ^payload}} = FluxNative.sixpack_decode(wire)
      end
    end

    test "a single-bit error in the body is rejected by the checksum" do
      payload = <<8>> <> :crypto.strong_rand_bytes(40)
      wire = FluxNative.sixpack_encode(3, payload)
      # flip a bit in a middle 6-bit group (never the SOF/EOF markers)
      mid = div(byte_size(wire), 2)
      <<a::binary-size(^mid), b, rest::binary>> = wire
      bad = <<a::binary, Bitwise.bxor(b, 1), rest::binary>>
      assert {:error, :bad_checksum} = FluxNative.sixpack_decode(bad)
    end

    test "malformed frames are reported, not crashed" do
      assert {:error, :bad_sof} = FluxNative.sixpack_decode(<<0x00, 0x40>>)
      assert {:error, :bad_frame} = FluxNative.sixpack_decode(<<0x40>>)
      assert {:error, :bad_frame} = FluxNative.sixpack_decode(<<>>)
    end
  end
end
