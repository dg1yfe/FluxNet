defmodule FluxChannel.ClaimsTest do
  use ExUnit.Case, async: true
  alias FluxChannel.Claims
  alias FluxCore.AX25.{Address, Frame}

  defp digi(call, passed), do: %{Address.parse(call) | command: passed}

  defp frame(dest, src, digis) do
    %{Frame.sabm(true) | dest: Address.parse(dest), src: Address.parse(src), digis: digis}
  end

  setup do
    link = spawn(fn -> Process.sleep(:infinity) end)
    n = System.unique_integer([:positive]) |> rem(1000)
    %{link: link, user: "U#{n}A", node: "N#{n}B-1", target: "T#{n}C"}
  end

  test "a claimed link takes only the answers that reached our hop", c do
    :ok = Claims.claim(c.link, c.user, c.target, c.node)
    answer = frame(c.user, c.target, [digi(c.node, false)])
    via_more = frame(c.user, c.target, [digi("DB0ABC", true), digi(c.node, false)])
    early = frame(c.user, c.target, [digi("DB0ABC", false), digi(c.node, false)])
    direct = frame(c.user, c.target, [])

    for {f, expected} <- [{answer, true}, {via_more, true}, {early, false}, {direct, false}] do
      assert Claims.accepts?(c.link, Frame.encode(f)) == expected
      assert Claims.claimed?(f) == expected
    end

    # an unclaimed link takes anything
    assert Claims.accepts?(self(), Frame.encode(direct))
  end

  test "our own onward frames are recognised as originated here", c do
    :ok = Claims.claim(c.link, c.user, c.target, c.node)
    assert Claims.originated?(Frame.encode(frame(c.target, c.user, [digi(c.node, true)])))
    refute Claims.originated?(Frame.encode(frame(c.target, c.user, [digi("DB0ABC", true)])))
    refute Claims.originated?(Frame.encode(frame(c.target, c.user, [])))
  end

  test "refuses a second claim; a released one lingers but no longer blocks", c do
    other = spawn(fn -> Process.sleep(:infinity) end)
    :ok = Claims.claim(c.link, c.user, c.target, c.node)
    # any SSID of the node
    second = String.replace_suffix(c.node, "-1", "-2")
    assert {:error, :taken} = Claims.claim(other, c.user, c.target, second)

    :ok = Claims.release(c.link)
    assert Claims.claimed?(frame(c.user, c.target, [digi(c.node, false)]))
    assert :ok = Claims.claim(other, c.user, c.target, c.node)
  end
end
