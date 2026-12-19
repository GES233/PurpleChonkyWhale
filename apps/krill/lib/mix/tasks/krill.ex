defmodule Mix.Tasks.Krill do
  @moduledoc """
  Start a krill execution node (B) serving one workspace root.

      mix krill --root /path/to/workspace [--sandbox-mode workspace_write] [--backend host|docker]

  Run the BEAM with distribution enabled and a cookie shared with the brain
  node (A). On Hyper-V, prefer explicit IPs and a pinned distribution port:

      ELIXIR_ERL_OPTIONS="-name krill@192.168.137.2 -setcookie $KRILL_COOKIE -kernel inet_dist_listen_min 9000 -kernel inet_dist_listen_max 9000" \\
        mix krill --root D:\\work\\my-project

  Options:

    * `--root`, `-r PATH` — workspace root on B (default: current directory)
    * `--sandbox-mode MODE` — `workspace_write` (default), `read_only` or `full_access`
    * `--backend NAME` — `host` (default) or `docker`
    * `--help`, `-h` — show this help
  """

  use Mix.Task

  @shortdoc "Start a krill execution node for a workspace root"

  @switches [
    root: :string,
    sandbox_mode: :string,
    backend: :string,
    help: :boolean
  ]

  @impl Mix.Task
  def run(argv) do
    case parse(argv) do
      :help ->
        Mix.shell().info(@moduledoc)

      {:ok, opts} ->
        Application.put_env(:krill, :config, opts)
        Mix.Task.run("app.start")

        {:ok, info} = Krill.configure(opts)

        Mix.shell().info(
          "krill serving #{info.cwd} (os: #{inspect(info.os)}, sandbox: #{Keyword.get(opts, :sandbox_mode, :workspace_write)})"
        )

        Process.sleep(:infinity)

      {:error, message} ->
        Mix.raise("#{message}\n\n#{@moduledoc}")
    end
  end

  defp parse(argv) do
    {opts, args, invalid} =
      OptionParser.parse(argv, strict: @switches, aliases: [r: :root, h: :help])

    cond do
      opts[:help] ->
        :help

      invalid != [] ->
        {:error, "invalid options: #{inspect(invalid)}"}

      args != [] ->
        {:error, "unexpected arguments: #{Enum.join(args, " ")}"}

      true ->
        with {:ok, mode} <- parse_mode(opts[:sandbox_mode]),
             {:ok, backend} <- parse_backend(opts[:backend]) do
          {:ok, [cwd: opts[:root] || File.cwd!(), sandbox_mode: mode, sandbox_backend: backend]}
        end
    end
  end

  defp parse_mode(nil), do: {:ok, :workspace_write}
  defp parse_mode("workspace_write"), do: {:ok, :workspace_write}
  defp parse_mode("read_only"), do: {:ok, :read_only}
  defp parse_mode("full_access"), do: {:ok, :full_access}
  defp parse_mode(other), do: {:error, "unknown sandbox mode: #{other}"}

  defp parse_backend(nil), do: {:ok, PurpleChonkyWhale.Sandbox.Host}
  defp parse_backend("host"), do: {:ok, PurpleChonkyWhale.Sandbox.Host}
  defp parse_backend("docker"), do: {:ok, PurpleChonkyWhale.Sandbox.Docker}
  defp parse_backend(other), do: {:error, "unknown sandbox backend: #{other}"}
end
