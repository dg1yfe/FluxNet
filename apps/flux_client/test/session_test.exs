defmodule FluxClient.SessionTest do
  @moduledoc "Two sessions complete a QSO through the loopback channel."
  use ExUnit.Case, async: true
  alias FluxChannel.Loopback
  alias FluxClient.Session

  test "connect, exchange text, disconnect via Session events" do
    {:ok, ch} = Loopback.start_link()
    me = self()

    {:ok, a} =
      Session.start_link(
        local: "AAA-1",
        remote: "BBB-2",
        notify: me,
        tx: fn bytes -> Loopback.tx(ch, :a, bytes) end,
        on_link: fn link -> Loopback.attach(ch, :a, link) end
      )

    {:ok, b} =
      Session.start_link(
        local: "BBB-2",
        remote: "AAA-1",
        notify: me,
        tx: fn bytes -> Loopback.tx(ch, :b, bytes) end,
        on_link: fn link -> Loopback.attach(ch, :b, link) end
      )

    Session.connect(a)
    assert_receive {:flux, ^a, :connected}, 1_000
    assert_receive {:flux, ^b, :connected}, 1_000
    assert Session.connected?(a)

    Session.send_text(a, "hello from A\r")
    assert_receive {:flux, ^b, {:data, "hello from A\r"}}, 1_000

    Session.send_text(b, "hi A, de B\r")
    assert_receive {:flux, ^a, {:data, "hi A, de B\r"}}, 1_000

    Session.disconnect(a)
    assert_receive {:flux, ^a, {:disconnected, _}}, 1_000
    assert_receive {:flux, ^b, {:disconnected, _}}, 1_000
    refute Session.connected?(a)
  end
end
