import Config

# Optional environment configuration for a standalone `krill` release (B).
if root = System.get_env("KRILL_ROOT") do
  mode =
    case System.get_env("KRILL_SANDBOX_MODE", "workspace_write") do
      "workspace_write" -> :workspace_write
      "read_only" -> :read_only
      "full_access" -> :full_access
      other -> raise "unknown KRILL_SANDBOX_MODE: #{inspect(other)}"
    end

  backend =
    case System.get_env("KRILL_BACKEND", "host") do
      "host" -> PurpleChonkyWhale.Sandbox.Host
      "docker" -> PurpleChonkyWhale.Sandbox.Docker
      other -> raise "unknown KRILL_BACKEND: #{inspect(other)}"
    end

  config :krill, :config, cwd: root, sandbox_mode: mode, sandbox_backend: backend
end
