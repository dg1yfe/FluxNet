defmodule FluxNode.Session do
  @moduledoc """
  One connected user's node session — the FlexNet node's per-user command shell.

  It owns the inbound user link, greets with a banner + `=>` prompt, parses each
  received line via `FluxNode.Commands`, and answers. `CONNECT <call>` resolves
  the destination through the router and, if reachable, opens an outbound link and
  **relays** the two connections (data both ways) until either drops — then
  returns the user to the command prompt.

  Ten lines in a row that are no command (blank ones included) end the session,
  so that a machine on the other end cannot keep it going for ever.

  The onward link keeps the **user's** callsign, with the node's call as a passed
  digipeater (`USER > TARGET via NODE*`), so the target sees who is calling.

  Data one side has sent has been acknowledged to it. A user who leaves an
  onward connection therefore ends it only once the target has that data
  (`FluxChannel.Drain`), and a side that takes data slowly makes the other one
  wait (RNR): each link holds no more I-frames than `FluxCore.L2.BusyLimits`
  says for `:node`. Where nobody is left to receive it (the user has gone, or
  the session ends) nothing more is taken and it stays unacknowledged. A
  conversation listener too slow to keep up is removed.

  The session is transport-agnostic: the caller (the listener) supplies `:tx`
  (channel send) and `:attach` (wire a link into the channel's routing). It is
  created in response to an incoming SABM, which it feeds to the user link to
  bring it up.
  """
  # a finished session (BYE / disconnect) must not be restarted
  use GenServer, restart: :temporary

  # lines in a row that are no command before the session is ended
  @max_invalid 10
  # I-frames waiting for a conversation listener at which it is removed
  @convers_limit 64
  alias FluxChannel.{Claims, Drain, Rejoin}
  alias FluxCore.AX25.Address
  alias FluxCore.L2.{BusyLimits, Link, Relay}
  alias FluxCore.L3.Router
  alias FluxCore.{NodePath, Reach}
  alias FluxNode.{Commands, Convers, MHeard, Search}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @impl true
  def init(opts) do
    # so terminate/2 runs on a station stop and can close the links in order
    Process.flag(:trap_exit, true)
    node_call = Keyword.fetch!(opts, :node_call)
    remote = Keyword.fetch!(opts, :remote)
    tx = Keyword.fetch!(opts, :tx)
    attach = Keyword.fetch!(opts, :attach)
    link_opts = Keyword.get(opts, :link_opts, [])

    {:ok, user} =
      Link.start_link(
        [local: node_call, remote: remote, owner: self(), tx: tx, notify_tx: true] ++
          [rx_hold: BusyLimits.limits(:node)] ++
          port_link_opts(link_opts, Map.get(Keyword.get(opts, :ports, %{}), opts[:port_id]))
      )

    attach.(user, node_call, remote)
    if sabm = Keyword.get(opts, :sabm), do: Link.deliver(user, sabm)

    {:ok,
     %{
       user: user,
       out: nil,
       mode: :command,
       # lines in a row that were no command; whether the last one was
       strikes: 0,
       idle: 0,
       # data came in for the user since the last minute boundary
       received?: false,
       idle_minutes: Keyword.get(opts, :idle_minutes, 0),
       convers_monitor: if(opts[:reach] && opts[:reach].node, do: Process.monitor(Convers)),
       invalid?: false,
       dest: nil,
       node_call: node_call,
       incoming_path: Keyword.get(opts, :incoming_path, []),
       search_paths: Keyword.get(opts, :search_paths, []),
       remote: remote,
       tx: tx,
       attach: attach,
       port_id: Keyword.get(opts, :port_id, 0),
       ports: Keyword.get(opts, :ports, %{}),
       reach: Keyword.get(opts, :reach, %FluxCore.Reach{}),
       link_opts: link_opts,
       router: Keyword.fetch!(opts, :router),
       mheard: Keyword.get(opts, :mheard),
       users_fun: Keyword.get(opts, :users_fun, fn -> [] end),
       search_fun: Keyword.get(opts, :search_fun, fn d -> {:no_route, d} end),
       detach_fun: Keyword.get(opts, :detach_fun, fn -> :ok end),
       drain_ms: Keyword.get(opts, :drain_ms, Drain.default_ms()),
       # what the user's link delivered and the onward one still has, and back
       from_user: Relay.new(),
       from_out: Relay.new(),
       info: Keyword.get(opts, :node_info, %{})
     }}
  end

  @impl true
  def handle_info({:l2, user, {:data, _} = event}, %{user: user} = s),
    do: from_user(event, %{s | idle: 0})

  # what one link has got rid of the other one no longer holds
  def handle_info({:l2, link, {:tx_status, n, _}}, s) do
    if s.mode == :draining and link == s.out, do: Drain.status(link, n)

    cond do
      link == s.user -> {:noreply, %{s | from_out: Relay.settle(s.from_out, link)}}
      link == s.out -> {:noreply, %{s | from_user: Relay.settle(s.from_user, link)}}
      true -> {:noreply, s}
    end
  end

  def handle_info({:drain_check, link, last}, s) do
    Drain.check(link, last, s.drain_ms)
    {:noreply, s}
  end

  def handle_info({:l2, link, event}, s) do
    cond do
      link == s.user -> from_user(event, s)
      link == s.out -> from_out(event, s)
      true -> {:noreply, stray(link, event, s)}
    end
  end

  # an onward link that was given up: stop it once late frames are over
  def handle_info({:drop_link, link}, s) do
    if Process.alive?(link), do: Link.release(link)
    {:noreply, s}
  end

  # A delayed progress line belongs to one onward attempt. A later connect,
  # the answer to this attempt or session closing makes its timer stale.
  def handle_info(
        {:link_setup, link},
        %{out: link, mode: :connecting, reach: %Reach{node: node}} = s
      )
      when not is_nil(node) do
    if Link.state(link) == :awaiting_connection, do: send_line(s, "link setup...")
    {:noreply, s}
  catch
    :exit, _ -> {:noreply, s}
  end

  def handle_info({:found, call, via}, %{mode: :command} = s) do
    {:noreply, reply(s, Commands.find_result({:found, call, via}))}
  end

  def handle_info({:convers, bytes}, %{mode: mode} = s) when mode not in [:closing, :draining] do
    cond do
      backlog(s.user) < @convers_limit ->
        Link.send_data(s.user, bytes)
        {:noreply, s}

      mode == :convers ->
        :ok = Convers.drop()
        Link.drop_queued(s.user, 0xF0, "")
        send_line(s, "\r*** reception too slow, removed from convers\r=>")
        {:noreply, %{s | mode: :command}}

      true ->
        {:noreply, s}
    end
  end

  # A link can die without first reporting an AX.25 disconnect.
  def handle_info({:EXIT, user, _reason}, %{user: user} = s),
    do: from_user({:disconnected, :error}, s)

  def handle_info({:EXIT, out, _reason}, %{out: out} = s) when is_pid(out),
    do: from_out({:disconnected, :error}, s)

  # Restarting the conversation service loses its roster. End sessions that
  # belonged to that service so they can reconnect and register again.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{convers_monitor: ref} = s),
    do: {:stop, :normal, s}

  # User traffic clears the count without moving the next minute boundary. A
  # minute in which data arrived for the user from an onward connection, or ends
  # with data still on its way, is no idle one (other users' conversation text
  # does not count).
  def handle_info(:session_minute, %{idle_minutes: limit, mode: mode} = s)
      when limit > 0 and mode not in [:closing, :draining] do
    active? = s.received? or delivering?(s)
    idle = if active?, do: 0, else: s.idle + 1

    if idle >= limit do
      s = if s.out, do: stop_relay(s), else: s
      Link.send_data(s.user, "\r*** Timeout\r")
      Link.disconnect(s.user, :flush)
      {:noreply, %{s | mode: :closing}}
    else
      Process.send_after(self(), :session_minute, 60_000)
      {:noreply, %{s | idle: idle, received?: false}}
    end
  end

  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  # The session ends (BYE, the user's disconnect, or a station stop): DISC every
  # link that is still up and wait briefly for the UAs (a stopped station used to
  # leave its peers polling).
  def terminate(_reason, s) do
    Link.disconnect_all([s.user, s.out], 2_000)
    :ok
  end

  # ---- events from the user link ----------------------------------------------
  defp from_user(:connected, s) do
    if s.reach.node do
      Search.register(s)
      Convers.register(s.remote)
    end

    if s.idle_minutes > 0, do: Process.send_after(self(), :session_minute, 60_000)
    reply(s, "[FluxNet node #{s.node_call}]  type HELP\r")
    {:noreply, s}
  end

  # passed on: it counts until the onward link has it off its hands
  defp from_user({:data, line}, %{mode: :relaying, out: out} = s) when is_pid(out),
    do: {:noreply, %{s | from_user: Relay.hand_on(s.from_user, s.user, out, line)}}

  # the session ends while connected onward: nobody is left to receive it
  defp from_user({:data, _}, %{mode: :closing, out: out} = s) when is_pid(out),
    do: {:noreply, s}

  # anything else is taken as it is read
  defp from_user({:data, line}, s) do
    Link.took(s.user)
    read(line, s)
  end

  defp from_user({:disconnected, reason}, s) do
    if s.reach.node, do: Convers.leave(reason)

    cond do
      s.out && backlog(s.out) > 0 ->
        {:noreply, drain_out(s)}

      true ->
        if s.out, do: Link.disconnect(s.out)
        {:stop, :normal, s}
    end
  end

  defp from_user(_event, s), do: {:noreply, s}

  defp read(line, %{mode: :convers} = s), do: {:noreply, %{s | mode: Convers.input(line)}}

  defp read(line, %{mode: :command} = s) do
    s = dispatch(Commands.parse(line, not is_nil(s.reach.node)), %{s | invalid?: false})
    {:noreply, count_invalid(s)}
  end

  # typed while a connect is under way, or while the session ends: ignored
  defp read(_line, s), do: {:noreply, s}

  # Nobody will receive what either side sends from now on: neither is taken
  # from, and what is held stays held.
  defp stop_relay(s) do
    Link.set_busy(s.user, true)
    Link.set_busy(s.out, true)
    %{s | from_user: Relay.new(), from_out: Relay.new()}
  end

  # the onward side is gone and the user is back at the prompt: heard again
  defp drop_relayed(s),
    do: %{s | from_user: Relay.drop(s.from_user), from_out: Relay.drop(s.from_out)}

  # The user is gone, the target has not had everything yet: give the user's
  # call free for a new session and stay until the onward link has ended.
  defp drain_out(%{user: user} = s) do
    # forgotten, not taken: a target held back stays held back until its DISC
    s = %{s | from_user: Relay.new(), from_out: Relay.new()}
    s.detach_fun.()

    try do
      Link.release(user)
    catch
      :exit, _ -> :ok
    end

    Drain.start(s.out, s.drain_ms)
    %{s | user: nil, mode: :draining}
  end

  # ---- events from the outbound (relayed) link --------------------------------
  defp from_out(:connected, %{mode: :connecting} = s) do
    prefix = if s.reach.node, do: "\r", else: ""
    send_line(s, prefix <> "*** connected to #{s.dest}\r")
    {:noreply, %{s | mode: :relaying}}
  end

  defp from_out({:data, data}, %{mode: :relaying} = s) do
    held = Relay.hand_on(s.from_out, s.out, s.user, data)
    {:noreply, %{s | from_out: held, received?: true}}
  end

  # nobody left to pass it to; not taken, so that no more is asked for
  defp from_out({:data, _}, s), do: {:noreply, s}

  defp from_out({:disconnected, _reason}, %{mode: :draining} = s), do: {:stop, :normal, s}

  defp from_out({:disconnected, _reason}, %{mode: :closing} = s) do
    Claims.release(s.out)
    Process.send_after(self(), {:drop_link, s.out}, Claims.linger_ms())
    {:noreply, %{drop_relayed(s) | out: nil, dest: nil}}
  end

  defp from_out({:disconnected, reason}, s) do
    s = drop_relayed(s)
    if s.reach.node, do: Convers.mode(:command)
    Claims.release(s.out)
    Process.send_after(self(), {:drop_link, s.out}, Claims.linger_ms())

    case {not is_nil(s.reach.node), s.mode, reason} do
      {true, :connecting, :refused} ->
        send_line(s, "\r*** busy from #{s.dest}\r=>")

      {true, :connecting, :timeout} ->
        send_line(s, "\r*** failure with #{s.dest}\r=>")

      {true, :relaying, :remote} ->
        send_line(s, "\r*** reconnected to #{s.node_call}\r=>")

      _ ->
        reply(s, "*** disconnected from #{s.dest} (#{inspect(reason)})\r")
    end

    {:noreply, %{s | out: nil, dest: nil, mode: :command}}
  end

  defp from_out(_event, s), do: {:noreply, s}

  # a given-up onward link that the target connects again is closed again
  defp stray(link, :connected, s) do
    Link.disconnect(link)
    s
  end

  defp stray(link, {:data, _}, s) do
    Link.took(link)
    s
  end

  defp stray(_link, _event, s), do: s

  # ---- command dispatch -------------------------------------------------------
  defp dispatch(:convers, s) do
    Link.send_data(s.user, Convers.enter())
    %{s | mode: :convers}
  end

  defp dispatch(:info, s), do: reply(s, info_text(s))

  defp dispatch(:nodes, s),
    do: reply(s, Commands.nodes(Router.routes(s.router), s.reach.routes))

  defp dispatch(:users, s), do: reply(s, Commands.users(s.users_fun.()))
  defp dispatch(:mheard, s), do: reply(s, Commands.mheard(mheard_list(s)))
  defp dispatch(:help, s), do: reply(s, Commands.help(not is_nil(s.reach.node)))
  defp dispatch(:ignore, s), do: invalid(s, "")
  defp dispatch({:error, msg}, s), do: invalid(s, "*** #{msg}\r")

  defp dispatch(:bye, s) do
    send_line(s, "73!\r")
    Link.disconnect(s.user)
    s
  end

  defp dispatch({:find, target}, s) do
    case Commands.find_args(target) do
      {:ok, call} ->
        result = if s.reach.node, do: Search.find(call, s), else: s.search_fun.(call)
        if result == :sent, do: reply(s, ""), else: reply(s, Commands.find_result(result))

      {:error, msg} ->
        invalid(s, "*** #{msg}\r")
    end
  end

  defp dispatch({:connect, target}, s) do
    case Commands.connect_args(target) do
      {:ok, call, digis} -> connect(call, digis, s)
      {:error, msg} -> invalid(s, "*** #{msg}\r")
    end
  end

  # answer a line that was no command
  defp invalid(s, text), do: reply(%{s | invalid?: true}, text)

  defp count_invalid(%{invalid?: false} = s), do: %{s | strikes: 0}

  defp count_invalid(%{strikes: n} = s) when n + 1 < @max_invalid,
    do: %{s | strikes: n + 1}

  # say why, and disconnect once that has arrived; nothing more is read
  defp count_invalid(s) do
    send_line(s, "*** too many invalid commands, disconnecting\r")
    Link.disconnect(s.user, :flush)
    %{s | mode: :closing}
  end

  # Find the port and the digipeaters to `call`. With `via` given by the user,
  # the first of those digipeaters is what has to be found.
  defp connect(call, digis, %{reach: %Reach{node: node}} = s) when not is_nil(node) do
    case NodePath.connect(s.reach, s.port_id, s.remote, s.node_call, s.incoming_path, call, digis) do
      {:ok, port, path} when is_map_key(s.ports, port) ->
        onward(call, path, port, s)

      _ ->
        reply(s, "*** can't route to #{call}\r")
    end
  end

  defp connect(call, digis, s) do
    first = List.first(digis, call)

    case Reach.locate(s.reach, first) do
      {:ok, hit} ->
        via = Enum.reject(hit.via ++ digis, &(&1 == s.node_call))

        node = Address.mark_repeated(Address.parse(s.node_call))

        if length(via) > 7,
          do: reply(s, "*** too many digipeaters\r"),
          else: onward(call, [node | Enum.map(via, &Address.parse/1)], hit.port, s)

      :unknown ->
        reply(s, "*** no route to #{first}\r")
    end
  end

  # Replies must reach the last passed hop. Its SSID can differ from the
  # node address the user chose when opening the command session.
  defp onward(call, path, port_id, s) do
    %{mod: mod, channel: ch} = port = egress_port(s, port_id)
    node = path |> Enum.take_while(&Address.repeated?/1) |> List.last() |> Address.to_string()

    {:ok, out} =
      Link.start_link(
        [
          local: s.remote,
          remote: call,
          owner: self(),
          tx: fn b -> mod.send_frame(ch, b) end,
          path: path,
          own_digi: node
        ] ++
          [notify_tx: true, rx_hold: BusyLimits.limits(:node)] ++
          port_link_opts(s.link_opts, port)
      )

    claim =
      if s.reach.node,
        do: Claims.claim(out, s.remote, call, node, ch, path),
        else: Claims.claim(out, s.remote, call, node)

    case claim do
      :ok ->
        Rejoin.attach(mod, ch, s.remote, call, out)
        if s.reach.node, do: Convers.mode(:onward)
        Link.connect(out)

        if s.reach.node do
          Process.send_after(self(), {:link_setup, out}, 2000)
        else
          send_line(s, "*** trying #{call} ...\r")
        end

        %{s | out: out, dest: call, mode: :connecting}

      {:error, :taken} ->
        Link.release(out)
        reply(s, "*** can't connect twice: #{s.remote} is already connected to #{call}\r")
    end
  end

  # the port `id`, else (none named) the one this session came in on
  defp egress_port(s, id), do: Map.get(s.ports, id) || Map.fetch!(s.ports, s.port_id)

  # the egress port's own paclen (N1), not the inbound one's
  defp port_link_opts(opts, %{paclen: n}) when is_integer(n), do: Keyword.put(opts, :paclen, n)
  defp port_link_opts(opts, _port), do: opts

  # ---- helpers ----------------------------------------------------------------
  # I-frames queued or unacknowledged on a link (0 without one)
  defp backlog(nil), do: 0

  defp backlog(link) do
    case Link.queued(link) do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  defp delivering?(%{mode: :convers}), do: false
  defp delivering?(s), do: backlog(s.user) > 0 or backlog(s.out) > 0

  defp info_text(s) do
    i = s.info
    up = if i[:started_at], do: System.monotonic_time(:second) - i.started_at, else: 0
    Commands.info(i[:call] || s.node_call, i[:ssid_lo] || 0, i[:ssid_hi] || 0, up)
  end

  defp mheard_list(%{mheard: nil}), do: []
  defp mheard_list(%{mheard: mh}), do: MHeard.list(mh)

  defp send_line(s, text), do: Link.send_data(s.user, to_cr(text))

  # send `text` then the command prompt
  defp reply(s, text) do
    prompt = if s.reach.node, do: "=>", else: "=> "
    Link.send_data(s.user, to_cr(text) <> prompt)
    s
  end

  # Packet terminals end lines with CR (the original kernel's l2_puts maps \n to
  # \r too). Text built with LF (heredocs, e.g. HELP) ran together in Paxon
  # (seen in an x64 test). Only the node's own text: relayed data is untouched.
  defp to_cr(text), do: text |> String.replace("\r\n", "\r") |> String.replace("\n", "\r")
end
