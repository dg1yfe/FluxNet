defmodule FluxChannel.IP.Tun do
  @moduledoc """
  The core's side of the `flux_tun` sidecar (Port protocol in
  `sidecar/flux_tun/README.md`; the Rust side is `src/msg.rs`). Framing is the
  Port's `packet: 4`; the first byte is the tag.

  core -> sidecar: `0x01` CONFIG `name_len name mtu:16 n (addr:32 plen:8)*n
  m (net:32 plen:8)*m` (the host's addresses and the prefixes to route to the
  device; only the Windows backend applies them), `0x02` PACKET.
  sidecar -> core: `0x81` PACKET, `0x82` STATE `state info` (0 down, 1 up,
  2 refused), `0x83` STATS `rx tx v6_dropped other_dropped` (u32 each),
  `0x85` LOG `level text`.
  """

  @doc "Spawn the sidecar and attach it to TUN `name`."
  @spec open(String.t(), String.t(), pos_integer(), [non_neg_integer()], [{integer(), integer()}]) ::
          port()
  def open(exe, name, mtu, addrs \\ [], routes \\ []) do
    port = Port.open({:spawn_executable, exe}, [:binary, :exit_status, :hide, {:packet, 4}])
    Port.command(port, config(name, mtu, addrs, routes))
    port
  end

  @doc "The CONFIG message."
  def config(name, mtu, addrs, routes) do
    a = for ip <- addrs, into: <<>>, do: <<ip::32, 32>>
    r = for {net, len} <- routes, into: <<>>, do: <<net::32, len>>

    <<0x01, byte_size(name), name::binary, mtu::16, length(addrs), a::binary, length(routes),
      r::binary>>
  end

  @spec packet(binary()) :: binary()
  def packet(ip), do: <<0x02, ip::binary>>

  @states %{0 => :down, 1 => :up, 2 => :refused}
  @levels %{0 => :info, 1 => :warning, 2 => :error}

  @doc "Decode a sidecar message."
  def decode(<<0x81, ip::binary>>), do: {:packet, ip}
  def decode(<<0x82, st, info::binary>>), do: {:state, Map.get(@states, st, :down), info}

  def decode(<<0x83, rx::32, tx::32, v6::32, other::32>>),
    do: {:stats, %{rx: rx, tx: tx, v6_dropped: v6, other_dropped: other}}

  def decode(<<0x85, l, text::binary>>), do: {:log, Map.get(@levels, l, :info), text}
  def decode(other), do: {:unknown, other}
end
