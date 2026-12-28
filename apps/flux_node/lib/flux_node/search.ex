defmodule FluxNode.Search do
  @moduledoc """
  Searches by logged-in users of a node with port SSIDs. The requesting
  callsign travels in the path. The destination of the returning DM
  identifies the node SSID on which that user logged in.
  """
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L3.{Protocol.FlexNet, Router}
  alias FluxCore.NodePath

  def child_spec(_), do: Registry.child_spec(keys: :duplicate, name: __MODULE__)

  def register(s) do
    node = s.reach.node

    via =
      case s.incoming_path do
        [] -> own(node, s.port_id)
        [first | _] -> Address.to_string(first)
      end

    Registry.register(__MODULE__, s.remote, {s.node_call, via})
  end

  def find(call, s) do
    case Registry.lookup(__MODULE__, call) do
      [{_, {_, via}} | _] ->
        {:found, call, via}

      [] ->
        case Router.destination?(s.router, call) do
          true ->
            {:found, call, own(s.reach.node, nil)}

          false ->
            for path <- s.search_paths do
              user = Address.parse(s.remote)
              hops = Enum.map(path, &Address.parse/1)

              frame = %{
                FlexNet.find_frame(call, s.node_call)
                | pf: true,
                  digis: [Address.mark_repeated(user) | hops]
              }

              with {:ok, id, f} <- NodePath.search(s.reach, frame),
                   {:ok, port} <- Map.fetch(s.ports, id),
                   true <- FluxChannel.PortMode.forward?(port.channel) do
                port.mod.send_frame(port.channel, Frame.encode(f))
              end
            end

            :sent
        end
    end
  end

  defp own(node, port) do
    Address.to_string(%Address{call: node.call, ssid: node.ports[port] || node.lo})
  end

  # Only called for DMs with exactly two hops left, our call and the user.
  def result(f) do
    node = Address.to_string(f.dest)
    user = Address.to_string(List.last(f.digis))
    via = Address.to_string(hd(f.digis))
    target = Address.to_string(f.src)

    for {pid, {^node, _}} <- Registry.lookup(__MODULE__, user) do
      send(pid, {:found, target, via})
    end
  end

  def answer(f, s) do
    path = for digi <- Enum.reverse(f.digis), do: %{digi | command: false}
    dm = %{Frame.dm(true) | src: f.dest, dest: f.src, digis: path}
    s.mod.send_frame(s.channel, Frame.encode(dm))
  end
end
