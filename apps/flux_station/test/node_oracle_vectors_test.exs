defmodule FluxStation.NodeOracleVectorsTest do
  use ExUnit.Case, async: false

  alias FluxCore.Config

  @moduletag :tmp_dir
  @vectors Path.expand("../../../test/vectors/node-through-vectors.json", __DIR__)

  test "replay 13 measured inputs and all 12 exact outputs from a three-port node", %{
    tmp_dir: dir
  } do
    previous = System.get_env("FLUXNET_DATA")
    System.put_env("FLUXNET_DATA", dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("FLUXNET_DATA", previous),
        else: System.delete_env("FLUXNET_DATA")
    end)

    peers =
      for id <- 0..2, into: %{} do
        {:ok, socket} = :gen_udp.open(0, [:binary, active: true, ip: {127, 0, 0, 1}])
        {:ok, port} = :inet.port(socket)
        {id, {socket, port}}
      end

    config =
      Config.from_map(%{
        "mycall" => "N0NODE",
        "node" => %{"call" => "N0NODE", "ssid_hi" => 2},
        "port" =>
          for(
            id <- 0..2,
            do: %{
              "id" => id,
              "type" => "axudp",
              "port" => 0,
              "node_ssid" => id,
              "digipeat" => true,
              "peers" => ["127.0.0.1:#{elem(peers[id], 1)}"]
            }
          )
      })

    start_supervised!(%{id: FluxStation, start: {FluxStation, :start_link, [config]}})
    outputs = for {id, {socket, _}} <- peers, into: %{}, do: {socket, id}

    cases = Jason.decode!(File.read!(@vectors))["cases"]
    assert length(cases) == 13
    assert Enum.sum(Enum.map(cases, &length(&1["output"]))) == 12

    for %{"name" => name, "input" => input, "output" => expected} <- cases do
      %{"port" => port, "hex" => hex} = input
      frame = Base.decode16!(hex, case: :lower)
      {socket, _} = peers[port]
      remote = FluxChannel.AXUDP.port(Process.whereis(FluxStation.channel_name(port)))
      :ok = :gen_udp.send(socket, {127, 0, 0, 1}, remote, FluxNative.fcs_append(frame))
      wanted = Enum.group_by(expected, & &1["port"], & &1["hex"])
      actual = collect(outputs, [], System.monotonic_time(:millisecond) + 300)
      assert Enum.group_by(actual, &elem(&1, 0), &elem(&1, 1)) == wanted, name
    end
  end

  defp collect(ports, seen, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:udp, socket, {127, 0, 0, 1}, _source, data} when is_map_key(ports, socket) ->
        assert FluxNative.fcs_check(data)
        frame = binary_part(data, 0, byte_size(data) - 2)
        collect(ports, [{ports[socket], Base.encode16(frame, case: :lower)} | seen], deadline)
    after
      remaining -> Enum.reverse(seen)
    end
  end
end
