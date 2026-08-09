defmodule FluxCore.AX25.DigipeaterTest do
  use ExUnit.Case, async: true
  alias FluxCore.AX25.{Address, Digipeater, Frame}

  @dest Address.parse("BBB-2")
  @src Address.parse("AAA-1")

  describe "frame codec with digipeaters" do
    test "round-trips a two-digi path with H-bits" do
      digis = [
        %{Address.parse("DIGI1") | command: false},
        %{Address.parse("DIGI2-3") | command: true}
      ]

      {:ok, g} =
        %{Frame.sabm() | dest: @dest, src: @src, digis: digis}
        |> Frame.encode()
        |> Frame.decode()

      assert length(g.digis) == 2
      [d1, d2] = g.digis
      assert d1.call == "DIGI1" and d1.ssid == 0 and Address.repeated?(d1) == false
      assert d2.call == "DIGI2" and d2.ssid == 3 and Address.repeated?(d2) == true
      # dest/src still decode correctly after the digis
      assert g.dest.call == "BBB" and g.src.call == "AAA"
      assert g.type == :sabm
    end
  end

  describe "Digipeater.repeat/2" do
    setup do
      digis = [
        %{Address.parse("DIGI1") | command: false},
        %{Address.parse("DIGI2") | command: false}
      ]

      %{frame: %{Frame.sabm() | dest: @dest, src: @src, digis: digis}}
    end

    test "repeats when we are the next un-repeated hop, marking it", %{frame: f} do
      assert {:repeat, out} = Digipeater.repeat(f, "DIGI1")
      [d1, d2] = out.digis
      assert Address.repeated?(d1) == true
      assert Address.repeated?(d2) == false
    end

    test "ignores when we are not the next hop (out of order)", %{frame: f} do
      # DIGI2 is second; DIGI1 hasn't repeated yet, so DIGI2 must not repeat
      assert Digipeater.repeat(f, "DIGI2") == :ignore
    end

    test "advances to the second hop after the first has repeated", %{frame: f} do
      {:repeat, once} = Digipeater.repeat(f, "DIGI1")
      assert {:repeat, twice} = Digipeater.repeat(once, "DIGI2")
      assert Enum.all?(twice.digis, &Address.repeated?/1)
    end

    test "ignores a frame with no digipeaters" do
      assert Digipeater.repeat(%{Frame.sabm() | dest: @dest, src: @src, digis: []}, "DIGI1") ==
               :ignore
    end

    test "does not repeat a frame it has already repeated (loop guard)", %{frame: f} do
      {:repeat, once} = Digipeater.repeat(f, "DIGI1")
      assert Digipeater.repeat(once, "DIGI1") == :ignore
    end
  end

  describe "UI frames" do
    test "round-trips type, PID and info" do
      {:ok, g} =
        %{Frame.ui("beacon text", 0xF0) | dest: Address.parse("BEACON"), src: @src}
        |> Frame.encode()
        |> Frame.decode()

      assert g.type == :ui
      assert g.pid == 0xF0
      assert g.info == "beacon text"
      assert g.dest.call == "BEACON"
    end

    test "UI can carry a digipeater path" do
      digis = [%{Address.parse("WIDE1-1") | command: false}]

      {:ok, g} =
        %{Frame.ui("via digi") | dest: Address.parse("APRS"), src: @src, digis: digis}
        |> Frame.encode()
        |> Frame.decode()

      assert g.type == :ui and g.info == "via digi"
      assert [%{call: "WIDE1", ssid: 1}] = g.digis
    end
  end
end
