defmodule FluxChannel.KISS.TCP do
  @moduledoc """
  KISS-over-TCP channel: a `gen_tcp` client to a KISS server (Direwolf's KISS
  port, soundmodem, UZ7HO, or another FluxNet node). Outbound AX.25 frames are
  KISS-framed and written to the socket; inbound bytes are deframed (with partial
  frames carried across reads) and routed to the matching link.

  ## Options (`start_link/1`)
    * `:host` — hostname/IP (string or charlist), `:port` — TCP port (required)
    * `:checksum` — use the FlexNet SMACK checksum (`cmd 0x20`); default `false`
      (plain KISS `cmd 0x00`, as a standard TNC expects)
    * `:name` — optional GenServer name
  """
  @behaviour FluxChannel
  use GenServer
  require Logger
  alias FluxChannel.KISS
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  # ---- API ---------------------------------------------------------------------
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @impl FluxChannel
  def send_frame(channel, ax25) when is_binary(ax25),
    do: GenServer.cast(channel, {:tx, ax25})

  @impl FluxChannel
  def attach(channel, local, remote, link),
    do: GenServer.call(channel, {:attach, key(local, remote), link})

  # ---- GenServer ---------------------------------------------------------------
  @impl GenServer
  def init(opts) do
    host = opts |> Keyword.fetch!(:host) |> host_charlist()
    port = Keyword.fetch!(opts, :port)
    checksum = Keyword.get(opts, :checksum, false)

    case :gen_tcp.connect(host, port, [:binary, active: true, packet: :raw]) do
      {:ok, sock} ->
        {:ok, %{sock: sock, buf: <<>>, routes: %{}, checksum: checksum}}

      {:error, reason} ->
        {:stop, {:tcp_connect, reason}}
    end
  end

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  @impl GenServer
  def handle_cast({:tx, ax25}, s) do
    :ok = :gen_tcp.send(s.sock, KISS.frame(ax25, 0x00, s.checksum))
    {:noreply, s}
  end

  @impl GenServer
  def handle_info({:tcp, sock, data}, %{sock: sock} = s) do
    {frames, rest} = KISS.deframe(s.buf <> data)
    Enum.each(frames, fn {_cmd, payload} -> route(payload, s.routes) end)
    {:noreply, %{s | buf: rest}}
  end

  def handle_info({:tcp_closed, _sock}, s) do
    Logger.info("KISS.TCP: connection closed")
    {:stop, :normal, s}
  end

  def handle_info({:tcp_error, _sock, reason}, s), do: {:stop, {:tcp_error, reason}, s}

  # ---- routing -----------------------------------------------------------------
  defp route(<<>>, _routes), do: :ok

  defp route(payload, routes) do
    case Frame.decode(payload) do
      {:ok, f} ->
        case Map.get(routes, key(Address.to_string(f.dest), Address.to_string(f.src))) do
          nil -> :ok
          link -> Link.deliver(link, payload)
        end

      {:error, _} ->
        :ok
    end
  end

  # Normalise callsign text so attach/route keys match regardless of case/format.
  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()

  defp host_charlist(h) when is_binary(h), do: String.to_charlist(h)
  defp host_charlist(h), do: h
end
