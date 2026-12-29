defmodule FluxChannel.FlexApi.LoopbackBackend do
  @moduledoc """
  A simulated-peer backend for the FlexNet-API shim: `connect` immediately
  reports the QSO connected, and anything `send`-ed to a QSO is echoed back as
  that QSO's receive data (an `:rx` push). It moves no real AX.25 traffic — its
  purpose is to round-trip a genuine FlexNet client through the whole shim path
  (mailbox → dispatcher → sidecar → this gateway) with no radio.

  The live backend that drives real `L2.Link` connections is separate (future
  work); it will emit the same push descriptors, just sourced from link events.
  """
  @behaviour FluxChannel.FlexApi.Backend

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_action(:init, state), do: {[], state}

  # Connect: report the sidecar-assigned QSO immediately connected (FlexNet
  # link state 5; see LinkBackend).
  def handle_action({:connect, qso, _port, _path, _meta}, state),
    do: {[{:link_state, qso, 5}], state}

  # Send: echo the bytes straight back as this QSO's receive data.
  def handle_action({:send, qso, pid, data}, state),
    do: {[{:rx, qso, if(pid == 0, do: 0xF0, else: pid), data}], state}

  def handle_action({:send_ui, _port, _path, _pid, _data}, state), do: {[], state}
  def handle_action({:disconnect, qso, :release}, state), do: {[{:link_state, qso, 0}], state}
  def handle_action({:disconnect, qso, _kind}, state), do: {[{:link_state, qso, 1}], state}
  def handle_action({:drop, _qso, _ref}, state), do: {[], state}
  def handle_action({:set_link, _a, _b}, state), do: {[], state}
  def handle_action({:tx_raw, _port, _raw}, state), do: {[], state}
  def handle_action({:monitor_set, _on?}, state), do: {[], state}
  def handle_action({:set_chmode, _chan, _mode}, state), do: {[], state}
  def handle_action({:rx_done, _qso}, state), do: {[], state}
  def handle_action({:set_pid, _qso, _pid}, state), do: {[], state}
  def handle_action({:resp_dm, _port, _own, _path}, state), do: {[], state}
  def handle_action({:accept, qso, _ref}, state), do: {[{:link_state, qso, 5}], state}
  def handle_action({:refuse, qso, _ref}, state), do: {[{:link_state, qso, 1}], state}
  def handle_action({:unknown, _tag, _body}, state), do: {[], state}
end
