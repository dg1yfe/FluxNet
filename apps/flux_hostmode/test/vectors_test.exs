defmodule FluxHostmode.VectorsTest do
  @moduledoc "The host-mode spec's vectors H1-H23, through a session on a bus port."
  use ExUnit.Case
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link
  alias FluxHostmode.Session

  @fast [t1: 300, t1_max: 600, n2: 2]

  setup do
    {:ok, bus} = SharedBus.start_link()
    {:ok, g} = BusChannel.start_link(bus: bus)
    {:ok, p} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(g), BusChannel.ref(p))
    me = self()

    {:ok, s} =
      Session.start_link(
        out: &send(me, {:out, &1}),
        mod: BusChannel,
        channel: g,
        mycall: nil,
        link_opts: @fast,
        version: "FluxNet test"
      )

    :ok = FluxChannel.Monitor.subscribe(p)
    %{s: s, g: g, p: p}
  end

  # Send bytes, return everything the session wrote back within `ms`.
  defp io(s, bytes, ms \\ 150) do
    Session.input(s, bytes)
    out(ms)
  end

  defp out(ms) do
    receive do
      {:out, b} -> b <> out(ms)
    after
      ms -> ""
    end
  end

  defp cmd(ch, text), do: <<ch, 1, byte_size(text) - 1>> <> text
  defp data(ch, d), do: <<ch, 0, byte_size(d) - 1>> <> d

  # Terminal mode -> host mode, own call N0TST.
  defp host(s) do
    assert io(s, <<0x1B, "JHOST1", 0x0D>>) == "* JHOST1\r\n"
    assert io(s, cmd(0, "IN0TST")) == <<0, 0>>
  end

  defp peer_ui(c, text, dest \\ "CQ") do
    f = %Frame{Frame.ui(text, 0xF0) | dest: Address.parse(dest), src: Address.parse("N0PEER")}
    BusChannel.send_frame(c, Frame.encode(f))
  end

  # N0PEER connects to N0TST: the peer's link and its events come here.
  defp peer_link(ctx) do
    {:ok, link} =
      Link.start_link(
        [local: "N0PEER", remote: "N0TST", tx: &BusChannel.send_frame(ctx.p, &1), owner: self()] ++
          @fast
      )

    :ok = BusChannel.attach(ctx.p, "N0PEER", "N0TST", link)
    link
  end

  defp connected(ctx) do
    host(ctx.s)
    link = peer_link(ctx)
    Link.connect(link)
    assert_receive {:l2, ^link, :connected}, 2_000
    Process.sleep(50)
    link
  end

  test "H1/H2/H3: JHOST1 from terminal mode, set and query the own call", ctx do
    host(ctx.s)
    assert io(ctx.s, cmd(0, "I")) == <<0, 1, "N0TST", 0>>
  end

  test "H4/H6/H7: monitor: L counts, G gives header then info; nothing pending is 00 00", ctx do
    host(ctx.s)
    assert io(ctx.s, cmd(0, "G")) == <<0, 0>>
    assert io(ctx.s, cmd(0, "M IUSC")) == <<0, 0>>
    for _ <- 1..3, do: peer_ui(ctx.p, "hello\r")
    Process.sleep(80)
    assert io(ctx.s, cmd(0, "L")) == <<0, 1, "0 3", 0>>
    assert io(ctx.s, cmd(0, "G")) == <<0, 5, "fm N0PEER to CQ ctl UI^ pid F0", 0>>
    assert io(ctx.s, cmd(0, "G")) == <<0, 6, 5, "hello\r">>
  end

  test "H5/H12/H20: idle channel status, D unconnected, Y", ctx do
    host(ctx.s)
    assert io(ctx.s, cmd(1, "L")) == <<1, 1, "0 0 0 0 0 0", 0>>
    assert io(ctx.s, cmd(5, "D")) == <<5, 1, "CHANNEL NOT CONNECTED", 0>>
    assert io(ctx.s, cmd(0, "Y")) == <<0, 1, "10 (0)", 0>>
  end

  test "H8/H9/H10: incoming connect on channel 1, data both ways", ctx do
    link = connected(ctx)
    assert io(ctx.s, cmd(1, "G")) == <<1, 3, "(1) CONNECTED to N0PEER", 0>>
    Link.send_data(link, "data from peer\r")
    Process.sleep(100)
    assert io(ctx.s, cmd(1, "G")) == <<1, 7, 14, "data from peer\r">>
    assert io(ctx.s, data(1, "reply\r")) == <<1, 0>>
    assert_receive {:l2, ^link, {:data, "reply\r"}}, 2_000
  end

  test "H11: a connect answered with DM is BUSY fm", ctx do
    host(ctx.s)
    assert io(ctx.s, cmd(2, "C N0PEER via DIGI1")) == <<2, 0>>
    assert_receive {:ax25_monitor, %Frame{type: :sabm}}, 1_000

    dm = %Frame{
      Frame.dm(true)
      | dest: Address.parse("N0TST"),
        src: Address.parse("N0PEER"),
        digis: [%{Address.parse("DIGI1") | command: true}]
    }

    BusChannel.send_frame(ctx.p, Frame.encode(dm))
    Process.sleep(100)
    assert io(ctx.s, cmd(2, "G")) == <<2, 3, "(2) BUSY fm N0PEER via DIGI1", 0>>
  end

  test "H13: the same station on another channel", ctx do
    _ = connected(ctx)
    assert io(ctx.s, cmd(5, "C N0PEER")) == <<5, 2, "STATION ALREADY CONNECTED", 0>>
  end

  test "H14-H17, H19: errors", ctx do
    host(ctx.s)
    assert io(ctx.s, cmd(0x63, "L")) == <<0x63, 2, "INVALID CHANNEL NUMBER", 0>>
    assert io(ctx.s, cmd(0, "Z9")) == <<0, 2, "INVALID VALUE: 9", 0>>
    assert io(ctx.s, cmd(0, "G2")) == <<0, 2, "INVALID VALUE: 2", 0>>
    assert io(ctx.s, cmd(0, "@Q")) == <<0, 2, "INVALID EXTENDED COMMAND: Q", 0>>
    assert io(ctx.s, <<1, 1, 1, 1, 1>>) == <<1, 2, "INVALID COMMAND: ^A", 0>>
  end

  test "H18: the extended poll with monitor frames pending", ctx do
    host(ctx.s)
    io(ctx.s, cmd(0, "M U"))
    peer_ui(ctx.p, "x")
    Process.sleep(80)
    assert io(ctx.s, cmd(255, "G")) == <<255, 1, 1, 0>>
  end

  test "H21: K", ctx do
    host(ctx.s)
    assert <<0, 1, "0 00/00/00 ", t::binary-8, 0>> = io(ctx.s, cmd(0, "K"))
    assert t =~ ~r/^\d\d:\d\d:\d\d$/
  end

  test "D2: TNT's entry string echoes as TF's line editing does", ctx do
    # console run against TF 2.7b (not a committed capture)
    assert io(ctx.s, <<0x11, 0x18, 0x12, 0x18, 0x1B, "JHOST 1", 0x0D>>) ==
             <<0x2E, 0x08, 0x20, 0x08, "* JHOST 1", 0x0D, 0x0A>>

    assert io(ctx.s, cmd(0, "I")) == <<0, 1, 0>>
  end

  test "D1: the peer resets the link that is up: LINK RESET fm", ctx do
    link = connected(ctx)
    assert io(ctx.s, cmd(1, "G")) == <<1, 3, "(1) CONNECTED to N0PEER", 0>>

    sabm = %Frame{Frame.sabm(true) | dest: Address.parse("N0TST"), src: Address.parse("N0PEER")}
    BusChannel.send_frame(ctx.p, Frame.encode(sabm))
    assert_receive {:ax25_monitor, %Frame{type: :ua, src: %Address{call: "N0TST"}}}, 1_000
    Process.sleep(50)
    assert io(ctx.s, cmd(1, "G")) == <<1, 3, "(1) LINK RESET fm N0PEER", 0>>
    assert io(ctx.s, cmd(1, "G")) == <<1, 0>>
    _ = link
  end

  test "H22: JHOST 0 back to terminal mode", ctx do
    host(ctx.s)
    assert io(ctx.s, cmd(0, "JHOST 0")) == <<0, 0>>
    assert io(ctx.s, <<0x1B, "V", 0x0D>>) == "* V\r\n* FluxNet test *\r\n"
  end

  test "H23: an unproto path and a beacon", ctx do
    host(ctx.s)
    assert io(ctx.s, cmd(0, "C CQ via DIGI1")) == <<0, 0>>
    assert io(ctx.s, data(0, "beacon\r")) == <<0, 0>>
    assert_receive {:ax25_monitor, %Frame{type: :ui, pid: 0xF0, info: "beacon\r"} = f}, 1_000
    assert {Address.to_string(f.dest), Enum.map(f.digis, & &1.call)} == {"CQ", ["DIGI1"]}
  end
end
