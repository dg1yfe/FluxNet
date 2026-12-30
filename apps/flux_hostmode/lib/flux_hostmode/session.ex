defmodule FluxHostmode.Session do
  @moduledoc """
  One WA8DED host-mode session on a FluxNet port: a TCP or pty client talks
  to it as to a TNC (`JHOST1`). Every session starts in terminal mode with an
  empty parser. In host mode each host frame gets exactly one response, and
  nothing is sent unasked.

  Host channels 1..n are AX.25 links on the port (`FluxCore.L2.Link`);
  channel 0 is unproto (UI), the monitor and channel-0 status. `QRES` resets
  this session only: its links are disconnected, its settings restored, and it
  returns to terminal mode.

  Received data waits until the client fetches it with `G`. A channel's link
  counts the I-frames not fetched and goes busy (RNR) at the `:hostmode` limit
  of `FluxCore.L2.BusyLimits` until the client has caught up.

  Options: `:out` (a 1-arity fun that writes bytes to the client), `:port_id`,
  `:mod` + `:channel` (the port's transport), `:mycall` (the default own
  call), `:channels` (n, default 10), `:link_opts`, `:version`.
  """
  use GenServer
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.{BusyLimits, Link}
  alias FluxHostmode.{Monitor, Protocol}

  @esc 0x1B
  @mon_max 1000
  @canned %{
    "T" => {30, 0..64},
    "P" => {32, 0..255},
    "W" => {10, 0..127},
    "X" => {1, 0..1},
    "Z" => {1, 0..1},
    "E" => {1, 0..1},
    "A" => {1, 0..1},
    "R" => {1, 0..1},
    "F" => {500, 1..65_535},
    "N" => {10, 0..127},
    "O" => {2, 1..7},
    "@D" => {0, 0..1},
    "@TA" => {0, 0..255},
    "@T2" => {200, 0..65_535},
    "@T3" => {18_000, 0..65_535},
    "@I" => {60, 0..65_535},
    "@V" => {0, 0..1},
    "@U" => {0, 0..1},
    "@F" => {0, 0..1},
    "@A1" => {0, 0..65_535},
    "@A2" => {0, 0..65_535},
    "@A3" => {0, 0..65_535}
  }

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Bytes from the client."
  def input(session, bytes), do: send(session, {:input, bytes})

  # ---- state ------------------------------------------------------------------
  @impl true
  def init(opts) do
    ch = Keyword.fetch!(opts, :channel)
    :ok = FluxChannel.Monitor.subscribe(ch)
    {:ok, fresh(opts)}
  end

  defp fresh(opts) do
    n = Keyword.get(opts, :channels, 10)

    %{
      opts: opts,
      out: Keyword.fetch!(opts, :out),
      mod: Keyword.fetch!(opts, :mod),
      channel: Keyword.fetch!(opts, :channel),
      n: n,
      mode: :terminal,
      buf: <<>>,
      line: nil,
      shown: 0,
      own: Keyword.get(opts, :mycall),
      unproto: {Address.parse("CQ"), []},
      mon: %{kinds: MapSet.new(), calls_mode: nil, calls: []},
      mon_q: :queue.new(),
      mon_info: nil,
      st0: :queue.new(),
      chans: Map.new(1..n, &{&1, new_chan()}),
      links: %{},
      params: Map.new(@canned, fn {k, {d, _}} -> {k, d} end),
      y: n,
      k: 0,
      clock: %{date: "00/00/00", euro: false, secs: 0, at: now()},
      utext: {0, nil}
    }
  end

  defp new_chan,
    do: %{
      link: nil,
      remote: nil,
      path: [],
      own: nil,
      q: :queue.new(),
      backlog: 0,
      closing: false,
      incoming: false
    }

  defp now, do: System.monotonic_time(:millisecond)

  # ---- input --------------------------------------------------------------------
  @impl true
  def handle_info({:input, bytes}, s), do: {:noreply, feed(s, bytes)}

  def handle_info({:l2, link, event}, s), do: {:noreply, link_event(s, link, event)}

  def handle_info({:ax25_monitor, %Frame{} = f}, s),
    do: {:noreply, s |> incoming?(f) |> monitor(f)}

  def handle_info({:ax25_monitor_tx, %Frame{} = f}, s), do: {:noreply, monitor(s, f)}
  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s), do: drop_links(s)

  defp feed(s, <<>>), do: s
  defp feed(%{mode: :terminal} = s, <<b, rest::binary>>), do: s |> terminal(b) |> feed(rest)

  defp feed(%{mode: :host} = s, bytes) do
    case Protocol.take(s.buf <> bytes) do
      {:frame, ch, kind, payload, rest} ->
        {s, reply} = frame(%{s | buf: <<>>}, ch, kind, payload)
        s.out.(reply)
        feed(s, rest)

      :more ->
        %{s | buf: s.buf <> bytes}
    end
  end

  # ---- terminal mode ----------------------------------------------------------------
  # Terminal-mode line editing, as TF echoes it. `shown` counts the
  # characters on screen since the prompt (or line start) that ^X/^U erase,
  # each with BS SP BS. ^R echoes "." (observed with an empty line: TNT's
  # entry string ^Q ^X ^R ^X ESC "JHOST 1" CR gives "." BS SP BS "* JHOST 1"
  # CR LF; from a console run, not a committed capture. What ^R shows with
  # text on the line is not established).
  defp terminal(s, @esc), do: echo(%{s | line: "", shown: 0}, "* ")
  defp terminal(s, 0x0D), do: %{s | shown: 0} |> echo("\r\n") |> run_line()

  defp terminal(s, c) when c in [0x18, 0x15],
    do: echo(%{s | line: nil, shown: 0}, String.duplicate(<<8, 32, 8>>, s.shown))

  defp terminal(s, 0x12), do: echo(%{s | shown: s.shown + 1}, ".")
  defp terminal(s, c) when c in [0x11, 0x13, 0x0A], do: s

  defp terminal(s, c) do
    s = echo(%{s | shown: s.shown + 1}, <<c>>)
    if s.line, do: %{s | line: s.line <> <<c>>}, else: s
  end

  defp echo(s, text) do
    s.out.(text)
    s
  end

  defp run_line(%{line: nil} = s), do: s

  defp run_line(%{line: line} = s) do
    s = %{s | line: nil}
    cmd = line |> String.trim() |> String.upcase()

    cond do
      cmd == "" ->
        s

      cmd in ["JHOST1", "JHOST 1"] ->
        %{s | mode: :host, buf: <<>>}

      cmd in ["JHOST0", "JHOST 0", "JHOST"] ->
        s

      cmd == "V" ->
        echo(s, "* #{version(s)} *\r\n")

      String.starts_with?(cmd, "@") ->
        echo(s, "* INVALID EXTENDED COMMAND: #{String.at(cmd, 1)} *\a\r\n")

      true ->
        echo(s, "* INVALID COMMAND: #{String.first(cmd)} *\a\r\n")
    end
  end

  defp version(s), do: Keyword.get(s.opts, :version, "FluxNet host mode")

  # ---- host frames ----------------------------------------------------------------
  defp frame(s, 255, 1, payload) do
    case command_parts(payload) do
      {:ok, "G", ""} -> {s, extended_poll(s)}
      _ -> {s, err(255, "INVALID CHANNEL NUMBER")}
    end
  end

  defp frame(s, ch, _kind, _payload) when ch > s.n, do: {s, err(ch, "INVALID CHANNEL NUMBER")}
  defp frame(s, ch, 0, data), do: data(s, ch, data)

  defp frame(s, ch, _kind, payload) do
    case command_parts(payload) do
      {:ok, cmd, args} -> command(s, ch, cmd, args)
      {:error, c} -> {s, err(ch, "INVALID COMMAND: " <> Protocol.show(c))}
      {:ext_error, c} -> {s, err(ch, "INVALID EXTENDED COMMAND: " <> Protocol.show(c))}
    end
  end

  defp err(ch, text), do: Protocol.text(ch, 2, text)
  defp info(ch, text), do: Protocol.text(ch, 1, text)

  # Leading spaces skipped; the first letter, case-insensitive, must be @..Z.
  defp command_parts(payload) do
    case String.trim_leading(payload, " ") do
      <<c, rest::binary>> when c in ?a..?z -> letter(c - 32, rest)
      <<c, rest::binary>> when c in ?@..?Z -> letter(c, rest)
      <<c, _::binary>> -> {:error, c}
      <<>> -> {:error, ?\s}
    end
  end

  defp letter(?@, <<c, rest::binary>>) do
    c = if c in ?a..?z, do: c - 32, else: c

    case {c, rest} do
      {?T, <<d, r::binary>>} when d in [?A, ?a, ?2, ?3] ->
        {:ok, "@T" <> String.upcase(<<d>>), String.trim(r)}

      {?A, <<d, r::binary>>} when d in ?1..?3 ->
        {:ok, "@A" <> <<d>>, String.trim(r)}

      {c, r} when c in [?B, ?D, ?I, ?V, ?U, ?F, ?S] ->
        {:ok, "@" <> <<c>>, String.trim(r)}

      {c, _} ->
        {:ext_error, c}
    end
  end

  defp letter(?@, <<>>), do: {:ext_error, ?\s}

  defp letter(?J, rest) do
    case String.upcase(rest) do
      "HOST" <> arg -> {:ok, "JHOST", String.trim(arg)}
      _ -> {:error, ?J}
    end
  end

  defp letter(?Q, rest) do
    if String.upcase(String.trim(rest)) == "RES", do: {:ok, "QRES", ""}, else: {:error, ?Q}
  end

  defp letter(c, rest), do: {:ok, <<c>>, String.trim(rest)}

  # ---- data ---------------------------------------------------------------------
  defp data(s, 255, _), do: {s, err(255, "INVALID CHANNEL NUMBER")}

  defp data(s, 0, data) do
    case s.own do
      nil ->
        {s, err(0, "NO SOURCE CALLSIGN")}

      own ->
        {dest, digis} = s.unproto
        f = %Frame{Frame.ui(data, 0xF0) | dest: dest, src: Address.parse(own), digis: digis}
        s.mod.send_frame(s.channel, Frame.encode(f))
        {s, Protocol.ok(0)}
    end
  end

  defp data(s, ch, data) do
    case s.chans[ch] do
      %{link: link, remote: r} when link != nil and r != nil -> Link.send_data(link, data)
      _ -> :ok
    end

    {s, Protocol.ok(ch)}
  end

  # ---- commands -----------------------------------------------------------------
  defp command(s, ch, "G", arg), do: poll(s, ch, arg)
  defp command(s, ch, "L", _), do: {s, info(ch, status_line(s, ch))}
  defp command(s, ch, "C", arg), do: connect(s, ch, arg)
  defp command(s, ch, "D", _), do: disconnect(s, ch)
  defp command(s, ch, "I", arg), do: own_call(s, ch, arg)
  defp command(s, ch, "M", arg), do: monitor_cmd(s, ch, arg)
  defp command(s, ch, "Y", arg), do: y_cmd(s, ch, arg)
  defp command(s, ch, "K", arg), do: k_cmd(s, ch, arg)
  defp command(s, ch, "U", arg), do: u_cmd(s, ch, arg)
  defp command(s, ch, "V", _), do: {s, info(ch, version(s))}
  defp command(s, ch, "B", ""), do: {s, info(ch, "1")}
  defp command(s, ch, "@B", ""), do: {s, info(ch, "1000")}
  defp command(s, 0, "@S", _), do: {s, err(0, "INVALID EXTENDED COMMAND: S")}
  defp command(s, ch, "@S", _), do: {s, info(ch, Integer.to_string(link_state(s, ch)))}

  defp command(s, ch, "JHOST", arg) do
    case arg do
      "" -> {s, info(ch, "1")}
      "1" -> {s, Protocol.ok(ch)}
      "0" -> {%{s | mode: :terminal, buf: <<>>, line: nil}, Protocol.ok(ch)}
      v -> {s, err(ch, "INVALID VALUE: " <> v)}
    end
  end

  # QRES: this session only, back to its defaults and terminal mode
  defp command(s, ch, "QRES", _) do
    drop_links(s)
    {fresh(s.opts), Protocol.ok(ch)}
  end

  defp command(s, ch, key, arg) do
    case @canned[key] do
      nil ->
        {s, err(ch, "INVALID COMMAND: " <> String.first(key))}

      {_d, range} ->
        case {arg, Integer.parse(arg)} do
          {"", _} ->
            {s, info(ch, Integer.to_string(s.params[key]))}

          {_, {v, ""}} ->
            if v in range,
              do: {put_in(s.params[key], v), Protocol.ok(ch)},
              else: {s, err(ch, "INVALID VALUE: #{v}")}

          _ ->
            {s, err(ch, "INVALID VALUE: " <> arg)}
        end
    end
  end

  # ---- G / L / extended poll -------------------------------------------------------
  defp poll_kind(""), do: {:ok, :any}
  defp poll_kind("0"), do: {:ok, :info}
  defp poll_kind("1"), do: {:ok, :status}
  defp poll_kind(v), do: {:error, v}

  defp poll(s, ch, arg) do
    case poll_kind(arg) do
      {:error, v} -> {s, err(ch, "INVALID VALUE: " <> v)}
      {:ok, kind} when ch == 0 -> poll0(s, kind)
      {:ok, kind} -> poll_chan(s, ch, kind)
    end
  end

  defp poll0(%{mon_info: info} = s, kind) when info != nil and kind != :status,
    do: {%{s | mon_info: nil}, mon_info(info)}

  defp poll0(s, kind) do
    with false <- kind == :info,
         {{:value, text}, q} <- :queue.out(s.st0) do
      {%{s | st0: q}, Protocol.text(0, 3, text)}
    else
      _ -> poll_monitor(s, kind)
    end
  end

  defp poll_monitor(s, :status), do: {s, Protocol.ok(0)}

  defp poll_monitor(s, _kind) do
    case :queue.out(s.mon_q) do
      {{:value, f}, q} ->
        s = %{s | mon_q: q}
        code = Monitor.code(f)
        header = Monitor.header(f, if(s.k == 2, do: stamp(s)))
        s = if code == 5, do: %{s | mon_info: f.info}, else: s
        {s, Protocol.text(0, code, header)}

      {:empty, _} ->
        {s, Protocol.ok(0)}
    end
  end

  defp mon_info(info) when byte_size(info) > 256, do: Protocol.bin(0, 6, "[frame too long]")
  defp mon_info(info), do: Protocol.bin(0, 6, info)

  defp poll_chan(s, ch, kind) do
    c = s.chans[ch]
    items = :queue.to_list(c.q)

    i =
      Enum.find_index(items, fn
        {:status, _} -> kind != :info
        {:data, _, _} -> kind != :status
      end)

    case i do
      nil ->
        {s, Protocol.ok(ch)}

      i ->
        {item, rest} = List.pop_at(items, i)
        s = put_in(s.chans[ch].q, :queue.from_list(rest))

        case item do
          {:status, text} ->
            {s, Protocol.text(ch, 3, text)}

          # fetched: the link that delivered it may count it off
          {:data, d, from} ->
            if from, do: Link.took(from)
            {s, Protocol.bin(ch, 7, d)}
        end
    end
  end

  defp extended_poll(s) do
    zero = if pending0?(s), do: <<1>>, else: <<>>
    chans = for n <- 1..s.n, not :queue.is_empty(s.chans[n].q), into: <<>>, do: <<n + 1>>
    Protocol.text(255, 1, zero <> chans)
  end

  defp pending0?(s),
    do: s.mon_info != nil or not :queue.is_empty(s.st0) or not :queue.is_empty(s.mon_q)

  defp status_line(s, 0) do
    mon = :queue.len(s.mon_q) + if(s.mon_info, do: 1, else: 0)
    "#{:queue.len(s.st0)} #{mon}"
  end

  defp status_line(s, ch) do
    c = s.chans[ch]
    items = :queue.to_list(c.q)
    st = Enum.count(items, &match?({:status, _}, &1))
    rx = length(items) - st
    retries = if c.link, do: retries(c.link), else: 0
    "#{st} #{rx} #{min(c.backlog, 40)} 0 #{min(retries, 100)} #{link_state(s, ch)}"
  end

  defp retries(link) do
    {r, _} = Link.stats(link)
    r
  catch
    :exit, _ -> 0
  end

  # The L2 state number (§4.3): 0 disconnected, 1 link setup, 3 disconnect
  # request, 4 information transfer, 6 waiting ack, 8 remote busy.
  defp link_state(s, ch) do
    case s.chans[ch].link do
      nil ->
        0

      link ->
        try do
          case Link.state(link) do
            :awaiting_connection -> 1
            :awaiting_release -> 3
            :timer_recovery -> 6
            :connected -> 4
            _ -> 0
          end
        catch
          :exit, _ -> 0
        end
    end
  end

  # ---- C / D / I ------------------------------------------------------------------
  defp connect(s, 0, ""), do: {s, info(0, path_text(s.unproto))}

  defp connect(s, 0, arg) do
    case parse_path(arg) do
      {:ok, dest, digis} -> {%{s | unproto: {dest, digis}}, Protocol.ok(0)}
      :error -> {s, err(0, "INVALID CALLSIGN")}
    end
  end

  defp connect(s, ch, "") do
    case s.chans[ch] do
      %{link: l, remote: r, path: p} when l != nil -> {s, info(ch, path_text({r, p}))}
      _ -> {s, info(ch, "CHANNEL NOT CONNECTED")}
    end
  end

  defp connect(s, ch, arg) do
    c = s.chans[ch]
    own = c.own || s.own

    with {:ok, dest, digis} <- parse_path(arg),
         :ok <- if(c.link, do: {:error, "CHANNEL ALREADY CONNECTED"}, else: :ok),
         :ok <- if(own, do: :ok, else: {:error, "NO SOURCE CALLSIGN"}),
         :ok <-
           if(station_busy?(s, dest, own), do: {:error, "STATION ALREADY CONNECTED"}, else: :ok) do
      {s, link} = open_link(s, ch, own, dest, digis)
      Link.connect(link)
      {s, Protocol.ok(ch)}
    else
      :error -> {s, err(ch, "INVALID CALLSIGN")}
      {:error, text} -> {s, err(ch, text)}
    end
  end

  defp station_busy?(s, dest, own) do
    Enum.any?(s.chans, fn {_n, c} ->
      c.link != nil and c.remote != nil and Address.same?(c.remote, dest) and
        (c.own || s.own) == own
    end)
  end

  defp disconnect(s, 0), do: {s, err(0, "INVALID COMMAND: D")}

  defp disconnect(s, ch) do
    case s.chans[ch] do
      %{link: nil} ->
        {s, info(ch, "CHANNEL NOT CONNECTED")}

      %{link: link, closing: true} ->
        Link.abort(link)
        {s, Protocol.ok(ch)}

      %{link: link} ->
        Link.disconnect(link)
        {put_in(s.chans[ch].closing, true), Protocol.ok(ch)}
    end
  end

  defp own_call(s, 0, ""), do: {s, info(0, s.own || "")}
  defp own_call(s, ch, ""), do: {s, info(ch, s.chans[ch].own || s.own || "")}

  defp own_call(s, ch, arg) do
    cond do
      not valid_call?(arg) -> {s, err(ch, "INVALID CALLSIGN")}
      ch == 0 -> {%{s | own: String.upcase(arg)}, Protocol.ok(0)}
      s.chans[ch].link != nil -> {s, err(ch, "NOT WHILE CONNECTED")}
      true -> {put_in(s.chans[ch].own, String.upcase(arg)), Protocol.ok(ch)}
    end
  end

  # A callsign: 1-6 characters, optionally -0..15.
  defp valid_call?(text) do
    case String.split(text, "-") do
      [c] -> byte_size(c) in 1..6
      [c, ssid] -> byte_size(c) in 1..6 and match?({n, ""} when n in 0..15, Integer.parse(ssid))
      _ -> false
    end
  end

  # "CALL [via|v] D1 D2" (commas allowed between digipeaters)
  defp parse_path(text) do
    case text |> String.replace(",", " ") |> String.split() do
      [call | rest] ->
        digis =
          case rest do
            [v | ds] -> if String.upcase(v) in ["VIA", "V"], do: ds, else: rest
            [] -> []
          end

        if valid_call?(call) and Enum.all?(digis, &valid_call?/1) do
          {:ok, Address.parse(String.upcase(call)),
           Enum.map(digis, &Address.parse(String.upcase(&1)))}
        else
          :error
        end

      [] ->
        :error
    end
  end

  defp path_text({dest, []}), do: Monitor.call(dest)

  defp path_text({dest, digis}),
    do: Monitor.call(dest) <> " via " <> Enum.map_join(digis, " ", &Monitor.call/1)

  # ---- M / Y / K / U ----------------------------------------------------------------
  defp monitor_cmd(s, ch, ""), do: {s, info(ch, monitor_text(s.mon))}

  defp monitor_cmd(s, ch, arg) do
    {letters, calls} =
      case String.split(arg, ~r/\s*([+-])\s*/, parts: 2, include_captures: true) do
        [l, sign, calls] -> {l, {sign, String.split(String.upcase(calls))}}
        [l] -> {l, nil}
      end

    letters = letters |> String.upcase() |> String.replace(" ", "")

    kinds =
      Enum.reduce_while(String.graphemes(letters), {:ok, MapSet.new(), false}, fn
        "I", {:ok, k, c} -> {:cont, {:ok, MapSet.put(k, :i), c}}
        "U", {:ok, k, c} -> {:cont, {:ok, MapSet.put(k, :u), c}}
        "S", {:ok, k, c} -> {:cont, {:ok, MapSet.put(k, :s), c}}
        "C", {:ok, k, _} -> {:cont, {:ok, k, true}}
        "N", {:ok, _, _} -> {:cont, {:ok, MapSet.new(), false}}
        _, _ -> {:halt, :error}
      end)

    case kinds do
      {:ok, k, c} ->
        {mode, list} =
          case calls do
            {"+", l} -> {:+, l}
            {"-", l} -> {:-, l}
            nil -> {s.mon.calls_mode, s.mon.calls}
          end

        {%{s | mon: %{kinds: k, connects: c, calls_mode: mode, calls: list}}, Protocol.ok(ch)}

      :error ->
        {s, err(ch, "INVALID PARAMETER")}
    end
  end

  defp monitor_text(mon) do
    letters =
      [{:i, "I"}, {:u, "U"}, {:s, "S"}]
      |> Enum.filter(fn {k, _} -> MapSet.member?(mon.kinds, k) end)
      |> Enum.map_join(&elem(&1, 1))

    letters = letters <> if(Map.get(mon, :connects), do: "C", else: "")
    letters = if letters == "", do: "N", else: letters

    case mon do
      %{calls_mode: m, calls: [_ | _] = calls} when m != nil ->
        letters <> " #{m} " <> Enum.join(calls, " ")

      _ ->
        letters
    end
  end

  defp y_cmd(s, ch, "") do
    current = Enum.count(s.chans, fn {_, c} -> c.link != nil end)
    {s, info(ch, "#{s.y} (#{current})")}
  end

  defp y_cmd(s, ch, arg) do
    case Integer.parse(arg) do
      {v, ""} when v in 0..s.n//1 -> {%{s | y: v}, Protocol.ok(ch)}
      {v, ""} -> {s, err(ch, "INVALID VALUE: #{v}")}
      _ -> {s, err(ch, "INVALID VALUE: " <> arg)}
    end
  end

  defp k_cmd(s, ch, ""), do: {s, info(ch, "#{s.k} " <> stamp(s))}

  defp k_cmd(s, ch, arg) do
    cond do
      arg in ["0", "1", "2"] ->
        {%{s | k: String.to_integer(arg)}, Protocol.ok(ch)}

      Regex.match?(~r/^\d{1,2}:\d{2}:\d{2}$/, arg) ->
        [h, m, sec] = arg |> String.split(":") |> Enum.map(&String.to_integer/1)
        {%{s | clock: %{s.clock | secs: h * 3600 + m * 60 + sec, at: now()}}, Protocol.ok(ch)}

      Regex.match?(~r/^\d{1,2}\.\d{1,2}\.\d{2}$/, arg) ->
        {%{s | clock: %{s.clock | date: pad_date(arg, "."), euro: true}}, Protocol.ok(ch)}

      Regex.match?(~r/^\d{1,2}\/\d{1,2}\/\d{2}$/, arg) ->
        {%{s | clock: %{s.clock | date: pad_date(arg, "/"), euro: false}}, Protocol.ok(ch)}

      true ->
        {s, err(ch, "INVALID VALUE: " <> arg)}
    end
  end

  defp pad_date(text, sep),
    do: text |> String.split(sep) |> Enum.map_join(sep, &String.pad_leading(&1, 2, "0"))

  # "mm/dd/yy hh:mm:ss" (or the date as set); the clock runs from the last set.
  defp stamp(s) do
    t = rem(s.clock.secs + div(now() - s.clock.at, 1000), 86_400)
    hms = :io_lib.format("~2..0B:~2..0B:~2..0B", [div(t, 3600), rem(div(t, 60), 60), rem(t, 60)])
    "#{s.clock.date} #{hms}"
  end

  defp u_cmd(s, ch, "") do
    case s.utext do
      {m, nil} -> {s, info(ch, "#{m}")}
      {m, text} -> {s, info(ch, "#{m} #{text}")}
    end
  end

  defp u_cmd(s, ch, arg) do
    case String.split(arg, " ", parts: 2) do
      ["0" | _] ->
        {%{s | utext: {0, elem(s.utext, 1)}}, Protocol.ok(ch)}

      [m, text] when m in ["1", "2"] and byte_size(text) > 72 ->
        {s, err(ch, "MESSAGE TOO LONG")}

      [m, text] when m in ["1", "2"] ->
        {%{s | utext: {String.to_integer(m), text}}, Protocol.ok(ch)}

      [m] when m in ["1", "2"] ->
        if elem(s.utext, 1),
          do: {%{s | utext: {String.to_integer(m), elem(s.utext, 1)}}, Protocol.ok(ch)},
          else: {s, err(ch, "NO MESSAGE AVAILABLE")}

      [v | _] ->
        {s, err(ch, "INVALID VALUE: " <> v)}
    end
  end

  # ---- links ----------------------------------------------------------------------
  defp open_link(s, ch, own, dest, digis) do
    local = own
    remote = Address.to_string(dest)

    {:ok, link} =
      Link.start_link(
        [
          local: local,
          remote: remote,
          tx: fn bytes -> s.mod.send_frame(s.channel, bytes) end,
          owner: self(),
          path: Enum.map(digis, &Address.to_string/1),
          notify_tx: true,
          notify_reset: true,
          rx_hold: BusyLimits.limits(:hostmode),
          t1: s.params["F"] * 10,
          n2: max(s.params["N"], 1),
          # what F and N mean to a TNC: N tries F apart, however fast the link
          patience: s.params["F"] * 10 * max(s.params["N"], 1),
          connect_patience: s.params["F"] * 10 * max(s.params["N"], 1)
        ] ++ Keyword.get(s.opts, :link_opts, [])
      )

    :ok = FluxChannel.Rejoin.attach(s.mod, s.channel, local, remote, link)

    c = %{
      s.chans[ch]
      | link: link,
        remote: dest,
        path: digis,
        closing: false,
        own: s.chans[ch].own
    }

    s = %{s | chans: Map.put(s.chans, ch, c), links: Map.put(s.links, link, ch)}
    {s, link}
  end

  defp link_event(s, link, event) do
    case s.links[link] do
      nil -> s
      ch -> chan_event(s, ch, link, event)
    end
  end

  defp chan_event(s, ch, _link, :connected) do
    c = s.chans[ch]
    s = status(s, ch, "(#{ch}) CONNECTED to " <> path_text({c.remote, c.path}))

    case {c.incoming, s.utext} do
      {true, {m, text}} when m in [1, 2] and text != nil -> Link.send_data(c.link, text <> "\r")
      _ -> :ok
    end

    s
  end

  # The peer re-sent SABM on the link that is up (answered with UA).
  defp chan_event(s, ch, _link, :reset) do
    c = s.chans[ch]
    status(s, ch, "(#{ch}) LINK RESET fm " <> path_text({c.remote, c.path}))
  end

  defp chan_event(s, ch, link, {:data, info}), do: queue_data(s, ch, link, info)
  defp chan_event(s, ch, link, {:data, info, _pid}), do: queue_data(s, ch, link, info)

  defp chan_event(s, ch, _link, {:tx_status, backlog, _flags}),
    do: put_in(s.chans[ch].backlog, backlog)

  defp chan_event(s, ch, link, {:disconnected, reason}) do
    c = s.chans[ch]
    who = path_text({c.remote, c.path})

    text =
      case reason do
        :refused -> "(#{ch}) BUSY fm " <> who
        :timeout -> "(#{ch}) LINK FAILURE with " <> who
        _ -> "(#{ch}) DISCONNECTED fm " <> who
      end

    release(link)
    s = %{s | links: Map.delete(s.links, link)}
    s = put_in(s.chans[ch], %{new_chan() | q: c.q, own: c.own})
    status(s, ch, text)
  end

  defp chan_event(s, _ch, _link, _event), do: s

  # an I-frame in pieces of at most 256 bytes, the last one naming its link
  defp queue_data(s, ch, link, info) when byte_size(info) > 256 do
    <<chunk::binary-size(256), rest::binary>> = info
    s = update_in(s.chans[ch].q, &:queue.in({:data, chunk, nil}, &1))
    queue_data(s, ch, link, rest)
  end

  # nothing for `G` to hand out: taken at once, or it would count against the
  # link's receive limit for good
  defp queue_data(s, _ch, link, "") do
    Link.took(link)
    s
  end

  defp queue_data(s, ch, link, info),
    do: update_in(s.chans[ch].q, &:queue.in({:data, info, link}, &1))

  defp status(s, ch, text) do
    text = if s.k >= 1, do: text <> " - " <> stamp(s), else: text
    update_in(s.chans[ch].q, &:queue.in({:status, text}, &1))
  end

  defp status0(s, text) do
    text = if s.k >= 1, do: text <> " - " <> stamp(s), else: text
    %{s | st0: :queue.in(text, s.st0)}
  end

  defp release(link) do
    Process.unlink(link)
    Link.release(link)
  catch
    :exit, _ -> :ok
  end

  defp drop_links(s) do
    for {link, _} <- s.links do
      Link.disconnect(link)
      Process.unlink(link)
    end

    :ok
  end

  # An incoming SABM to our call: the lowest free channel takes it; with none
  # free (or Y reached), a channel-0 CONNECT REQUEST and a DM.
  defp incoming?(s, %Frame{type: :sabm, dest: dest, src: src, digis: digis} = f) do
    own = s.own

    cond do
      own == nil or not Address.same?(dest, Address.parse(own)) ->
        s

      not Enum.all?(digis, &Address.repeated?/1) ->
        s

      Enum.any?(s.chans, fn {_, c} ->
        c.link != nil and c.remote != nil and Address.same?(c.remote, src)
      end) ->
        s

      true ->
        accept(s, f)
    end
  end

  defp incoming?(s, _f), do: s

  defp accept(s, f) do
    back = f.digis |> Enum.reverse() |> Enum.map(&%{&1 | command: false, last: false})
    remote = %{f.src | command: false, last: false}
    active = Enum.count(s.chans, fn {_, c} -> c.link != nil end)
    free = Enum.find(1..s.n, &(s.chans[&1].link == nil))

    if free == nil or active >= s.y do
      dm = %Frame{Frame.dm(f.pf) | dest: remote, src: Address.parse(s.own), digis: back}
      s.mod.send_frame(s.channel, Frame.encode(dm))
      status0(s, "CONNECT REQUEST fm " <> path_text({remote, back}))
    else
      {s, link} = open_link(s, free, s.own, remote, back)
      s = put_in(s.chans[free].incoming, true)
      Link.deliver(link, Frame.encode(f))
      s
    end
  end

  # ---- monitor ---------------------------------------------------------------------
  defp monitor(s, f) do
    if Monitor.pass?(f, s.mon) do
      q = :queue.in(f, s.mon_q)
      q = if :queue.len(q) > @mon_max, do: :queue.drop(q), else: q
      %{s | mon_q: q}
    else
      s
    end
  end
end
