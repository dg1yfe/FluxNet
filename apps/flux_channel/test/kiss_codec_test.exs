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

  test "RMNC and SMACK frames carry a CRC and round-trip through deframe" do
    plain = KISS.frame("hi")
    rmnc = KISS.frame("hi", :rmnc)
    smack = KISS.frame("hi", :smack)

    assert byte_size(rmnc) > byte_size(plain)
    assert byte_size(smack) > byte_size(plain)
    # command byte reflects the variant (0x20 RMNC, 0x80 SMACK)
    assert <<0xC0, 0x20, _::binary>> = rmnc
    assert <<0xC0, 0x80, _::binary>> = smack

    # RX in the matching mode verifies + strips the CRC back to the payload
    assert {[{0x20, "hi"}], <<>>} = KISS.deframe(rmnc, :rmnc)
    assert {[{0x80, "hi"}], <<>>} = KISS.deframe(smack, :smack)

    # a corrupted frame fails the CRC check and is dropped
    corrupt = binary_part(rmnc, 0, 2) <> "x" <> binary_part(rmnc, 3, byte_size(rmnc) - 3)
    assert {[], <<>>} = KISS.deframe(corrupt, :rmnc)
  end
end
