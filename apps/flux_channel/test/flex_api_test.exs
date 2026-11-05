defmodule FluxChannel.FlexApiTest do
  @moduledoc """
  The FlexNet-API shim bridge, core side. The action/push codec and the dispatch
  logic are unit-tested against the exact wire encodings the `flux_flexapi` Rust
  sidecar uses (`src/bridge.rs`). The Port transport itself (spawning the sidecar
  over stdin/stdout) is validated at runtime against the real binary.
  """
  use ExUnit.Case, async: true

  alias FluxChannel.FlexApi.{Dispatch, LoopbackBackend, Protocol}

  describe "Protocol" do
    test "decodes each action" do
      assert :init = Protocol.decode_action(<<0x01>>)

      # CONNECT = {u16 qso; port; mode; desc+0x11; own NUL; path} (bridge.rs)
      assert {:connect, 1, 0, "DB0ABC", %{own: "N0PAX-3", mode: 1, desc_mode: 1}} =
               Protocol.decode_action(<<0x10, 1::little-16, 0, 1, 1, "N0PAX-3\0DB0ABC">>)

      assert {:send, 7, 0xF0, "hi"} = Protocol.decode_action(<<0x11, 7::little-16, 0xF0, "hi">>)

      assert {:send_ui, 1, "DB0X", 0xF0, "beacon"} =
               Protocol.decode_action(<<0x12, 1, "DB0X\0", 0xF0, "beacon">>)

      assert {:disconnect, 3, :flush} = Protocol.decode_action(<<0x14, 3::little-16, 0>>)
      assert {:disconnect, 3, :abort} = Protocol.decode_action(<<0x14, 3::little-16, 1>>)
      assert {:disconnect, 3, :flush} = Protocol.decode_action(<<0x14, 3::little-16>>)
      assert {:disconnect, 3, :discard} = Protocol.decode_action(<<0x14, 3::little-16, 2>>)
      assert {:disconnect, 3, :release} = Protocol.decode_action(<<0x14, 3::little-16, 3>>)
      assert {:drop, 3, 7} = Protocol.decode_action(<<0x1A, 3::little-16, 7::little-16>>)
      assert {:set_link, 3, 9} = Protocol.decode_action(<<0x1B, 3, 0, 9, 0>>)
      assert {:tx_raw, 2, "ax25"} = Protocol.decode_action(<<0x1C, 2, "ax25">>)
      assert {:monitor_set, true} = Protocol.decode_action(<<0x17, 1>>)
      assert {:set_pid, 4, 0xCC} = Protocol.decode_action(<<0x15, 4::little-16, 0xCC>>)

      assert {:resp_dm, 1, "N0PAX-3", "N0NOD DB0ABC"} =
               Protocol.decode_action(<<0x16, 1, "N0PAX-3\0N0NOD DB0ABC">>)

      # ACCEPT / REFUSE = {u16 qso; u16 ref}
      assert {:accept, 3, 0x0102} = Protocol.decode_action(<<0x18, 3, 0, 2, 1>>)
      assert {:refuse, 3, 7} = Protocol.decode_action(<<0x19, 3::little-16, 7::little-16>>)

      assert {:unknown, 0x7F, ""} = Protocol.decode_action(<<0x7F>>)
    end

    test "encodes each push (matching the sidecar's reader)" do
      assert <<0x80, 5::little-16, 0xF0, "hi">> = Protocol.encode_push({:rx, 5, 0xF0, "hi"})
      assert <<0x81, 5::little-16, 1>> = Protocol.encode_push({:link_state, 5, 1})
      assert <<0x82, 0, 3>> = Protocol.encode_push({:ch_state, 0, 3})
      assert <<0x85, 1, "6PACK COM1", 0>> = Protocol.encode_push({:ident, 1, "6PACK COM1"})
      assert <<0x83, 2, 0, "mon">> = Protocol.encode_push({:monitor, 2, :rx, "mon"})
      assert <<0x83, 2, 1, "mon">> = Protocol.encode_push({:monitor, 2, :tx, "mon"})
      assert <<0x86, 3, "ax25">> = Protocol.encode_push({:rx_frame, 3, "ax25"})
      assert <<0x87, 2, 1, 4, "sabm">> = Protocol.encode_push({:incoming, 0x0102, 4, "sabm"})
      assert <<0x88>> = Protocol.encode_push(:ready)
      assert <<0x89, 3, 0, 2, 0x10>> = Protocol.encode_push({:tx_status, 3, 2, 0x10})
      assert <<0x89, 3, 0, 255, 0>> = Protocol.encode_push({:tx_status, 3, 999, 0})

      assert <<0x84, "DB0FBB\0#0\0", 5, 2>> =
               Protocol.encode_push({:routes, [{"DB0FBB", "#0", 5, 2}]})
    end
  end

  describe "Dispatch + LoopbackBackend" do
    setup do
      {:ok, state} = LoopbackBackend.init([])
      %{state: state}
    end

    test "connect action yields a link_state push", %{state: state} do
      {pushes, _state} =
        Dispatch.on_action(<<0x10, 1::little-16, 0, 1, 1, "\0DB0ABC">>, LoopbackBackend, state)

      assert pushes == [Protocol.encode_push({:link_state, 1, 5})], "5 = connected"
    end

    test "send action echoes back as an rx push for the same QSO", %{state: state} do
      {pushes, _state} =
        Dispatch.on_action(<<0x11, 42::little-16, 0, "hello">>, LoopbackBackend, state)

      assert pushes == [<<0x80, 42::little-16, 0xF0, "hello">>]
    end

    test "init yields only READY (loopback has no ports), monitor_set nothing", %{state: state} do
      assert {[<<0x88>>], _} = Dispatch.on_action(<<0x01>>, LoopbackBackend, state),
             "INIT's pushes end with READY"

      assert {[], _} = Dispatch.on_action(<<0x17, 1>>, LoopbackBackend, state)
    end

    test "on_info is a no-op for a backend without handle_info/2", %{state: state} do
      assert {[], ^state} = Dispatch.on_info({:l2, self(), :connected}, LoopbackBackend, state)
    end
  end
end
