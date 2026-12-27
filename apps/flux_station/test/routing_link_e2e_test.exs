defmodule FluxStation.RoutingLinkE2ETest do
  @moduledoc """
  A configured neighbour connects to the node call: that is the routing link
  (routing messages on it), not a user (no banner, no prompt).
  """
  use ExUnit.Case, async: false
  alias FluxChannel.AXUDP
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.Config

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_link_#{System.unique_integer([:positive])}")
    before = System.get_env("FLUXNET_DATA")
    System.put_env("FLUXNET_DATA", dir)

    on_exit(fn ->
      if before,
        do: System.put_env("FLUXNET_DATA", before),
        else: System.delete_env("FLUXNET_DATA")

      File.rm_rf(dir)
    end)

    far = start_supervised!({AXUDP, port: 0})

    config =
      Config.from_map(%{
        "mycall" => "N0NODE",
        "node" => %{"call" => "N0NODE"},
        "timing" => %{"t1" => 500, "n2" => 8},
        "port" => [
          %{
            "type" => "axudp",
            "port" => 0,
            "peers" => ["127.0.0.1:#{AXUDP.port(far)}"],
            "neighbors" => ["N0NBR"]
          }
        ]
      })

    start_supervised!(%{id: FluxStation, start: {FluxStation, :start_link, [config]}})
    station = Process.whereis(FluxStation.channel_name(0))
    :ok = AXUDP.add_peer(far, ~c"127.0.0.1", AXUDP.port(station))
    %{far: far}
  end

  defp frames(acc \\ []) do
    receive do
      {:ax25_monitor, f} -> frames([f | acc])
    after
      500 -> Enum.reverse(acc)
    end
  end

  test "the neighbour's connect is the routing link", %{far: far} do
    :ok = AXUDP.monitor(far, self())

    sabm = %{Frame.sabm(true) | dest: Address.parse("N0NODE"), src: Address.parse("N0NBR")}
    AXUDP.send_frame(far, Frame.encode(sabm))

    got = frames()
    assert Enum.any?(got, &(&1.type == :ua))
    # routing messages may follow (PID CE), never the node's banner or prompt
    assert for(%{type: :i, pid: 0xF0} = f <- got, do: f.info) == []
    assert FluxNode.users() == []
  end
end
