defmodule FluxChannel.IP.ForwardTest do
  @moduledoc """
  IP forwarding between radio neighbours. Gateway G (N0GGG-10, host 44.0.0.10)
  on one AXUDP channel; this test plays the neighbours A (44.1.1.1, N0AAA-1)
  and B (44.2.2.2, N0BBB-1) on a peer channel and sees what G sends.
  """
  use ExUnit.Case
  alias FluxChannel.AXUDP
  alias FluxChannel.IP.Gateway
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.IP.{Config, Packet, Prefix}
  alias FluxCore.L2.Link

  @fast [t1: 200, t1_max: 400, n2: 2]

  defp a(t), do: elem(Prefix.parse_addr(t), 1)

  defp ip(proto, src, dst, payload, o) do
    h = %{tos: 0, id: 7, ttl: Keyword.get(o, :ttl, 64), protocol: proto, src: a(src), dst: a(dst)}
    off = Keyword.get(o, :offset, 0)

    Packet.build_header(h, <<>>, 20 + byte_size(payload), Keyword.get(o, :df, false), false, off) <>
      payload
  end

  defp udp(src, dst, o \\ []), do: ip(17, src, dst, Keyword.get(o, :data, "hello, radio"), o)

  defp tcp(src, dst, data, o \\ []),
    do:
      ip(
        6,
        src,
        dst,
        <<1024::16, 23::16, 1::32, 1::32, 5::4, 0::4, 0x10, 512::16, 0::32>> <> data,
        o
      )

  setup do
    {:ok, chg} = AXUDP.start_link(port: 0)
    {:ok, chx} = AXUDP.start_link(port: 0, peers: [{~c"127.0.0.1", AXUDP.port(chg)}])
    :ok = AXUDP.add_peer(chg, ~c"127.0.0.1", AXUDP.port(chx))
    :ok = FluxChannel.Monitor.subscribe(chx)
    %{chg: chg, chx: chx}
  end

  defp gateway(s, cfg, extra \\ []) do
    me = self()

    tun =
      spawn_link(fn ->
        Stream.repeatedly(fn -> receive(do: ({:to_tun, d} -> send(me, {:host, d}))) end)
        |> Stream.run()
      end)

    {:ok, gw} =
      Gateway.start_link(
        [
          ip: Config.parse(Map.merge(%{"address" => "44.0.0.10"}, cfg)),
          call: "N0GGG-10",
          channels: [%{port_id: 0, mod: AXUDP, channel: s.chg}],
          tun: {:fake, tun},
          link_opts: @fast,
          tick_ms: 50
        ] ++ extra
      )

    Process.sleep(50)
    gw
  end

  @route_b %{"dest" => "44.2.2.2", "via" => "N0BBB-1"}

  # A neighbour sends a datagram to G (UI, PID 0xCC).
  defp from(s, call, dgram) do
    f = %Frame{Frame.ui(dgram, 0xCC) | dest: Address.parse("N0GGG-10"), src: Address.parse(call)}
    AXUDP.send_frame(s.chx, Frame.encode(f))
  end

  # The datagrams G sent by UI to `call` within `ms`.
  defp ui_to(call, ms \\ 400) do
    receive do
      {:ax25_monitor, %Frame{type: :ui, pid: 0xCC, dest: d, info: info}} ->
        if Address.to_string(d) == call, do: [info | ui_to(call, ms)], else: ui_to(call, ms)

      {:ax25_monitor, _} ->
        ui_to(call, ms)
    after
      ms -> []
    end
  end

  # Every UI datagram G sent within `ms`: {dest, info}.
  defp all_ui(ms \\ 400) do
    receive do
      {:ax25_monitor, %Frame{type: :ui, pid: 0xCC, dest: d, info: info}} ->
        [{Address.to_string(d), info} | all_ui(ms)]

      {:ax25_monitor, _} ->
        all_ui(ms)
    after
      ms -> []
    end
  end

  defp icmp(dgram) do
    {:ok, h, <<t, c, _::binary>>} = Packet.parse(dgram)
    {h.protocol, t, c, h.ttl, Prefix.to_string(h.src), Prefix.to_string(h.dst)}
  end

  test "F1: forwarding off, A to the host: delivered, TTL unchanged", s do
    gw = gateway(s, %{})
    d = udp("44.1.1.1", "44.0.0.10")
    from(s, "N0AAA-1", d)
    assert_receive {:host, ^d}, 2_000
    assert Gateway.info(gw).stats.forwarded == 0
  end

  test "F2: forwarding off, A to B: dropped, nothing on air, no ICMP", s do
    gw = gateway(s, %{"route" => [@route_b]})
    from(s, "N0AAA-1", udp("44.1.1.1", "44.2.2.2"))
    assert all_ui() == []
    assert Gateway.info(gw).stats.not_for_us == 1
  end

  test "F3: forwarding on, A to B: to N0BBB-1 with TTL 63 and a valid checksum", s do
    gw = gateway(s, %{"forwarding" => true, "route" => [@route_b]})
    from(s, "N0AAA-1", udp("44.1.1.1", "44.2.2.2"))
    assert [out] = ui_to("N0BBB-1")
    assert {:ok, %{ttl: 63, src: src}, "hello, radio"} = Packet.parse(out)
    assert src == a("44.1.1.1")
    assert Gateway.info(gw).stats.forwarded == 1
  end

  test "F4/F13: TTL 1 (UDP or an echo request): ICMP 11/0 to A from the host address, TTL 32",
       s do
    gateway(s, %{"forwarding" => true, "route" => [@route_b]})
    from(s, "N0AAA-1", udp("44.1.1.1", "44.2.2.2", ttl: 1))
    assert [err] = ui_to("N0AAA-1")
    assert icmp(err) == {1, 11, 0, 32, "44.0.0.10", "44.1.1.1"}
    from(s, "N0AAA-1", ip(1, "44.1.1.1", "44.2.2.2", <<8, 0, 0::16, 1::32, "ping">>, ttl: 1))
    assert [err] = ui_to("N0AAA-1")
    assert {1, 11, 0, _, _, _} = icmp(err)
    assert ui_to("N0BBB-1", 0) == []
  end

  test "host_source_check: only the host's own source addresses go on air (identical: any)", s do
    gw = gateway(s, %{"route" => [@route_b]})
    send(gw, {:from_tun, udp("44.0.0.10", "44.2.2.2")})
    send(gw, {:from_tun, udp("192.168.1.5", "44.2.2.2")})
    assert [_] = ui_to("N0BBB-1")
    assert Gateway.info(gw).stats.host_source_dropped == 1

    gw2 = gateway(s, %{"route" => [@route_b], "flexnet_identical" => true})
    send(gw2, {:from_tun, udp("192.168.1.5", "44.2.2.2")})
    assert [_] = ui_to("N0BBB-1")
  end

  test "ARP replies: the sender's SSID byte as FlexNet writes it; the target is the requester (identical: zeros)",
       s do
    req =
      FluxCore.IP.ARP.encode(%{
        op: 1,
        sha: Address.parse("N0AAA-1"),
        spa: a("44.1.1.1"),
        tha: Address.parse("QST"),
        tpa: a("44.0.0.10")
      })

    ask = fn ->
      f = %Frame{Frame.ui(req, 0xCD) | dest: Address.parse("QST"), src: Address.parse("N0AAA-1")}
      AXUDP.send_frame(s.chx, Frame.encode(f))

      receive do
        {:ax25_monitor, %Frame{pid: 0xCD, info: info}} -> info
      after
        2_000 -> flunk("no ARP reply")
      end
    end

    gw = gateway(s, %{})
    <<_::binary-8, sha::binary-7, _spa::32, tha::binary-7, _::binary>> = ask.()
    # N0GGG-10: SSID 10 -> (10 << 1) | 1
    assert binary_part(sha, 6, 1) == <<21>>
    assert tha == Address.encode(%Address{Address.parse("N0AAA-1") | command: false, last: false})
    GenServer.stop(gw)

    gateway(s, %{"flexnet_identical" => true})
    <<_::binary-8, _sha::binary-7, _spa::32, tha::binary-7, _::binary>> = ask.()
    assert tha == <<0::56>>
  end

  test "a frame with more than 300 info bytes is dropped silently", s do
    gw = gateway(s, %{"forwarding" => true, "route" => [@route_b]})
    from(s, "N0AAA-1", udp("44.1.1.1", "44.2.2.2", data: :binary.copy("z", 281)))
    assert all_ui() == []
    assert Gateway.info(gw).stats.oversize_dropped == 1
  end

  test "F14/F15: no ICMP about an ICMP error or a non-first fragment", s do
    gw = gateway(s, %{"forwarding" => true, "route" => [@route_b]})
    from(s, "N0AAA-1", ip(1, "44.1.1.1", "44.2.2.2", <<11, 0, 0::16, 0::32, 0::64>>, ttl: 1))
    from(s, "N0AAA-1", udp("44.1.1.1", "44.2.2.2", ttl: 1, offset: 10))
    assert ui_to("N0AAA-1") == []
    assert Gateway.info(gw).stats.ttl_expired == 2
  end

  test "F5: a destination outside [[ip.routed]] is not forwarded, even with a default route", s do
    gateway(s, %{
      "forwarding" => true,
      "route" => [%{"dest" => "default", "via" => "N0BBB-1"}]
    })

    from(s, "N0AAA-1", udp("44.1.1.1", "10.0.0.1"))
    # 44.192.0.0/10 is outside the default scope too
    from(s, "N0AAA-1", udp("44.1.1.1", "44.200.0.1"))
    assert all_ui() == []
  end

  test "the scope is configurable: [[ip.routed]]", s do
    gateway(s, %{
      "forwarding" => true,
      "routed" => [%{"prefix" => "10.0.0.0/8"}],
      "route" => [%{"dest" => "default", "via" => "N0BBB-1"}]
    })

    from(s, "N0AAA-1", udp("44.1.1.1", "10.0.0.1"))
    assert [_] = ui_to("N0BBB-1")
  end

  test "F6: deliver_from_permanent hands a non-forwarded datagram from a configured sender to the host",
       s do
    route_a = %{"dest" => "44.1.1.1", "via" => "N0AAA-1"}
    gw = gateway(s, %{"route" => [route_a], "deliver_from_permanent" => true})
    d = udp("44.1.1.1", "10.0.0.1")
    from(s, "N0AAA-1", d)
    assert_receive {:host, ^d}, 2_000
    assert Gateway.info(gw).stats.permanent_to_host == 1
    # a learned sender does not qualify
    from(s, "N0CCC-1", udp("44.3.3.3", "10.0.0.1"))
    refute_receive {:host, _}, 300
  end

  test "the hand-off counts permanent routes only, not manual ones", s do
    route_a = %{"dest" => "44.1.1.1", "via" => "N0AAA-1", "kind" => "manual"}
    gateway(s, %{"route" => [route_a], "deliver_from_permanent" => true})
    from(s, "N0AAA-1", udp("44.1.1.1", "10.0.0.1"))
    refute_receive {:host, _}, 300
  end

  test "deliver_from_permanent is off by default", s do
    gateway(s, %{"route" => [%{"dest" => "44.1.1.1", "via" => "N0AAA-1"}]})
    from(s, "N0AAA-1", udp("44.1.1.1", "10.0.0.1"))
    refute_receive {:host, _}, 300
  end

  test "F7: no route and no default: queued, sent once a route is learned", s do
    gateway(s, %{"forwarding" => true})
    from(s, "N0AAA-1", udp("44.1.1.1", "44.9.9.9"))
    assert ui_to("N0III-1", 200) == []
    # 44.9.9.9 speaks up: G learns it and the waiting datagram goes out
    from(s, "N0III-1", udp("44.9.9.9", "44.0.0.10"))
    assert [d] = ui_to("N0III-1")
    assert {:ok, %{dst: dst}, _} = Packet.parse(d)
    assert dst == a("44.9.9.9")
  end

  test "F7': after vc_queue seconds with no route: ICMP 3/1 to the source (FluxNet); silent in identical mode",
       s do
    gw = gateway(s, %{"forwarding" => true, "vc_queue" => 1})
    from(s, "N0AAA-1", udp("44.1.1.1", "44.9.9.9"))
    assert [err] = ui_to("N0AAA-1", 1_800)
    assert {1, 3, 1, 32, "44.0.0.10", "44.1.1.1"} = icmp(err)
    assert Gateway.info(gw).stats.unrouted_expired == 1
  end

  test "F7 identical: the datagram just ages out", s do
    gw = gateway(s, %{"forwarding" => true, "vc_queue" => 1, "flexnet_identical" => true})
    from(s, "N0AAA-1", udp("44.1.1.1", "44.9.9.9"))
    assert ui_to("N0AAA-1", 1_800) == []
    assert Gateway.info(gw).stats.unrouted_expired == 1
  end

  test "F8: the route leads back to the sender: dropped with ICMP 3/1 (FluxNet loop guard)", s do
    gw =
      gateway(s, %{"forwarding" => true, "route" => [%{"dest" => "default", "via" => "N0AAA-1"}]})

    from(s, "N0AAA-1", udp("44.1.1.1", "44.9.9.9"))
    assert [err] = ui_to("N0AAA-1")
    assert {1, 3, 1, _, "44.0.0.10", "44.1.1.1"} = icmp(err)
    assert Gateway.info(gw).stats.loop_dropped == 1
  end

  test "F8 identical: sent back to the sender, TTL one lower", s do
    gateway(s, %{
      "forwarding" => true,
      "flexnet_identical" => true,
      "route" => [%{"dest" => "default", "via" => "N0AAA-1"}]
    })

    from(s, "N0AAA-1", udp("44.1.1.1", "44.9.9.9"))
    assert [back] = ui_to("N0AAA-1")
    assert {:ok, %{ttl: 63, protocol: 17}, _} = Packet.parse(back)
  end

  test "F9/F10: 300 bytes on a UI route: fragments 252 + 68; with DF: ICMP 3/4 to A", s do
    gateway(s, %{"forwarding" => true, "route" => [@route_b]})
    # 300 bytes, the most a frame may carry: forwarded as 252 + 68
    from(s, "N0AAA-1", udp("44.1.1.1", "44.2.2.2", data: :binary.copy("x", 280)))
    frags = ui_to("N0BBB-1")
    assert Enum.map(frags, &byte_size/1) == [252, 68]

    from(s, "N0AAA-1", udp("44.1.1.1", "44.2.2.2", data: :binary.copy("x", 280), df: true))
    sent = all_ui()
    assert for({"N0BBB-1", _} <- sent, do: 1) == []
    # the error quotes 256 bytes, so it goes to A as two fragments itself
    assert [first, _] = for({"N0AAA-1", i} <- sent, do: i)
    assert {:ok, %{mf: true}, <<3, 4, _::16, 0::16, 256::16, _::binary>>} = Packet.parse(first)
  end

  # B answers G's connect on the test channel; its link's events come here.
  defp b_link(s) do
    {:ok, link} =
      Link.start_link(
        [
          local: "N0BBB-1",
          remote: "N0GGG-10",
          tx: &AXUDP.send_frame(s.chx, &1),
          owner: self(),
          data_pid: true
        ] ++
          @fast
      )

    :ok = AXUDP.attach(s.chx, "N0BBB-1", "N0GGG-10", link)
    link
  end

  defp link_data(link, ms \\ 500) do
    receive do
      {:l2, ^link, {:data, info, pid}} -> [{pid, info} | link_data(link, ms)]
    after
      ms -> []
    end
  end

  test "F11: 300 bytes on a VC route: one link to B, PID 0x08 segments", s do
    gateway(s, %{"forwarding" => true, "route" => [Map.put(@route_b, "mode", "vc")]})
    link = b_link(s)
    d = tcp("44.1.1.1", "44.2.2.2", :binary.copy("y", 260))
    from(s, "N0AAA-1", d)
    assert_receive {:l2, ^link, :connected}, 2_000
    got = link_data(link)
    # 300 bytes: two 0x08 segments of 152 + 151
    assert Enum.map(got, fn {pid, info} -> {pid, byte_size(info)} end) == [
             {0x08, 152},
             {0x08, 151}
           ]
  end

  test "F12: VJ from A over a link, forwarded to B's link without VJ as a full 0xCC datagram",
       s do
    gateway(s, %{"forwarding" => true, "route" => [Map.put(@route_b, "mode", "vc")]})
    lb = b_link(s)

    {:ok, la} =
      Link.start_link(
        [
          local: "N0AAA-1",
          remote: "N0GGG-10",
          tx: &AXUDP.send_frame(s.chx, &1),
          owner: self(),
          data_pid: true
        ] ++
          @fast
      )

    :ok = AXUDP.attach(s.chx, "N0AAA-1", "N0GGG-10", la)
    Link.connect(la)
    assert_receive {:l2, ^la, :connected}, 2_000
    d = tcp("44.1.1.1", "44.2.2.2", "vj!")
    <<pre::binary-9, _, _::16, post::binary-8, rest::binary>> = d
    Link.send_data(la, pre <> <<0, 0::16>> <> post <> rest, 0x07)
    assert_receive {:l2, ^lb, :connected}, 2_000
    assert [{0xCC, out}] = link_data(lb)
    {:ok, h, payload} = Packet.parse(out)
    {:ok, h0, payload0} = Packet.parse(d)
    assert {h.ttl, payload} == {h0.ttl - 1, payload0}
  end

  test "F18: ICMP errors are rate-limited per destination (burst 3); identical: no limit", s do
    gw = gateway(s, %{"forwarding" => true, "route" => [@route_b]})
    for _ <- 1..10, do: from(s, "N0AAA-1", udp("44.1.1.1", "44.2.2.2", ttl: 1))
    assert length(ui_to("N0AAA-1", 600)) == 3
    assert Gateway.info(gw).stats.icmp_limited == 7
  end

  test "F18 identical: one ICMP per expired datagram", s do
    gateway(s, %{"forwarding" => true, "flexnet_identical" => true, "route" => [@route_b]})
    for _ <- 1..10, do: from(s, "N0AAA-1", udp("44.1.1.1", "44.2.2.2", ttl: 1))
    assert length(ui_to("N0AAA-1", 600)) == 10
  end
end
