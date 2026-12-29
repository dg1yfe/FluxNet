defmodule FluxChannel.RawFd do
  @moduledoc """
  Obtain a raw IP socket from the privileged `flux_rawfd` helper without the core
  ever being privileged (FD-4 / FD-12).

  The BEAM runs unprivileged; opening `SOCK_RAW` (for the AXIP channel) needs
  `CAP_NET_RAW`/root, which only the small `flux_rawfd` helper carries. `open/1`:

    1. creates a private AF_UNIX stream listener in a `0700` temp dir,
    2. spawns the helper, pointing it at that socket,
    3. the helper opens the raw socket and sends its fd back via `SCM_RIGHTS`,
    4. `recvmsg/5` receives the fd; `:socket.open(fd, …)` wraps it as an OTP
       `:socket` of the right domain/type/protocol,
    5. the listener + temp dir are cleaned up and the ready socket returned.

  The helper keeps its own copy of the fd until we close the connection, and then
  exits. That order matters: on macOS an fd whose only reference is in flight can
  be shut down by the kernel, which leaves a socket that never receives anything
  (see `docs/known-issues.md`). After the helper's exit the wrapped socket keeps
  working in the core (using an already-open raw socket needs no privilege).

  Known issue: the received fd itself is never closed (one leaked fd per `open/1`;
  `:socket.open/2` dups it). See `docs/known-issues.md`.

  ## Options
    * `:mode` — `:raw` (default; AX.25 raw IP, proto 93) or `:udp` (an ordinary
      UDP socket — needs no privilege, used to test this path)
    * `:helper` — path to the `flux_rawfd` binary (default: `priv/flux_rawfd`,
      overridable via `config :flux_channel, :rawfd_helper`)
    * `:timeout` — per-step timeout in ms (default 5000)
  """

  @ax25_proto 93

  @spec open(keyword()) :: {:ok, :socket.socket()} | {:error, term()}
  def open(opts \\ []) do
    mode = Keyword.get(opts, :mode, :raw)
    helper = Keyword.get(opts, :helper) || helper_path()
    timeout = Keyword.get(opts, :timeout, 5_000)

    cond do
      is_nil(helper) -> {:error, :helper_not_configured}
      not File.exists?(helper) -> {:error, {:helper_missing, helper}}
      true -> request_fd(helper, mode, timeout)
    end
  end

  @doc "Resolve the configured/default helper path (`nil` if it can't be located)."
  @spec helper_path() :: String.t() | nil
  def helper_path do
    case Application.get_env(:flux_channel, :rawfd_helper) do
      path when is_binary(path) ->
        path

      _ ->
        case :code.priv_dir(:flux_channel) do
          {:error, _} -> nil
          dir -> Path.join(to_string(dir), "flux_rawfd")
        end
    end
  end

  # ---- internals ---------------------------------------------------------------
  defp request_fd(helper, mode, timeout) do
    with {:ok, dir} <- make_priv_dir() do
      path = Path.join(dir, "rawfd.sock")

      case :socket.open(:local, :stream) do
        {:ok, listener} ->
          try do
            do_exchange(listener, path, helper, mode, timeout)
          after
            :socket.close(listener)
            File.rm_rf(dir)
          end

        {:error, _} = err ->
          File.rm_rf(dir)
          err
      end
    end
  end

  defp do_exchange(listener, path, helper, mode, timeout) do
    :ok = :socket.bind(listener, %{family: :local, path: path})
    :ok = :socket.listen(listener)

    args = if mode == :udp, do: [path, "--udp"], else: [path]
    task = Task.async(fn -> System.cmd(helper, args, stderr_to_stdout: true) end)

    result =
      with {:ok, conn} <- :socket.accept(listener, timeout),
           {:ok, fd} <- recv_and_close(conn, timeout) do
        wrap(fd, mode)
      end

    finish(result, task, timeout)
  end

  # If the exchange failed, surface the helper's own exit/stderr when it explains
  # the failure (e.g. "need CAP_NET_RAW" when unprivileged).
  defp finish({:ok, _} = ok, task, timeout) do
    _ = Task.yield(task, timeout) || Task.shutdown(task)
    ok
  end

  defp finish({:error, reason}, task, timeout) do
    case Task.yield(task, timeout) || Task.shutdown(task) do
      {:ok, {out, code}} when code != 0 -> {:error, {:helper_failed, code, String.trim(out)}}
      _ -> {:error, reason}
    end
  end

  # Closing the connection releases the helper, so it happens on failure too.
  defp recv_and_close(conn, timeout) do
    recv_fd(conn, timeout)
  after
    :socket.close(conn)
  end

  defp recv_fd(conn, timeout) do
    case :socket.recvmsg(conn, 64, 1024, [], timeout) do
      {:ok, msg} ->
        case extract_fd(msg) do
          nil -> {:error, :no_fd_received}
          fd -> {:ok, fd}
        end

      {:error, _} = err ->
        err
    end
  end

  defp extract_fd(%{ctrl: ctrl}) do
    Enum.find_value(ctrl, fn
      %{level: :socket, type: :rights, data: <<fd::native-32, _::binary>>} -> fd
      _ -> false
    end)
  end

  defp extract_fd(_), do: nil

  defp wrap(fd, :udp), do: :socket.open(fd, %{domain: :inet, type: :dgram, protocol: :udp})
  defp wrap(fd, :raw), do: :socket.open(fd, %{domain: :inet, type: :raw, protocol: @ax25_proto})

  @doc false
  def make_priv_dir(next_id \\ fn -> System.unique_integer([:positive]) end) do
    base = Path.join(System.tmp_dir!(), "flux_rawfd")
    File.mkdir_p!(base)
    # A unique 0700 subdir so the handoff socket isn't reachable by other users.
    dir = Path.join(base, "s#{next_id.()}")

    case File.mkdir(dir) do
      :ok ->
        _ = File.chmod(dir, 0o700)
        {:ok, dir}

      # Left behind by a VM that was killed: the numbers start over in each VM.
      {:error, :eexist} ->
        make_priv_dir(next_id)

      err ->
        err
    end
  end
end
