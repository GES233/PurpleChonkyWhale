defmodule Krill.RemoteRunner do
  @moduledoc """
  Runner that executes a `PurpleChonkyWhale.Executor.Runner.plan()` on a remote
  krill node while keeping output collection and `Executor.OutputArchive` on
  the brain node.

  The remote node materializes the script, wraps it in its own sandbox, spawns
  the port, enforces the timeout and kills the OS process tree if this
  collector dies. Raw output chunks stream back as `{:pcw_exec, req_id, event}`
  messages and are accumulated locally by `Executor.Collector`.
  """

  alias Krill.Transport.Erpc
  alias PurpleChonkyWhale.Executor.Collector

  # B enforces the timeout on the child itself; A only waits an extra grace
  # window for B's terminal frame before declaring the remote side wedged.
  @collect_grace_ms 1_000

  @spec local?() :: false
  def local?, do: false

  @spec run(map(), %{
          cwd: String.t(),
          env: map(),
          timeout_ms: pos_integer(),
          max_output_bytes: pos_integer()
        }) :: {:ok, String.t()} | {:error, String.t()}
  def run(plan, ctx) do
    env = if is_map(ctx.env), do: ctx.env, else: Map.new(ctx.env)

    start_and_collect({:plan, plan}, env, ctx.cwd, ctx.timeout_ms, ctx.max_output_bytes)
  end

  @doc """
  Run `Tools.Executor` on the remote node so runtime/program discovery and
  plan construction use the remote host's filesystem and PATH.
  """
  @spec run_tool(module(), map(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def run_tool(module, args, env) do
    timeout_ms = positive(args["timeout_ms"], env[:shell_timeout_ms], 30_000) |> min(600_000)
    max_bytes = positive(args["max_output_bytes"], env[:max_output_bytes], 30_000)
    start_and_collect({:tool, module, args}, env, env[:cwd], timeout_ms, max_bytes)
  end

  defp start_and_collect(target, env, cwd, timeout_ms, max_bytes) do
    remote = normalize_remote(env[:remote])
    transport = Keyword.get(remote, :transport, Erpc)
    req_id = make_ref()
    encoding = Keyword.get(remote, :encoding, :auto)
    acc = Collector.start(env, encoding)

    opts = [
      cwd: cwd,
      timeout_ms: timeout_ms,
      shell_env: Map.get(env, :shell_env, %{}),
      env_allowlist: Map.get(env, :env_allowlist, []),
      grant: Map.get(env, :grant)
    ]

    case transport.start_exec(remote, req_id, target, opts, self()) do
      :ok ->
        watcher = spawn_node_watcher(remote, req_id, self())

        try do
          collect(acc, req_id, timeout_ms: timeout_ms, max_bytes: max_bytes)
        after
          send(watcher, :stop)
          transport.cancel_exec(remote, req_id)
        end

      {:error, message} ->
        Collector.fail(acc, message, max_bytes)
    end
  end

  defp positive(value, _env_value, _default) when is_integer(value) and value > 0, do: value

  defp positive(_value, env_value, _default) when is_integer(env_value) and env_value > 0,
    do: env_value

  defp positive(_value, _env_value, default), do: default

  defp normalize_remote(remote) when is_list(remote), do: remote
  defp normalize_remote(remote) when is_map(remote), do: Map.to_list(remote)
  defp normalize_remote(_), do: []

  defp collect(acc, req_id, opts) do
    timeout_ms = Keyword.fetch!(opts, :timeout_ms)
    max_bytes = Keyword.fetch!(opts, :max_bytes)

    receive do
      {:pcw_exec, ^req_id, {:data, data}} ->
        collect(Collector.absorb(acc, data, max_bytes), req_id, opts)

      {:pcw_exec, ^req_id, {:exit_status, status}} ->
        Collector.ok(acc, status, max_bytes)

      {:pcw_exec, ^req_id, {:timeout, ms}} ->
        Collector.timeout(acc, ms, max_bytes)

      {:pcw_exec, ^req_id, :cancelled} ->
        Collector.cancelled(acc, max_bytes)

      {:pcw_exec, ^req_id, {:error, message}} ->
        Collector.fail(acc, message, max_bytes)
    after
      timeout_ms + @collect_grace_ms ->
        Collector.timeout(acc, timeout_ms, max_bytes)
    end
  end

  # Fail promptly when the remote VM is shut down or loses network mid-run
  # instead of waiting out the whole command timeout.
  defp spawn_node_watcher(remote, req_id, collector) do
    node = Keyword.get(remote, :node)

    spawn(fn ->
      if is_atom(node) and Node.alive?() and node != Node.self() do
        :net_kernel.monitor_nodes(true)

        receive do
          {:nodedown, ^node} ->
            send(collector, {:pcw_exec, req_id, {:error, "remote node #{node} disconnected"}})

          :stop ->
            :ok
        end
      else
        receive do
          :stop -> :ok
        end
      end
    end)
  end
end
