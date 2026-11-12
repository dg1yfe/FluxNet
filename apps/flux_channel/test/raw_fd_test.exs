defmodule FluxChannel.RawFdTest do
  @moduledoc """
  fd-passing from the real `flux_rawfd` helper. The raw socket needs root, so the
  handoff path is exercised in the helper's `--udp` mode (unprivileged): the
  helper opens a UDP socket, passes its fd via SCM_RIGHTS, and we confirm the
  wrapped socket is the *same*, live kernel socket by sending it a datagram and
  receiving it. Requires the helper to be built (`mix flux.rawfd`); built here in
  `setup_all` if missing, else the suite is skipped.
  """
  use ExUnit.Case, async: false
  # Unix-only: builds the Rust helper and passes an fd over AF_UNIX via SCM_RIGHTS.
  @moduletag :unix
  alias FluxChannel.RawFd

  @root Path.expand("../../..", __DIR__)
  @crate Path.join([@root, "sidecar", "flux_rawfd"])
  @helper Path.join([@crate, "target", "release", "flux_rawfd"])

  setup_all do
    unless File.exists?(@helper) do
      if System.find_executable("cargo") do
        System.cmd("cargo", ["build", "--release"], cd: @crate, stderr_to_stdout: true)
      end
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

    case :socket.recvfrom(sock, [], 2_000) do
      {:ok, {_from, "ping"}} ->
        :ok

      other ->
        # Seen rarely (3 in 60 full flux_channel runs, never reproduced since):
        # {:ok, {%{family: :unspec, addr: ""}, ""}}. OTP zeroes the source address
        # before recvfrom(), so that is the kernel returning 0 bytes with no
        # address -- what a connected *stream* socket at EOF returns, never an
        # AF_INET datagram socket. I.e. the fd number no longer named our UDP
        # socket (closed elsewhere and reused) -- suspected, not proven. Record
        # what the fd is now (getsockname is a kernel call) so a recurrence
        # settles it. Recurred once more (2026-11-12, a full umbrella run under
        # load); 15 runs of this file alone passed. Still open: not a timing
        # race in the test itself (the 2 s receive is ample on loopback).
        flunk("""
        expected the "ping" datagram on 127.0.0.1:#{port}, got #{inspect(other)}
        the wrapped fd now: sockname=#{inspect(:socket.sockname(sock))} \
        peername=#{inspect(:socket.peername(sock))}
        """)
    end

    :socket.close(tx)
    :socket.close(sock)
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
end
