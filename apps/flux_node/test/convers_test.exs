defmodule FluxNode.ConversTest do
  use ExUnit.Case, async: false

  alias FluxNode.Convers

  setup do
    start_supervised!({Convers, flush_ms: 60})
    %{a: user("N0AAAA-1"), b: user("N0BBBB"), c: user("N0CCCC")}
  end

  defp user(call) do
    parent = self()

    pid =
      spawn_link(fn ->
        Process.monitor(parent)
        :ok = Convers.register(call)
        send(parent, {:ready, self()})
        user_loop(parent)
      end)

    assert_receive {:ready, ^pid}
    pid
  end

  defp user_loop(parent) do
    receive do
      {:act, from, ref, fun} ->
        send(from, {ref, fun.()})
        user_loop(parent)

      {:convers, bytes} ->
        send(parent, {:heard, self(), bytes})
        user_loop(parent)

      {:DOWN, _ref, :process, ^parent, _reason} ->
        :ok

      :stop ->
        :ok
    end
  end

  defp call(user, fun) do
    ref = make_ref()
    send(user, {:act, self(), ref, fun})
    assert_receive {^ref, result}
    result
  end

  defp input(user, data), do: call(user, fn -> Convers.input(data) end)

  defp join(user, ch) do
    call(user, &Convers.enter/0)
    assert :convers == input(user, Integer.to_string(ch) <> "\r")
    assert_receive {:heard, ^user, "\r*** starting convers\r"}, 250
  end

  test "initial listing, byte-oriented channel selection, invalid answer exits", %{
    a: a,
    b: b,
    c: c
  } do
    join(b, 7)

    assert call(a, &Convers.enter/0) ==
             "users:\r---: N0AAAA    7: N0BBBB  ---: N0CCCC  \rchannel? "

    assert :convers == input(a, "007xyz\r/q\r")
    assert_receive {:heard, ^a, "\r*** starting convers\r"}
    assert_receive {:heard, ^b, "<N0AAAA>:  *** Logon\r"}, 250
    refute_receive {:heard, ^c, _}, 15

    for data <- ["\r", " 7\r", "-1\r", "/q\r", "256\r"] do
      call(c, &Convers.enter/0)
      assert :command == input(c, data)
      assert_receive {:heard, ^c, "\r=>"}
    end
  end

  test "listing wraps every six users and channel selection accepts both endpoints", %{a: a, b: b} do
    for call <- ["N0DDDD", "N0EEEE", "N0FFFF", "N0GGGG"], do: user(call)

    assert call(a, &Convers.enter/0) ==
             "users:\r---: N0AAAA  ---: N0BBBB  ---: N0CCCC  ---: N0DDDD  ---: N0EEEE  ---: N0FFFF  \r---: N0GGGG  \rchannel? "

    assert :convers == input(a, "255\r")
    assert_receive {:heard, ^a, "\r*** starting convers\r"}
    join(b, 0)
    input(a, "/w nondigit\r")

    assert_receive {:heard, ^a,
                    "users:\r255: N0AAAA    0: N0BBBB  ---: N0CCCC  ---: N0DDDD  ---: N0EEEE  ---: N0FFFF  \r---: N0GGGG  \r"}
  end

  test "public text goes only to others on same channel, buffered and formatted", %{
    a: a,
    b: b,
    c: c
  } do
    join(a, 7)
    join(b, 7)
    assert_receive {:heard, ^a, "<N0BBBB>:  *** Logon\r"}, 250
    join(c, 8)

    assert :convers == input(a, "  a\tb\rc\nd  \r")
    refute_receive {:heard, ^b, _}, 15
    assert_receive {:heard, ^b, "<N0AAAA>: abc d\r"}, 250
    refute_receive {:heard, ^a, _}, 15
    refute_receive {:heard, ^c, _}, 15

    assert :convers == input(a, "q\r")
    assert_receive {:heard, ^b, "<N0AAAA>: q\r"}, 250

    input(a, <<32, ?x, 7, 127, 1, ?y, 13>>)
    input(a, "another\r")
    assert_receive {:heard, ^b, "<N0AAAA>: x\ay\r<N0AAAA>: another\r"}, 250
  end

  test "wrap at 69 columns, word boundaries and exact size limit", %{a: a, b: b} do
    join(a, 7)
    join(b, 7)
    assert_receive {:heard, ^a, "<N0BBBB>:  *** Logon\r"}, 250

    word = String.duplicate("x", 69)
    input(a, word <> "x\r")
    expected = "<N0AAAA>: " <> word <> "\r          x\r"
    assert_receive {:heard, ^b, ^expected}, 250

    word = String.duplicate("y", 66)
    input(a, word <> "   abc\r")
    expected = "<N0AAAA>: " <> word <> "\r          abc\r"
    assert_receive {:heard, ^b, ^expected}, 250

    input(a, String.duplicate("x", 251) <> "\r")
    assert_receive {:heard, ^b, output}, 250

    assert output ==
             "<N0AAAA>: " <>
               Enum.join(
                 List.duplicate(String.duplicate("x", 69), 3) ++ [String.duplicate("x", 44)],
                 "\r          "
               ) <> "\r"

    input(a, String.duplicate("x", 252) <> "\r")
    assert_receive {:heard, ^a, "too long!\r"}
    refute_receive {:heard, ^b, _}, 80

    input(a, <<0, ?x, 13>>)
    refute_receive {:heard, ^b, _}, 80
  end

  test "slash commands list, switch, status and invalid command", %{a: a, b: b, c: c} do
    join(a, 7)
    join(b, 7)
    assert_receive {:heard, ^a, "<N0BBBB>:  *** Logon\r"}, 250
    join(c, 8)

    assert :convers == input(a, "/w 7\r")
    assert_receive {:heard, ^a, "users:\r  7: N0AAAA    7: N0BBBB  \r"}
    input(a, "/w 10\r")
    assert_receive {:heard, ^a, "\r"}
    input(a, "/c\r")
    assert_receive {:heard, ^a, "convers channel 7\rusers:\r  7: N0AAAA    7: N0BBBB  \r"}
    input(a, "/c 256\r")

    assert_receive {:heard, ^a,
                    "invalid channel\rconvers channel 7\rusers:\r  7: N0AAAA    7: N0BBBB  \r"}

    input(a, "/C8\r")
    assert_receive {:heard, ^a, "convers channel 8\rusers:\r  8: N0AAAA    8: N0CCCC  \r"}
    assert_receive {:heard, ^b, "<N0AAAA>:  *** switched to channel 8\r"}, 250
    assert_receive {:heard, ^c, "<N0AAAA>:  *** Logon\r"}, 250
    input(a, "/unknown\r")
    assert_receive {:heard, ^a, "\rinvalid command; exit: /q\r"}
  end

  test "private one-shot versus continuing target, explicit SSID, command-mode prompt", %{
    a: a,
    b: b,
    c: c
  } do
    join(a, 7)
    join(b, 7)
    assert_receive {:heard, ^a, "<N0BBBB>:  *** Logon\r"}, 250
    d = user("N0BBBB-2")
    join(d, 9)

    input(a, "/m N0BBBB-2 hello\r")
    assert_receive {:heard, ^d, "*N0AAAA*: hello\r"}
    refute_receive {:heard, ^b, _}, 15

    input(a, "/s N0CCCC test\r")
    assert_receive {:heard, ^c, "\r*N0AAAA*: test\r=>"}
    input(a, "/t N0BBBB\r")

    assert_receive {:heard, ^a,
                    "convers channel 7\rusers:\r  7: N0AAAA    7: N0BBBB  \rtalking to N0BBBB\r"}

    input(a, "hi\r")
    assert_receive {:heard, ^b, "*N0AAAA*: hi\r"}
    input(a, "/m N0CCCC temp\r")
    assert_receive {:heard, ^c, "\r*N0AAAA*: temp\r=>"}
    input(a, "still private\r")
    assert_receive {:heard, ^b, "*N0AAAA*: still private\r"}
    input(a, "/t\r")
    assert_receive {:heard, ^a, "convers channel 7\rusers:\r  7: N0AAAA    7: N0BBBB  \r"}
    input(a, "public\r")
    assert_receive {:heard, ^b, "<N0AAAA>: public\r"}, 250
  end

  test "channel-wide public text also reaches a listener with private destination", %{a: a, b: b} do
    join(a, 7)
    join(b, 7)
    assert_receive {:heard, ^a, "<N0BBBB>:  *** Logon\r"}, 250
    input(b, "/t N0NONE\r")

    assert_receive {:heard, ^b,
                    "convers channel 7\rusers:\r  7: N0AAAA    7: N0BBBB  \rtalking to N0NONE\r"}

    input(b, "x\r")
    assert_receive {:heard, ^b, "*** N0NONE not connected!\r"}
    input(a, "all\r")
    assert_receive {:heard, ^b, "<N0AAAA>: all\r"}, 250
    input(b, "x\r")
    assert_receive {:heard, ^b, "*** N0NONE not connected!\r"}
  end

  test "private destination is retained on channel switch and participant wins over command session",
       %{a: a, b: b, c: c} do
    join(a, 7)
    join(c, 8)
    other_ssid = user("N0BBBB-2")
    join(other_ssid, 9)

    input(a, "/t N0BBBB\r")
    assert_receive {:heard, ^a, "convers channel 7\rusers:\r  7: N0AAAA  \rtalking to N0BBBB\r"}
    input(a, "/c 8\r")

    assert_receive {:heard, ^a,
                    "convers channel 8\rusers:\r  8: N0AAAA    8: N0CCCC  \rtalking to N0BBBB\r"}

    assert_receive {:heard, ^c, "<N0AAAA>:  *** Logon\r"}, 250
    input(a, "a private line\r")
    assert_receive {:heard, ^other_ssid, "*N0AAAA*: a private line\r"}
    refute_receive {:heard, ^b, _}, 15
    refute_receive {:heard, ^c, _}, 15
  end

  test "quit, disconnect and process death announce only actual membership", %{a: a, b: b, c: c} do
    join(a, 7)
    join(b, 7)
    assert_receive {:heard, ^a, "<N0BBBB>:  *** Logon\r"}, 250
    assert :command == input(b, "/quit\r")
    assert_receive {:heard, ^b, "\r=>"}
    assert_receive {:heard, ^a, "<N0BBBB>:  *** Logoff\r"}, 250

    join(b, 7)
    assert_receive {:heard, ^a, "<N0BBBB>:  *** Logon\r"}, 250
    :ok = call(b, fn -> Convers.leave(:timeout) end)
    assert_receive {:heard, ^a, "<N0BBBB>:  *** Link failed\r"}, 250

    call(c, &Convers.enter/0)
    send(c, :stop)
    refute_receive {:heard, ^a, _}, 80
    d = user("N0DDDD")
    join(d, 7)
    assert_receive {:heard, ^a, "<N0DDDD>:  *** Logon\r"}, 250
    send(d, :stop)
    assert_receive {:heard, ^a, "<N0DDDD>:  *** Logoff\r"}, 250
  end

  test "private messages reach choosing and onward sessions without restoring a prompt", %{
    a: a,
    b: b
  } do
    join(a, 7)
    call(b, &Convers.enter/0)
    input(a, "/m N0BBBB hello\r")
    assert_receive {:heard, ^b, "\r*N0AAAA*: hello\r"}
    :ok = call(b, fn -> Convers.mode(:onward) end)
    input(a, "/m N0BBBB hello\r")
    assert_receive {:heard, ^b, "\r*N0AAAA*: hello\r"}
    refute_receive {:heard, ^a, _}, 20
    :ok = call(b, fn -> Convers.mode(:command) end)
    input(a, "/m N0BBBB hello\r")
    assert_receive {:heard, ^b, "\r*N0AAAA*: hello\r=>"}
  end
end
