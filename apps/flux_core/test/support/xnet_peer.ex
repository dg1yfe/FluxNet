defmodule FluxCore.TestWire do
  @moduledoc """
  A lossless wire between L2 links, each plugged in under its own and its far
  callsign. A watcher gets every frame as `{:wire, from, to, frame}`.
  """
  use GenServer
  alias FluxCore.AX25.{Address, Frame}
  alias FluxCore.L2.Link

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)
  def plug(wire, local, remote, link), do: GenServer.call(wire, {:plug, {local, remote}, link})

  @doc "The `:tx` of any link on this wire."
  def tx(wire), do: &GenServer.cast(wire, {:tx, &1})

  @impl true
  def init(opts), do: {:ok, %{links: %{}, watcher: opts[:watcher]}}

  @impl true
  def handle_call({:plug, key, link}, _, s), do: {:reply, :ok, put_in(s.links[key], link)}

  @impl true
  def handle_cast({:tx, bytes}, s) do
    {:ok, f} = Frame.decode(bytes)
    {from, to} = {Address.to_string(f.src), Address.to_string(f.dest)}
    if s.watcher, do: send(s.watcher, {:wire, from, to, f})
    if link = s.links[{to, from}], do: Link.deliver(link, bytes)
    {:noreply, s}
  end
end

defmodule FluxCore.XNetPeer do
  @moduledoc """
  A scripted (X)Net neighbour, written from a description of how one behaves:
  it greets with five bytes as soon as the link is up, whoever called, answers
  each probe once, and answers a request for the turn with a bare minus. It does
  not greet again, probe or send routes by itself: the test does that (`say/3`,
  `probe/1`). Not a real (X)Net.

  The test process gets `{:xnet_rx, payload, pid}` for every I-frame and
  `{:xnet_down, reason}`.

  Options: `:test`, `:wire`, `:local`, `:remote`; `:call` (it calls us); `:metrics`, the
  answers to our probes in turn, the last one for ever; `:greeting` (nil: none);
  `:minus` (false: leave requests to the test).
  """
  use GenServer
  alias FluxCore.L2.Link

  @greeting <<0x30, 0x3F, 0x25, 0x21, 0x0D>>
  # 241 bytes, without CR
  @probe "2" <> String.duplicate(" ", 240)

  def greeting, do: @greeting
  def probe_text, do: @probe

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def say(peer, payload, pid \\ 0xCE), do: GenServer.call(peer, {:say, payload, pid})
  def probe(peer), do: say(peer, @probe)
  def link(peer), do: GenServer.call(peer, :link)

  @impl true
  def init(opts) do
    {local, remote, wire} =
      {Keyword.fetch!(opts, :local), Keyword.fetch!(opts, :remote), Keyword.fetch!(opts, :wire)}

    {:ok, link} =
      Link.start_link(
        local: local,
        remote: remote,
        tx: FluxCore.TestWire.tx(wire),
        owner: self(),
        pid: 0xCE,
        data_pid: true,
        paclen: :infinity,
        t1: 500,
        n2: 5,
        t3: 60_000
      )

    :ok = FluxCore.TestWire.plug(wire, local, remote, link)
    if opts[:call], do: Link.connect(link)

    {:ok,
     %{
       link: link,
       test: Keyword.fetch!(opts, :test),
       greeting: Keyword.get(opts, :greeting, @greeting),
       metrics: Keyword.get(opts, :metrics, [10]),
       minus: Keyword.get(opts, :minus, true)
     }}
  end

  @impl true
  def handle_call({:say, payload, pid}, _, s),
    do: {:reply, Link.queue_data(s.link, payload, pid), s}

  def handle_call(:link, _, s), do: {:reply, s.link, s}

  @impl true
  def handle_info({:l2, link, :connected}, %{link: link} = s) do
    if s.greeting, do: Link.send_data(link, s.greeting)
    {:noreply, s}
  end

  def handle_info({:l2, link, {:data, bytes, pid}}, %{link: link} = s) do
    send(s.test, {:xnet_rx, bytes, pid})
    {:noreply, answer(s, bytes)}
  end

  def handle_info({:l2, link, {:disconnected, reason}}, %{link: link} = s) do
    send(s.test, {:xnet_down, reason})
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  defp answer(%{metrics: [next | rest]} = s, <<?2, _::binary>>) do
    Link.send_data(s.link, "1#{next}\r")
    %{s | metrics: if(rest == [], do: [next], else: rest)}
  end

  defp answer(%{minus: true} = s, <<?3, rest::binary>>) do
    if String.ends_with?(rest, "+\r"), do: Link.send_data(s.link, "3-\r")
    s
  end

  defp answer(s, _), do: s
end
