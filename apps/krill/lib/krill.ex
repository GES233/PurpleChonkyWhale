defmodule Krill do
  @moduledoc """
  The krill worker service (B): executes file tools and subprocess plans inside
  one workspace root on the machine where the code actually lives.

  Start it on the isolated work machine with `mix krill --root <dir>` (see
  `Mix.Tasks.Krill`). The brain node (A) reaches it through a
  `Krill.Transport` (`Erpc` over BEAM distribution today, SSH stdio later).

  Security boundary:

    * Only `Read`, `Write`, `Edit`, `Glob` and `Grep` may be invoked remotely.
    * Every path (including `execute`'s `cwd`) is authorized on **this** node
      by `Security.PathGuard` against B's own `:cwd` / `:readable_roots` /
      `:writable_roots` / `:protected_dirs`.
    * Subprocesses are wrapped in B's own `Sandbox` (`fail_open?: false`);
      callers may only narrow it monotonically via `%Security.Grant{}`.
    * In-process `runtime: "elixir"` stays disabled unless B explicitly opts in.
  """

  use GenServer

  alias Krill.{ExecWorker, Transport}
  alias PurpleChonkyWhale.{Sandbox, Tool, Tools}
  alias PurpleChonkyWhale.Executor.{Collector, Runner}
  alias PurpleChonkyWhale.Executor.Runtimes.Shell

  @allowed_tools [Tools.Read, Tools.Write, Tools.Edit, Tools.Glob, Tools.Grep]

  defstruct config: nil, workers: %{}

  ## Client API (called on B, locally or via :erpc)

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Configure (or reconfigure) the workspace root and sandbox on a running krill service."
  @spec configure(keyword()) :: {:ok, map()} | {:error, String.t()}
  def configure(opts), do: GenServer.call(__MODULE__, {:configure, opts})

  @doc "Handshake: report B's platform, workspace root, shell description and OEM encoding."
  @spec info() :: {:ok, Transport.info()} | {:error, String.t()}
  def info do
    with {:ok, config} <- fetch_config(), do: {:ok, info_from(config)}
  end

  @doc "Run one allowlisted file tool locally on B under B's path policy."
  @spec call_tool(module(), map(), map()) :: {:ok, term()} | {:error, term()}
  def call_tool(module, args, opts \\ %{}) when is_map(args) and is_map(opts) do
    with {:ok, config} <- fetch_config(),
         :ok <- check_tool(module) do
      env =
        config
        |> base_env()
        |> Map.put(:vision?, Map.get(opts, :vision?, true))
        |> maybe_put_grant(opts[:grant])

      with {:ok, cwd} <- session_cwd(env, opts[:cwd]) do
        safe_execute(module, args, %{env | cwd: cwd})
      end
    end
  end

  @typedoc "What to run on B: a raw plan (map) or a wrapped `{:plan, plan}` / `{:tool, module, args}`."
  @type target :: Runner.plan() | {:plan, Runner.plan()} | {:tool, module(), map()}

  @doc "Start an asynchronous sandboxed subprocess streaming `{:pcw_exec, req_id, event}` to `collector`."
  @spec start_exec(term(), target(), keyword(), pid()) :: :ok | {:error, String.t()}
  def start_exec(req_id, target, opts, collector)
      when (is_map(target) or is_tuple(target)) and is_list(opts) and is_pid(collector) do
    GenServer.call(__MODULE__, {:start_exec, req_id, target, opts, collector})
  catch
    :exit, {:noproc, _} -> {:error, "krill service is not running on this node"}
  end

  @doc "Cancel a running exec by `req_id` (no-op if it already settled)."
  @spec cancel_exec(term()) :: :ok
  def cancel_exec(req_id) do
    GenServer.cast(__MODULE__, {:cancel_exec, req_id})
  catch
    :exit, {:noproc, _} -> :ok
  end

  ## GenServer

  @impl true
  def init(opts) do
    case opts do
      [] -> {:ok, %__MODULE__{}}
      _ -> configure_state(%__MODULE__{}, opts)
    end
  end

  @impl true
  def handle_call({:configure, opts}, _from, state) do
    case configure_state(state, opts) do
      {:ok, state} -> {:reply, {:ok, info_from(state.config)}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:get_config, _from, %__MODULE__{config: nil} = state),
    do: {:reply, {:error, unconfigured_message()}, state}

  def handle_call(:get_config, _from, state), do: {:reply, {:ok, state.config}, state}

  def handle_call(_call, _from, %__MODULE__{config: nil} = state) do
    {:reply, {:error, unconfigured_message()}, state}
  end

  def handle_call({:start_exec, req_id, target, opts, collector}, _from, state) do
    if Map.has_key?(state.workers, req_id) do
      {:reply, {:error, "duplicate exec id"}, state}
    else
      case validate_target(target, opts, state.config) do
        {:ok, validated_target, cwd} ->
          worker_opts = %{
            req_id: req_id,
            target: validated_target,
            cwd: cwd,
            opts: opts,
            collector: collector,
            config: state.config
          }

          case DynamicSupervisor.start_child(__MODULE__.ExecSupervisor, {ExecWorker, worker_opts}) do
            {:ok, pid} ->
              ref = Process.monitor(pid)
              workers = Map.put(state.workers, req_id, %{pid: pid, ref: ref})
              {:reply, :ok, %{state | workers: workers}}

            {:error, reason} ->
              {:reply, {:error, "cannot start exec worker: #{inspect(reason)}"}, state}
          end

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  @impl true
  def handle_cast({:cancel_exec, req_id}, state) do
    case Map.pop(state.workers, req_id) do
      {nil, _} ->
        {:noreply, state}

      {%{pid: pid, ref: ref}, workers} ->
        Process.demonitor(ref, [:flush])
        ExecWorker.cancel(pid)
        {:noreply, %{state | workers: workers}}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    workers = for {id, w} <- state.workers, w.ref != ref, into: %{}, do: {id, w}
    {:noreply, %{state | workers: workers}}
  end

  ## Internals

  defp configure_state(state, opts) do
    cwd = opts |> Keyword.get(:cwd, File.cwd!()) |> Path.expand()

    if File.dir?(cwd) do
      mode = Keyword.get(opts, :sandbox_mode, :workspace_write)
      backend = Keyword.get(opts, :sandbox_backend, Sandbox.Host)

      sandbox =
        Sandbox.from_config(
          backend: backend,
          mode: mode,
          cwd: cwd,
          readable_roots: Keyword.get(opts, :readable_roots, []),
          writable_roots: Keyword.get(opts, :writable_roots, []),
          network?: Keyword.get(opts, :network?, :on_grant),
          fail_open?: false
        )

      config = %{
        cwd: cwd,
        sandbox: sandbox,
        readable_roots: Keyword.get(opts, :readable_roots, []),
        writable_roots: Keyword.get(opts, :writable_roots, []),
        protected_dirs: Keyword.get(opts, :protected_dirs, []),
        allowed_runtimes:
          Keyword.get(opts, :allowed_runtimes, Tools.Executor.default_allowed_runtimes())
      }

      {:ok, %{state | config: config}}
    else
      {:error, "krill root is not a directory: #{cwd}"}
    end
  end

  defp info_from(config) do
    %{
      os: :os.type(),
      cwd: config.cwd,
      shell: Shell.describe(%{cwd: config.cwd}),
      encoding: Collector.detect_codepage()
    }
  end

  defp fetch_config do
    case Process.whereis(__MODULE__) do
      nil ->
        {:error, "krill service is not running on this node"}

      pid ->
        case GenServer.call(pid, :get_config) do
          {:ok, config} -> {:ok, config}
          {:error, _} = error -> error
        end
    end
  end

  defp unconfigured_message,
    do: "krill node has no workspace root configured (start with mix krill --root <dir>)"

  defp base_env(config) do
    Tool.Env.new(
      %{
        cwd: config.cwd,
        sandbox: config.sandbox,
        require_sandbox?: true,
        readable_roots: config.readable_roots,
        writable_roots: config.writable_roots,
        protected_dirs: config.protected_dirs,
        allowed_runtimes: config.allowed_runtimes
      },
      strict?: true
    )
  end

  defp maybe_put_grant(env, %PurpleChonkyWhale.Security.Grant{} = grant),
    do: PurpleChonkyWhale.Security.Grant.apply_to_env(grant, env)

  defp maybe_put_grant(env, _other), do: env

  defp check_tool(module) when module in @allowed_tools, do: :ok

  defp check_tool(module),
    do: {:error, "tool #{inspect(module)} is not allowed on this krill node"}

  defp safe_execute(module, args, env) do
    module.execute(args, env)
  rescue
    exception -> {:error, "tool #{module.schema().name} crashed: #{Exception.message(exception)}"}
  catch
    kind, reason -> {:error, "tool #{module.schema().name} crashed: #{kind}: #{inspect(reason)}"}
  end

  defp validate_target({:tool, Tools.Executor, %{"code" => code} = args}, opts, config)
       when is_binary(code) do
    env = maybe_put_grant(base_env(config), opts[:grant])

    with {:ok, cwd} <- session_cwd(env, opts[:cwd]) do
      {:ok, {:tool, Tools.Executor, args}, cwd}
    end
  end

  defp validate_target({:tool, module, _args}, _opts, _config) do
    {:error, "tool #{inspect(module)} is not allowed for remote exec"}
  end

  defp validate_target({:plan, plan}, opts, config), do: validate_target(plan, opts, config)

  defp validate_target(%{exe: exe, args: args} = plan, opts, config)
       when is_binary(exe) and is_list(args) do
    env = maybe_put_grant(base_env(config), opts[:grant])

    with {:ok, cwd} <- session_cwd(env, opts[:cwd]),
         :ok <- validate_script(plan[:script]) do
      {:ok, {:plan, %{plan | cwd: plan.cwd || cwd}}, cwd}
    end
  end

  defp validate_target(_target, _opts, _config), do: {:error, "invalid exec target"}

  defp session_cwd(env, requested) do
    raw = requested || env.cwd

    with {:ok, cwd} <- Tool.authorize_path(env, raw, :read),
         true <- File.dir?(cwd) || {:error, "not a directory on krill node: #{cwd}"} do
      {:ok, cwd}
    end
  end

  defp validate_script(nil), do: :ok

  defp validate_script(%{name: name, content: content})
       when is_binary(name) and is_binary(content) do
    if name == Path.basename(name) and name not in ["", ".", ".."] do
      :ok
    else
      {:error, "invalid script name: #{inspect(name)}"}
    end
  end

  defp validate_script(_), do: {:error, "invalid script payload"}
end
