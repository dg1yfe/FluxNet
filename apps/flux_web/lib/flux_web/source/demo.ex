defmodule FluxWeb.Source.Demo do
  @moduledoc "A canned station snapshot so the console runs and demos without RF."
  @behaviour FluxWeb.Source

  @impl true
  def snapshot do
    %{
      station: %{up: true, name: "FluxNet demo station (DL1ABC)"},
      channels: [
        %{
          name: "Channel",
          transport: "KISS/TCP",
          status: :up,
          peer: "Direwolf @127.0.0.1:8001",
          mode: "su"
        }
      ],
      links: [
        %{local: "DL1ABC", remote: "DB0FBB", state: :connected, dir: :out, since: "12:03:41"},
        %{local: "DL1ABC-1", remote: "DB0PR", state: :connecting, dir: :out, since: "12:05:02"}
      ],
      monitor: [
        %{ts: "12:05:10", from: "DB0FBB", to: "DL1ABC", text: "Hello via FluxNet"},
        %{ts: "12:05:08", from: "DL1ABC", to: "DB0FBB", text: "Hi there, 599 into the console"}
      ],
      node: %{enabled: true, call: "DB0XYZ", neighbors: 2, routes: 5}
    }
  end

  @impl true
  def ip do
    %{
      call: "DL1ABC-10",
      addresses: ["44.130.63.47"],
      tun: :up,
      tun_stats: %{rx: 120, tx: 98, v6_dropped: 4, other_dropped: 0},
      stats: %{to_radio: 120, from_radio: 98, to_host: 97, arp_answered: 2, vc_connects: 1},
      settings: %{
        mtu: 256,
        vc_all: false,
        vc_idle: 180,
        vc_queue: 59,
        vc_max: 100,
        vc_accept: true,
        vc_retry: 0,
        vc_queue_max: 0
      },
      routes: [
        %{dest: "44.130.20.78/32", via: "DB0BM-8", digis: ["DB0TTM"], port: 0, mode: :vc, kind: :permanent},
        %{dest: "44.130.20.5/32", via: "DL2XYZ", digis: [], port: 0, mode: :ui, kind: :learned},
        %{dest: "0.0.0.0/0", via: "DB0GW-10", digis: [], port: 0, mode: :ui, kind: :permanent}
      ],
      learn: [%{prefix: "44.0.0.0/9", note: "AMPRNet"}, %{prefix: "44.128.0.0/10", note: "AMPRNet"}],
      routed: [],
      vcs: [%{port: 0, peer: "DB0BM-8", state: :up, queued: 0}],
      queues: []
    }
  end
end
