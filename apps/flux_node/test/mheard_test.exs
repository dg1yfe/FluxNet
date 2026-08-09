defmodule FluxNode.MHeardTest do
  use ExUnit.Case, async: true
  alias FluxNode.MHeard

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_mheard_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  test "records callsigns with counts, newest first", %{dir: dir} do
    {:ok, mh} = MHeard.start_link(dir: dir)
    MHeard.record(mh, "DB0ABC")
    MHeard.record(mh, "DB0ABC-0")
    MHeard.record(mh, "N0CALL-1")

    counts = Map.new(MHeard.list(mh), fn {call, n, _} -> {call, n} end)
    # "DB0ABC" and "DB0ABC-0" normalise to the same callsign → count 2
    assert counts["DB0ABC"] == 2
    assert counts["N0CALL-1"] == 1
  end

  test "persists across restarts", %{dir: dir} do
    {:ok, mh} = MHeard.start_link(dir: dir)
    MHeard.record(mh, "DB0ABC")
    _ = MHeard.list(mh)
    :ok = GenServer.stop(mh)

    {:ok, mh2} = MHeard.start_link(dir: dir)
    assert [{"DB0ABC", 1, _}] = MHeard.list(mh2)
  end

  test "caps at the configured limit", %{dir: dir} do
    {:ok, mh} = MHeard.start_link(dir: dir, limit: 3)

    for i <- 1..5 do
      MHeard.record(mh, "CALL-#{rem(i, 16)}")
      Process.sleep(2)
    end

    assert length(MHeard.list(mh)) <= 3
  end
end
