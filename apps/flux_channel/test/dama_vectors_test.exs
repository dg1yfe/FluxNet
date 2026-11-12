defmodule FluxChannel.DamaVectorsTest do
  @moduledoc """
  The DAMA vectors measured on the original (`test/vectors/dama-vectors.json`,
  both builds) replayed against FluxNet on a simulated clock: the test
  drives the DAMA scheduler's 100 ms tick itself (`tick: :external`) and
  lets every process settle before the next one, so the result does not
  depend on the OS timer resolution or load.

  FluxNet plays the original (calls N0FLX-1 / N0FLX-2 on a bus port with the
  vector's port mode); this test plays the scripted station:
    * its own commands and its unasked responses go out at their recorded
      times (N(R)/N(S) from its own state);
    * it answers FluxNet's SABM and DISC with UA, and each command with P
      with its next recorded answer (RR or RNR, marked as recorded) after
      the recorded delay; with none left it stays silent;
    * the application actions (connect, send, disconnect, UI, mode) run at
      their recorded times.
  Every frame the original sent up to the vector's horizon must come from
  FluxNet in the same order with the same shape (addresses, type,
  command/response, P/F, N(S), the DAMA mark, info length) within
  #{0.4} s of its recorded time, and FluxNet must send nothing else.
  Deviations are listed with their reason.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{BusChannel, SharedBus}
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  @vectors Path.expand("../../../test/vectors/dama-vectors.json", __DIR__)
  @tol 0.4

  # Where FluxNet deviates, with the reason (docs/compatibility.md, FD-20).
  @deviations %{
    "S1" =>
      "a poll opening carries what FluxNet's link hands over within the 100 ms: the F and I-frames up to the window at once; the original, run in an emulator, got only 0-1 I-frames out per opening",
    "D3b" =>
      "the original left 3 queued lines waiting through two polls after the station's busy phase (seen once, cause unknown); FluxNet sends them at the next poll",
    "S2" =>
      "the disconnect of the second held link: the original sent DISC without P at the next opening, FluxNet drops it like the first (the measured usual case)"
  }

  # Compared up to here (s); later frames are no longer DAMA behaviour.
  @horizon %{
    # after leaving slave mode: the L2 recovery of a normal link (FluxNet
    # polls with RR P after its own T1, the original repeats the I-frame)
    "S3" => 12.0,
    "S4" => 12.0,
    # the original answered the run's last poll 1 s late (the end of the
    # capture), all others within 50 ms
    "S5" => 15.0
  }

  setup_all do
    prev = Application.get_env(:flux_core, :dama)
    Application.put_env(:flux_core, :dama, tick: :external)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:flux_core, :dama, prev),
        else: Application.delete_env(:flux_core, :dama)
    end)

    %{doc: @vectors |> File.read!() |> Jason.decode!()}
  end

  # ---- the recorded frames ----------------------------------------------------------
  defp frame(hex), do: hex |> Base.decode16!(case: :mixed) |> Frame.decode() |> elem(1)

  defp shape(%Frame{} = f) do
    {Address.to_string(f.src), Address.to_string(f.dest), f.type, f.command, f.pf,
     if(f.type == :i, do: f.ns), f.dama, if(f.type in [:i, :ui], do: byte_size(f.info))}
  end

  defp orig?(f), do: String.starts_with?(f["dir"], "orig")

  # ---- the run (simulated time: tick T is T x 100 ms) ------------------------------
  defp run(v) do
    {:ok, bus} = SharedBus.start_link()
    {:ok, g} = BusChannel.start_link(bus: bus, port_mode: port_mode(v))
    {:ok, p} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(g), BusChannel.ref(p))
    coord = FluxChannel.PortMode.dama(g)
    me = self()
    station = spawn_link(fn -> station_init(v, p, me) end)
    receive do: (:station_ready -> :ok)

    stop = tick_of(Enum.max([horizon(v) | Enum.map(v["actions"], & &1["t_rel"])]) + 1.5)
    acts = for a <- v["actions"], w = String.split(a["app"]), do: {tick_of(action_t(v, a, w)), w}
    base = [coord, g, p, bus, station]

    {links, _} =
      Enum.reduce(0..stop, {%{}, acts}, fn t, {links, acts} ->
        {due, acts} = Enum.split_with(acts, fn {at, _} -> at <= t end)
        links = Enum.reduce(due, links, fn {_, w}, links -> action(v, g, w, links) end)
        pids = base ++ Map.values(links)
        send(station, {:time, t})
        settle(pids)
        # the scheduler's tick first: what the station sends during tick t
        # arrives between ticks and is seen at the next one, as on air
        FluxChannel.Dama.tick(coord)
        settle(pids)

        send(station, {:vtick, t})
        settle(pids)
        {links, acts}
      end)

    send(station, {:done, self()})
    got = receive do: ({:station_log, log} -> log)

    if System.get_env("DAMA_DEBUG"),
      do: for({t, f} <- got, do: IO.puts("#{t} #{f.type} #{f.pf}"))

    for {_, l} <- links, Process.alive?(l), do: Process.unlink(l) && Process.exit(l, :kill)
    got
  end

  defp tick_of(t), do: round(t * 10)

  # Wait until none of these processes has anything left to do (twice in a row).
  defp settle(pids, calm \\ 0)
  defp settle(_pids, 2), do: :ok

  defp settle(pids, calm) do
    if Enum.all?(pids, &idle?/1) do
      :erlang.yield()
      settle(pids, calm + 1)
    else
      Process.sleep(0)
      settle(pids, 0)
    end
  end

  defp idle?(pid) do
    case Process.info(pid, [:message_queue_len, :status]) do
      nil -> true
      [message_queue_len: 0, status: :waiting] -> true
      _ -> false
    end
  end

  defp port_mode(v) do
    case Regex.run(~r/0x([0-9a-fA-F]{4})/, v["state"]["port"] || "") do
      [_, hex] -> String.to_integer(hex, 16)
      nil -> 0
    end
  end

  defp horizon(v), do: Map.get(@horizon, v["case"], 1.0e9) |> min(last_t(v))
  defp last_t(v), do: v["frames"] |> Enum.map(& &1["t_rel"]) |> Enum.max(fn -> 0 end)

  # The application side.
  defp action(v, g, words, links) do
    line = v["frames"] |> Enum.find(&(orig?(&1) and &1["decoded"]["type"] == "I"))
    line_len = if line, do: byte_size(frame(line["frame_hex"]).info), else: 8

    case words do
      ["conn", name, local, remote] ->
        {:ok, l} =
          Link.start_link(
            local: local,
            remote: remote,
            tx: &BusChannel.send_frame(g, &1),
            owner: spawn(fn -> Process.sleep(:infinity) end)
          )

        :ok = BusChannel.attach(g, local, remote, l)
        Link.connect(l)
        Map.put(links, name, l)

      ["send", name, n] ->
        for i <- 1..String.to_integer(n),
            do: Link.send_data(links[name], String.pad_trailing("line #{i}", line_len))

        links

      ["send", name, n, size] ->
        for _ <- 1..String.to_integer(n),
            do: Link.send_data(links[name], :binary.copy("x", String.to_integer(size)))

        links

      ["disc", name] ->
        Link.disconnect(links[name])
        links

      ["ui", from, to] ->
        ui = v["frames"] |> Enum.find(&(orig?(&1) and &1["decoded"]["type"] == "UI"))
        info = if ui, do: frame(ui["frame_hex"]).info, else: "hello"
        f = %Frame{Frame.ui(info, 0xF0) | src: Address.parse(from), dest: Address.parse(to)}
        BusChannel.send_frame(g, Frame.encode(f))
        links

      ["mode", _port, hex] ->
        FluxChannel.PortMode.put(g, String.to_integer(hex, 16))
        links

      _ ->
        links
    end
  end

  # A connect starts when the original's SABM went out (its own start-up
  # latency varies, 0.03-1.8 s, and is not what is compared).
  defp action_t(v, a, ["conn", _name, local, remote]) do
    sabm =
      Enum.find(v["frames"], fn f ->
        d = f["decoded"]
        orig?(f) and d["type"] == "SABM" and d["src"] == local and d["dest"] == remote
      end)

    if sabm, do: max(sabm["t_rel"] - 0.005, a["t_rel"]), else: a["t_rel"]
  end

  defp action_t(_v, a, _words), do: a["t_rel"]

  # ---- the station ----------------------------------------------------------------
  defp station_init(v, p, parent) do
    :ok = FluxChannel.Monitor.subscribe(p)
    stn = Enum.reject(v["frames"], &orig?/1)

    # its own commands and unasked responses go out at their ticks
    timed = for f <- stn, timed?(f), do: {tick_of(f["t_rel"]), f}

    # its answer to each of the original's polls (RR, RNR, I with P), in
    # order: the recorded RR/RNR with F before the next poll and its delay,
    # or nothing (it stayed silent)
    polls =
      v["frames"]
      |> Enum.with_index()
      |> Enum.filter(fn {f, _} ->
        d = f["decoded"]
        orig?(f) and d["cmd"] == "C" and d["pf"] == 1 and d["type"] in ["I", "RR", "RNR", "REJ"]
      end)

    answers =
      polls
      |> Enum.with_index()
      |> Enum.map(fn {{f, _i}, k} ->
        until =
          case Enum.at(polls, k + 1) do
            {next, _} -> next["t_rel"]
            nil -> 1.0e9
          end

        ans =
          Enum.find(stn, fn a ->
            answer?(a) and a["t_rel"] >= f["t_rel"] and a["t_rel"] < until and
              a["decoded"]["dest"] == f["decoded"]["src"]
          end)

        if ans, do: {frame(ans["frame_hex"]), max(ans["t_rel"] - f["t_rel"], 0.0)}, else: nil
      end)

    # the marks of its UA frames, in order
    uas = for f <- stn, f["decoded"]["type"] == "UA", do: f["decoded"]["dama_mark"]

    send(parent, :station_ready)

    station(%{
      p: p,
      t: 0,
      timed: timed,
      later: [],
      answers: answers,
      uas: uas,
      vr: %{},
      vs: %{},
      log: []
    })
  end

  # RR/RNR responses with F answer a poll; UA answers SABM/DISC (generated)
  defp answer?(f) do
    d = f["decoded"]
    d["cmd"] == "R" and d["pf"] == 1 and d["type"] in ["RR", "RNR"]
  end

  defp timed?(f) do
    d = f["decoded"]
    d["cmd"] == "C" or (d["cmd"] == "R" and d["pf"] == 0 and d["type"] in ["RR", "RNR"])
  end

  defp station(s) do
    receive do
      {:ax25_monitor_tx, _} ->
        station(s)

      {:ax25_monitor, %Frame{} = f} ->
        s = %{s | log: [{s.t / 10, f} | s.log]}
        station(react(s, f))

      {:time, t} ->
        station(%{s | t: t})

      {:vtick, t} ->
        s = %{s | t: t}
        {due, timed} = Enum.split_with(s.timed, fn {at, _} -> at <= t end)

        s =
          Enum.reduce(due, %{s | timed: timed}, fn {_, rec}, s ->
            send_timed(s, frame(rec["frame_hex"]))
          end)

        {now, later} = Enum.split_with(s.later, fn {at, _} -> at <= t end)
        for {_, a} <- now, do: answer(s, a)
        station(%{s | later: later})

      {:done, to} ->
        send(to, {:station_log, Enum.reverse(s.log)})
    end
  end

  defp key(%Frame{src: a, dest: b}), do: {Address.to_string(b), Address.to_string(a)}

  defp react(s, %Frame{} = f) do
    k = key(f)

    # its own view of the link: the I-frames it took
    s =
      case f do
        %Frame{type: :i, ns: ns} ->
          if ns == Map.get(s.vr, k, 0),
            do: put_in(s.vr[k], rem(ns + 1, 8)),
            else: s

        %Frame{type: :sabm} ->
          %{s | vr: Map.put(s.vr, k, 0), vs: Map.put(s.vs, k, 0)}

        _ ->
          s
      end

    cond do
      f.type in [:sabm, :disc] ->
        # a SABM or DISC is answered with UA at once, marked as recorded
        {mark, uas} =
          case s.uas do
            [m] -> {m, [m]}
            [m | rest] -> {m, rest}
            [] -> {false, []}
          end

        out(s, reply(%Frame{Frame.ua(f.pf) | dama: mark}, f))
        %{s | uas: uas}

      f.command and f.pf and f.type in [:i, :rr, :rnr, :rej] ->
        case s.answers do
          [{rec, delay} | rest] ->
            case tick_of(delay) do
              0 ->
                answer(s, {k, rec, f})
                %{s | answers: rest}

              d ->
                %{s | answers: rest, later: s.later ++ [{s.t + d, {k, rec, f}}]}
            end

          [nil | rest] ->
            %{s | answers: rest}

          [] ->
            s
        end

      true ->
        s
    end
  end

  # N(R) as the station's state is when it answers
  defp answer(s, {k, rec, f}), do: out(s, reply(Map.put(rec, :nr, Map.get(s.vr, k, 0)), f))

  defp reply(%Frame{} = r, %Frame{src: src, dest: dest}),
    do: %{r | src: dest, dest: src, digis: []}

  defp send_timed(s, %Frame{} = f) do
    k = {Address.to_string(f.src), Address.to_string(f.dest)}

    {f, s} =
      case f.type do
        :i ->
          vs = Map.get(s.vs, k, 0)
          {%{f | ns: vs, nr: Map.get(s.vr, k, 0)}, put_in(s.vs[k], rem(vs + 1, 8))}

        t when t in [:rr, :rnr, :rej] ->
          {%{f | nr: Map.get(s.vr, k, 0)}, s}

        _ ->
          {f, s}
      end

    out(s, f)
    s
  end

  defp out(s, %Frame{} = f), do: BusChannel.send_frame(s.p, Frame.encode(f))

  # ---- comparing ----------------------------------------------------------------------
  # Per link (source, destination): the same frames in the same order, each
  # as far from the one before as recorded (±@tol). Answers to the station's
  # own commands are compared with their recorded time (±@tol). The first
  # frame after an application action, and the first two polls after a
  # connect, depend on where the scheduler's pass happens to be (the builds
  # differ there): they need only come within 0.8 s of their recorded time.
  defp compare(v, got) do
    h = horizon(v)
    acts = Enum.map(v["actions"], &action_t(v, &1, String.split(&1["app"])))

    want =
      for f <- v["frames"],
          orig?(f),
          f["t_rel"] <= h + 1.0e-6,
          do: {f["t_rel"], shape(frame(f["frame_hex"]))}

    got = for {t, f} <- got, do: {t, shape(f)}
    group = fn list -> Enum.group_by(list, fn {_, sh} -> {elem(sh, 0), elem(sh, 1)} end) end
    gw = group.(want)
    gg = group.(got)

    Enum.reduce_while(Map.keys(gw) ++ Map.keys(gg), :ok, fn k, :ok ->
      case match(Map.get(gw, k, []), Map.get(gg, k, []), nil, acts, h) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp match([], rest, _prev, _acts, h) do
    case Enum.filter(rest, fn {t, _} -> t <= h end) do
      [] -> :ok
      extra -> {:error, {:extra, Enum.take(extra, 3)}}
    end
  end

  defp match([{t, sh} | want], got, prev, acts, h) do
    case got do
      [{tg, ^sh} | rest] ->
        polls = if elem(sh, 2) == :sabm, do: 0, else: (prev && elem(prev, 3)) || 0
        polls = if elem(sh, 2) == :rr and elem(sh, 3), do: polls + 1, else: polls

        ok? =
          cond do
            # answers to the station's commands: when the station sent them
            elem(sh, 3) == false ->
              abs(tg - t) <= @tol

            # the first two polls of a link, the first frame after an action
            prev == nil or polls <= 2 or
                Enum.any?(acts, fn a -> a > elem(prev, 0) and a <= t end) ->
              abs(tg - t) <= 0.8

            true ->
              abs(tg - elem(prev, 1) - (t - elem(prev, 0))) <= @tol
          end

        if ok?,
          do: match(want, rest, {t, tg, sh, polls}, acts, h),
          else: {:error, {:timing, t, sh, :got, tg, :prev, prev}}

      [{tg, shg} | grest] ->
        # Right after an application action the original's and FluxNet's
        # passes need not fall on the same side of it: one empty poll (RR
        # with P) more on either side is the same behaviour.
        near = fn tt -> Enum.any?(acts, fn a -> abs(tt - a) <= 0.8 end) end
        empty_poll = fn x -> elem(x, 2) == :rr and elem(x, 3) and elem(x, 4) end

        cond do
          empty_poll.(sh) and near.(t) -> match(want, got, prev, acts, h)
          empty_poll.(shg) and near.(tg) -> match([{t, sh} | want], grest, prev, acts, h)
          true -> {:error, {:at, t, sh, :got, tg, shg}}
        end

      [] ->
        {:error, {:missing, t, sh}}
    end
  end

  # Two links to one neighbour (D5): which link a pass reaches first near an
  # application action is a matter of phase, so frame-by-frame order is not
  # comparable; the rates are. Per link, before the first send (both idle)
  # and while link A has data: the median poll interval, as recorded ±0.3 s.
  defp compare_rates(v, got) do
    first_send =
      v["actions"] |> Enum.find(&String.starts_with?(&1["app"], "send")) |> Map.get("t_rel")

    last_send =
      v["actions"]
      |> Enum.filter(&String.starts_with?(&1["app"], "send"))
      |> List.last()
      |> Map.get("t_rel")

    rec = for f <- v["frames"], orig?(f), do: {f["t_rel"], frame(f["frame_hex"])}

    polls = fn list, src, from, to ->
      for {t, f} <- list,
          f.command and f.pf and f.type in [:rr, :i],
          Address.to_string(f.src) == src,
          t >= from,
          t < to,
          do: t
    end

    median = fn ts ->
      gaps =
        ts |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end) |> Enum.sort()

      if gaps == [], do: nil, else: Enum.at(gaps, div(length(gaps), 2))
    end

    phases = [{"idle", 5.0, first_send}, {"A busy", first_send + 1.0, last_send + 3.0}]

    Enum.reduce_while(phases, :ok, fn {name, from, to}, :ok ->
      bad =
        for src <- ["N0FLX-1", "N0FLX-2"],
            r = median.(polls.(rec, src, from, to)),
            g = median.(polls.(got, src, from, to)),
            r == nil or g == nil or abs(r - g) > 0.3,
            do: {src, :recorded, r, :fluxnet, g}

      if bad == [], do: {:cont, :ok}, else: {:halt, {:error, {:rates, name, bad}}}
    end)
  end

  # ---- the test -----------------------------------------------------------------------
  @tag timeout: 600_000
  test "the measured DAMA vectors replay through FluxNet", %{doc: doc} do
    results =
      doc["vectors"]
      |> Enum.filter(&(System.get_env("DAMA_ONLY") in [nil, &1["id"]]))
      |> Task.async_stream(
        fn v ->
          cond do
            why = @deviations[v["case"]] ->
              {:deviation, v["id"], why}

            v["case"] == "setm" ->
              {setm(), v["id"], nil}

            true ->
              check = if v["case"] == "D5", do: &compare_rates/2, else: &compare/2

              case check.(v, run(v)) do
                :ok -> {:pass, v["id"], nil}
                {:error, e} -> {:fail, v["id"], e}
              end
          end
        end,
        timeout: 600_000,
        max_concurrency: 9,
        ordered: true
      )
      |> Enum.map(fn {:ok, r} -> r end)

    by = Enum.group_by(results, &elem(&1, 0))

    IO.puts(
      "\nDAMA vectors: #{length(by[:pass] || [])} pass, #{length(by[:deviation] || [])} deviations, #{length(by[:fail] || [])} fail"
    )

    for {:deviation, id, why} <- by[:deviation] || [], do: IO.puts("  deviation #{id}: #{why}")
    fails = for {:fail, id, e} <- by[:fail] || [], do: "#{id}: #{inspect(e)}"
    assert fails == [], Enum.join(fails, "\n")
  end

  # The master mode set at run time (the vector has no frames): the port
  # turns master and marks.
  defp setm do
    {:ok, bus} = SharedBus.start_link()
    {:ok, g} = BusChannel.start_link(bus: bus)
    {:ok, p} = BusChannel.start_link(bus: bus)
    :ok = SharedBus.link(bus, BusChannel.ref(g), BusChannel.ref(p))
    :ok = FluxChannel.Monitor.subscribe(p)
    FluxChannel.PortMode.put(g, 0x0400)
    ui = %Frame{Frame.ui("x", 0xF0) | src: Address.parse("N0FLX-1"), dest: Address.parse("CQ")}
    BusChannel.send_frame(g, Frame.encode(ui))
    # a pass with nobody to poll lets the UI frame go
    for _ <- 1..10, do: FluxChannel.Dama.tick(FluxChannel.PortMode.dama(g))

    receive do
      {:ax25_monitor, %Frame{dama: true}} -> :pass
    after
      1_000 -> :fail
    end
  end
end
