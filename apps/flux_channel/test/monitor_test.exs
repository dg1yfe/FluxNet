defmodule FluxChannel.MonitorTest do
  use ExUnit.Case, async: true
  alias FluxChannel.Monitor
  alias FluxCore.AX25.{Address, Frame}

  # An Agent stands in for a channel process: Agent.update runs the fun *in* that
  # process, so `self()` inside rx/tx is the "channel" the subscription is keyed to.
  #
  # Started under the test supervisor, which stops it synchronously after the
  # test. The earlier `start_link` + `on_exit(if alive?, do: Agent.stop)` raced:
  # on_exit runs after the test process has exited, and that exit kills the
  # linked Agent asynchronously, so it could die between the alive? check and
  # GenServer.stop (exit :noproc, seen 1 in 60 runs).
  defp channel, do: start_supervised!({Agent, fn -> nil end})

  test "rx and tx fan out to this channel's subscribers, by direction" do
    chan = channel()
    assert :ok = Monitor.subscribe(chan)

    rx = %Frame{type: :ui, src: Address.parse("DL1ABC"), dest: Address.parse("APRS"), info: "in"}
    tx = %{Frame.ui("out") | src: Address.parse("DB0XYZ"), dest: Address.parse("BEACON")}

    Agent.update(chan, fn s ->
      Monitor.rx(rx)
      Monitor.tx(Frame.encode(tx))
      s
    end)

    assert_receive {:ax25_monitor, %Frame{info: "in"}}
    assert_receive {:ax25_monitor_tx, %Frame{type: :ui, info: "out"}}
  end

  test "unsubscribe stops delivery" do
    chan = channel()
    :ok = Monitor.subscribe(chan)
    :ok = Monitor.unsubscribe(chan)

    Agent.update(chan, fn s ->
      Monitor.rx(%Frame{type: :ui, src: Address.parse("A"), dest: Address.parse("B")})
      s
    end)

    refute_receive {:ax25_monitor, _}, 200
  end

  test "the subscription clears when the subscriber dies" do
    chan = channel()
    me = self()

    sub =
      spawn(fn ->
        Monitor.subscribe(chan)
        send(me, :subscribed)
        receive do: (:stop -> :ok)
      end)

    assert_receive :subscribed
    assert [{^sub, ^sub}] = Registry.lookup(FluxChannel.MonitorRegistry, chan)

    Process.monitor(sub)
    send(sub, :stop)
    assert_receive {:DOWN, _, :process, ^sub, _}

    # Registry clears entries on registrant death asynchronously — wait for it.
    assert eventually(fn -> Registry.lookup(FluxChannel.MonitorRegistry, chan) == [] end)
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(5) && eventually(fun, tries - 1)
    end
  end

  test "subscribing to a channel that isn't running returns an error" do
    assert {:error, :no_channel} = Monitor.subscribe(:flux_no_such_channel)
  end
end
