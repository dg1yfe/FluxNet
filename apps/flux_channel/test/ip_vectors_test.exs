defmodule FluxChannel.IP.VectorsTest do
  @moduledoc """
  The IP-gateway vectors measured on the original (`test/vectors/ip-vectors.json`):
  a two-station lab, gateway A (N0IPA-1, host 44.130.63.1) with station B on
  port 0 and the injector C on port 1. Each vector is replayed through
  FluxNet's gateway in `flexnet_identical` mode (plus the original's
  always-on permanent-sender hand-off, its 44/8 learn and forward scope):
  C's and B's frames and the host's datagrams go in, in recorded order, and
  every frame A puts on air must come out the same (destination, PID, info).
  Vectors that cannot be replayed here, or where FluxNet deviates on purpose,
  are listed with the reason.

  A default route that appears while it runs ("none, then N0IPB-1 DG at
  ~+57 s") is put in with `Gateway.put_route/2` at that time on the
  gateway's clock, which the harness moves forward instead of waiting.
  The time is the one in the vector's state (measured from the injected
  datagram); its `t_default_set` counts from an earlier mark.
  """
  use ExUnit.Case
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxChannel.IP.Gateway
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.IP.{Config, Packet, Prefix}

  @vectors Path.expand("../../../test/vectors/ip-vectors.json", __DIR__)
  @host "44.130.63.1"
  # the lab host's other interfaces (test data): its traffic from them goes out too
  @host_ips ["44.130.63.1", "192.168.77.1", "10.0.2.15"]

  # Deliberate deviations (compatibility.md, FD-14/FD-15).
  @deviations %{
    "ip.F18" =>
      "the original's ICMP stopped after 96 of 100 errors, an accidental cap; FluxNet sends one per datagram in identical mode and rate-limits by design otherwise",
    "ip.T13" =>
      "a connect to a silent station: FluxNet's L2 retries (N2) and reconnect pacing differ (FD-14)",
    "ip.T3-idle" =>
      "connected-mode idle polling: FluxNet's L2 keep-alive timing (T3) differs from the original's poll timer"
  }

  # Not replayable in this harness, with the reason.
  defp not_replayed(v) do
    st = v["state"] || %{}
    routes = (st["routes_A"] || []) ++ [st["default"] || ""]

    cond do
      v["verdict"] == "invalid" ->
        "the measurement itself is marked invalid"

      Enum.any?(routes, &(&1 =~ ~r/\bVC\b|\bVJ\b/)) ->
        "connected mode: L2 numbering and timing are FluxNet's own; the VC tests cover the IP side"

      true ->
        nil
    end
  end

  setup_all do
    %{doc: @vectors |> File.read!() |> Jason.decode!()}
  end

  defp a(t), do: elem(Prefix.parse_addr(t), 1)

  # ".2 DG permanent N0IPB-1", ".3 learned N0IPC-1 port 1", "N0IPC-1 DG via port 1"
  defp route(text, dest) do
    toks = String.split(text)
    call = Enum.find(toks, &(&1 =~ ~r/^N0[A-Z]+-\d+$/))
    port = if "port" in toks, do: String.to_integer(List.last(toks)), else: port_of(call)
    kind = if "learned" in toks, do: "manual", else: "permanent"
    %{"dest" => dest, "via" => call, "port" => port, "mode" => "ui", "kind" => kind}
  end

  defp port_of("N0IPC" <> _), do: 1
  defp port_of(_), do: 0

  defp config(st) do
    routes =
      for r <- st["routes_A"] || [] do
        [d | _] = String.split(r)
        dest = if String.starts_with?(d, "."), do: "44.130.63" <> d, else: d
        route(r, dest)
      end

    default =
      if st["default"] && later(st) == nil, do: [route(st["default"], "default")], else: []

    Config.parse(%{
      "address" => @host,
      "call" => "N0IPA-1",
      "forwarding" => st["fwd"] == true,
      "vc_mode" => if(st["udp_in_vc"], do: "all", else: "tcp"),
      "flexnet_identical" => true,
      "deliver_from_permanent" => true,
      "learn" => [%{"prefix" => "44.0.0.0/8"}],
      "routed" => [%{"prefix" => "44.0.0.0/8"}],
      "route" => routes ++ default
    })
  end

  # "none, then N0IPB-1 DG at ~+57 s" -> {seconds, the route}
  defp later(st) do
    case Regex.run(~r/then (.*) at ~?\+(\d+(?:\.\d+)?) s/, st["default"] || "") do
      [_, r, t] -> {elem(Float.parse(t), 0), route(r, "default")}
      nil -> nil
    end
  end

  defp frame(hex), do: hex |> Base.decode16!(case: :lower) |> Frame.decode() |> elem(1)

  # Who put a recorded frame on air: "A" (the gateway), "B", or "C".
  defp origin(%Frame{src: src}),
    do: if(src.call == "N0IPA", do: "A", else: String.slice(src.call, -1, 1))

  defp ip_of(%Frame{pid: 0xCC, info: info}) do
    case Packet.parse(info) do
      {:ok, h, _} -> h
      _ -> nil
    end
  end

  defp ip_of(_), do: nil

  # A frame A sent that the host made (not an ICMP error A made: TTL 32).
  defp from_host?(f) do
    h = ip_of(f)
    h != nil and h.src in Enum.map(@host_ips, &a/1) and h.ttl != 32
  end

  # ARP: the reply's target hardware address is not compared (the original
  # leaves it unwritten: whatever was in its buffer; FluxNet writes zeros in
  # identical mode, the requester's call otherwise).
  defp key(%Frame{pid: 0xCD, info: <<pre::binary-19, _tha::binary-7, rest::binary>>} = f),
    do: {Address.to_string(f.dest), 0xCD, pre <> <<0::56>> <> rest}

  defp key(%Frame{} = f), do: {Address.to_string(f.dest), f.pid, f.info}

  defp replay(v) do
    {:ok, bus} = SharedBus.start_link()
    chans = for _ <- 1..4, do: elem(BusChannel.start_link(bus: bus), 1)
    [g0, g1, b, c] = chans
    :ok = SharedBus.link(bus, BusChannel.ref(g0), BusChannel.ref(b))
    :ok = SharedBus.link(bus, BusChannel.ref(g1), BusChannel.ref(c))
    me = self()

    tun =
      spawn_link(fn ->
        Stream.repeatedly(fn -> receive(do: ({:to_tun, d} -> send(me, {:host, d}))) end)
        |> Stream.run()
      end)

    offset = :atomics.new(1, [])

    {:ok, gw} =
      Gateway.start_link(
        clock: fn -> System.monotonic_time(:millisecond) + :atomics.get(offset, 1) end,
        ip: config(v["state"] || %{}),
        call: "N0IPA-1",
        channels: [
          %{port_id: 0, mod: BusChannel, channel: g0},
          %{port_id: 1, mod: BusChannel, channel: g1}
        ],
        tun: {:fake, tun}
      )

    :ok = FluxChannel.Monitor.subscribe(b)
    :ok = FluxChannel.Monitor.subscribe(c)
    Process.sleep(30)

    inputs = for i <- v["inputs"] || [], do: {:c, frame(i["frame_hex"])}
    outs = for o <- v["outputs"] || [], do: frame(o["frame_hex"])

    # what B and C sent: A's frames carrying one of those were forwarded
    sent_by_others =
      for {_, f} <- inputs, into: MapSet.new(), do: ip_id(f)

    sent_by_others =
      Enum.reduce(outs, sent_by_others, fn f, acc ->
        if origin(f) in ["B", "C"], do: MapSet.put(acc, ip_id(f)), else: acc
      end)

    # host datagrams to inject: the host's frames, fragments put back together
    host =
      outs
      |> Enum.filter(&(origin(&1) == "A" and from_host?(&1) and ip_id(&1) not in sent_by_others))
      |> Enum.group_by(&ip_of(&1).id)
      |> Enum.map(fn {_id, [f | _] = fs} -> {f, reassemble(fs)} end)
      |> Map.new()

    steps =
      inputs ++
        for f <- outs,
            o = origin(f),
            o == "B" or (o == "A" and Map.has_key?(host, f)),
            do: if(o == "B", do: {:b, f}, else: {:host, host[f]})

    for {who, x} <- steps do
      case who do
        :c -> BusChannel.send_frame(c, Frame.encode(x))
        :b -> BusChannel.send_frame(b, Frame.encode(x))
        :host -> send(gw, {:from_tun, x})
      end

      Process.sleep(40)
    end

    case later(v["state"] || %{}) do
      {secs, r} ->
        # time passes (the queue ages on the next pass), then the route appears
        :atomics.put(offset, 1, round(secs * 1000))
        Process.sleep(150)
        {:ok, _} = Gateway.put_route(gw, r)

      nil ->
        :ok
    end

    Process.sleep(150)
    got = collect([])
    # compared per destination: the lab's two links were recorded separately
    want = for f <- outs, origin(f) == "A", do: key(f)
    {Enum.group_by(want, &elem(&1, 0)), Enum.group_by(got, &elem(&1, 0))}
  end

  defp ip_id(f) do
    case ip_of(f) do
      nil -> nil
      h -> {h.src, h.id}
    end
  end

  defp reassemble([single]), do: single.info

  defp reassemble(frags) do
    parts =
      frags
      |> Enum.map(fn f ->
        {:ok, h, p} = Packet.parse(f.info)
        {h, p}
      end)
      |> Enum.sort_by(fn {h, _} -> h.offset end)

    {h0, _} = hd(parts)
    data = Enum.map_join(parts, fn {_, p} -> p end)
    h = %{h0 | tos: h0.tos}
    Packet.build_header(h, Packet.options(h0), 20 + byte_size(data), h0.df, false, 0) <> data
  end

  defp collect(acc) do
    receive do
      {:ax25_monitor, %Frame{src: %Address{call: "N0IPA"}} = f} -> collect([key(f) | acc])
      {:ax25_monitor, _} -> collect(acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "the measured IP vectors replay through the gateway", %{doc: doc} do
    results =
      for v <- doc["vectors"] do
        id = v["id"]

        cond do
          why = @deviations[id] ->
            {:deviation, id, why}

          why = not_replayed(v) ->
            {:skip, id, why}

          true ->
            {want, got} = replay(v)
            if want == got, do: {:pass, id, nil}, else: {:fail, id, {want, got}}
        end
      end

    by = Enum.group_by(results, &elem(&1, 0))

    IO.puts(
      "\nIP vectors: #{length(by[:pass] || [])} pass, #{length(by[:deviation] || [])} deviations, #{length(by[:skip] || [])} not replayed, #{length(by[:fail] || [])} fail"
    )

    for {:skip, id, why} <- by[:skip] || [], do: IO.puts("  not replayed #{id}: #{why}")

    fails =
      for {:fail, id, {want, got}} <- by[:fail] || [] do
        "#{id}\n    want #{inspect(Map.new(want, fn {k, l} -> {k, Enum.map(l, &summ/1)} end))}\n    got  #{inspect(Map.new(got, fn {k, l} -> {k, Enum.map(l, &summ/1)} end))}"
      end

    assert fails == [], Enum.join(fails, "\n")
  end

  defp summ({dest, pid, info}),
    do:
      {dest, pid, byte_size(info),
       Base.encode16(binary_part(info, 0, min(28, byte_size(info))), case: :lower)}
end
