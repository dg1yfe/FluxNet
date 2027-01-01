defmodule FluxHostmode.Pty do
  @moduledoc """
  Host mode over a pseudo-tty (macOS, Linux), for terminal programs that
  open a serial device. The `flux_pty` sidecar opens the pty and publishes
  its terminal side under `:path` (a symlink, e.g. `~/.fluxnet/tnc0`).

  A session starts fresh (terminal mode) when a program opens the device and
  sends its first bytes, and ends, disconnecting its links, when the program
  closes it. Options: `:path`, `:executable` (the sidecar), `:name`, and the
  session options (`FluxHostmode.Session`).
  """
  use GenServer
  require Logger
  alias FluxCore.AddOn
  alias FluxHostmode.Session

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "The terminal device the symlink points to (nil until the sidecar said)."
  def device(server), do: GenServer.call(server, :device)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = opts |> Keyword.fetch!(:path) |> Path.expand()
    exe = Keyword.fetch!(opts, :executable)

    if File.exists?(exe) do
      port =
        Port.open({:spawn_executable, exe}, [
          :binary,
          :exit_status,
          {:packet, 4},
          args: [path]
        ])

      opts = Keyword.drop(opts, [:path, :executable, :name])
      {:ok, %{port: port, path: path, device: nil, opts: opts, session: nil}}
    else
      {:stop, {:shutdown, {:no_sidecar, exe}}}
    end
  end

  @impl true
  def handle_call(:device, _from, s), do: {:reply, s.device, s}

  @impl true
  def handle_info({port, {:data, <<0x83, dev::binary>>}}, %{port: port} = s) do
    Logger.info("[hostmode] pty #{s.path} -> #{dev}")
    {:noreply, %{s | device: dev}}
  end

  def handle_info({port, {:data, <<0x82, 1>>}}, %{port: port} = s), do: {:noreply, open(s)}
  def handle_info({port, {:data, <<0x82, 0>>}}, %{port: port} = s), do: {:noreply, close(s)}

  def handle_info({port, {:data, <<0x81, data::binary>>}}, %{port: port} = s) do
    s = if s.session, do: s, else: open(s)
    Session.input(s.session, data)
    {:noreply, s}
  end

  def handle_info({:write, bytes}, s) do
    AddOn.command(s.port, <<1>> <> bytes)
    {:noreply, s}
  end

  def handle_info({port, {:exit_status, st}}, %{port: port} = s),
    do: {:stop, {:shutdown, {:sidecar_exit, st}}, s}

  def handle_info({:EXIT, port, reason}, %{port: port} = s),
    do: {:stop, {:shutdown, {:sidecar_exit, AddOn.exit_status(port, reason)}}, s}

  def handle_info({:EXIT, pid, _}, %{session: pid} = s), do: {:noreply, %{s | session: nil}}
  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s), do: close(s)

  defp open(%{session: nil} = s) do
    me = self()
    {:ok, session} = Session.start_link([out: &send(me, {:write, &1})] ++ s.opts)
    %{s | session: session}
  end

  defp open(s), do: s

  defp close(%{session: nil} = s), do: s

  defp close(s) do
    try do
      GenServer.stop(s.session, :normal)
    catch
      :exit, _ -> :ok
    end

    %{s | session: nil}
  end
end
