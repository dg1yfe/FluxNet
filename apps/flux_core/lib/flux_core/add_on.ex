defmodule FluxCore.AddOn do
  @moduledoc """
  The optional parts of a station (add-ons): the FlexNet API, IP over AX.25,
  host mode, the web console, a modem's helper program. An add-on that fails
  never stops the station: the ports and the node keep running, the add-on is
  started again, each time later (after 5 s, doubling up to 5 minutes), and the
  operator is told once, in the log and in `last-error.txt`
  (`FluxCore.StartError.warn/2`). One that ran for 10 minutes starts over: it
  counts as recovered, its warning is taken out of the file and one log line
  says so.

  `wrap/2` puts a child spec under such a guard. A process that has to outlive
  its helper program counts the attempts with `retry/1`, `up/1` and `failed/1`,
  warns with `tell/4`, and after `watch/1` hands `:add_on_stable` to
  `recovered/2`.

  The timing can be set with `config :flux_core, :add_on, first_ms:, max_ms:,
  stable_ms:` (tests).
  """
  use GenServer
  require Logger
  alias FluxCore.StartError

  defmodule Retry do
    @moduledoc false
    defstruct first_ms: 5_000,
              max_ms: 300_000,
              stable_ms: 600_000,
              next_ms: nil,
              up_at: nil,
              told: false,
              # the warning that is out
              message: nil
  end

  @typedoc "Why an add-on is down and what the operator can do about it."
  @type explain :: (term() -> {String.t(), String.t()})

  # ---- counting the attempts ---------------------------------------------------
  @doc false
  def retry(opts \\ []),
    do: struct!(Retry, Keyword.merge(Application.get_env(:flux_core, :add_on, []), opts))

  @doc false
  # The add-on has been started.
  def up(%Retry{} = r), do: %{r | up_at: now()}

  @doc false
  # It failed: how long to wait, and whether the operator has to be told.
  def failed(%Retry{} = r) do
    r =
      if r.up_at && now() - r.up_at >= r.stable_ms,
        do: %{r | next_ms: nil, told: false},
        else: r

    delay = r.next_ms || r.first_ms
    {delay, not r.told, %{r | next_ms: min(delay * 2, r.max_ms), up_at: nil, told: true}}
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc false
  # It runs: with a warning out, `:add_on_stable` comes to the caller once it
  # has run long enough to count as recovered.
  def watch(%Retry{message: nil}), do: :ok
  def watch(%Retry{} = r), do: Process.send_after(self(), :add_on_stable, r.stable_ms)

  @doc false
  # `:add_on_stable` came: if it has run that long since it was last started,
  # take the warning back. A later failure is a new one.
  def recovered(%Retry{message: message, up_at: up_at} = r, what)
      when is_binary(message) and is_integer(up_at) do
    if now() - up_at >= r.stable_ms do
      StartError.recovered(message)
      Logger.info("#{what} is available again.")
      %{r | message: nil, told: false, next_ms: nil}
    else
      r
    end
  end

  def recovered(%Retry{} = r, _what), do: r

  # ---- telling the operator ----------------------------------------------------
  @doc "One warning: what is missing, why, and what to do about it."
  def tell(%Retry{} = r, what, cause, remedy) do
    message =
      "#{what} is not available: #{String.trim_trailing(cause, ".")}. The station runs without it and " <>
        "tries again now and then. #{remedy}"

    message = message |> String.replace(~r/\s*[\r\n]+\s*/, " ") |> String.trim()
    Logger.warning(message)
    StartError.warn(message)
    %{r | message: message}
  end

  # ---- helper programs (ports) -------------------------------------------------
  @doc false
  # Port.command/2 for a helper that may have ended already.
  def command(port, data) do
    Port.command(port, data)
  rescue
    ArgumentError -> false
  end

  @doc false
  # The helper's port closed with `reason` (a write to it failed): its exit
  # status, if that still comes.
  def exit_status(port, reason) do
    receive do
      {^port, {:exit_status, status}} -> status
    after
      500 -> reason
    end
  end

  # ---- the guard ---------------------------------------------------------------
  @doc """
  `spec` under a guard. Options: `:what` (the name in the warning), `:explain`
  (`t:explain/0`) and the timing of `retry/1`.
  """
  def wrap(spec, opts) do
    child = Supervisor.child_spec(spec, [])
    # a supervisor is given the time it takes to stop
    stop_ms = if Map.get(child, :type) == :supervisor, do: :infinity, else: 8_000

    %{
      id: child.id,
      start: {__MODULE__, :start_link, [[start: child.start, stop_ms: stop_ms] ++ opts]},
      shutdown: if(stop_ms == :infinity, do: :infinity, else: 10_000)
    }
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {start, opts} = Keyword.pop!(opts, :start)
    {what, opts} = Keyword.pop!(opts, :what)
    {explain, opts} = Keyword.pop!(opts, :explain)
    {stop_ms, opts} = Keyword.pop!(opts, :stop_ms)

    # started here, so the station comes up in its usual order
    {:ok,
     start_add_on(%{
       start: start,
       what: what,
       explain: explain,
       stop_ms: stop_ms,
       retry: retry(opts),
       pid: nil
     })}
  end

  @impl true
  def handle_info(:retry, %{pid: nil} = s), do: {:noreply, start_add_on(s)}

  def handle_info(:add_on_stable, %{pid: pid} = s) when is_pid(pid),
    do: {:noreply, %{s | retry: recovered(s.retry, s.what)}}

  def handle_info({:EXIT, pid, reason}, %{pid: pid} = s) when is_pid(pid),
    do: {:noreply, down(%{s | pid: nil}, reason)}

  # a failed start's process, or a late message of an earlier one
  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, %{pid: pid, stop_ms: stop_ms}) when is_pid(pid) do
    Process.exit(pid, :shutdown)

    receive do
      {:EXIT, ^pid, _} -> :ok
    after
      stop_ms -> Process.exit(pid, :kill)
    end
  end

  def terminate(_reason, _s), do: :ok

  defp start_add_on(%{start: {mod, fun, args}} = s) do
    result =
      try do
        apply(mod, fun, args)
      catch
        kind, reason -> {:error, Exception.format_banner(kind, reason, __STACKTRACE__)}
      end

    case result do
      {:ok, pid} -> started(s, pid)
      {:ok, pid, _info} -> started(s, pid)
      :ignore -> down(s, :ignore)
      {:error, reason} -> down(s, reason)
    end
  end

  defp started(s, pid) do
    retry = up(s.retry)
    watch(retry)
    %{s | pid: pid, retry: retry}
  end

  defp down(s, reason) do
    {delay, tell?, retry} = failed(s.retry)
    {cause, remedy} = s.explain.(reason)

    retry =
      if tell? do
        tell(retry, s.what, cause, remedy)
      else
        Logger.debug("#{s.what} is still not available: #{cause}")
        retry
      end

    Process.send_after(self(), :retry, delay)
    %{s | retry: retry}
  end
end
