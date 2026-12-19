defmodule Krill.Remote do
  @moduledoc """
  Proxy file tools forwarding calls to a krill node (B) via `env[:remote]`.

  Schemas, capability tags and write-target declarations delegate to the local
  tool modules, so the model-facing surface, `tools/pre-execute` policy checks
  and per-path write serialization on the brain node (A) stay identical. Path
  authorization runs on B against B's own filesystem.
  """

  defmacro __using__(local: local) do
    quote do
      @behaviour PurpleChonkyWhale.Tool
      @local unquote(local)

      @impl true
      def schema, do: @local.schema()

      @impl true
      def capabilities, do: PurpleChonkyWhale.Tool.capabilities(@local)

      @impl true
      def write_target(args, env), do: PurpleChonkyWhale.Tool.write_target(@local, args, env)

      @impl true
      def execute(args, env) do
        env = if is_map(env), do: env, else: Map.new(env)
        remote = Map.new(env[:remote] || [])
        transport = Map.get(remote, :transport, Krill.Transport.Erpc)

        transport.call_tool(remote, @local, args, %{
          cwd: env[:cwd],
          grant: env[:grant],
          vision?: Map.get(env, :vision?, true)
        })
      end
    end
  end
end

defmodule Krill.Remote.Read do
  @moduledoc false
  use Krill.Remote, local: PurpleChonkyWhale.Tools.Read
end

defmodule Krill.Remote.Write do
  @moduledoc false
  use Krill.Remote, local: PurpleChonkyWhale.Tools.Write
end

defmodule Krill.Remote.Edit do
  @moduledoc false
  use Krill.Remote, local: PurpleChonkyWhale.Tools.Edit
end

defmodule Krill.Remote.Glob do
  @moduledoc false
  use Krill.Remote, local: PurpleChonkyWhale.Tools.Glob
end

defmodule Krill.Remote.Grep do
  @moduledoc false
  use Krill.Remote, local: PurpleChonkyWhale.Tools.Grep
end
