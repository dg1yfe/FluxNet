defmodule FluxChannel.SixPackTxdTest do
  @moduledoc """
  The TX delay of a 6PACK port, in 10 ms units. It goes out as the TXD byte of
  every packet and is channel access's slot. `baud` is the radio's bit rate.

    1. `txd` not set: 1200 -> 25, 4800 -> 16, 9600 -> 12.
    2. Other rates: below 4800 -> 25, from 4800 below 9600 -> 16, from 9600 -> 12.
    3. Neither `txd` nor `baud` set: as for 1200, 25.
    4. `txd` set, 0 included: exactly that.
    5. Two ports of one TNC: each by its own `baud`.

  These defaults are FluxNet's choice, not a FlexNet 6PACK default.
  """
  use ExUnit.Case, async: false
  alias FluxChannel.{FakeUART, Line, SixPack}
  alias FluxChannel.SixPack.Serial
  alias FluxCore.AX25.{Address, Frame}

  @moduletag :unix

  defp ui do
    %{Frame.ui("x", 0xF0) | dest: Address.parse("N0DEST"), src: Address.parse("N0CALL")}
    |> Frame.encode()
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  # the TXD byte of the data packets written to `uart`
  defp sent(uart) do
    for bytes <- FakeUART.written(uart), bytes != <<0xE8>> do
      {[wire], _} = SixPack.deframe(SixPack.new(), bytes)
      {:ok, {channel, <<txd, _::binary>>}} = FluxNative.sixpack_decode(wire)
      {channel, txd}
    end
  end

  # {TXD byte on the wire, slot in ms} of a port started with `opts`
  defp delay(opts) do
    {:ok, port} = Serial.start_link([device: "/dev/null", uart_mod: FakeUART] ++ opts)
    wait_until(fn -> :sys.get_state(port).up end)
    %{uart: uart, tq: tq} = :sys.get_state(port)
    Serial.send_frame(port, ui())
    wait_until(fn -> sent(uart) != [] end)
    [{0, txd}] = sent(uart)
    GenServer.stop(port)
    {txd, tq.ca.slot_ms}
  end

  test "1: an unset TX delay goes by the bit rate" do
    for {baud, txd} <- [{1200, 25}, {4800, 16}, {9600, 12}] do
      assert delay(baud: baud) == {txd, txd * 10}
      # the station passes an unset value on as nil
      assert delay(baud: baud, txd: nil) == {txd, txd * 10}
    end
  end

  test "2: rates between and beyond" do
    for {baud, txd} <- [
          {300, 25},
          {2400, 25},
          {4799, 25},
          {9599, 16},
          {19_200, 12},
          {38_400, 12}
        ] do
      assert delay(baud: baud) == {txd, txd * 10}, "baud #{baud}"
    end
  end

  test "3: with no bit rate either it is 1200's" do
    assert delay([]) == {25, 250}
    assert delay(baud: nil, txd: nil) == {25, 250}
  end

  test "4: a set TX delay is used as it is, 0 too" do
    for baud <- [1200, 9600], txd <- [0, 1, 12, 40] do
      assert delay(baud: baud, txd: txd) == {txd, txd * 10}
    end
  end

  test "5: two ports of one TNC, each by its own bit rate" do
    name = :"txd_line#{System.unique_integer([:positive])}"

    start_supervised!(
      {Line, name: name, framing: :sixpack, device: "/dev/null", uart_mod: FakeUART}
    )

    wait_until(fn -> :sys.get_state(name).up end)

    ports =
      for {channel, baud} <- [{0, 1200}, {1, 9600}] do
        spec = {Serial, device: "/dev/null", line: name, channel: channel, baud: baud}
        port = start_supervised!(Supervisor.child_spec(spec, id: channel))
        wait_until(fn -> :sys.get_state(port).up end)
        port
      end

    uart = :sys.get_state(name).uart
    Enum.each(ports, &Serial.send_frame(&1, ui()))
    wait_until(fn -> length(sent(uart)) == 2 end)

    assert Enum.sort(sent(uart)) == [{0, 25}, {1, 12}]
    assert Enum.map(ports, &:sys.get_state(&1).tq.ca.slot_ms) == [250, 120]
  end
end
