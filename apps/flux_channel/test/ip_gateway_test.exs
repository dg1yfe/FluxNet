defmodule FluxChannel.IP.GatewayTest do
  @moduledoc """
  IP over AX.25, datagram mode, end to end: two FluxNet stations, each an AXUDP
  channel on localhost and an `IP.Gateway` with a fake TUN (this test process
  plays both hosts). No TUN device or privilege needed.
  """
  use ExUnit.Case
  alias FluxChannel.AXUDP
  alias FluxChannel.IP.Gateway
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.IP.{ARP, Config, Packet, Prefix}

  defp a(t), do: elem(Prefix.parse_addr(t), 1)

  defp udp(src, dst, payload, opts \\ []) do
    h = %{tos: 0, id: 7, ttl: 64, protocol: 17, src: src, dst: dst}

    Packet.build_header(h, <<>>, 20 + byte_size(payload), Keyword.get(opts, :df, false), false, 0) <>
      payload
  end

  # A fake TUN: forwards {:to_tun, ip} to the test as {tag, ip}.
  defp fake_tun(tag) do
    me = self()

    spawn_link(fn ->
      Stream.repeatedly(fn -> receive(do: ({:to_tun, ip} -> send(me, {tag, ip}))) end)
      |> Stream.run()
    end)
  end

  setup do
    {:ok, cha} = AXUDP.start_link(port: 0)
    {:ok, chb} = AXUDP.start_link(port: 0, peers: [{~c"127.0.0.1", AXUDP.port(cha)}])
    :ok = AXUDP.add_peer(cha, ~c"127.0.0.1", AXUDP.port(chb))

    ipa =
      Config.parse(%{
        "address" => "44.0.0.1",
        "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10"}]
      })

    # B has no route to A: it learns one from A's traffic (44.0.0.0/9).
    ipb = Config.parse(%{"address" => "44.0.0.2"})

    {:ok, gwa} =
      Gateway.start_link(
        ip: ipa,
        call: "N0AAA-10",
        channels: [%{port_id: 0, mod: AXUDP, channel: cha}],
        tun: {:fake, fake_tun(:host_a)}
      )

    {:ok, gwb} =
      Gateway.start_link(
        ip: ipb,
        call: "N0BBB-10",
        channels: [%{port_id: 0, mod: AXUDP, channel: chb}],
        tun: {:fake, fake_tun(:host_b)}
      )

    # let the monitor relays subscribe
    Process.sleep(50)
    %{cha: cha, chb: chb, gwa: gwa, gwb: gwb}
  end

  test "a datagram from host A reaches host B, and B's answer finds its way back by learning",
       s do
    d = udp(a("44.0.0.1"), a("44.0.0.2"), "ping")
    send(s.gwa, {:from_tun, d})
    assert_receive {:host_b, ^d}, 2_000

    reply = udp(a("44.0.0.2"), a("44.0.0.1"), "pong")
    send(s.gwb, {:from_tun, reply})
    assert_receive {:host_a, ^reply}, 2_000

    routes = Gateway.info(s.gwb).routes
    assert [%{dest: "44.0.0.1/32", via: "N0AAA-10", kind: :learned}] = routes
    i = Gateway.info(s.gwa)
    assert length(i.routed) == 2 and i.settings.vc_max == 100 and i.settings.mtu == 576
  end

  test "a big datagram goes as RFC 791 fragments of at most 256 bytes; the host gets them as they are",
       s do
    payload = :binary.copy("0123456789", 80)
    send(s.gwa, {:from_tun, udp(a("44.0.0.1"), a("44.0.0.2"), payload)})

    frags =
      for _ <- 1..4 do
        assert_receive {:host_b, f}, 2_000
        f
      end

    assert Enum.all?(frags, &(byte_size(&1) <= 256))

    parsed =
      Enum.map(frags, fn f ->
        {:ok, h, p} = Packet.parse(f)
        {h, p}
      end)

    assert parsed |> Enum.sort_by(fn {h, _} -> h.offset end) |> Enum.map_join(fn {_, p} -> p end) ==
             payload

    assert Gateway.info(s.gwa).stats.fragments == 4
  end

  test "DF set and too big: ICMP 3/4 back to the host, nothing on air", s do
    d = udp(a("44.0.0.1"), a("44.0.0.2"), :binary.copy("x", 400), df: true)
    send(s.gwa, {:from_tun, d})
    assert_receive {:host_a, icmp}, 1_000

    assert {:ok, %{protocol: 1, src: src, dst: dst}, <<3, 4, _::16, 0::16, 256::16, _::binary>>} =
             Packet.parse(icmp)

    # to the host, from the unreachable destination (never from the host's own address)
    assert {dst, src} == {a("44.0.0.1"), a("44.0.0.2")}
    refute_receive {:host_b, _}, 200
  end

  test "no route: dropped and counted", s do
    send(s.gwa, {:from_tun, udp(a("44.0.0.1"), a("44.9.9.9"), "x")})
    Process.sleep(50)
    assert Gateway.info(s.gwa).stats.no_route == 1
  end

  test "an ARP request for host B is answered from B's IP callsign", s do
    :ok = FluxChannel.Monitor.subscribe(s.cha)

    req =
      ARP.encode(%{
        op: 1,
        sha: Address.parse("N0XYZ-1"),
        spa: a("44.0.0.77"),
        tha: Address.parse("QST"),
        tpa: a("44.0.0.2")
      })

    f = %Frame{Frame.ui(req, 0xCD) | dest: Address.parse("QST"), src: Address.parse("N0XYZ-1")}
    AXUDP.send_frame(s.cha, Frame.encode(f))

    assert_receive {:ax25_monitor, %Frame{pid: 0xCD, src: src, dest: dest, info: info}}, 2_000
    assert {Address.to_string(src), Address.to_string(dest)} == {"N0BBB-10", "N0XYZ-1"}
    assert {:ok, %{op: 2, spa: spa, tpa: tpa}} = ARP.decode(info)
    assert {spa, tpa} == {a("44.0.0.2"), a("44.0.0.77")}
    # and B learned the requester (inside 44.0.0.0/9)
    assert Enum.any?(Gateway.info(s.gwb).routes, &(&1.dest == "44.0.0.77/32"))
  end

  test "frames for another callsign or not yet digipeated are ignored", s do
    d = udp(a("44.0.0.1"), a("44.0.0.2"), "nope")

    other = %Frame{
      Frame.ui(d, 0xCC)
      | dest: Address.parse("N0OTHER"),
        src: Address.parse("N0AAA-10")
    }

    AXUDP.send_frame(s.cha, Frame.encode(other))

    via_digi = %Frame{
      Frame.ui(d, 0xCC)
      | dest: Address.parse("N0BBB-10"),
        src: Address.parse("N0AAA-10"),
        digis: [Address.parse("DIGI")]
    }

    AXUDP.send_frame(s.cha, Frame.encode(via_digi))
    refute_receive {:host_b, _}, 300
  end
end
