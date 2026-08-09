defmodule FluxClient.Session do
  @moduledoc """
  A single terminal session: owns one `FluxCore.L2.Link` and relays L2 events to
  a subscriber. Transport-agnostic — the caller supplies the link's `:tx` fun and
  (optionally) an `:on_link` callback to wire the started link into a channel.

  Emits `{:flux, session_pid, event}` to `:notify`, where event is `:connected`,
  `{:data, binary}`, or `{:disconnected, reason}`.

  ## Options
    * `:local` / `:remote` — callsigns (required)
    * `:tx` — 1-arity fun sending on-air bytes (required)
    * `:notify` — pid to receive `{:flux, ...}` (default: caller)
    * `:on_link` — optional `fun(link_pid)` run after the link starts
    * `:link_opts` — extra opts passed to `Link.start_link/1` (t1/t3/n2)
  """
  use GenServer
  alias FluxCore.L2.Link

  # ---- API ---------------------------------------------------------------------
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  def connect(session), do: GenServer.cast(session, :connect)
  def disconnect(session), do: GenServer.cast(session, :disconnect)
  def send_text(session, text) when is_binary(text), do: GenServer.cast(session, {:send, text})
  def link(session), do: GenServer.call(session, :link)
  def connected?(session), do: GenServer.call(session, :connected?)

  # ---- GenServer ---------------------------------------------------------------
  @impl true
  def init(opts) do
    local = Keyword.fetch!(opts, :local)
    remote = Keyword.fetch!(opts, :remote)
    tx = Keyword.fetch!(opts, :tx)
    notify = Keyword.get(opts, :notify, self())
    link_opts = Keyword.get(opts, :link_opts, [])

    {:ok, link} =
      Link.start_link([local: local, remote: remote, owner: self(), tx: tx] ++ link_opts)

    if cb = Keyword.get(opts, :on_link), do: cb.(link)

    {:ok, %{link: link, notify: notify, local: local, remote: remote, connected: false}}
  end

  @impl true
  def handle_call(:link, _from, s), do: {:reply, s.link, s}
  def handle_call(:connected?, _from, s), do: {:reply, s.connected, s}

  @impl true
  def handle_cast(:connect, s) do
    Link.connect(s.link)
    {:noreply, s}
  end

  def handle_cast(:disconnect, s) do
    Link.disconnect(s.link)
    {:noreply, s}
  end

  def handle_cast({:send, text}, s) do
    Link.send_data(s.link, text)
    {:noreply, s}
  end

  @impl true
  def handle_info({:l2, link, event}, %{link: link} = s) do
    s =
      case event do
        :connected -> %{s | connected: true}
        {:disconnected, _} -> %{s | connected: false}
        _ -> s
      end

    send(s.notify, {:flux, self(), event})
    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}
end
