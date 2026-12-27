defmodule FluxChannel.FakeUART do
  @moduledoc "A scriptable stand-in for `Circuits.UART` (the channels' `:uart_mod` option)."
  def start_link, do: Agent.start_link(fn -> %{open: nil, result: :ok, written: []} end)

  def open(pid, path, _opts) do
    Agent.get_and_update(pid, fn st ->
      if st.result == :ok, do: {:ok, %{st | open: path}}, else: {st.result, st}
    end)
  end

  def write(pid, data) do
    Agent.get_and_update(pid, fn st ->
      if st.open, do: {:ok, %{st | written: [data | st.written]}}, else: {{:error, :ebadf}, st}
    end)
  end

  def close(pid), do: Agent.update(pid, &%{&1 | open: nil})

  @doc "What the next `open/3` returns: `:ok` or `{:error, reason}`."
  def set_result(pid, result), do: Agent.update(pid, &%{&1 | result: result})
  def opened(pid), do: Agent.get(pid, & &1.open)
  def written(pid), do: pid |> Agent.get(& &1.written) |> Enum.reverse()
end
