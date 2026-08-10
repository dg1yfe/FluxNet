defmodule FluxChannel.FlexApiTest do
  @moduledoc """
  The FlexNet-API shim bridge, core side. The protocol codec is unit-tested, and
  the gateway is driven end-to-end by a TCP client speaking the exact wire format
  the `flux_flexapi` Rust sidecar speaks — so a real client round-trips through
  the whole gateway + backend path.
  """
  use ExUnit.Case, async: true

  alias FluxChannel.FlexApi.{Gateway, LoopbackBackend, Protocol}

  describe "Protocol" do
    test "take_frame handles partial and complete buffers" do
      assert :more = Protocol.take_frame(<<5::little-32, "abc">>)
      assert {:ok, "hello", "x"} = Protocol.take_frame(<<5::little-32, "hellox">>)
    end

    test "decode tags each op" do
      assert :init = Protocol.decode(<<0x01>>)
      assert {:connect, "DB0X-1"} = Protocol.decode(<<0x10, "DB0X-1\0trailing">>)
      assert {:send, 7, "hi"} = Protocol.decode(<<0x11, 7::little-16, "hi">>)

      assert {:send_ui, "DB0X", 0xF0, "beacon"} =
               Protocol.decode(<<0x12, "DB0X\0", 0xF0, "beacon">>)

      assert {:poll_rx, 3} = Protocol.decode(<<0x13, 3::little-16>>)
      assert :monitor_poll = Protocol.decode(<<0x18>>)
    end

    test "reply frames a status + payload" do
      assert <<3::little-32, 0, 9, 0>> = Protocol.reply(:ok, Protocol.u16(9))
      assert <<1::little-32, 1>> = Protocol.reply(:error)
    end
  end

  describe "Gateway end-to-end (loopback backend)" do
    setup do
      {:ok, gw} = Gateway.start_link(backend: LoopbackBackend, port: 0)
      on_exit(fn -> if Process.alive?(gw), do: GenServer.stop(gw) end)
      port = Gateway.port(gw)
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: 0])
      %{sock: sock}
    end

    test "connect, send and poll round-trip a client through the shim", %{sock: sock} do
      # ax_init
      assert {0, <<>>} = call(sock, 0x01, <<>>)

      # connect "DB0ABC" -> QSO number
      assert {0, <<qso::little-16>>} = call(sock, 0x10, "DB0ABC\0")
      assert qso == 1

      # send "hello" to the QSO
      assert {0, <<>>} = call(sock, 0x11, <<qso::little-16, "hello">>)

      # poll_rx -> the loopback peer echoed it back
      assert {0, "hello"} = call(sock, 0x13, <<qso::little-16>>)
      # draining leaves it empty
      assert {0, ""} = call(sock, 0x13, <<qso::little-16>>)
    end

    test "channel state reports the simulated port up", %{sock: sock} do
      assert {0, <<1>>} = call(sock, 0x15, <<0>>)
      assert {0, <<1>>} = call(sock, 0x16, <<0>>)
    end

    test "a second connect gets a distinct QSO", %{sock: sock} do
      assert {0, <<1, 0>>} = call(sock, 0x10, "DB0ABC\0")
      assert {0, <<2, 0>>} = call(sock, 0x10, "DB0DEF\0")
    end

    test "an unknown op is rejected", %{sock: sock} do
      assert {1, <<>>} = call(sock, 0x7F, <<>>)
    end
  end

  # One request/reply round-trip over the bridge wire format.
  defp call(sock, op, payload) do
    body = <<op, payload::binary>>
    :ok = :gen_tcp.send(sock, <<byte_size(body)::little-32, body::binary>>)
    {:ok, <<len::little-32>>} = :gen_tcp.recv(sock, 4)
    {:ok, <<status, rest::binary>>} = :gen_tcp.recv(sock, len)
    {status, rest}
  end
end
