defmodule FluxCore.L3.ProtocolTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias FluxCore.L3.Protocol

  test "advertisement round-trips" do
    adv = [{"AAA", 0}, {"BBB-2", 3}, {"CCC", 12}]
    assert Protocol.decode_advert(Protocol.encode_advert(adv)) == adv
  end

  test "find / found encode and decode" do
    assert Protocol.decode(Protocol.encode_find("DB0ABC")) == [{:find, "DB0ABC"}]

    assert Protocol.decode(Protocol.encode_found("DB0ABC", "DB0REL")) == [
             {:found, "DB0ABC", "DB0REL"}
           ]
  end

  test "unrecognised lines are ignored" do
    assert Protocol.decode("garbage\nR X 5\n\nR bad cost\n") == [{:route, "X", 5}]
  end

  property "advertisement round-trips for arbitrary dest/cost pairs" do
    check all(
            pairs <-
              list_of(tuple({string(?A..?Z, min_length: 1, max_length: 6), integer(0..29_999)}))
          ) do
      assert Protocol.decode_advert(Protocol.encode_advert(pairs)) == pairs
    end
  end
end
