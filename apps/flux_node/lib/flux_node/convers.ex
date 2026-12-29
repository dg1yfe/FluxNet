defmodule FluxNode.Convers do
  @moduledoc """
  Numbered conversations shared by the node's user sessions. The service owns
  membership order, private destinations and per-recipient output buffers.
  Sessions remain responsible for their existing AX.25 connections and receive
  raw output bytes as `{:convers, bytes}`.
  """
  use GenServer
  alias FluxCore.AX25.Address

  @flush_ms 2000
  @buffer_size 256
  @line_columns 69
  @max_formatted 285

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Register the calling node session, preserving its original session order."
  def register(remote), do: GenServer.call(__MODULE__, {:register, remote})

  @doc "Return the all-users listing and initial channel-selection prompt."
  def enter, do: GenServer.call(__MODULE__, :enter)

  @doc "Process one received information frame in conversation mode."
  def input(bytes) when is_binary(bytes), do: GenServer.call(__MODULE__, {:input, bytes})

  @doc "Mark a logged-in session as occupied by an onward connection or back in command mode."
  def mode(mode) when mode in [:onward, :command], do: GenServer.call(__MODULE__, {:mode, mode})

  @doc "Take the calling session out of its channel (too slow), back to command mode."
  def drop, do: GenServer.call(__MODULE__, :drop)

  @doc "Remove a session and announce its departure if it belonged to a channel."
  def leave(reason), do: GenServer.call(__MODULE__, {:leave, reason})

  @impl true
  def init(opts) do
    {:ok, %{users: %{}, order: [], flush_ms: Keyword.get(opts, :flush_ms, @flush_ms)}}
  end

  @impl true
  def handle_call({:register, remote}, {pid, _}, s) do
    if Map.has_key?(s.users, pid) do
      {:reply, :ok, s}
    else
      entry = %{
        address: Address.parse(remote),
        mode: :command,
        private: nil,
        buffer: <<>>,
        timer: nil,
        ref: Process.monitor(pid)
      }

      {:reply, :ok, %{s | users: Map.put(s.users, pid, entry), order: s.order ++ [pid]}}
    end
  end

  def handle_call(:enter, {pid, _}, s) do
    case s.users[pid] do
      nil ->
        {:reply, <<>>, s}

      entry ->
        s = flush(s, pid)

        s =
          put_in(s.users[pid], %{entry | mode: :choosing, private: nil, buffer: <<>>, timer: nil})

        {:reply, listing(s, :all) <> "channel? ", s}
    end
  end

  def handle_call({:mode, mode}, {pid, _}, s) do
    s =
      case s.users[pid] do
        nil ->
          s

        _ ->
          s = discard_buffer(s, pid)
          update_in(s.users[pid], &%{&1 | mode: mode, private: nil})
      end

    {:reply, :ok, s}
  end

  def handle_call({:input, bytes}, {pid, _}, s) do
    case s.users[pid] do
      %{mode: :choosing} ->
        {mode, s} = choose(s, pid, bytes)
        {:reply, mode, s}

      %{mode: {:channel, channel}} ->
        {mode, s} = channel_input(s, pid, channel, bytes)
        {:reply, mode, s}

      _ ->
        {:reply, :command, s}
    end
  end

  def handle_call(:drop, {pid, _}, s) do
    s =
      case s.users[pid] do
        %{mode: {:channel, channel}} -> notice(s, pid, channel, " *** Logoff\r")
        _ -> s
      end

    s =
      if s.users[pid] do
        s = discard_buffer(s, pid)
        update_in(s.users[pid], &%{&1 | mode: :command, private: nil})
      else
        s
      end

    {:reply, :ok, s}
  end

  def handle_call({:leave, reason}, {pid, _}, s), do: {:reply, :ok, remove_user(s, pid, reason)}

  @impl true
  def handle_info({:flush, pid, token}, s) do
    case s.users[pid] do
      %{timer: {_ref, ^token}} -> {:noreply, flush(s, pid)}
      _ -> {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, s) do
    case s.users[pid] do
      %{ref: ^ref} -> {:noreply, remove_user(s, pid, reason)}
      _ -> {:noreply, s}
    end
  end

  # Initial channel response is deliberately not a slash command parser. The
  # very first byte in the received frame determines whether selection proceeds.
  defp choose(s, pid, bytes) do
    case number(bytes) do
      ch when ch in 0..255 ->
        s = put_in(s.users[pid].mode, {:channel, ch})
        s = put_in(s.users[pid].private, nil)
        s = deliver(s, pid, "\r*** starting convers\r", true)
        {:convers, notice(s, pid, ch, " *** Logon\r")}

      _ ->
        s = put_in(s.users[pid].mode, :command)
        {:command, deliver(s, pid, "\r=>", true)}
    end
  end

  defp channel_input(s, pid, channel, <<?/, letter, args::binary>>) do
    args = skip_separators(args)

    case ascii_lower(letter) do
      ?q ->
        s = notice(s, pid, channel, " *** Logoff\r")
        s = update_in(s.users[pid], &%{&1 | mode: :command, private: nil})
        {:command, deliver(s, pid, "\r=>", true)}

      ?w ->
        filter = number(args) || :all
        {:convers, deliver(s, pid, listing(s, filter), true)}

      ?c ->
        {:convers, change_channel(s, pid, channel, number(args))}

      letter when letter in [?m, ?s] ->
        {target, body} = private_args(args)
        {:convers, send_private(s, pid, target, body)}

      ?t ->
        {target, _body} = private_args(args)
        s = put_in(s.users[pid].private, target)
        {:convers, status(s, pid, channel)}

      _ ->
        {:convers, deliver(s, pid, "\rinvalid command; exit: /q\r", true)}
    end
  end

  defp channel_input(s, pid, _channel, <<?/>>),
    do: {:convers, deliver(s, pid, "\rinvalid command; exit: /q\r", true)}

  defp channel_input(s, pid, channel, bytes) do
    s =
      case s.users[pid].private do
        nil -> send_public(s, pid, channel, bytes)
        target -> send_private(s, pid, target, bytes)
      end

    {:convers, s}
  end

  defp change_channel(s, pid, current, nil), do: status(s, pid, current)
  defp change_channel(s, pid, current, current), do: status(s, pid, current)

  defp change_channel(s, pid, current, next) when next in 0..255 do
    s = notice(s, pid, current, " *** switched to channel #{next}\r")
    s = put_in(s.users[pid].mode, {:channel, next})
    s = notice(s, pid, next, " *** Logon\r")
    status(s, pid, next)
  end

  defp change_channel(s, pid, current, _invalid), do: status(s, pid, current, "invalid channel\r")

  defp status(s, pid, channel, prefix \\ <<>>) do
    talking =
      case s.users[pid].private do
        nil -> <<>>
        target -> "talking to #{target.text}\r"
      end

    deliver(
      s,
      pid,
      prefix <> "convers channel #{channel}\r" <> listing(s, channel) <> talking,
      true
    )
  end

  defp listing(s, filter) do
    matches =
      for pid <- s.order,
          entry = s.users[pid],
          filter == :all or entry.mode == {:channel, filter},
          do: listing_entry(entry)

    case matches do
      [] ->
        "\r"

      _ ->
        "users:\r" <>
          (matches |> Enum.chunk_every(6) |> Enum.map_join("\r", &Enum.join/1)) <> "\r"
    end
  end

  defp listing_entry(entry) do
    channel =
      case entry.mode do
        {:channel, n} -> String.pad_leading(Integer.to_string(n), 3)
        _ -> "---"
      end

    channel <> ": " <> padded_call(entry) <> "  "
  end

  defp padded_call(entry), do: String.pad_trailing(entry.address.call, 6)

  defp public_prefix(s, pid), do: "<" <> padded_call(s.users[pid]) <> ">: "
  defp private_prefix(s, pid), do: "*" <> padded_call(s.users[pid]) <> "*: "

  defp send_public(s, pid, channel, bytes) do
    case format_text(bytes) do
      :too_long -> deliver(s, pid, "too long!\r", true)
      <<>> -> s
      text -> broadcast(s, pid, channel, public_prefix(s, pid) <> text)
    end
  end

  defp notice(s, pid, channel, text),
    do: broadcast(s, pid, channel, public_prefix(s, pid) <> text)

  defp broadcast(s, sender, channel, bytes) do
    Enum.reduce(s.order, s, fn pid, acc ->
      if pid != sender and acc.users[pid].mode == {:channel, channel},
        do: deliver(acc, pid, bytes, false),
        else: acc
    end)
  end

  defp private_args(args) do
    {target, body} = take_token(args, <<>>)
    {parse_target(target), skip_separators(body)}
  end

  defp parse_target(<<>>), do: nil

  defp parse_target(target) do
    explicit = :binary.match(target, "-") != :nomatch

    if Address.valid?(target) do
      address = Address.parse(target)
      %{address: address, explicit: explicit, text: Address.to_string(address)}
    else
      %{address: nil, explicit: explicit, text: target}
    end
  end

  defp send_private(s, _pid, nil, _body), do: s

  defp send_private(s, pid, target, body) do
    recipients = private_recipients(s, target)

    case {recipients, format_text(body)} do
      {[], _} ->
        deliver(s, pid, "*** #{target.text} not connected!\r", true)

      {_, :too_long} ->
        deliver(s, pid, "too long!\r", true)

      {_, <<>>} ->
        s

      {recipients, text} ->
        message = private_prefix(s, pid) <> text

        Enum.reduce(recipients, s, fn recipient, acc ->
          bytes =
            case acc.users[recipient].mode do
              :command when recipient != pid -> "\r" <> message <> "=>"
              {:channel, _} -> message
              _ -> "\r" <> message
            end

          deliver(acc, recipient, bytes, true)
        end)
    end
  end

  defp private_recipients(s, target) do
    matches =
      for pid <- s.order,
          entry = s.users[pid],
          matches_target?(entry.address, target),
          do: pid

    case Enum.find(matches, &match?({:channel, _}, s.users[&1].mode)) do
      nil -> matches
      first -> [first]
    end
  end

  defp matches_target?(_address, %{address: nil}), do: false

  defp matches_target?(address, %{address: target, explicit: explicit}) do
    address.call == target.call and (not explicit or address.ssid == target.ssid)
  end

  defp remove_user(s, pid, reason) do
    case s.users[pid] do
      nil ->
        s

      entry ->
        s =
          case entry.mode do
            {:channel, channel} ->
              notice(
                s,
                pid,
                channel,
                if(normal_departure?(reason), do: " *** Logoff\r", else: " *** Link failed\r")
              )

            _ ->
              s
          end

        Process.demonitor(entry.ref, [:flush])
        cancel_timer(entry.timer)
        %{s | users: Map.delete(s.users, pid), order: List.delete(s.order, pid)}
    end
  end

  defp normal_departure?(reason) when reason in [:normal, :shutdown, :local, :remote, :logoff],
    do: true

  defp normal_departure?({:shutdown, _}), do: true
  defp normal_departure?(_), do: false

  # Output buffers are per recipient. Reset the partial-buffer timer on each
  # append and use a token to ignore an already queued stale timer message.
  defp deliver(s, pid, bytes, immediate?) do
    entry = s.users[pid]
    buffer = entry.buffer <> bytes
    cancel_timer(entry.timer)

    if immediate? or byte_size(buffer) >= @buffer_size do
      send(pid, {:convers, buffer})
      put_in(s.users[pid], %{entry | buffer: <<>>, timer: nil})
    else
      token = make_ref()
      timer = Process.send_after(self(), {:flush, pid, token}, s.flush_ms)
      put_in(s.users[pid], %{entry | buffer: buffer, timer: {timer, token}})
    end
  end

  defp flush(s, pid) do
    entry = s.users[pid]
    if entry.buffer != <<>>, do: send(pid, {:convers, entry.buffer})
    discard_buffer(s, pid)
  end

  defp discard_buffer(s, pid) do
    entry = s.users[pid]
    cancel_timer(entry.timer)
    put_in(s.users[pid], %{entry | timer: nil, buffer: <<>>})
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer({timer, _token}), do: Process.cancel_timer(timer)

  # Numeric channel input is an unsigned 16-bit leading decimal field.
  defp number(<<d, rest::binary>>) when d in ?0..?9, do: number(rest, d - ?0)
  defp number(_), do: nil

  defp number(<<d, rest::binary>>, n) when d in ?0..?9,
    do: number(rest, rem(n * 10 + d - ?0, 65_536))

  defp number(_, n), do: n

  defp ascii_lower(c) when c in ?A..?Z, do: c + 32
  defp ascii_lower(c), do: c

  defp skip_separators(<<c, rest::binary>>) when c in [32, 9, 10, 13, ?,],
    do: skip_separators(rest)

  defp skip_separators(rest), do: rest

  defp take_token(<<c, _::binary>> = rest, acc) when c in [0, 32, 9, 10, 13, ?,], do: {acc, rest}
  defp take_token(<<c, rest::binary>>, acc), do: take_token(rest, <<acc::binary, c>>)
  defp take_token(<<>>, acc), do: {acc, <<>>}

  # Format bytes directly: packet-radio text is not necessarily UTF-8. Count
  # already formatted bytes before consuming each input byte, including controls.
  defp format_text(bytes) do
    case format(bytes, <<>>, 0) do
      :too_long ->
        :too_long

      output ->
        case trim_end(output, [32, 13]) do
          <<>> -> <<>>
          trimmed -> trimmed <> "\r"
        end
    end
  end

  defp format(<<>>, output, _column), do: output
  defp format(<<0, _::binary>>, output, _column), do: output
  defp format(_bytes, output, _column) when byte_size(output) >= @max_formatted, do: :too_long

  defp format(bytes, output, column) when column >= @line_columns,
    do: format(bytes, continuation(output), 0)

  defp format(<<c, rest::binary>>, output, column) when c in [32, 10] do
    cond do
      column == 0 ->
        format(rest, output, column)

      c == 10 and rest == <<>> ->
        format(rest, output, column)

      next_word_length(rest) > 0 and column + next_word_length(rest) >= @line_columns ->
        format(rest, continuation(output), 0)

      true ->
        format(rest, output <> " ", column + 1)
    end
  end

  defp format(<<c, rest::binary>>, output, column) when (c < 32 and c != 7) or c == 127,
    do: format(rest, output, column)

  defp format(<<c, rest::binary>>, output, column),
    do: format(rest, <<output::binary, c>>, column + 1)

  defp continuation(output), do: trim_end(output, [32]) <> "\r          "

  defp next_word_length(bytes), do: word_length(skip_word_separators(bytes), 0)

  defp skip_word_separators(<<c, rest::binary>>) when c in [32, 10],
    do: skip_word_separators(rest)

  defp skip_word_separators(rest), do: rest

  defp word_length(<<c, _::binary>>, n) when c in [0, 32, 10], do: n

  defp word_length(<<c, rest::binary>>, n) when (c < 32 and c != 7) or c == 127,
    do: word_length(rest, n)

  defp word_length(<<_, rest::binary>>, n), do: word_length(rest, n + 1)
  defp word_length(<<>>, n), do: n

  defp trim_end(<<>>, _chars), do: <<>>

  defp trim_end(bytes, chars) do
    if :binary.last(bytes) in chars,
      do: trim_end(binary_part(bytes, 0, byte_size(bytes) - 1), chars),
      else: bytes
  end
end
