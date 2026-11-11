defmodule FluxCore.IP.ArpRoutesConfigTest do
  use ExUnit.Case, async: true
  alias FluxCore.AX25.Address
  alias FluxCore.IP.{ARP, Config, Prefix, Routes}

  defp a(text), do: elem(Prefix.parse_addr(text), 1)
  defp call(c), do: Address.parse(c)

  describe "prefixes" do
    test "parse, mask, member" do
      assert Prefix.parse("44.0.0.0/9") == {:ok, {a("44.0.0.0"), 9}}
      assert Prefix.parse("44.130.63.47") == {:ok, {a("44.130.63.47"), 32}}
      assert Prefix.parse("44.130.63.47/16") == {:ok, {a("44.130.0.0"), 16}}
      assert Prefix.parse("44.0.0.0/33") == :error
      assert Prefix.parse("300.0.0.1") == :error
      assert Prefix.member?({a("44.128.0.0"), 10}, a("44.191.255.255"))
      refute Prefix.member?({a("44.128.0.0"), 10}, a("44.192.0.1"))
      assert Prefix.member?({0, 0}, a("1.2.3.4"))
      assert Prefix.format({a("44.0.0.0"), 9}) == "44.0.0.0/9"
    end
  end

  describe "AX.25 ARP" do
    test "a request for our address gets a reply with a proper THA" do
      req = %{
        op: 1,
        sha: call("N0AAA-10"),
        spa: a("44.0.0.1"),
        tha: call("QST"),
        tpa: a("44.0.0.2")
      }

      bin = ARP.encode(req)
      assert byte_size(bin) == 30
      assert <<0, 3, 0, 0xCC, 7, 4, 0, 1, _::binary>> = bin
      {:ok, d} = ARP.decode(bin)
      rep = ARP.answer(d, call("N0BBB-10"), [a("44.0.0.2")])
      assert %{op: 2, spa: spa, tpa: tpa} = rep
      assert {spa, tpa} == {a("44.0.0.2"), a("44.0.0.1")}
      assert Address.to_string(rep.sha) == "N0BBB-10"
      assert Address.to_string(rep.tha) == "N0AAA-10"
      # not for us: no answer
      assert ARP.answer(%{d | tpa: a("44.0.0.3")}, call("N0BBB-10"), [a("44.0.0.2")]) == nil
    end

    test "op 3 for our callsign gets op 4" do
      req = %{op: 3, sha: call("N0AAA-10"), spa: a("44.0.0.1"), tha: call("N0BBB-10"), tpa: 0}
      {:ok, d} = ARP.decode(ARP.encode(req))
      assert %{op: 4, spa: spa} = ARP.answer(d, call("N0BBB-10"), [a("44.0.0.2")])
      assert spa == a("44.0.0.2")
      assert ARP.answer(d, call("N0BBB-9"), [a("44.0.0.2")]) == nil
    end

    test "a reply with garbage THA (as FlexNet/32 sends) decodes; its THA is not read" do
      good =
        ARP.encode(%{op: 2, sha: call("DB0XX-10"), spa: a("44.130.63.47"), tpa: a("44.0.0.1")})

      <<head::binary-19, _tha::binary-7, tail::binary>> = good
      garbage = head <> <<0xFF, 0x13, 0x00, 0x7E, 0x99, 0x01, 0xAB>> <> tail
      assert {:ok, %{op: 2, tha: nil, spa: spa}} = ARP.decode(garbage)
      assert spa == a("44.130.63.47")
    end

    test "other hardware/protocol types are refused" do
      assert {:error, _} = ARP.decode(<<0, 1, 8, 0, 6, 4, 0, 1, 0::size(20)-unit(8)>>)
      assert {:error, _} = ARP.decode(<<0, 3, 0, 0xCC>>)
    end
  end

  describe "routes" do
    defp route(dest, via, opts \\ []) do
      {:ok, p} = if dest == "default", do: {:ok, {0, 0}}, else: Prefix.parse(dest)

      Map.merge(
        %{prefix: p, via: call(via), digis: [], port: 0, mode: :ui, vj: false},
        Map.new(opts)
      )
    end

    test "longest prefix wins; default catches the rest" do
      t =
        Routes.new([
          route("44.130.0.0/16", "DB0A"),
          route("44.130.20.0/24", "DB0B"),
          route("default", "DB0GW")
        ])

      assert Routes.lookup(t, a("44.130.20.78")).via.call == "DB0B"
      assert Routes.lookup(t, a("44.130.21.1")).via.call == "DB0A"
      assert Routes.lookup(t, a("8.8.8.8")).via.call == "DB0GW"
      assert Routes.lookup(Routes.new([]), a("8.8.8.8")) == nil
    end

    test "learning only inside the learn table; never over a configured route" do
      t = Routes.new([route("44.130.20.0/24", "DB0B")])
      t = Routes.learn(t, a("44.1.2.3"), call("N0X-1"), [], 0, :ui, 1)
      assert Routes.lookup(t, a("44.1.2.3")).via.call == "N0X"
      # 44.192/10 is not AMPRNet any more: not learned by default
      t = Routes.learn(t, a("44.200.0.1"), call("N0Y"), [], 0, :ui, 2)
      assert Routes.lookup(t, a("44.200.0.1")) == nil
      # covered by a configured route: not learned
      t = Routes.learn(t, a("44.130.20.9"), call("N0Z"), [], 0, :ui, 3)
      assert Routes.lookup(t, a("44.130.20.9")).via.call == "DB0B"
      # an empty learn table learns nowhere
      t0 = Routes.new([], [])
      assert Routes.learn(t0, a("44.1.2.3"), call("N0X"), [], 0, :ui, 1) == t0
    end

    test "at most max_learned learned entries, the least recently used goes" do
      t = Routes.new([], nil, max_learned: 2)

      t =
        Enum.reduce(1..3, t, fn i, t ->
          Routes.learn(t, a("44.0.0.#{i}"), call("N0#{i}"), [], 0, :ui, i)
        end)

      assert Routes.lookup(t, a("44.0.0.1")) == nil
      assert Routes.lookup(t, a("44.0.0.3")).via.call == "N03"
    end
  end

  describe "[ip] config" do
    test "defaults: AMPRNet learn table and forwarding scope; forwarding off" do
      c = Config.parse(%{"address" => "44.130.63.47"})
      assert c.enabled and c.addresses == [a("44.130.63.47")] and c.mtu == 576
      assert Enum.map(c.learn, &Prefix.format(&1.prefix)) == ["44.0.0.0/9", "44.128.0.0/10"]
      assert Enum.map(c.routed, &Prefix.format(&1.prefix)) == ["44.0.0.0/9", "44.128.0.0/10"]
      refute c.forwarding or c.deliver_from_permanent
      assert {c.icmp_rate, c.icmp_burst} == {1, 3}
      assert Config.parse(%{"flexnet_identical" => true}).icmp_rate == 0
      assert Config.parse(%{"routed" => []}).routed == []
      assert Config.parse(nil) == nil
    end

    test "[[ip.learn]] replaces the defaults; an empty list learns nowhere; [[ip.routed]] alike" do
      c =
        Config.parse(%{
          "learn" => [%{"prefix" => "44.130.0.0/16", "note" => "DL"}, %{"prefix" => "bad"}],
          "routed" => [%{"prefix" => "44.143.0.0/16", "note" => "OE"}]
        })

      assert [%{note: "DL"}] = c.learn
      assert [%{note: "OE"}] = c.routed
      assert [w] = c.warnings
      assert w =~ "ip.learn"
      assert Config.parse(%{"learn" => []}).learn == []
    end

    test "route kind: permanent by default, manual, an unknown one warns and is permanent" do
      c =
        Config.parse(%{
          "route" => [
            %{"dest" => "44.1.0.0/16", "via" => "A"},
            %{"dest" => "44.2.0.0/16", "via" => "B", "kind" => "manual"},
            %{"dest" => "44.3.0.0/16", "via" => "C", "kind" => "fixed"}
          ]
        })

      assert Enum.map(c.routes, & &1.kind) == [:permanent, :manual, :permanent]
      assert [w] = c.warnings
      assert w =~ "kind"
    end

    test "learning replaces a manual route, never a permanent one" do
      t =
        Routes.new([
          %{prefix: {a("44.1.1.1"), 32}, via: Address.parse("OLD"), kind: :manual},
          %{prefix: {a("44.2.2.2"), 32}, via: Address.parse("OLD"), kind: :permanent},
          %{prefix: {a("44.3.0.0"), 16}, via: Address.parse("OLD"), kind: :manual}
        ])

      learn = fn t, ip -> Routes.learn(t, a(ip), Address.parse("NEW"), [], 0, :ui, 1) end
      t = t |> learn.("44.1.1.1") |> learn.("44.2.2.2") |> learn.("44.3.3.3")
      via = fn ip -> Address.to_string(Routes.lookup(t, a(ip)).via) end
      assert {via.("44.1.1.1"), via.("44.2.2.2"), via.("44.3.3.3")} == {"NEW", "OLD", "NEW"}
      assert Routes.lookup(t, a("44.1.1.1")).kind == :learned
      # the manual prefix still serves the rest of its range
      assert via.("44.3.9.9") == "OLD"
    end

    test "routes with dest/via/digis/port/mode; bad ones become warnings" do
      c =
        Config.parse(%{
          "route" => [
            %{
              "dest" => "44.130.20.78",
              "via" => "DB0BM-8",
              "digis" => ["DB0TTM"],
              "port" => 1,
              "mode" => "vc"
            },
            %{"dest" => "default", "via" => "DB0GW"},
            %{"dest" => "44.1.2.3", "via" => "X", "mode" => "tcp"},
            %{"via" => "Y"}
          ]
        })

      assert [r1, r2] = c.routes

      assert {Prefix.format(r1.prefix), r1.via.call, r1.via.ssid, r1.port, r1.mode} ==
               {"44.130.20.78/32", "DB0BM", 8, 1, :vc}

      assert Enum.map(r1.digis, & &1.call) == ["DB0TTM"]
      assert r2.prefix == {0, 0} and r2.mode == :ui
      assert length(c.warnings) == 2
    end

    test "connected-mode defaults are the original's; FluxNet's additions are off" do
      c = Config.parse(%{})

      assert {c.vc_all, c.vc_idle, c.vc_queue, c.vc_max, c.vc_accept} ==
               {false, 180, 59, 100, true}

      assert {c.vc_retry, c.vc_queue_max, c.vj_auto} == {0, 0, false}
      assert Config.parse(%{"vj_auto" => true}).vj_auto
      c = Config.parse(%{"vc_max" => 5, "vc_retry" => 30, "vc_queue_max" => 10})
      assert {c.vc_max, c.vc_retry, c.vc_queue_max} == {5, 30, 10}
    end

    test "host_routes" do
      c = Config.parse(%{"host_routes" => ["44.130.0.0/16", "nope"]})
      assert Enum.map(c.host_routes, &Prefix.format/1) == ["44.130.0.0/16"]
      assert [w] = c.warnings
      assert w =~ "host_routes"
    end

    test "through FluxCore.Config" do
      cfg = FluxCore.Config.from_map(%{"ip" => %{"address" => "44.0.0.1", "call" => "N0CALL-10"}})
      assert %Config{call: "N0CALL-10"} = cfg.ip
      assert FluxCore.Config.from_map(%{}).ip == nil
    end
  end
end
