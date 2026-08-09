# FluxNet ⇄ Direwolf interop: a full connected-mode QSO over a real soundcard
# TNC with no radio. Two FluxNet stations (TEST-1, TEST-2) share one Direwolf
# instance (KISS-over-TCP :8001); frames travel FluxNet → KISS → Direwolf 1200
# AFSK → BlackHole loopback → Direwolf demod → KISS → FluxNet.
#
# Run Direwolf first (see README.md), then from the umbrella root:
#     mix run integration/direwolf/qso_loopback.exs
alias FluxChannel.KISS.TCP
alias FluxCore.AX25.Address
alias FluxCore.L2.Link

me = self()

print_frame = fn f ->
  info = if f.info != <<>>, do: " " <> inspect(f.info), else: ""
  IO.puts("    RF   #{Address.to_string(f.src)}>#{Address.to_string(f.dest)} [#{f.type}]#{info}")
end

# Wait until every predicate in `preds` ([{tag, fun}]) has matched, printing
# monitor + L2 traffic as it flows. Returns :ok or {:timeout, missing}.
wait_all = fn preds, timeout ->
  loop = fn remaining, loop ->
    if remaining == [] do
      :ok
    else
      receive do
        {:ax25_monitor, f} ->
          print_frame.(f)
          loop.(remaining, loop)

        {:l2, _who, ev} = msg ->
          IO.puts("    L2   #{inspect(ev)}")
          loop.(Enum.reject(remaining, fn {_t, p} -> p.(msg) end), loop)
      after
        timeout -> {:timeout, Enum.map(remaining, &elem(&1, 0))}
      end
    end
  end

  loop.(preds, loop)
end

{:ok, cha} = TCP.start_link(host: ~c"127.0.0.1", port: 8001)
{:ok, chb} = TCP.start_link(host: ~c"127.0.0.1", port: 8001)
:ok = TCP.monitor(cha, me)

{:ok, la} =
  Link.start_link(
    local: "TEST-1",
    remote: "TEST-2",
    owner: me,
    tx: fn b -> TCP.send_frame(cha, b) end,
    t1: 8_000,
    n2: 8
  )

{:ok, lb} =
  Link.start_link(
    local: "TEST-2",
    remote: "TEST-1",
    owner: me,
    tx: fn b -> TCP.send_frame(chb, b) end,
    t1: 8_000,
    n2: 8
  )

:ok = TCP.attach(cha, "TEST-1", "TEST-2", la)
:ok = TCP.attach(chb, "TEST-2", "TEST-1", lb)

IO.puts("\n=== 1. Connect  TEST-1 -> TEST-2  (over Direwolf 1200 AFSK / BlackHole) ===")
Link.connect(la)

connect =
  wait_all.(
    [
      {:a_up, fn m -> match?({:l2, ^la, :connected}, m) end},
      {:b_up, fn m -> match?({:l2, ^lb, :connected}, m) end}
    ],
    25_000
  )

IO.puts("=== connect: #{inspect(connect)} ===\n")

msg = "Hello over the air, de TEST-1\r"

data =
  if connect == :ok do
    IO.puts("=== 2. Data  TEST-1 -> TEST-2 : #{inspect(msg)} ===")
    Link.send_data(la, msg)
    wait_all.([{:rx, fn m -> match?({:l2, ^lb, {:data, ^msg}}, m) end}], 25_000)
  else
    :skipped
  end

IO.puts("=== data: #{inspect(data)} ===\n")

if connect == :ok do
  IO.puts("=== 3. Disconnect ===")
  Link.disconnect(la)
  dis = wait_all.([{:a_down, fn m -> match?({:l2, ^la, {:disconnected, _}}, m) end}], 25_000)
  IO.puts("=== disconnect: #{inspect(dis)} ===\n")
end

pass = connect == :ok and data == :ok
IO.puts("########################################")
IO.puts("# RESULT: #{if pass, do: "PASS — full connected-mode QSO over Direwolf", else: "FAIL"}")
IO.puts("########################################")
System.halt(if pass, do: 0, else: 1)
