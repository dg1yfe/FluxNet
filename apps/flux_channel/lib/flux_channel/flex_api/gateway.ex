defmodule FluxChannel.FlexApi.Gateway do
  @moduledoc """
  The core side of the FlexNet-API shim bridge: a local TCP server the
  `flux_flexapi` sidecar connects to. Each connection is served by a `Handler`
  that decodes bridge ops (`FluxChannel.FlexApi.Protocol`) and drives a
  `FluxChannel.FlexApi.Backend`.

  Start it with a `:backend` module (and optional `:backend_opts`), a `:port`
  (0 = ephemeral, discoverable via `port/1`), and an optional `:name`:

      {:ok, gw} = Gateway.start_link(backend: LoopbackBackend, port: 8730)
  """
  use GenServer

  alias FluxChannel.FlexApi.Gateway.Handler

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "The TCP port the gateway is listening on (useful when started with port 0)."
  def port(gw), do: GenServer.call(gw, :port)

  @impl true
  def init(opts) do
    mod = Keyword.fetch!(opts, :backend)
    bopts = Keyword.get(opts, :backend_opts, [])
    port = Keyword.get(opts, :port, 8730)

    {:ok, listen} =
      :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true, packet: 0])

    acceptor = spawn_link(fn -> accept_loop(listen, mod, bopts) end)
    {:ok, %{listen: listen, acceptor: acceptor}}
  end

  @impl true
  def handle_call(:port, _from, %{listen: listen} = s) do
    {:ok, port} = :inet.port(listen)
    {:reply, port, s}
  end

  @impl true
  def terminate(_reason, %{listen: listen}), do: :gen_tcp.close(listen)

  defp accept_loop(listen, mod, bopts) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        {:ok, handler} = Handler.start(sock, mod, bopts)
        :ok = :gen_tcp.controlling_process(sock, handler)
        GenServer.cast(handler, :activate)
        accept_loop(listen, mod, bopts)

      {:error, :closed} ->
        :ok

      {:error, _other} ->
        accept_loop(listen, mod, bopts)
    end
  end

  defmodule Handler do
    @moduledoc false
    use GenServer
    alias FluxChannel.FlexApi.Protocol

    def start(socket, mod, bopts), do: GenServer.start(__MODULE__, {socket, mod, bopts})

    @impl true
    def init({socket, mod, bopts}) do
      {:ok, bstate} = mod.init(bopts)
      {:ok, %{socket: socket, mod: mod, bstate: bstate, buf: <<>>}}
    end

    @impl true
    def handle_cast(:activate, s) do
      :inet.setopts(s.socket, active: :once)
      {:noreply, s}
    end

    @impl true
    def handle_info({:tcp, sock, data}, %{socket: sock} = s) do
      {buf, bstate} = process(s.buf <> data, sock, s.mod, s.bstate)
      :inet.setopts(sock, active: :once)
      {:noreply, %{s | buf: buf, bstate: bstate}}
    end

    def handle_info({:tcp_closed, _}, s), do: {:stop, :normal, s}
    def handle_info({:tcp_error, _, _}, s), do: {:stop, :normal, s}

    # Async notifications (e.g. {:l2, link, event}) → the backend, if it wants them.
    def handle_info(msg, %{mod: mod, bstate: bstate} = s) do
      bstate =
        if function_exported?(mod, :handle_l2, 2) do
          {:ok, b} = mod.handle_l2(msg, bstate)
          b
        else
          bstate
        end

      {:noreply, %{s | bstate: bstate}}
    end

    # Peel complete frames, dispatch each, send its reply; return leftover + state.
    defp process(buf, sock, mod, bstate) do
      case Protocol.take_frame(buf) do
        {:ok, body, rest} ->
          {reply, bstate} = handle_op(Protocol.decode(body), mod, bstate)
          :gen_tcp.send(sock, reply)
          process(rest, sock, mod, bstate)

        :more ->
          {buf, bstate}
      end
    end

    defp handle_op(:init, mod, bs) do
      {:ok, bs} = mod.ax_init(bs)
      {Protocol.reply(:ok), bs}
    end

    defp handle_op(:exit, mod, bs) do
      {:ok, bs} = mod.ax_exit(bs)
      {Protocol.reply(:ok), bs}
    end

    defp handle_op({:connect, path}, mod, bs) do
      case mod.connect(path, bs) do
        {:ok, qso, bs} -> {Protocol.reply(:ok, Protocol.u16(qso)), bs}
        {:error, bs} -> {Protocol.reply(:error), bs}
      end
    end

    defp handle_op({:send, qso, data}, mod, bs), do: ok_or_error(mod.send(qso, data, bs))

    defp handle_op({:send_ui, path, pid, data}, mod, bs),
      do: ok_or_error(mod.send_ui(path, pid, data, bs))

    defp handle_op({:poll_rx, qso}, mod, bs) do
      {:ok, data, bs} = mod.poll_rx(qso, bs)
      {Protocol.reply(:ok, data), bs}
    end

    defp handle_op({:ch_state, chan}, mod, bs) do
      {:ok, st, bs} = mod.ch_state(chan, bs)
      {Protocol.reply(:ok, <<st>>), bs}
    end

    defp handle_op({:ch_active, chan}, mod, bs) do
      {:ok, act, bs} = mod.ch_active(chan, bs)
      {Protocol.reply(:ok, <<act>>), bs}
    end

    defp handle_op({:monitor_set, on?}, mod, bs) do
      {:ok, bs} = mod.monitor_set(on?, bs)
      {Protocol.reply(:ok), bs}
    end

    defp handle_op(:monitor_poll, mod, bs) do
      {:ok, data, bs} = mod.monitor_poll(bs)
      {Protocol.reply(:ok, data), bs}
    end

    defp handle_op({:unknown, _op, _payload}, _mod, bs), do: {Protocol.reply(:error), bs}

    defp ok_or_error({:ok, bs}), do: {Protocol.reply(:ok), bs}
    defp ok_or_error({:error, bs}), do: {Protocol.reply(:error), bs}
  end
end
