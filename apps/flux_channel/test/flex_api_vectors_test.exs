defmodule FluxChannel.FlexApiVectorsTest do
  @moduledoc """
  The shared FlexNet-API vectors (`test/vectors/flexapi-vectors.json`, synced
  from the analysis repo; provenance in `flexapi-vectors.source`) on the core
  side of the shim. The mailbox replies are checked in the sidecar
  (`sidecar/flux_flexapi/tests/flexapi_vectors.rs`); here: what the core feeds
  it. The sidecar parses the frames the core pushes (RX_FRAME, MONITOR) like the
  kernel's RX parser, and the core puts l2_tx_frame's frames on air as built, so
  every on-air frame in the vectors must survive the core byte for byte.
  """
  use ExUnit.Case, async: false

  alias FluxChannel.BusChannel
  alias FluxChannel.FlexApi.{LinkBackend, Protocol}
  alias FluxChannel.SharedBus
  alias FluxCore.AX25.Frame

  @dir Path.join([__DIR__, "..", "..", "..", "test", "vectors"])
  @json Path.join(@dir, "flexapi-vectors.json")
  @source Path.join(@dir, "flexapi-vectors.source")
  @external_resource @json
  @external_resource @source

  defp vectors, do: @json |> File.read!() |> JSON.decode!() |> Map.fetch!("vectors")

  defp unhex(h), do: h |> String.replace(" ", "") |> Base.decode16!(case: :lower)

  # {id, raw on-air bytes} of every vector that has a complete on-air frame
  defp onair_frames do
    for v <- vectors(),
        h = get_in(v, ["onair", "hex"]) || v["expect_onair"],
        is_binary(h) and h =~ ~r/^[0-9a-f ]+$/,
        do: {v["id"], unhex(h)}
  end

  test "the vector file is the one its provenance record names" do
    sha = :crypto.hash(:sha256, File.read!(@json)) |> Base.encode16(case: :lower)
    assert File.read!(@source) =~ "sha256: #{sha}", "re-run test/vectors/sync-flexapi-vectors.sh"
    assert length(vectors()) > 0
  end

  test "every on-air frame in the vectors decodes and re-encodes byte for byte" do
    frames = onair_frames()
    assert length(frames) >= 10

    for {id, raw} <- frames do
      assert {:ok, f} = Frame.decode(raw), id
      assert Frame.encode(f) == raw, "#{id}: re-encoded #{Base.encode16(Frame.encode(f))}"
    end
  end

  describe "through LinkBackend" do
    setup do
      {:ok, bus} = SharedBus.start_link()
      {:ok, ch} = BusChannel.start_link(bus: bus)
      {:ok, peer} = BusChannel.start_link(bus: bus)
      :ok = SharedBus.link(bus, BusChannel.ref(ch), BusChannel.ref(peer))
      {:ok, bstate} = LinkBackend.init(channel: {BusChannel, ch}, local: "N0PAX")
      %{bstate: bstate, peer: peer}
    end

    test "a received frame reaches the sidecar unchanged (RX_FRAME, MONITOR)", %{bstate: bstate} do
      {[], bstate} = LinkBackend.handle_action({:monitor_set, true}, bstate)

      for {id, raw} <- onair_frames() do
        {:ok, f} = Frame.decode(raw)
        {pushes, _} = LinkBackend.handle_info({:flexapi_monitor, 0, :rx, f}, bstate)
        bodies = Enum.map(pushes, &Protocol.encode_push/1)
        assert (<<0x83, 0, 0>> <> raw) in bodies, "#{id}: MONITOR body"
        assert (<<0x86, 0>> <> raw) in bodies, "#{id}: RX_FRAME body"
      end
    end

    test "l2_tx_frame's frame goes on air as the sidecar built it", %{bstate: bstate, peer: peer} do
      :ok = BusChannel.monitor(peer, self())
      [v] = Enum.filter(vectors(), &(&1["id"] == "l2_tx_frame.send_ui"))
      raw = unhex(v["expect_onair"])
      {[], _} = LinkBackend.handle_action({:tx_raw, 0, raw}, bstate)
      assert_receive {:ax25_monitor, %Frame{} = f}, 2_000
      assert Frame.encode(f) == raw
    end
  end
end
