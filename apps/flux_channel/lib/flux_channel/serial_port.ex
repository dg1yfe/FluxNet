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
    result =
      with {:ok, path} <- resolve(s.device) do
        case s.uart_mod.open(s.uart, path, [speed: s.speed, active: true] ++ s.uart_opts) do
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
    _ = s.uart_mod.close(s.uart)
    msg = "serial device #{s.device} lost: #{inspect(reason)}"
    Logger.warning("#{msg}; retrying every #{s.reopen_ms} ms")
    Process.send_after(self(), :reopen, s.reopen_ms)
    %{s | up: false, last_err: msg}
  end

  @doc "Write to the port; a failed write is ignored (the port reports its loss itself)."
  def write(%{up: false}, _data), do: :down
  def write(s, data), do: s.uart_mod.write(s.uart, data)
end
