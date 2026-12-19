defmodule Krill.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {DynamicSupervisor, strategy: :one_for_one, name: Krill.ExecSupervisor},
      {Krill, Application.get_env(:krill, :config, [])}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Krill.Supervisor)
  end
end
