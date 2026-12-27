defmodule FluxCore.L3.NeighborTest do
  @moduledoc "A routing neighbour stays registered with the router."
  use ExUnit.Case, async: false
  alias FluxCore.L3.{Neighbor, Router}

  @router __MODULE__.Router

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp dests do
    case Process.whereis(@router) do
      nil -> []
      _ -> @router |> Router.routes() |> Enum.map(& &1.dest) |> Enum.sort()
    end
  end

  test "a restarted router gets its neighbour back" do
    start_supervised!({Router, name: @router, locals: ["N0AAA"], advertise_ms: 60_000})

    neighbor =
      start_supervised!(
        {Neighbor, router: @router, local: "N0AAA", neighbor: "N0BBB", tx: fn _ -> :ok end}
      )

    assert dests() == ["N0AAA", "N0BBB"]

    old = Process.whereis(@router)
    Process.exit(old, :kill)
    assert eventually(fn -> Process.whereis(@router) not in [nil, old] end)

    assert eventually(fn -> dests() == ["N0AAA", "N0BBB"] end)
    assert Process.alive?(neighbor)
  end
end
