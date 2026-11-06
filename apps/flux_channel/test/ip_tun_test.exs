defmodule FluxChannel.IP.TunTest do
  use ExUnit.Case, async: true
  alias FluxChannel.IP.Tun

  test "CONFIG carries the addresses and host routes (same bytes as the sidecar's decoder test)" do
    a = fn {x, y, z, w} -> Bitwise.bsl(x, 24) + Bitwise.bsl(y, 16) + Bitwise.bsl(z, 8) + w end

    assert Tun.config("x", 256, [a.({44, 0, 0, 1})], [
             {a.({44, 130, 0, 0}), 16},
             {a.({10, 0, 0, 0}), 8}
           ]) ==
             <<1, 1, "x", 1, 0, 1, 44, 0, 0, 1, 32, 2, 44, 130, 0, 0, 16, 10, 0, 0, 0, 8>>

    assert Tun.config("fx0", 256, [], []) == <<1, 3, "fx0", 1, 0, 0, 0>>
  end
end
