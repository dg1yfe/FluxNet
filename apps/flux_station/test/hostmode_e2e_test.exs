defmodule FluxStation.HostmodeE2ETest do
  @moduledoc """
  Host mode end to end: station A (a FluxStation with an AXUDP port and a
  `[[hostmode]]` TCP listener) and station B (an AXUDP channel with its own
  host-mode listener) on loopback. A host-mode client on A connects to B,
  data goes both ways, A's monitor shows the QSO, A disconnects.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.AXUDP
  alias FluxCore.Config

  defp free_port do
    {:ok, l} = :gen_tcp.listen(0, [])
    {:ok, p} = :inet.port(l)
    :gen_tcp.close(l)
    p
  end

  # One host frame out, exactly one response back.
  defp cmd(sock, ch, text), do: xfer(sock, <<ch, 1, byte_size(text) - 1>> <> text)
  defp data(sock, ch, d), do: xfer(sock, <<ch, 0, byte_size(d) - 1>> <> d)

  defp xfer(sock, frame) do
    :ok = :gen_tcp.send(sock, frame)
    resp(sock)
  end

  defp resp(sock) do
    {:ok, <<ch, code>>} = :gen_tcp.recv(sock, 2, 2_000)

    case code do
      0 -> {ch, 0, ""}
      c when c in 1..5 -> {ch, c, until_nul(sock, "")}
      c when c in 6..7 -> {ch, c, counted(sock)}
    end
  end

  defp until_nul(sock, acc) do
    case :gen_tcp.recv(sock, 1, 2_000) do
      {:ok, <<0>>} -> acc
      {:ok, b} -> until_nul(sock, acc <> b)
    end
  end

  defp counted(sock) do
    {:ok, <<n>>} = :gen_tcp.recv(sock, 1, 2_000)
    {:ok, d} = :gen_tcp.recv(sock, n + 1, 2_000)
    d
  end

  # Poll channel `ch` with G until something other than "nothing" arrives.
  defp poll(sock, ch, tries \\ 40) do
    case cmd(sock, ch, "G") do
      {^ch, 0, ""} when tries > 0 ->
        Process.sleep(50)
        poll(sock, ch, tries - 1)

      r ->
        r
    end
  end

  defp client(port) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    :ok = :gen_tcp.send(sock, <<0x1B, "JHOST1", 0x0D>>)
    {:ok, "* JHOST1\r\n"} = :gen_tcp.recv(sock, 10, 2_000)
    sock
  end

  test "connect, data both ways, monitor, disconnect" do
    a_tcp = free_port()

    config =
      Config.from_map(%{
        "mycall" => "N0AAA",
        "timing" => %{"t1" => 500, "t1_max" => 2_000},
        "port" => [%{"type" => "axudp", "port" => 0}],
        "hostmode" => [%{"port" => 0, "tcp" => a_tcp, "channels" => 4}]
      })

    start_supervised!({FluxStation, config})
    a_chan = Process.whereis(FluxStation.channel_name(0))

    b_chan = start_supervised!({AXUDP, port: 0, peers: []}, id: :b)
    :ok = AXUDP.add_peer(b_chan, ~c"127.0.0.1", AXUDP.port(a_chan))
    :ok = AXUDP.add_peer(a_chan, ~c"127.0.0.1", AXUDP.port(b_chan))

    b_hm =
      start_supervised!(
        {FluxHostmode.Listener,
         port: 0,
         mod: AXUDP,
         channel: b_chan,
         mycall: "N0BBB",
         link_opts: [t1: 500, t1_max: 2_000]},
        id: :b_hm
      )

    a = client(a_tcp)
    b = client(FluxHostmode.Listener.port(b_hm))

    # the own call is the station's; the channel count is the configured 4
    assert cmd(a, 0, "I") == {0, 1, "N0AAA"}
    assert cmd(a, 0, "Y") == {0, 1, "4 (0)"}
    assert cmd(a, 0, "M IUSC") == {0, 0, ""}

    assert cmd(a, 1, "C N0BBB") == {1, 0, ""}
    assert poll(a, 1) == {1, 3, "(1) CONNECTED to N0BBB"}
    assert poll(b, 1) == {1, 3, "(1) CONNECTED to N0AAA"}

    assert data(a, 1, "hello B\r") == {1, 0, ""}
    assert poll(b, 1) == {1, 7, "hello B\r"}
    assert data(b, 1, "hello A\r") == {1, 0, ""}
    assert poll(a, 1) == {1, 7, "hello A\r"}

    # A's monitor saw the SABM it sent and B's I frame with its info
    mon = drain(a, [])
    assert "fm N0AAA to N0BBB ctl SABM+" in mon
    assert Enum.any?(mon, &String.starts_with?(&1, "fm N0BBB to N0AAA ctl I"))
    assert "hello A\r" in mon

    assert cmd(a, 1, "D") == {1, 0, ""}
    assert poll(a, 1) == {1, 3, "(1) DISCONNECTED fm N0BBB"}
    assert poll(b, 1) == {1, 3, "(1) DISCONNECTED fm N0AAA"}

    :gen_tcp.close(a)
    :gen_tcp.close(b)
  end

  # Channel-0 G until nothing is left: the monitor headers and infos.
  defp drain(sock, acc) do
    case cmd(sock, 0, "G") do
      {0, 0, ""} -> Enum.reverse(acc)
      {0, _code, text} -> drain(sock, [text | acc])
    end
  end
end
