defmodule FluxHostmode.MonitorTest do
  use ExUnit.Case, async: true
  alias FluxCore.AX25.{Address, Frame}
  alias FluxHostmode.Monitor

  # As on air, then decoded (the C bits and the H bits as received).
  defp f(frame), do: frame |> Frame.encode() |> Frame.decode() |> elem(1)
  defp a(t), do: Address.parse(t)

  test "a DAMA-marked frame carries the [DAMA] tag (captured), before the stamp" do
    ui = %Frame{Frame.ui("hello\r", 0xF0) | dama: true, dest: a("CQ"), src: a("N0PEER")}
    assert Monitor.header(f(ui)) == "fm N0PEER to CQ ctl UI^ pid F0 [DAMA]"

    assert Monitor.header(f(ui), "00/00/00 00:00:07") ==
             "fm N0PEER to CQ ctl UI^ pid F0 [DAMA] - 00/00/00 00:00:07"

    refute Monitor.header(f(%{ui | dama: false})) =~ "DAMA"
  end

  test "the captured headers" do
    ui = %Frame{Frame.ui("x", 0xCF) | pf: true, dest: a("QST"), src: a("N0PEER-7")}
    digis = [%{a("DIGI1") | command: true}, a("DIGI2-3")]

    assert Monitor.header(f(%{ui | digis: digis})) ==
             "fm N0PEER-7 to QST via DIGI1* DIGI2-3 ctl UI+ pid CF"

    sabm = %Frame{Frame.sabm(true) | dest: a("N0TST"), src: a("N0PEER")}
    assert Monitor.header(f(sabm)) == "fm N0PEER to N0TST ctl SABM+"
    ua = %Frame{Frame.ua(true) | dest: a("N0PEER"), src: a("N0TST")}
    assert Monitor.header(f(ua)) == "fm N0TST to N0PEER ctl UA-"

    i = %Frame{
      type: :i,
      command: true,
      pf: true,
      ns: 0,
      nr: 0,
      pid: 0xF0,
      info: "a",
      dest: a("N0TST"),
      src: a("N0PEER")
    }

    assert Monitor.header(f(i)) == "fm N0PEER to N0TST ctl I00+ pid F0"
    rr = %Frame{Frame.rr(1, false, true) | dest: a("N0PEER"), src: a("N0TST")}
    assert Monitor.header(f(rr)) == "fm N0TST to N0PEER ctl RR1-"
    i2 = %Frame{i | ns: 0, nr: 1, pf: false, dest: a("N0PEER"), src: a("N0TST")}
    assert Monitor.header(f(i2)) == "fm N0TST to N0PEER ctl I10^ pid F0"

    assert Monitor.header(f(sabm), "00/00/00 00:00:07") ==
             "fm N0PEER to N0TST ctl SABM+ - 00/00/00 00:00:07"
  end

  test "code 5 only for I/UI with info; the M filter" do
    ui = f(%Frame{Frame.ui("hi", 0xF0) | dest: a("CQ"), src: a("N0A")})
    assert Monitor.code(ui) == 5
    assert Monitor.code(f(%Frame{Frame.ui("", 0xF0) | dest: a("CQ"), src: a("N0A")})) == 4
    m = %{kinds: MapSet.new([:u]), calls_mode: :+, calls: ["N0A"]}
    assert Monitor.pass?(ui, m)
    refute Monitor.pass?(ui, %{m | calls: ["N0B"]})
    assert Monitor.pass?(ui, %{m | calls_mode: :-, calls: ["N0B"]})
    refute Monitor.pass?(ui, %{m | kinds: MapSet.new([:i, :s])})
  end
end
