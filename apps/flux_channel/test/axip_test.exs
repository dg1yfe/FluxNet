defmodule FluxChannel.AXIPTest do
  @moduledoc """
  AXIP (AX.25 over raw IP proto 93). The raw socket needs root, so the datapath
  is exercised without one: the channel is started with `open?: false` and fed
  synthetic IP datagrams via `{:axip_rx, ...}` (exactly what the receiver process
  delivers), proving IP-header stripping, source-IP peer auth, FCS verification,
  decoding and routing. `strip_ip_header/1` is unit-tested directly, and the
  privileged open path is smoke-tested tolerantly.
  """
  use ExUnit.Case, async: true
  alias FluxChannel.AXIP
  alias FluxCore.AX25.{Address, Frame}

  # Minimal well-formed IPv4 datagram carrying `body`, from `src`, with `ihl_words`
  # 32-bit words of header (5 = no options, 20 bytes).
  defp ipv4({a, b, c, d} = _src, body, ihl_words \\ 5) do
    total = ihl_words * 4 + byte_size(body)

    base =
      <<4::4, ihl_words::4, 0, total::16, 0::16, 0::16, 64, 93, 0::16, a, b, c, d, 44, 0, 0, 1>>

    options = :binary.copy(<<0>>, (ihl_words - 5) * 4)
    base <> options <> body
  end

  defp ui(dest, src, text) do
    %{Frame.ui(text, 0xF0) | dest: Address.parse(dest), src: Address.parse(src)}
    |> Frame.encode()
  end

  describe "strip_ip_header/1" do
    test "extracts source IP and payload from a 20-byte header" do
      assert {:ok, {10, 0, 0, 7}, "PAYLOAD"} =
               AXIP.strip_ip_header(ipv4({10, 0, 0, 7}, "PAYLOAD"))
    end

    test "honours IHL when the header carries options" do
      pkt = ipv4({192, 168, 1, 9}, "BODY", 6)
      assert {:ok, {192, 168, 1, 9}, "BODY"} = AXIP.strip_ip_header(pkt)
    end

    test "rejects non-IPv4 and truncated packets" do
      assert :error = AXIP.strip_ip_header(<<0x60, 0, 0, 0>>)
      # claims IHL 6 (24 bytes) but only 20 present
      assert :error = AXIP.strip_ip_header(<<4::4, 6::4, 0::size(18)-unit(8)>>)
      assert :error = AXIP.strip_ip_header(<<>>)
    end
  end

  describe "receive pipeline (no raw socket)" do
    setup do
      {:ok, ch} = AXIP.start_link(open?: false, peers: [{192, 0, 2, 10}])
      :ok = AXIP.monitor(ch, self())
      %{ch: ch}
    end

    test "accepts an authenticated datagram and delivers the frame", %{ch: ch} do
      body = FluxNative.fcs_append(ui("DEST-1", "SRC-1", "hi over axip"))
      send(ch, {:axip_rx, %{}, ipv4({192, 0, 2, 10}, body)})
      assert_receive {:ax25_monitor, %Frame{type: :ui, info: "hi over axip"}}, 1_000
    end

    test "drops a datagram from an unconfigured source IP", %{ch: ch} do
      body = FluxNative.fcs_append(ui("DEST-1", "SRC-1", "spoofed"))
      send(ch, {:axip_rx, %{}, ipv4({203, 0, 113, 5}, body)})
      refute_receive {:ax25_monitor, _}, 200
    end

    test "drops a datagram with a bad FCS", %{ch: ch} do
      # append a wrong checksum instead of the real FCS
      bad = ui("DEST-1", "SRC-1", "corrupt") <> <<0, 0>>
      send(ch, {:axip_rx, %{}, ipv4({192, 0, 2, 10}, bad)})
      refute_receive {:ax25_monitor, _}, 200
    end
  end

  describe "raw socket acquisition" do
    # Unix-only: raw sockets + the AF_UNIX/SCM_RIGHTS helper. The header/pipeline
    # tests above are pure and run everywhere.
    @describetag :unix
    test ":direct mode tolerates either privilege state" do
      Process.flag(:trap_exit, true)

      case AXIP.start_link(socket_source: :direct, peers: []) do
        {:ok, pid} ->
          # running as root: a real raw socket opened in-process
          assert Process.alive?(pid)
          GenServer.stop(pid)

        {:error, {:socket_open, reason}} ->
          # unprivileged (the usual case): reported, not crashed
          assert reason in [:eperm, :eacces]
      end
    end

    test ":helper mode reports a missing helper binary" do
      Process.flag(:trap_exit, true)

      assert {:error, {:socket_open, {:helper_missing, _}}} =
               AXIP.start_link(socket_source: :helper, helper: "/no/such/flux_rawfd", peers: [])
    end
  end
end
