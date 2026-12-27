defmodule FluxCore.AX25Test do
  use ExUnit.Case, async: true
  alias FluxCore.AX25.{Address, Frame}

  describe "Address" do
    test "encodes on-air form with <<1 shift and SSID octet (hand-checked)" do
      # "AB" (padded "AB    "), ssid 0, response (C=0), last address.
      # 'A'=0x41<<1=0x82, 'B'=0x42<<1=0x84, ' '=0x20<<1=0x40, octet=0x60|last(1)=0x61
      addr = %Address{call: "AB", ssid: 0, command: false, last: true}
      assert Address.encode(addr) == <<0x82, 0x84, 0x40, 0x40, 0x40, 0x40, 0x61>>
    end

    test "SSID and command bit in the octet" do
      addr = %Address{call: "DB0TTM", ssid: 10, command: true, last: false}
      <<_::binary-size(6), octet>> = Address.encode(addr)
      # C=1 (0x80) | reserved (0x60) | ssid 10<<1 (0x14) | last=0  == 0xF4
      assert octet == 0xF4
    end

    test "round-trips call/ssid" do
      for spec <- ["DB0TTM-5", "N0CALL", "OE3XSR-10", "W1AW"] do
        a = Address.parse(spec)
        rt = a |> Map.put(:last, true) |> Address.encode() |> Address.decode()
        assert rt.call == a.call
        assert rt.ssid == a.ssid
      end
    end
  end

  describe "Frame round-trips" do
    test "a received v1 frame (equal C-bits) re-encodes byte for byte" do
      # UI QST <- N0PAX, both C-bits 0, PID CC (FlexNet-API vector monitor.rx_UI_v1)
      raw = Base.decode16!("A2A6A8404040609C60A082B0406103CC4500")
      assert {:ok, %Frame{command: false, src_c: false} = f} = Frame.decode(raw)
      assert Frame.encode(f) == raw
      # frames built here still get the v2 C-bits from :command
      ui = %{Frame.ui("x") | dest: Address.parse("CQ"), src: Address.parse("N0PAX")}
      <<_::binary-6, d, _::binary-6, s, _::binary>> = Frame.encode(ui)
      assert {Bitwise.band(d, 0x80), Bitwise.band(s, 0x80)} == {0x80, 0}
    end

    setup do
      %{dest: Address.parse("BBB-2"), src: Address.parse("AAA-1")}
    end

    test "SABM command", %{dest: d, src: s} do
      {:ok, f} = %{Frame.sabm() | dest: d, src: s} |> Frame.encode() |> Frame.decode()
      assert f.type == :sabm
      assert f.command == true
      assert f.pf == true
      assert f.src.call == "AAA" and f.src.ssid == 1
      assert f.dest.call == "BBB" and f.dest.ssid == 2
    end

    test "UA response", %{dest: d, src: s} do
      {:ok, f} = %{Frame.ua() | dest: d, src: s} |> Frame.encode() |> Frame.decode()
      assert f.type == :ua
      assert f.command == false
    end

    test "DISC / DM", %{dest: d, src: s} do
      {:ok, disc} = %{Frame.disc() | dest: d, src: s} |> Frame.encode() |> Frame.decode()
      {:ok, dm} = %{Frame.dm() | dest: d, src: s} |> Frame.encode() |> Frame.decode()
      assert disc.type == :disc and disc.command == true
      assert dm.type == :dm and dm.command == false
    end

    test "RR carries N(R)", %{dest: d, src: s} do
      {:ok, f} = %{Frame.rr(5, false, true) | dest: d, src: s} |> Frame.encode() |> Frame.decode()
      assert f.type == :rr and f.nr == 5 and f.pf == true
    end

    test "I-frame carries N(S)/N(R), PID and info", %{dest: d, src: s} do
      payload = "Hello, OM!"

      {:ok, f} =
        %{Frame.info(3, 5, payload) | dest: d, src: s} |> Frame.encode() |> Frame.decode()

      assert f.type == :i
      assert f.ns == 3 and f.nr == 5
      assert f.pid == 0xF0
      assert f.info == payload
    end

    test "I-frame sequence numbers wrap correctly at modulo-8", %{dest: d, src: s} do
      for ns <- 0..7, nr <- 0..7 do
        {:ok, f} =
          %{Frame.info(ns, nr, "x") | dest: d, src: s} |> Frame.encode() |> Frame.decode()

        assert f.ns == ns and f.nr == nr
      end
    end
  end

  describe "raw frame preservation" do
    # N0BBB <- N0AAA via N0DIG. Command, DAMA-marked source, one unrepeated hop.
    @raw_header Base.decode16!("9C6084848440E09C6082828240409C6088928E4061")
    @repeated_header Base.decode16!("9C6084848440E09C6082828240409C6088928E40E1")

    test "every control and arbitrary following bytes survive repetition" do
      for ctrl <- 0..255, tail <- [<<>>, <<0>>, <<0xFF, 0x00, 0x80, 0xF0, 0x7F>>] do
        raw = @raw_header <> <<ctrl>> <> tail
        assert {:ok, frame} = Frame.decode(raw)
        assert Frame.encode(frame) == raw

        assert {:repeat, out} = FluxCore.AX25.Digipeater.repeat(frame, "N0DIG")
        assert Frame.encode(out) == @repeated_header <> <<ctrl>> <> tail
      end
    end

    test "FRMR, SREJ and unsupported U controls retain their decoded information" do
      info = <<0xFF, 0x12, 0x34>>

      for {ctrl, type} <- [
            {0x97, :frmr},
            {0xBD, :srej},
            {0x7F, :unknown},
            {0xBF, :unknown},
            {0xF3, :unknown},
            {0x57, :unknown}
          ] do
        raw = @raw_header <> <<ctrl>> <> info
        assert {:ok, %Frame{type: ^type, ctrl: ^ctrl, pf: true, info: ^info}} = Frame.decode(raw)
      end
    end

    test "edits to control fields and payload are reflected on air" do
      assert {:ok, i} = Frame.decode(@raw_header <> <<0x24, 0xCC, 0x01>>)

      edited = %{i | ns: 7, nr: 6, pf: true, pid: 0xCF, info: <<0xFF, 0>>}
      assert Frame.encode(edited) == @raw_header <> <<0xDE, 0xCF, 0xFF, 0>>

      assert {:ok, srej} = Frame.decode(@raw_header <> <<0xBD>>)
      assert Frame.encode(%{srej | nr: 2, pf: false}) == @raw_header <> <<0x4D>>

      assert {:ok, xid} = Frame.decode(@raw_header <> <<0xAF, 0xAA>>)
      assert Frame.encode(%{xid | pf: true, info: <<0xBB>>}) == @raw_header <> <<0xBF, 0xBB>>

      assert {:ok, frmr} = Frame.decode(@raw_header <> <<0x87, 0x12, 0x34, 0x56>>)

      assert Frame.encode(%{frmr | pf: true, info: <<0xAB, 0xCD, 0xEF>>}) ==
               @raw_header <> <<0x97, 0xAB, 0xCD, 0xEF>>
    end

    test "I/UI frames received without PID can still be edited to include PID and data" do
      for ctrl <- [0x00, 0x03] do
        raw = @raw_header <> <<ctrl>>
        assert {:ok, frame} = Frame.decode(raw)
        assert Frame.encode(frame) == raw

        assert Frame.encode(%{frame | info: <<0xAB>>}) == raw <> <<0xF0, 0xAB>>
        assert Frame.encode(%{frame | pid: 0xCC}) == raw <> <<0xCC>>
        assert Frame.encode(%{frame | pid: 0xCC, info: <<0xAB>>}) == raw <> <<0xCC, 0xAB>>
      end
    end
  end

  test "a callsign with a '-' on air is no callsign: the frame does not decode" do
    good = %{Frame.ui("x") | dest: Address.parse("N0TGT"), src: Address.parse("N0USR")}
    odd = %Address{call: "A-B", ssid: 0}

    for f <- [%{good | dest: odd}, %{good | src: odd}, %{good | digis: [odd]}] do
      assert Frame.decode(Frame.encode(f)) == {:error, :bad_address}
    end
  end

  test "routing entries that are no callsigns are left out, the others learned" do
    alias FluxCore.L3.Protocol.FlexNet
    alias FluxCore.L3.RouteTable

    advert = "3" <> "A-B   005 " <> "A-3   555 " <> "\xFF\xFE    004 " <> "N0XA  003 "
    assert FlexNet.decode_advert(advert) == [{"N0XA", 3}]

    table = RouteTable.learn(RouteTable.new(), "N0NBR", [{"A-B", 1}, {"N0XA", 1}], 1, 0)
    assert Map.keys(table) == ["N0XA"]
    assert RouteTable.best(table, "DB0-X") == nil
  end
end
