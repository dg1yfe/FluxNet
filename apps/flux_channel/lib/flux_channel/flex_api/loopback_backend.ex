defmodule FluxChannel.FlexApi.LoopbackBackend do
  @moduledoc """
  A simulated-peer backend for the FlexNet-API shim: every `connect` succeeds and
  is assigned a QSO number, and anything `send`-ed to a QSO is echoed straight
  back as that QSO's receive data. It moves no real AX.25 traffic — its purpose is
  to round-trip a genuine FlexNet client through the *entire* shim path
  (Windows mailbox → dispatcher → sidecar → this gateway) with no radio, so the
  bridge can be smoke-tested end to end.

  The live backend that drives real `L2.Link` connections over a station channel
  is separate (future work).
  """
  @behaviour FluxChannel.FlexApi.Backend

  @impl true
  def init(_opts), do: {:ok, %{next_qso: 0, rx: %{}}}

  @impl true
  def ax_init(state), do: {:ok, %{state | next_qso: 0, rx: %{}}}

  @impl true
  def ax_exit(state), do: {:ok, state}

  @impl true
  def connect(_path, %{next_qso: n} = state) do
    qso = n + 1
    {:ok, qso, %{state | next_qso: qso, rx: Map.put(state.rx, qso, <<>>)}}
  end

  @impl true
  def send(qso, data, state) do
    # Loopback: echo the sent bytes back as this QSO's receive data.
    {:ok, %{state | rx: Map.update(state.rx, qso, data, &(&1 <> data))}}
  end

  @impl true
  def send_ui(_path, _pid, _data, state), do: {:ok, state}

  @impl true
  def poll_rx(qso, state) do
    data = Map.get(state.rx, qso, <<>>)
    {:ok, data, %{state | rx: Map.put(state.rx, qso, <<>>)}}
  end

  @impl true
  # Channel 0 reports "up"; there is a single simulated port.
  def ch_state(0, state), do: {:ok, 1, state}
  def ch_state(_chan, state), do: {:ok, 0, state}

  @impl true
  def ch_active(_chan, state), do: {:ok, 1, state}

  @impl true
  def monitor_set(_on?, state), do: {:ok, state}

  @impl true
  def monitor_poll(state), do: {:ok, <<>>, state}
end
