defmodule FluxNative.CallsignTest do
  @moduledoc "FlexNet internal 7-byte callsign codec — golden vectors (FD-7)."
  use ExUnit.Case, async: true
  import FluxNet.VectorHelpers

  @external_resource FluxNet.VectorHelpers.path("callsign.json")
  @vectors FluxNet.VectorHelpers.load("callsign.json")

  describe "callsign codec golden vectors" do
    for {vector, idx} <- Enum.with_index(@vectors) do
      @vector vector
      test "##{idx} #{vector["func"]}: #{vector["name"]}" do
        v = @vector

        case v["func"] do
          "build_call" ->
            assert FluxNative.build_call(v["in"]["callsign"]) == unhex(v["out"]["internal_hex"])

          "strcall" ->
            assert FluxNative.strcall(unhex(v["in"]["internal_hex"])) == v["out"]["callsign"]
        end
      end
    end
  end

  test "build_call/strcall round-trip on a plain callsign" do
    assert FluxNative.build_call("DB0AIS-10") == FluxNative.build_call("db0ais-10")
    assert FluxNative.strcall(FluxNative.build_call("DB0TTM-8")) == "DB0TTM-8"
  end
end
