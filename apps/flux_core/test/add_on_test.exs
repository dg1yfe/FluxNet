defmodule FluxCore.AddOnTest do
  # async: false: the warning file is found through FLUXNET_CONFIG
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias FluxCore.{AddOn, StartError}

  defmodule Fake do
    @moduledoc "An add-on that does what `plan` says at each start and reports the start."
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init({test, plan}) do
      send(test, {:started, self(), System.monotonic_time(:millisecond)})

      case plan do
        :refuses -> {:stop, {:shutdown, {:sidecar_exited, 77}}}
        :raises -> raise "broken add-on"
        :ignores -> :ignore
        :exits_at_once -> {:ok, plan, {:continue, :exit}}
        :runs -> {:ok, plan}
      end
    end

    @impl true
    def handle_continue(:exit, s), do: {:stop, {:shutdown, {:sidecar_exited, 77}}, s}
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "addon-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = System.get_env("FLUXNET_CONFIG")
    System.put_env("FLUXNET_CONFIG", Path.join(dir, "station.toml"))

    on_exit(fn ->
      if old,
        do: System.put_env("FLUXNET_CONFIG", old),
        else: System.delete_env("FLUXNET_CONFIG")

      File.rm_rf!(dir)
    end)

    %{warnings: Path.join(dir, "last-error.txt")}
  end

  defp guard(plan, opts \\ []) do
    AddOn.wrap(
      {Fake, {self(), plan}},
      [
        what: "[fake] the add-on",
        explain: fn reason -> {"it said #{inspect(reason)}", "Do something."} end,
        first_ms: 20,
        max_ms: 80
      ] ++ opts
    )
  end

  defp station(spec) do
    neighbour = %{id: :port, start: {Agent, :start_link, [fn -> :a_port end]}}
    {:ok, sup} = Supervisor.start_link([neighbour, spec], strategy: :one_for_one)
    sup
  end

  defp starts(ms, acc \\ []) do
    receive do
      {:started, _, at} -> starts(ms, [at | acc])
    after
      ms -> Enum.reverse(acc)
    end
  end

  defp collect_for(ms) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn -> nil end)
    |> Enum.reduce_while([], fn _, acc ->
      left = deadline - System.monotonic_time(:millisecond)

      receive do
        {:started, _, at} when left > 0 -> {:cont, [at | acc]}
      after
        max(left, 0) -> {:halt, Enum.reverse(acc)}
      end
    end)
  end

  defp count(text, part), do: length(String.split(text, part)) - 1

  for plan <- [:refuses, :raises, :ignores, :exits_at_once] do
    test "an add-on that #{plan} is tried again slowly and warned of once", %{warnings: file} do
      plan = unquote(plan)

      {{sup, times}, log} =
        with_log(fn ->
          sup = station(guard(plan))
          {sup, collect_for(700)}
        end)

      # the waits are 20, 40, 80, 80 ... ms: 11 starts at most in 700 ms
      assert length(times) in 3..12
      gaps = Enum.zip_with(tl(times), times, &(&1 - &2))
      assert Enum.all?(Enum.drop(gaps, 2), &(&1 >= 75)), inspect(gaps)

      assert Process.alive?(sup)
      assert %{active: 2} = Supervisor.count_children(sup)
      assert count(log, "[fake] the add-on is not available") == 1
      assert log =~ "Do something."
      text = File.read!(file)
      assert text =~ "FluxNet is running, with a warning."
      refute text =~ "did not start"
      assert count(text, "[fake] the add-on is not available") == 1
      Supervisor.stop(sup)
    end
  end

  test "an add-on that ends later in operation is started again and warned of once", %{
    warnings: file
  } do
    log =
      capture_log(fn ->
        sup = station(guard(:runs))
        assert_receive {:started, first, _}, 1_000
        refute File.exists?(file)

        Process.exit(first, :kill)
        assert_receive {:started, second, _}, 1_000
        Process.exit(second, :kill)
        assert_receive {:started, _third, _}, 1_000

        assert Process.alive?(sup)
        Supervisor.stop(sup)
      end)

    assert count(log, "is not available") == 1
    assert count(File.read!(file), "is not available") == 1
  end

  test "one that ran long enough starts over: short wait, and a new warning", %{warnings: file} do
    log =
      capture_log(fn ->
        sup = station(guard(:runs, stable_ms: 50))
        assert_receive {:started, first, _}, 1_000
        Process.exit(first, :kill)
        assert_receive {:started, second, _}, 1_000
        Process.sleep(100)
        Process.exit(second, :kill)
        assert_receive {:started, _third, _}, 1_000
        Supervisor.stop(sup)
      end)

    assert count(log, "is not available") == 2
    # the same sentence stays in the file once
    assert count(File.read!(file), "is not available") == 1
  end

  test "one that has recovered: its warning is removed, one log line, a new one next time",
       %{warnings: file} do
    other = "[other] it is not available: still broken."

    log =
      capture_log(fn ->
        sup = station(guard(:runs, stable_ms: 100))
        assert_receive {:started, first, _}, 1_000
        Process.exit(first, :kill)
        assert_receive {:started, second, _}, 1_000
        StartError.warn(other)
        # not yet: it may fail again at once
        assert File.read!(file) =~ "[fake] the add-on"
        Process.sleep(300)

        text = File.read!(file)
        refute text =~ "[fake] the add-on"
        assert text =~ other
        assert text =~ "FluxNet is running, with a warning."

        Process.exit(second, :kill)
        assert_receive {:started, _third, _}, 1_000
        assert File.read!(file) =~ "[fake] the add-on"
        Supervisor.stop(sup)
      end)

    assert count(log, "[fake] the add-on is available again") == 1
    assert count(log, "[fake] the add-on is not available") == 2
  end

  test "the last warning gone, the file is gone", %{warnings: file} do
    capture_log(fn ->
      sup = station(guard(:runs, stable_ms: 50))
      assert_receive {:started, first, _}, 1_000
      Process.exit(first, :kill)
      assert_receive {:started, _second, _}, 1_000
      Process.sleep(200)
      refute File.exists?(file)
      Supervisor.stop(sup)
    end)
  end

  test "stopping the station stops the add-on" do
    sup = station(guard(:runs))
    assert_receive {:started, pid, _}, 1_000
    ref = Process.monitor(pid)
    Supervisor.stop(sup)
    assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 1_000
    assert starts(100) == []
  end
end
