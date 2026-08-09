defmodule FluxChannel.QsoLoopbackTest do
  @moduledoc """
  End-to-end: two `FluxCore.L2.Link` state machines complete a full connected-mode
  AX.25 QSO — SABM/UA connect, bidirectional I-frames (ack'd via RR), DISC/UA
  release — through the KISS codec (via `FluxChannel.Loopback`). This is the
  KISS-first vertical slice proving the whole stack works together.
  """
  use ExUnit.Case
  alias FluxChannel.Loopback
  alias FluxCore.L2.Link

  setup do
    {:ok, ch} = Loopback.start_link()
    me = self()

    {:ok, a} =
      Link.start_link(
        local: "AAA-1",
        remote: "BBB-2",
        owner: me,
        tx: fn bytes -> Loopback.tx(ch, :a, bytes) end,
        t1: 300,
        n2: 5
      )

    {:ok, b} =
      Link.start_link(
        local: "BBB-2",
        remote: "AAA-1",
        owner: me,
        tx: fn bytes -> Loopback.tx(ch, :b, bytes) end,
        t1: 300,
        n2: 5
      )

    :ok = Loopback.attach(ch, :a, a)
    :ok = Loopback.attach(ch, :b, b)
    %{a: a, b: b}
  end

  test "connect, exchange data both ways, disconnect", %{a: a, b: b} do
    # --- connect (A calls B) ---
    Link.connect(a)
    assert_receive {:l2, ^a, :connected}, 1000
    assert_receive {:l2, ^b, :connected}, 1000
    assert Link.state(a) == :connected
    assert Link.state(b) == :connected

    # --- data A -> B ---
    Link.send_data(a, "Hello, OM! de AAA")
    assert_receive {:l2, ^b, {:data, "Hello, OM! de AAA"}}, 1000

    # --- data B -> A ---
    Link.send_data(b, "72 es 73 de BBB")
    assert_receive {:l2, ^a, {:data, "72 es 73 de BBB"}}, 1000

    # --- disconnect (A releases) ---
    Link.disconnect(a)
    assert_receive {:l2, ^a, {:disconnected, _}}, 1000
    assert_receive {:l2, ^b, {:disconnected, _}}, 1000
    assert Link.state(a) == :disconnected
    assert Link.state(b) == :disconnected
  end

  test "multiple queued I-frames are delivered in order", %{a: a, b: b} do
    Link.connect(a)
    assert_receive {:l2, ^a, :connected}, 1000
    assert_receive {:l2, ^b, :connected}, 1000

    msgs = for i <- 1..6, do: "frame-#{i}"
    Enum.each(msgs, &Link.send_data(a, &1))

    for expected <- msgs do
      assert_receive {:l2, ^b, {:data, ^expected}}, 1000
    end
  end
end
