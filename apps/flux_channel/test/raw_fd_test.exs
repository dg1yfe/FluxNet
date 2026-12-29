defmodule FluxChannel.RawFdTest do
  @moduledoc """
  fd-passing from the real `flux_rawfd` helper. The raw socket needs root, so the
  handoff path is exercised in the helper's `--udp` mode (unprivileged): the
  helper opens a UDP socket, passes its fd via SCM_RIGHTS, and we confirm the
  wrapped socket is the *same*, live kernel socket by sending it a datagram and
  receiving it. Requires the helper to be built (`mix flux.rawfd`); brought up to
  date here in `setup_all` if `cargo` is there.
  """
  use ExUnit.Case, async: false
  # Unix-only: builds the Rust helper and passes an fd over AF_UNIX via SCM_RIGHTS.
  @moduletag :unix
  alias FluxChannel.RawFd

  @root Path.expand("../../..", __DIR__)
  @crate Path.join([@root, "sidecar", "flux_rawfd"])
  @helper Path.join([@crate, "target", "release", "flux_rawfd"])

  setup_all do
    # Always, not only when missing: an old helper would be tested otherwise.
    if System.find_executable("cargo") do
      System.cmd("cargo", ["build", "--release"], cd: @crate, stderr_to_stdout: true)
    end

    if File.exists?(@helper), do: {:ok, helper: @helper}, else: {:ok, skip: true}
  end

  test "receives a live socket fd from the helper (udp mode)", ctx do
    if ctx[:skip], do: flunk("flux_rawfd not built; run `mix flux.rawfd`")

    {:ok, sock} = RawFd.open(mode: :udp, helper: ctx.helper)
    {:ok, %{addr: {127, 0, 0, 1}, port: port}} = :socket.sockname(sock)
    assert port > 0

    # Prove it is a working socket: send it a datagram and receive it.
    {:ok, tx} = :socket.open(:inet, :dgram, :udp)
    :ok = :socket.sendto(tx, "ping", %{family: :inet, port: port, addr: {127, 0, 0, 1}})

    assert {:ok, {_from, "ping"}} = :socket.recvfrom(sock, [], 2_000)

    :socket.close(tx)
    :socket.close(sock)
  end

  # On macOS a socket whose only reference is in flight is shut down for receiving
  # when a Unix socket closes, e.g. the exiting helper's own. So the helper must
  # still hold it when the core is slow to take it.
  test "the helper holds the fd until the core has taken it", ctx do
    if ctx[:skip], do: flunk("flux_rawfd not built; run `mix flux.rawfd`")
    {conn, helper} = start_helper(ctx.helper)

    refute Task.yield(helper, 300), "the helper exited with the fd still in flight"

    {:ok, %{ctrl: [%{type: :rights, data: <<fd::native-32>>}]}} =
      :socket.recvmsg(conn, 64, 1024, [], 2_000)

    :socket.close(conn)
    assert {:ok, {_port, 0}} = Task.yield(helper, 5_000)

    {:ok, sock} = :socket.open(fd, %{domain: :inet, type: :dgram, protocol: :udp})
    {:ok, addr} = :socket.sockname(sock)
    {:ok, tx} = :socket.open(:inet, :dgram, :udp)
    :ok = :socket.sendto(tx, "ping", addr)
    assert {:ok, {_from, "ping"}} = :socket.recvfrom(sock, [], 2_000)
    :socket.close(tx)
    :socket.close(sock)
  end

  test "the helper exits when the core goes away without taking the fd", ctx do
    if ctx[:skip], do: flunk("flux_rawfd not built; run `mix flux.rawfd`")
    {conn, helper} = start_helper(ctx.helper)
    :socket.close(conn)
    assert {:ok, {_out, _code}} = Task.yield(helper, 5_000)
  end

  test "steps over a temp directory left behind by a killed VM" do
    id = "test#{System.unique_integer([:positive])}"
    {:ok, left} = RawFd.make_priv_dir(fn -> id end)
    on_exit(fn -> File.rm_rf(left) end)

    ids = start_supervised!({Agent, fn -> [id, id <> "b"] end})
    next = fn -> Agent.get_and_update(ids, fn [h | t] -> {h, t} end) end
    assert {:ok, dir} = RawFd.make_priv_dir(next)
    on_exit(fn -> File.rm_rf(dir) end)
    assert dir == left <> "b"
  end

  test "reports a missing helper binary" do
    assert {:error, {:helper_missing, "/no/such/flux_rawfd"}} =
             RawFd.open(helper: "/no/such/flux_rawfd")
  end

  test "raw mode surfaces the helper's failure when unprivileged", ctx do
    if ctx[:skip], do: flunk("flux_rawfd not built; run `mix flux.rawfd`")

    # Unprivileged: the helper cannot open SOCK_RAW and exits non-zero, which is
    # reported (not hung/crashed). Running as root, it would succeed instead.
    case RawFd.open(mode: :raw, helper: ctx.helper) do
      {:ok, sock} ->
        :socket.close(sock)

      {:error, {:helper_failed, code, msg}} ->
        assert code != 0
        assert msg =~ "CAP_NET_RAW" or msg =~ "socket"
    end
  end

  # Plays the core up to the accepted connection, with the fd not yet received.
  defp start_helper(helper) do
    dir = Path.join(System.tmp_dir!(), "rawfd_test#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    path = Path.join(dir, "s")
    {:ok, listener} = :socket.open(:local, :stream)
    :ok = :socket.bind(listener, %{family: :local, path: path})
    :ok = :socket.listen(listener)
    task = Task.async(fn -> System.cmd(helper, [path, "--udp"], stderr_to_stdout: true) end)
    {:ok, conn} = :socket.accept(listener, 5_000)
    :socket.close(listener)
    {conn, task}
  end
end
