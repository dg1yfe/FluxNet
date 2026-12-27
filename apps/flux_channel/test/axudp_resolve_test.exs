defmodule FluxChannel.AXUDPResolveTest do
  @moduledoc "AXUDP peers given by name are looked up again while the port runs."
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias FluxChannel.AXUDP
  alias FluxCore.AX25.{Address, Frame}

  @here {127, 0, 0, 1}
  @elsewhere {10, 255, 255, 1}

  defp ui(src) do
    Frame.encode(%{Frame.ui("x") | dest: Address.parse("CQ"), src: Address.parse(src)})
  end

  # is a frame from `from` heard on the monitored channel?
  defp heard?(from, src) do
    AXUDP.send_frame(from, ui(src))

    receive do
      {:ax25_monitor, %Frame{src: %{call: ^src}}} -> true
    after
      150 -> false
    end
  end

  test "a name not resolvable at start, then moving, then failing again" do
    {:ok, dns} = Agent.start_link(fn -> {:error, :nxdomain} end)
    answer = fn a -> Agent.update(dns, fn _ -> a end) && Process.sleep(150) end

    {:ok, peer} = AXUDP.start_link(port: 0)
    peer_port = AXUDP.port(peer)

    log =
      capture_log(fn ->
        {:ok, ch} =
          AXUDP.start_link(
            port: 0,
            peers: [{~c"peer.example", peer_port}],
            resolver: fn ~c"peer.example" -> Agent.get(dns, & &1) end,
            refresh_ms: 30,
            retry_ms: 20
          )

        :ok = AXUDP.add_peer(peer, ~c"127.0.0.1", AXUDP.port(ch))
        :ok = AXUDP.monitor(ch, self())
        Process.sleep(100)
        refute heard?(peer, "EARLY")

        answer.({:ok, [@here]})
        assert heard?(peer, "FOUND")

        # moved: datagrams from the old address are no longer accepted
        answer.({:ok, [@elsewhere]})
        refute heard?(peer, "MOVED")
        answer.({:ok, [@here]})
        assert heard?(peer, "BACK")

        # a failing lookup keeps the last address
        answer.({:error, :timeout})
        assert heard?(peer, "KEPT")
      end)

    # one line per change, not one per attempt
    assert length(String.split(log, "cannot resolve peer")) == 3
    assert log =~ "resolves to 10.255.255.1 (was 127.0.0.1)"
  end

  test "peer_refresh in station.toml, in seconds" do
    ports = fn map -> FluxCore.Config.ports(FluxCore.Config.from_map(map)) end
    assert [%{peer_refresh: 300}] = ports.(%{"transport" => %{"type" => "axudp"}})
    assert [%{peer_refresh: 60}] = ports.(%{"transport" => %{"peer_refresh" => 60}})
    assert [%{peer_refresh: 300}] = ports.(%{"port" => [%{"peer_refresh" => -1}]})
  end
end
