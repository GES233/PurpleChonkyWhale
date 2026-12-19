defmodule Noctilucent.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [
        {Registry, keys: :unique, name: Noctilucent.ConversationRegistry},
        {DynamicSupervisor, strategy: :one_for_one, name: Noctilucent.ConversationSupervisor}
      ],
      strategy: :rest_for_one,
      name: Noctilucent.Supervisor
    )
  end
end
