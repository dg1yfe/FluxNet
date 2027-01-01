defmodule FluxChannel.SerialPort do
  @moduledoc """
  Shared serial-port handling for `KISS.Serial` and `SixPack.Serial`.

    * `resolve/1` — `Circuits.UART` accepts port names of at most 63 characters,
      while names such as `/dev/serial/by-id/usb-...-if00-port0` are often longer.
      A symlink is therefore followed (relative targets and chains, with a loop
      limit) and the real device opened instead. Windows names (`COM3`) are left
      alone.
    * `connect/1` / `lost/2` — non-fatal open and retry, in the style of the
      reconnecting `KISS.TCP`: a port that is missing or unplugged leaves the
      channel process up in a "down" state and retries every `:reopen_ms`. State
      changes are logged once, not on every retry. The resolution is repeated on
      every attempt, as a replugged USB adapter may get another target.

    * `helper_gone/2` — the helper program of the serial driver ended. The owner
      traps exits, goes down and starts a new one on its next try
      (`FluxChannel.SerialPort.UART`).

  The channel state map carries `:uart_mod`, `:uart`, `:device`, `:speed`,
  `:uart_opts`, `:reopen_ms`, `:up` and `:last_err`.
  """
  require Logger

  @max_name 63
  @max_links 16

  @doc """
  The device a configured name stands for, to tell whether two names are one
  device.

    * Linux and macOS: the path the serial driver opens (it puts `/dev/` before
      a name that starts with neither `/` nor `.`), with symbolic links followed.
      Case counts. A `COM3`-style name with no such file is compared as on
      Windows.
    * Windows: neither case nor a leading `\\\\.\\` counts.
  """
  @spec identity(String.t(), {atom(), atom()}) :: String.t()
  def identity(name, os \\ :os.type())
  def identity(name, {:win32, _}), do: windows_name(name)

  def identity(name, _unix) do
    path =
      if String.starts_with?(name, ["/", "."]),
        do: Path.expand(name),
        else: Path.expand("/dev/" <> name)

    case resolve(path) do
      {:ok, real} -> real
      {:error, _} -> if name =~ ~r/^(\\\\\.\\)?com\d+$/i, do: windows_name(name), else: path
    end
  end

  defp windows_name(name), do: name |> String.replace_prefix("\\\\.\\", "") |> String.upcase()

  @doc """
  Resolve a configured device name to the path to open: `{:ok, path}` or
  `{:error, message}` (the message names the configured path).
  """
  @spec resolve(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def resolve("/" <> _ = device), do: follow(device, device, @max_links)
  def resolve(device), do: {:ok, device}

  defp follow(configured, _path, 0),
    do: {:error, "serial device #{configured}: too many levels of symbolic links"}

  defp follow(configured, path, left) do
    case File.read_link(path) do
      {:ok, target} -> follow(configured, Path.expand(target, Path.dirname(path)), left - 1)
      {:error, :enoent} -> {:error, "serial device #{configured} does not exist"}
      {:error, _not_a_link} -> check_length(configured, path)
    end
  end

  defp check_length(configured, path) when byte_size(path) > @max_name do
    {:error,
     "serial device #{configured}: the name #{path} is longer than #{@max_name} characters, " <>
       "which the serial driver cannot open; use a shorter path (e.g. a symlink such as /dev/ttyTNC)"}
  end

  defp check_length(_configured, path), do: {:ok, path}

  @doc """
  Try to open the port. On success `up: true`; otherwise the state stays down,
  the failure is logged when it differs from the last one, and `:reopen` is
  scheduled.
  """
  def connect(s) do
    s = with_helper(s)

    result =
      with {:ok, path} <- resolve(s.device) do
        case call(fn ->
               s.uart_mod.open(s.uart, path, [speed: s.speed, active: true] ++ s.uart_opts)
             end) do
          :ok ->
            :ok

          {:error, reason} ->
            {:error, "cannot open serial device #{s.device}: #{inspect(reason)}"}
        end
      end

    case result do
      :ok ->
        if s.last_err, do: Logger.info("serial device #{s.device} is up")
        %{s | up: true, last_err: nil}

      {:error, msg} ->
        if msg != s.last_err, do: Logger.warning("#{msg}; retrying every #{s.reopen_ms} ms")
        Process.send_after(self(), :reopen, s.reopen_ms)
        %{s | up: false, last_err: msg}
    end
  end

  @doc "The port failed while open (unplugged): close it, go down and retry."
  def lost(s, reason) do
    _ = call(fn -> s.uart_mod.close(s.uart) end)
    msg = "serial device #{s.device} lost: #{inspect(reason)}"
    Logger.warning("#{msg}; retrying every #{s.reopen_ms} ms")
    Process.send_after(self(), :reopen, s.reopen_ms)
    %{s | up: false, last_err: msg}
  end

  @doc """
  The helper program ended, and with it the UART process (`s.uart`). Go down;
  `connect/1` starts a new one. A port that is down already has its retry
  pending.
  """
  def helper_gone(%{up: false} = s, _reason), do: %{s | uart: nil}

  def helper_gone(s, reason) do
    msg = "serial device #{s.device}: the serial helper ended (#{inspect(reason)})"
    Logger.warning("#{msg}; retrying every #{s.reopen_ms} ms")
    Process.send_after(self(), :reopen, s.reopen_ms)
    %{s | uart: nil, up: false, last_err: msg}
  end

  @doc "Write to the port; a failed write is ignored (the port reports its loss itself)."
  def write(%{up: false}, _data), do: :down
  def write(s, data), do: call(fn -> s.uart_mod.write(s.uart, data) end)

  defp with_helper(%{uart: nil} = s) do
    {:ok, uart} = s.uart_mod.start_link()
    %{s | uart: uart}
  end

  defp with_helper(s), do: s

  # the UART process may have ended before we heard of it
  defp call(fun) do
    fun.()
  catch
    :exit, reason -> {:error, reason}
  end
end
