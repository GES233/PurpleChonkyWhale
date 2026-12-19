defmodule Krill.ExecWorker do
  @moduledoc false

  use GenServer, restart: :temporary

  alias Krill.StreamArchive
  alias PurpleChonkyWhale.Executor.Runner
  alias PurpleChonkyWhale.Tool

  # B discards the rendered preview (A accumulates the real head+tail from the
  # streamed chunks), so a small preview cap is enough on the execution side.
  @preview_bytes 4_096

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def cancel(pid), do: send(pid, {:cancel, :cancel})

  @impl true
  def init(state) do
    Process.flag(:trap_exit, true)
    collector_ref = Process.monitor(state.collector)
    owner = self()
    req_id = state.req_id

    runner_pid =
      spawn_link(fn ->
        Process.flag(:trap_exit, true)
        Process.put(:krill_stream_terminal, false)
        ctx = run_ctx(state)

        result =
          case state.target do
            {:plan, plan} -> Runner.run(plan, ctx)
            {:tool, module, args} -> module.execute_local(args, ctx.env)
          end

        if not Process.get(:krill_stream_terminal, false) do
          send(state.collector, {:pcw_exec, req_id, {:error, error_message(result)}})
        end

        send(owner, {:runner_done, self()})
      end)

    {:ok, Map.merge(state, %{collector_ref: collector_ref, runner_pid: runner_pid, done?: false})}
  end

  @impl true
  def handle_info({:runner_done, pid}, state) when pid == state.runner_pid do
    Process.demonitor(state.collector_ref, [:flush])
    {:stop, :normal, %{state | done?: true}}
  end

  def handle_info({:DOWN, ref, :process, _collector, _reason}, state)
      when ref == state.collector_ref do
    stop_runner(state)
    {:stop, :normal, state}
  end

  def handle_info({:cancel, :cancel}, state) do
    send(state.collector, {:pcw_exec, state.req_id, :cancelled})
    stop_runner(state)
    {:stop, :normal, state}
  end

  def handle_info({:EXIT, pid, reason}, state) when pid == state.runner_pid do
    if not state.done? and reason != :normal do
      send(
        state.collector,
        {:pcw_exec, state.req_id, {:error, "exec worker crashed: #{inspect(reason)}"}}
      )
    end

    {:stop, :normal, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    stop_runner(state)
    :ok
  end

  defp stop_runner(state) do
    if Process.alive?(state.runner_pid), do: Process.exit(state.runner_pid, :kill)
    :ok
  end

  defp run_ctx(state) do
    config = state.config
    opts = state.opts

    env =
      Tool.Env.new(
        %{
          cwd: state.cwd,
          sandbox: config.sandbox,
          require_sandbox?: true,
          readable_roots: config.readable_roots,
          writable_roots: config.writable_roots,
          protected_dirs: config.protected_dirs,
          allowed_runtimes: config.allowed_runtimes,
          shell_env: Keyword.get(opts, :shell_env, %{}),
          env_allowlist: Keyword.get(opts, :env_allowlist, []),
          output_archive: StreamArchive,
          stream_to: %{collector: state.collector, req_id: state.req_id},
          stream_timeout_ms: Keyword.get(opts, :timeout_ms, 30_000)
        },
        strict?: true
      )

    env =
      case Keyword.get(opts, :grant) do
        %PurpleChonkyWhale.Security.Grant{} = grant ->
          PurpleChonkyWhale.Security.Grant.apply_to_env(grant, env)

        _ ->
          env
      end

    %{
      cwd: state.cwd,
      env: env,
      timeout_ms: Keyword.get(opts, :timeout_ms, 30_000),
      max_output_bytes: @preview_bytes
    }
  end

  defp error_message({:error, message}) when is_binary(message), do: message
  defp error_message({:error, other}), do: inspect(other)
  defp error_message(other), do: "remote run ended unexpectedly: #{inspect(other)}"
end
