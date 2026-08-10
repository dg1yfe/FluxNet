defmodule FluxWeb.Source.Demo do
  @moduledoc "A canned station snapshot so the console runs and demos without RF."
  @behaviour FluxWeb.Source

  @impl true
  def snapshot do
    %{
      station: %{up: true, name: "FluxNet demo station (DL1ABC)"},
      channels: [
        %{name: "Channel", transport: "KISS/TCP", status: :up, peer: "Direwolf @127.0.0.1:8001"}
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
end
