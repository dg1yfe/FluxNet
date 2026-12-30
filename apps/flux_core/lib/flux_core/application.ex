defmodule FluxCore.Application do
  @moduledoc """
  FluxNet core OTP application. Starts the link registry and the dynamic
  supervisor under which one `FluxCore.L2.Link` process runs per AX.25 link
  (the modern, isolated replacement for the original's fixed QSO table).
  """
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: FluxCore.Registry},
      # every L2 link, for FluxCore.L2.Link.active/0
      {Registry, keys: :unique, name: FluxCore.Links},
      {DynamicSupervisor, name: FluxCore.LinkSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: FluxCore.Supervisor)
  end
end
