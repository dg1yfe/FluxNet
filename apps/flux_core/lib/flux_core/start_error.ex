defmodule FluxCore.StartError do
  @moduledoc """
  Why the station did not start, or what a running one is missing (`warn/2`),
  where its operator can read it. A station run by the Windows tray launcher or
  as a service has no console, so the reason is written to `last-error.txt`:

    * next to the station config (`FLUXNET_CONFIG`);
    * if that folder is not writable (a tray station installed under
      `C:\\Program Files`), in `%LOCALAPPDATA%\\FluxNet` instead.

  The Windows launcher shows the file. A Windows service also puts the text in
  the Application event log (source `FluxNet`). Every successful load of the
  config removes an old file. Without `FLUXNET_CONFIG` nothing is written.

  The first line tells the two apart: "FluxNet did not start." for an error,
  "FluxNet is running, with a warning." for a warning. The launcher goes by it.
  """

  @file_name "last-error.txt"
  @failed "FluxNet did not start."
  @warning "FluxNet is running, with a warning."
  # where an entry of the file begins
  @entry ~S"(?=^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d FluxNet )"

  @doc """
  The places the file is written to, the preferred one first. `env` is a map of
  environment variables (default: the real one).
  """
  @spec paths(%{optional(String.t()) => String.t()}) :: [Path.t()]
  def paths(env \\ System.get_env()) do
    case env["FLUXNET_CONFIG"] do
      nil ->
        []

      config ->
        fallback =
          case env["LOCALAPPDATA"] do
            nil -> []
            dir -> [Path.join([dir, "FluxNet", @file_name])]
          end

        [Path.join(Path.dirname(config), @file_name) | fallback]
    end
  end

  @doc """
  Record `message`. Returns the path written, or `nil` if none could be. Never
  raises: it runs while something else is already failing.
  """
  @spec report(String.t(), %{optional(String.t()) => String.t()}) :: Path.t() | nil
  def report(message, env \\ System.get_env()) do
    text = entry(@failed, message, env)
    written = Enum.find(paths(env), &write(&1, text, []))
    event_log("ERROR", @failed <> " " <> message, env)
    written
  rescue
    _ -> nil
  end

  @doc """
  Record that the running station is missing something. Added to the file, each
  `message` once. Returns the path, or `nil` if none could be written. Never
  raises.
  """
  @spec warn(String.t(), %{optional(String.t()) => String.t()}) :: Path.t() | nil
  def warn(message, env \\ System.get_env()) do
    text = entry(@warning, message, env)
    # one add-on at a time
    :global.trans({__MODULE__, self()}, fn -> add(paths(env), message, text, env) end, [node()])
  rescue
    _ -> nil
  end

  defp add(paths, message, text, env) do
    case Enum.find(paths, &contains?(&1, message)) do
      nil ->
        written = Enum.find(paths, &write(&1, text <> lines("\n"), [:append]))
        event_log("WARNING", @warning <> " " <> message, env)
        written

      path ->
        path
    end
  end

  @doc """
  Take back the warning `message`: what was missing is there again. A file with
  nothing left in it is removed. Never raises.
  """
  @spec recovered(String.t(), %{optional(String.t()) => String.t()}) :: :ok
  def recovered(message, env \\ System.get_env()) do
    drop_all = fn -> Enum.each(paths(env), &drop(&1, message)) end
    :global.trans({__MODULE__, self()}, drop_all, [node()])
    :ok
  rescue
    _ -> :ok
  end

  defp drop(path, message) do
    with {:ok, old} <- File.read(path) do
      entries = String.split(old, Regex.compile!(@entry, "m"), trim: true)

      case Enum.reject(entries, &String.contains?(&1, lines(message))) do
        ^entries -> :ok
        [] -> File.rm(path)
        rest -> File.write(path, rest)
      end
    end
  end

  # Only a warning of this run counts: every start removes the file.
  defp contains?(path, message) do
    case File.read(path) do
      {:ok, old} -> String.contains?(old, lines(message))
      _ -> false
    end
  end

  defp entry(heading, message, env) do
    {{y, mo, d}, {h, mi, s}} = :calendar.local_time()
    stamp = :io_lib.format("~4..0B-~2..0B-~2..0B ~2..0B:~2..0B:~2..0B", [y, mo, d, h, mi, s])

    lines("#{stamp} #{heading}\n\n#{message}\n\nConfig: #{env["FLUXNET_CONFIG"]}\n")
  end

  # CRLF for Notepad on Windows.
  defp lines(text) do
    if match?({:win32, _}, :os.type()), do: String.replace(text, "\n", "\r\n"), else: text
  end

  defp write(path, text, modes) do
    File.mkdir_p(Path.dirname(path)) == :ok and File.write(path, text, modes) == :ok
  end

  @doc "Pass an application's start result on, recording why it failed."
  def check({:error, reason} = error) do
    report(describe(reason))
    error
  end

  def check(started), do: started

  @doc "Remove the files of an earlier failed start."
  @spec clear(%{optional(String.t()) => String.t()}) :: :ok
  def clear(env \\ System.get_env()) do
    Enum.each(paths(env), &File.rm/1)
  end

  @doc """
  The reason of a failed application start in one line: the part that could not
  start and why, without the supervisors around it.
  """
  @spec describe(term()) :: String.t()
  def describe(reason), do: describe(reason, nil)

  defp describe({:shutdown, {:failed_to_start_child, child, reason}}, _outer),
    do: describe(reason, child)

  defp describe({:shutdown, reason}, child), do: describe(reason, child)

  defp describe(reason, child) do
    part = if child, do: "#{inspect(child)}: ", else: ""

    case reason do
      :eaddrinuse ->
        part <>
          "a network port is already in use. Is another FluxNet (or another program) running?"

      {exception, _stack} when is_exception(exception) ->
        part <> Exception.message(exception)

      other ->
        part <> inspect(other, limit: 20, printable_limit: 500)
    end
  end

  # The service runs under erlsrv, which sets this variable; it may write to the
  # event log (it is LocalSystem).
  defp event_log(type, message, %{"ERLSRV_SERVICE_NAME" => _}) do
    with {:win32, _} <- :os.type(),
         {:ok, windows} <- windows_dir() do
      System.cmd(
        Path.join([windows, "System32", "eventcreate.exe"]),
        ~w(/L APPLICATION /T #{type} /SO FluxNet /ID 1 /D) ++
          [String.slice(message, 0, 1000)],
        stderr_to_stdout: true
      )
    end
  end

  defp event_log(_type, _message, _env), do: :ok

  # Windows' folder from the registry, where Windows keeps it: this runs as
  # LocalSystem, so nothing is looked up by name or through the environment.
  defp windows_dir do
    with {:ok, reg} <- :win32reg.open([:read]) do
      key = ~c"\\hklm\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion"

      result =
        with :ok <- :win32reg.change_key(reg, key),
             {:ok, dir} <- :win32reg.value(reg, ~c"SystemRoot"),
             do: {:ok, to_string(dir)}

      :win32reg.close(reg)
      result
    end
  end
end
