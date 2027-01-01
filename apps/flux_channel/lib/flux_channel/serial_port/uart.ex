defmodule FluxChannel.SerialPort.UART do
  @moduledoc """
  `Circuits.UART`, except that it ends quietly when its helper program does.

  The library drives the device through a small program of its own and has no
  clause for that program ending: its process crashed with a
  `FunctionClauseError`. The program ends when something else kills it, for
  instance a service manager that signals every process of the station to stop
  it. Here the process then stops with `{:shutdown, {:helper_exit, status}}`,
  which its owner handles (`FluxChannel.SerialPort.helper_gone/2`).
  """
  use GenServer
  alias Circuits.UART

  def start_link, do: GenServer.start_link(__MODULE__, [])

  defdelegate open(uart, device, opts), to: UART
  defdelegate write(uart, data), to: UART
  defdelegate close(uart), to: UART

  # the library's own process, with one clause in front
  @impl GenServer
  defdelegate init(args), to: UART

  @impl GenServer
  defdelegate handle_call(request, from, state), to: UART

  @impl GenServer
  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: {:stop, {:shutdown, {:helper_exit, status}}, state}

  def handle_info(message, state), do: UART.handle_info(message, state)
end
