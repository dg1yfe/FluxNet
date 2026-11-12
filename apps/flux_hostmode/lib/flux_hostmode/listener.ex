defmodule FluxHostmode.Listener do
  @moduledoc """
  Host mode over TCP: one client at a time. Each accepted connection gets a
  fresh `FluxHostmode.Session` (terminal mode, defaults); when the client
  disconnects the session ends and its links are disconnected. A second
  client is closed at once while one is connected.

  Options: `:ip` (a tuple, default `{127, 0, 0, 1}`), `:port` (0 = any; see
  `port/1`), `:name`, and the session options (`FluxHostmode.Session`).
  """
  use GenServer
  require Logger
  alias FluxHostmode.Session

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "The TCP port the listener is bound to."
  def port(server), do: GenServer.call(server, :port)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})

    case :gen_tcp.listen(Keyword.get(opts, :port, 0), [
           :binary,
           ip: ip,
           active: false,
           reuseaddr: true,
           nodelay: true
         ]) do
      {:ok, lsock} ->
        {:ok, port} = :inet.port(lsock)
        me = self()
        acceptor = spawn_link(fn -> accept(lsock, me) end)
        Logger.info("[hostmode] TCP #{:inet.ntoa(ip)}:#{port}")

        {:ok,
         %{
           lsock: lsock,
           port: port,
           acceptor: acceptor,
           opts: session_opts(opts),
           sock: nil,
           session: nil
         }}

      {:error, reason} ->
        # not fatal for the station: no listener, an error in the log
        Logger.error("[hostmode] TCP #{:inet.ntoa(ip)}: #{inspect(reason)}; not listening")
        :ignore
    end
  end

  defp session_opts(opts), do: Keyword.drop(opts, [:ip, :port, :name])

  defp accept(lsock, owner) do
    case :gen_tcp.accept(lsock) do
      {:ok, sock} ->
        :ok = :gen_tcp.controlling_process(sock, owner)
        send(owner, {:accepted, sock})
        accept(lsock, owner)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit({:accept, reason})
    end
  end

  @impl true
  def handle_call(:port, _from, s), do: {:reply, s.port, s}

  @impl true
  def handle_info({:accepted, sock}, %{sock: nil} = s) do
    {:ok, session} = Session.start_link([out: &:gen_tcp.send(sock, &1)] ++ s.opts)
    :ok = :inet.setopts(sock, active: :once)
    {:noreply, %{s | sock: sock, session: session}}
  end

  def handle_info({:accepted, sock}, s) do
    :gen_tcp.close(sock)
    {:noreply, s}
  end

  def handle_info({:tcp, sock, data}, %{sock: sock} = s) do
    Session.input(s.session, data)
    :inet.setopts(sock, active: :once)
    {:noreply, s}
  end

  def handle_info({:tcp_closed, sock}, %{sock: sock} = s), do: {:noreply, close(s)}
  def handle_info({:tcp_error, sock, _}, %{sock: sock} = s), do: {:noreply, close(s)}

  def handle_info({:EXIT, pid, _reason}, %{session: pid} = s) do
    :gen_tcp.close(s.sock)
    {:noreply, %{s | sock: nil, session: nil}}
  end

  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = s), do: {:stop, reason, s}
  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    _ = close(s)
    :gen_tcp.close(s.lsock)
  end

  defp close(%{session: nil} = s), do: s

  defp close(s) do
    :gen_tcp.close(s.sock)
    stop(s.session)
    %{s | sock: nil, session: nil}
  end

  defp stop(session) do
    GenServer.stop(session, :normal)
  catch
    :exit, _ -> :ok
  end
end
