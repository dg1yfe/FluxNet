defmodule FluxNativeTest do
  @moduledoc """
  Drives the FluxNet native primitives against the shared golden vectors — the
  acceptance gate (FD-7). The same JSON also gates the Rust `cargo test` suite,
  so the primitive and its Elixir wrapper are held to one spec.
  """
  use ExUnit.Case, async: true

  @vectors_path Path.join([__DIR__, "..", "..", "..", "test", "vectors", "crc16_x25.json"])
  @external_resource @vectors_path
  @vectors @vectors_path |> File.read!() |> JSON.decode!() |> Map.fetch!("vectors")

  defp parse_hex("0x" <> h), do: String.to_integer(h, 16)
  defp parse_hex(h) when is_binary(h), do: String.to_integer(h, 16)

  defp unhex(""), do: <<>>
  defp unhex(h), do: Base.decode16!(h, case: :lower)

  describe "CRC-16/X-25 golden vectors" do
    for {vector, idx} <- Enum.with_index(@vectors) do
      # Emit one test per vector so a failure names the exact case.
      @vector vector
      test "##{idx} #{vector["func"]}: #{vector["name"]}" do
        v = @vector

        case v["func"] do
          "crc16_x25" ->
            data = unhex(v["in"]["data_hex"])
            expected = parse_hex(v["out"]["crc"])
            assert FluxNative.crc16_x25(data) == expected

          "fcs_append" ->
            data = unhex(v["in"]["data_hex"])
            expected = unhex(v["out"]["frame_hex"])
            assert FluxNative.fcs_append(data) == expected

          "fcs_check" ->
            frame = unhex(v["in"]["frame_hex"])
            assert FluxNative.fcs_check(frame) == v["out"]["valid"]
        end
      end
    end
  end

  test "canonical check value: crc16_x25(\"123456789\") == 0x906E" do
    assert FluxNative.crc16_x25("123456789") == 0x906E
  end
end
