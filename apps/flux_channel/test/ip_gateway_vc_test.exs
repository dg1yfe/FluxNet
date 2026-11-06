defmodule FluxChannel.IP.GatewayVCTest do
  @moduledoc """
  IP over AX.25, connected mode, end to end: two FluxNet stations over AXUDP on
  localhost, each with an `IP.Gateway` and a fake TUN (this test process plays
  both hosts). Covers TCP over an AX.25 link, the UI fallback for other
  protocols, PID 0x08 segmentation, VJ reception, link reuse, failed connects,
  idle disconnect and incoming links.
  """
  use ExUnit.Case
  alias FluxChannel.AXUDP
  alias FluxChannel.IP.Gateway
  alias FluxCore.AX25.Frame
  alias FluxCore.IP.{Config, Packet, Prefix}
  alias FluxCore.L2.Link

  @fast [t1: 200, t1_max: 400, n2: 2]

  defp a(t), do: elem(Prefix.parse_addr(t), 1)

  defp ip(proto, src, dst, payload, id \\ 7) do
    h = %{tos: 0, id: id, ttl: 64, protocol: proto, src: src, dst: dst}
    Packet.build_header(h, <<>>, 20 + byte_size(payload), true, false, 0) <> payload
  end

  # IP 44.0.0.1 -> 44.0.0.2, TCP 1024 -> 23 (20-byte headers)
  defp tcp(id, seq, ack, flags, win, data, csum \\ 0) do
    t = <<1024::16, 23::16, seq::32, ack::32, 5::4, 0::4, flags, win::16, csum::16, 0::16>>
    ip(6, a("44.0.0.1"), a("44.0.0.2"), t <> data, id)
  end

  defp fake_tun(tag) do
    me = self()

    spawn_link(fn ->
      Stream.repeatedly(fn -> receive(do: ({:to_tun, d} -> send(me, {tag, d}))) end)
      |> Stream.run()
    end)
  end

  defp gateway(ipcfg, call, ch, tag, extra \\ []) do
    {:ok, gw} =
      Gateway.start_link(
        [
          ip: Config.parse(ipcfg),
          call: call,
          channels: [%{port_id: 0, mod: AXUDP, channel: ch}],
          tun: {:fake, fake_tun(tag)},
          link_opts: @fast
        ] ++ extra
      )

    gw
  end

  # Frames received on a channel, as {:ax25_monitor, frame} to the test.
  defp watch(ch), do: :ok = FluxChannel.Monitor.subscribe(ch)

  defp i_frames(timeout \\ 300) do
    receive do
      {:ax25_monitor, %Frame{type: :i} = f} -> [f | i_frames(timeout)]
      {:ax25_monitor, _} -> i_frames(timeout)
    after
      timeout -> []
    end
  end

  setup do
    {:ok, cha} = AXUDP.start_link(port: 0)
    {:ok, chb} = AXUDP.start_link(port: 0, peers: [{~c"127.0.0.1", AXUDP.port(cha)}])
    :ok = AXUDP.add_peer(cha, ~c"127.0.0.1", AXUDP.port(chb))
    %{cha: cha, chb: chb}
  end

  defp pair(s, a_extra \\ %{}, b_extra \\ %{}) do
    ipa =
      Map.merge(
        %{
          "address" => "44.0.0.1",
          "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10", "mode" => "vc"}]
        },
        a_extra
      )

    gwa = gateway(ipa, "N0AAA-10", s.cha, :host_a)
    gwb = gateway(Map.merge(%{"address" => "44.0.0.2"}, b_extra), "N0BBB-10", s.chb, :host_b)
    Process.sleep(50)
    {gwa, gwb}
  end

  test "TCP goes over an AX.25 link (I-frames, PID 0xCC); the answer reuses that link", s do
    {gwa, gwb} = pair(s)
    watch(s.chb)
    d = tcp(1, 1000, 0, 0x02, 512, "")
    send(gwa, {:from_tun, d})
    assert_receive {:host_b, ^d}, 3_000
    assert [%Frame{pid: 0xCC, info: ^d}] = i_frames()

    # B learned A in mode vc from the link and answers over the same link
    reply = ip(6, a("44.0.0.2"), a("44.0.0.1"), <<23::16, 1024::16, 0::128>>)
    send(gwb, {:from_tun, reply})
    assert_receive {:host_a, ^reply}, 3_000

    ia = Gateway.info(gwa)
    ib = Gateway.info(gwb)
    assert [%{peer: "N0BBB-10", state: :up}] = ia.vcs
    assert [%{peer: "N0AAA-10", state: :up}] = ib.vcs
    assert {ia.stats.vc_connects, ib.stats.vc_connects} == {1, 0}
    assert [%{dest: "44.0.0.1/32", mode: :vc, kind: :learned}] = ib.routes
  end

  test "on a vc route, other protocols go UI unless vc_all is set", s do
    {gwa, _} = pair(s)
    watch(s.chb)
    d = ip(17, a("44.0.0.1"), a("44.0.0.2"), "udp")
    send(gwa, {:from_tun, d})
    assert_receive {:host_b, ^d}, 2_000
    assert_receive {:ax25_monitor, %Frame{type: :ui, pid: 0xCC}}, 1_000
    assert Gateway.info(gwa).vcs == []
  end

  test "vc_all = true: UDP goes over the link too", s do
    {gwa, _} = pair(s, %{"vc_all" => true})
    d = ip(17, a("44.0.0.1"), a("44.0.0.2"), "udp")
    send(gwa, {:from_tun, d})
    assert_receive {:host_b, ^d}, 3_000
    assert [%{state: :up}] = Gateway.info(gwa).vcs
  end

  test "a datagram over 256 bytes goes as PID 0x08 segments and arrives whole", s do
    {gwa, gwb} = pair(s)
    watch(s.chb)
    d = tcp(2, 1, 0, 0x10, 512, :binary.copy("0123456789", 58))
    assert byte_size(d) == 620
    send(gwa, {:from_tun, d})
    assert_receive {:host_b, ^d}, 3_000

    segs = i_frames()
    assert Enum.map(segs, & &1.pid) == [0x08, 0x08, 0x08]
    assert Enum.map(segs, &byte_size(&1.info)) == [208, 208, 208]
    assert Gateway.info(gwb).stats.vc_reassembled == 1
  end

  test "VJ frames (PID 0x07, then 0x06) from a peer are decompressed for the host", s do
    {_gwa, gwb} = pair(s)
    me = self()

    {:ok, link} =
      Link.start_link(
        [
          local: "N0XYZ-1",
          remote: "N0BBB-10",
          tx: &AXUDP.send_frame(s.cha, &1),
          owner: me,
          data_pid: true
        ] ++ @fast
      )

    :ok = AXUDP.attach(s.cha, "N0XYZ-1", "N0BBB-10", link)
    Link.connect(link)
    assert_receive {:l2, ^link, :connected}, 2_000

    d1 = tcp(100, 1000, 2000, 0x10, 512, "0123456789")
    <<pre::binary-9, _, _::16, post::binary-8, rest::binary>> = d1
    Link.send_data(link, pre <> <<3, 0::16>> <> post <> rest, 0x07)
    assert_receive {:host_b, ^d1}, 2_000

    # C|P|S, slot 3, TCP checksum BEEF, seq delta 10
    Link.send_data(link, <<0x58, 3, 0xBE, 0xEF, 10>> <> "abcde", 0x06)
    d2 = tcp(101, 1010, 2000, 0x18, 512, "abcde", 0xBEEF)
    assert_receive {:host_b, ^d2}, 2_000
    assert Gateway.info(gwb).stats.vj_decoded == 2
  end

  # A station whose routes point at N0NONE, which never answers.
  defp lonely(s, extra, opts \\ []) do
    gateway(
      Map.merge(
        %{
          "address" => "44.0.0.1",
          "route" => [
            %{"dest" => "44.0.0.9", "via" => "N0NONE", "mode" => "vc"},
            %{"dest" => "44.0.0.2", "via" => "N0BBB-10", "mode" => "vc"}
          ]
        },
        extra
      ),
      "N0AAA-10",
      s.cha,
      :host_a,
      opts
    )
  end

  # B's answer to A: TCP 23 -> 1024
  defp tcp_back(id, seq, data) do
    t = <<23::16, 1024::16, seq::32, 1::32, 5::4, 0::4, 0x10, 512::16, 0::16, 0::16>>
    ip(6, a("44.0.0.2"), a("44.0.0.1"), t <> data, id)
  end

  test "vj = true on the route: TCP toward that station goes VJ-compressed (0x07, then 0x06)",
       s do
    {gwa, gwb} =
      pair(s, %{
        "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10", "mode" => "vc", "vj" => true}]
      })

    watch(s.chb)
    d1 = tcp(1, 1000, 1, 0x10, 512, "0123456789")
    d2 = tcp(2, 1010, 1, 0x10, 512, "abcde")
    send(gwa, {:from_tun, d1})
    assert_receive {:host_b, ^d1}, 3_000
    send(gwa, {:from_tun, d2})
    assert_receive {:host_b, ^d2}, 3_000
    assert Enum.map(i_frames(), & &1.pid) == [0x07, 0x06]
    assert Gateway.info(gwa).stats.vj_compressed == 2
    assert Gateway.info(gwb).stats.vj_decoded == 2

    # B's learned route back has no vj flag and vj_auto is off: B answers uncompressed
    watch(s.cha)
    r = tcp_back(1, 1, "ok")
    send(gwb, {:from_tun, r})
    assert_receive {:host_a, ^r}, 3_000
    assert [%Frame{pid: 0xCC}] = i_frames()
  end

  test "VJ slots die with the link: after a new link the first segment goes uncompressed again",
       s do
    {gwa, _gwb} =
      pair(s, %{
        "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10", "mode" => "vc", "vj" => true}]
      })

    watch(s.chb)
    d1 = tcp(1, 1000, 1, 0x10, 512, "0123456789")
    d2 = tcp(2, 1010, 1, 0x10, 512, "abcde")
    send(gwa, {:from_tun, d1})
    assert_receive {:host_b, ^d1}, 3_000
    send(gwa, {:from_tun, d2})
    assert_receive {:host_b, ^d2}, 3_000
    assert Enum.map(i_frames(), & &1.pid) == [0x07, 0x06]

    [%{link: link}] = :sys.get_state(gwa).vcs |> Map.values()
    Link.disconnect(link)
    Process.sleep(300)
    assert Gateway.info(gwa).vcs == []

    d3 = tcp(3, 1015, 1, 0x10, 512, "xyz")
    send(gwa, {:from_tun, d3})
    assert_receive {:host_b, ^d3}, 3_000
    assert Enum.map(i_frames(), & &1.pid) == [0x07]
  end

  test "vj_auto = true: once VJ from a peer decodes, TCP back to it is compressed too", s do
    {gwa, gwb} =
      pair(
        s,
        %{
          "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10", "mode" => "vc", "vj" => true}]
        },
        %{"vj_auto" => true}
      )

    d1 = tcp(1, 1000, 1, 0x10, 512, "0123456789")
    send(gwa, {:from_tun, d1})
    assert_receive {:host_b, ^d1}, 3_000
    watch(s.cha)
    r1 = tcp_back(1, 1, "ok")
    r2 = tcp_back(2, 3, "more")
    send(gwb, {:from_tun, r1})
    assert_receive {:host_a, ^r1}, 3_000
    send(gwb, {:from_tun, r2})
    assert_receive {:host_a, ^r2}, 3_000
    assert Enum.map(i_frames(), & &1.pid) == [0x07, 0x06]
    assert Gateway.info(gwb).stats.vj_compressed == 2
  end

  test "a failed connect is retried on the next pass while datagrams are queued, until they age out",
       s do
    # vc_queue 2 s; housekeeping every 300 ms; T1 200 ms, N2 2: an attempt fails in about 1 s
    gwa = lonely(s, %{"vc_queue" => 2}, tick_ms: 300)
    send(gwa, {:from_tun, ip(6, a("44.0.0.1"), a("44.0.0.9"), <<0::160>>)})
    Process.sleep(2_800)
    st = Gateway.info(gwa).stats
    assert st.vc_connects >= 2
    assert st.vc_failed >= 1
    Process.sleep(1_500)
    i = Gateway.info(gwa)
    assert i.queues == [] and i.stats.vc_dropped == 1
    n = i.stats.vc_connects
    Process.sleep(1_500)
    assert Gateway.info(gwa).stats.vc_connects == n
  end

  test "vc_retry (a FluxNet hold-off): no new attempt for that long after a failure", s do
    gwa = lonely(s, %{"vc_retry" => 60}, tick_ms: 300)
    send(gwa, {:from_tun, ip(6, a("44.0.0.1"), a("44.0.0.9"), <<0::160>>)})
    Process.sleep(2_500)
    st = Gateway.info(gwa).stats
    assert {st.vc_connects, st.vc_failed} == {1, 1}
    assert [%{dest: "44.0.0.9/32", queued: 1}] = Gateway.info(gwa).queues
  end

  test "the queue is per destination route; a duplicate TCP segment replaces its queued copy",
       s do
    gwa = lonely(s, %{})
    seg = fn seq -> ip(6, a("44.0.0.1"), a("44.0.0.9"), <<1024::16, 23::16, seq::32, 0::96>>) end
    for d <- [seg.(1), seg.(2), seg.(1)], do: send(gwa, {:from_tun, d})
    Process.sleep(50)
    i = Gateway.info(gwa)
    assert [%{dest: "44.0.0.9/32", peer: "N0NONE", queued: 2}] = i.queues
    assert i.stats.vc_replaced == 1
    assert [%{peer: "N0NONE", state: :connecting, queued: 2}] = i.vcs
  end

  test "duplicates as the original compares them: PSH and the ack ignored, URG never, the copy goes to the back",
       s do
    gwa = lonely(s, %{})
    # TCP 1024 -> 23: seq, ack, flags
    seg = fn seq, ack, flags, id ->
      t = <<1024::16, 23::16, seq::32, ack::32, 5::4, 0::4, flags, 512::16, 0::16, 0::16>>
      ip(6, a("44.0.0.1"), a("44.0.0.9"), t, id)
    end

    first = seg.(1, 0, 0x10, 1)
    other = seg.(2, 0, 0x10, 2)
    # PSH added, another ack and IP ID: still the same segment
    again = seg.(1, 99, 0x18, 3)
    urg = seg.(2, 0, 0x30, 4)
    for d <- [first, other, again, urg], do: send(gwa, {:from_tun, d})
    Process.sleep(50)
    i = Gateway.info(gwa)
    assert [%{queued: 3}] = i.queues
    assert i.stats.vc_replaced == 1
    # the survivor is the new copy, at the back
    assert :sys.get_state(gwa).queues
           |> Map.values()
           |> hd()
           |> Map.fetch!(:items)
           |> Enum.map(&elem(&1, 1)) == [other, again, urg]
  end

  test "vc_queue_max (a FluxNet cap, off by default) drops the oldest", s do
    gwa = lonely(s, %{"vc_queue_max" => 2})
    for n <- 1..3, do: send(gwa, {:from_tun, tcp(n, n, 0, 0x02, 512, "")})
    Process.sleep(50)
    # 44.0.0.2 via N0BBB-10: B is not running here, so they wait
    i = Gateway.info(gwa)
    assert [%{dest: "44.0.0.2/32", queued: 2}] = i.queues
    assert i.stats.vc_dropped == 1
  end

  test "at most vc_max links: no new link beyond it; the datagrams wait", s do
    gwa = lonely(s, %{"vc_max" => 1})
    send(gwa, {:from_tun, ip(6, a("44.0.0.1"), a("44.0.0.9"), <<0::160>>)})
    send(gwa, {:from_tun, tcp(5, 1, 0, 0x02, 512, "")})
    Process.sleep(50)
    i = Gateway.info(gwa)
    assert [%{peer: "N0NONE"}] = i.vcs
    assert i.stats.vc_at_limit == 1
    assert Enum.any?(i.queues, &(&1.peer == "N0BBB-10"))
  end

  test "an incoming connect beyond vc_max is refused with DM", s do
    {gwa, gwb} = pair(s, %{}, %{"vc_max" => 0})
    watch(s.cha)
    send(gwa, {:from_tun, tcp(6, 1, 0, 0x02, 512, "")})
    assert_receive {:ax25_monitor, %Frame{type: :dm} = dm}, 2_000
    assert {dm.src.call, dm.dest.call} == {"N0BBB", "N0AAA"}
    Process.sleep(100)
    assert Gateway.info(gwb).stats.vc_refused >= 1
    assert Gateway.info(gwa).stats.vc_failed >= 1
  end

  test "reconnects to a peer that answers DM are paced to one per reconnect_ms", s do
    gwa =
      gateway(
        %{
          "address" => "44.0.0.1",
          "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10", "mode" => "vc"}]
        },
        "N0AAA-10",
        s.cha,
        :host_a,
        reconnect_ms: 500
      )

    _gwb = gateway(%{"address" => "44.0.0.2", "vc_max" => 0}, "N0BBB-10", s.chb, :host_b)
    Process.sleep(50)
    watch(s.chb)
    send(gwa, {:from_tun, tcp(8, 1, 0, 0x02, 512, "")})
    Process.sleep(1_200)
    sabms = count_sabms()
    # at 0, ~0.5 s and ~1.0 s; unpaced it would be one per DM round trip (dozens)
    assert sabms in 2..3, "#{sabms} SABMs"
    assert Gateway.info(gwa).stats.vc_connects == sabms
  end

  describe "flexnet_identical" do
    test "reconnects to a DM-answering peer on every pass (no pacing)", s do
      gwa =
        gateway(
          %{
            "address" => "44.0.0.1",
            "flexnet_identical" => true,
            "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10", "mode" => "vc"}]
          },
          "N0AAA-10",
          s.cha,
          :host_a,
          reconnect_ms: 500
        )

      _gwb = gateway(%{"address" => "44.0.0.2", "vc_max" => 0}, "N0BBB-10", s.chb, :host_b)
      Process.sleep(50)
      watch(s.chb)
      send(gwa, {:from_tun, tcp(8, 1, 0, 0x02, 512, "")})
      Process.sleep(1_200)
      # paced it would be 2-3 in this time
      assert count_sabms() > 5
    end

    test "a retransmitted TCP segment on a link is suppressed and counted", s do
      {gwa, _gwb} = pair(s, %{"flexnet_identical" => true})
      watch(s.chb)
      d = tcp(1, 1000, 1, 0x10, 512, "0123456789")
      send(gwa, {:from_tun, d})
      # identical mode also clears the host's DF-only flag
      sent = FluxCore.IP.Packet.clear_df_only(d)
      assert sent != d
      assert_receive {:host_b, ^sent}, 3_000
      send(gwa, {:from_tun, tcp(2, 1000, 1, 0x10, 512, "0123456789")})
      refute_receive {:host_b, _}, 500
      assert Gateway.info(gwa).stats.tcp_dup_suppressed == 1
      assert [%Frame{pid: 0xCC}] = i_frames()
    end

    test "without it the same segment is passed on", s do
      {gwa, _gwb} = pair(s)
      d = tcp(1, 1000, 1, 0x10, 512, "0123456789")
      send(gwa, {:from_tun, d})
      assert_receive {:host_b, ^d}, 3_000
      d2 = tcp(2, 1000, 1, 0x10, 512, "0123456789")
      send(gwa, {:from_tun, d2})
      assert_receive {:host_b, ^d2}, 3_000
      assert Gateway.info(gwa).stats.tcp_dup_suppressed == 0
    end

    test "the host's DF-only datagram is fragmented to 256 instead of ICMP 3/4", s do
      gwa =
        gateway(
          %{
            "address" => "44.0.0.1",
            "flexnet_identical" => true,
            "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10"}]
          },
          "N0AAA-10",
          s.cha,
          :host_a
        )

      _gwb = gateway(%{"address" => "44.0.0.2"}, "N0BBB-10", s.chb, :host_b)
      Process.sleep(50)
      d = ip(17, a("44.0.0.1"), a("44.0.0.2"), :binary.copy("x", 400))
      send(gwa, {:from_tun, d})
      assert_receive {:host_b, f1}, 2_000
      assert_receive {:host_b, _f2}, 2_000
      assert byte_size(f1) <= 256
      refute_receive {:host_a, _}, 200
    end
  end

  test "vc_mode all_but_udp: ICMP over the link, UDP as UI", s do
    {gwa, _} = pair(s, %{"vc_mode" => "all_but_udp"})
    watch(s.chb)
    icmp = ip(1, a("44.0.0.1"), a("44.0.0.2"), <<8, 0, 0, 0, 0, 0, 0, 0>>)
    send(gwa, {:from_tun, icmp})
    assert_receive {:host_b, ^icmp}, 3_000
    assert [%Frame{pid: 0xCC}] = i_frames()
    udp = ip(17, a("44.0.0.1"), a("44.0.0.2"), "u")
    send(gwa, {:from_tun, udp})
    assert_receive {:host_b, ^udp}, 2_000
    assert_receive {:ax25_monitor, %Frame{type: :ui, pid: 0xCC}}, 1_000
  end

  defp count_sabms(n \\ 0) do
    receive do
      {:ax25_monitor, %Frame{type: :sabm}} -> count_sabms(n + 1)
      {:ax25_monitor, _} -> count_sabms(n)
    after
      0 -> n
    end
  end

  test "more than 3 consecutive I-frames with an unknown PID close the link", s do
    {_gwa, gwb} = pair(s)

    {:ok, link} =
      Link.start_link(
        [
          local: "N0XYZ-1",
          remote: "N0BBB-10",
          tx: &AXUDP.send_frame(s.cha, &1),
          owner: self(),
          data_pid: true
        ] ++ @fast
      )

    :ok = AXUDP.attach(s.cha, "N0XYZ-1", "N0BBB-10", link)
    Link.connect(link)
    assert_receive {:l2, ^link, :connected}, 2_000

    # three, then a datagram: the count starts again
    for _ <- 1..3, do: Link.send_data(link, "?", 0xF0)
    d = tcp(7, 1, 0, 0x10, 512, "")
    Link.send_data(link, d, 0xCC)
    assert_receive {:host_b, ^d}, 2_000
    for _ <- 1..3, do: Link.send_data(link, "?", 0xF0)
    refute_receive {:l2, ^link, {:disconnected, _}}, 500
    Link.send_data(link, "?", 0xF0)
    assert_receive {:l2, ^link, {:disconnected, _}}, 3_000
    assert Gateway.info(gwb).stats.vc_bad_pid_close == 1
  end

  test "UI frames to QST carrying IP are taken too", s do
    {_gwa, _gwb} = pair(s)
    d = ip(17, a("44.0.0.1"), a("44.0.0.2"), "qst")

    f = %Frame{
      Frame.ui(d, 0xCC)
      | dest: FluxCore.AX25.Address.parse("QST"),
        src: FluxCore.AX25.Address.parse("N0XYZ-1")
    }

    AXUDP.send_frame(s.cha, Frame.encode(f))
    assert_receive {:host_b, ^d}, 2_000
  end

  test "an idle link is disconnected after vc_idle seconds", s do
    # housekeeping every 100 ms here (5 s in a station)
    gwa =
      gateway(
        %{
          "address" => "44.0.0.1",
          "vc_idle" => 1,
          "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10", "mode" => "vc"}]
        },
        "N0AAA-10",
        s.cha,
        :host_a,
        tick_ms: 100
      )

    gwb = gateway(%{"address" => "44.0.0.2"}, "N0BBB-10", s.chb, :host_b, tick_ms: 100)
    Process.sleep(50)

    d = tcp(3, 1, 0, 0x02, 512, "")
    send(gwa, {:from_tun, d})
    assert_receive {:host_b, ^d}, 3_000
    assert [%{state: :up}] = Gateway.info(gwa).vcs
    Process.sleep(1_600)
    assert Gateway.info(gwa).vcs == []
    assert Gateway.info(gwb).vcs == []
  end

  test "vc_accept = false, or an IP call inside the node's SSID range: no incoming link" do
    for {b_extra, opts} <- [
          {%{"vc_accept" => false}, []},
          {%{}, [node: %{call: "N0BBB", ssid_lo: 0, ssid_hi: 15}]}
        ] do
      {:ok, chb} = AXUDP.start_link(port: 0)
      {:ok, cha} = AXUDP.start_link(port: 0, peers: [{~c"127.0.0.1", AXUDP.port(chb)}])
      :ok = AXUDP.add_peer(chb, ~c"127.0.0.1", AXUDP.port(cha))

      gwa =
        gateway(
          %{
            "address" => "44.0.0.1",
            "route" => [%{"dest" => "44.0.0.2", "via" => "N0BBB-10", "mode" => "vc"}]
          },
          "N0AAA-10",
          cha,
          :host_a
        )

      gwb =
        gateway(Map.merge(%{"address" => "44.0.0.2"}, b_extra), "N0BBB-10", chb, :host_b, opts)

      Process.sleep(50)
      send(gwa, {:from_tun, tcp(4, 1, 0, 0x02, 512, "")})
      refute_receive {:host_b, _}, 1_500
      assert Gateway.info(gwa).stats.vc_failed >= 1
      assert Gateway.info(gwb).vcs == []
    end
  end
end
