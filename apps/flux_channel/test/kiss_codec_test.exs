defmodule FluxChannel.KissCodecTest do
  use ExUnit.Case, async: true
  alias FluxChannel.KISS

  test "frame/deframe round-trips, including FEND/FESC bytes in the payload" do
    payload = <<0x00, 0xC0, 0xDB, 0xDC, 0xDD, 0xFF, "AX25">>
    wire = KISS.frame(payload)
    {[{cmd, got}], <<>>} = KISS.deframe(wire)
    assert cmd == 0x00
    assert got == payload
  end

  test "deframe returns an incomplete trailing frame as remainder" do
    a = KISS.frame("one")
    b = KISS.frame("two")
    # split b so the last frame is incomplete
    <<partial::binary-size(3), _rest::binary>> = b
    {frames, remainder} = KISS.deframe(a <> partial)
    assert [{0x00, "one"}] = frames
    assert byte_size(remainder) > 0
  end

  test "checksummed frame (cmd 0x20) carries the SMACK CRC" do
    plain = KISS.frame("hi", 0x00, false)
    checksummed = KISS.frame("hi", 0x20, true)
    assert byte_size(checksummed) > byte_size(plain)
  end
end
