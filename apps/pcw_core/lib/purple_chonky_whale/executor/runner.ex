defmodule PurpleChonkyWhale.Executor.Runner do
  # Defined ahead of the moduledoc, which reads them.
  @kill_grace_ms 200

  # Host environment variables forwarded to child processes by default
  # (matched case-insensitively because Windows env names vary in casing).
  # Secrets such as *_API_KEY, *_TOKEN, AWS_* and arbitrary host vars are
  # explicitly unset (`false` in Port.open's `:env` option) unless named in
  # `env[:env_allowlist]` or `env[:shell_env]`.
  @default_env_allowlist ~w[
    PATH
    PATHEXT
    COMSPEC
    SYSTEMROOT
    WINDIR
    SYSTEMDRIVE
    OS
    NUMBER_OF_PROCESSORS
    PROCESSOR_ARCHITECTURE
    PROCESSOR_IDENTIFIER
    PROGRAMFILES
    PROGRAMFILES(X86)
    PROGRAMW6432
    PROGRAMDATA
    COMMONPROGRAMFILES
    COMMONPROGRAMFILES(X86)
    USERPROFILE
    HOMEDRIVE
    HOMEPATH
    APPDATA
    LOCALAPPDATA
    USERNAME
    USERDOMAIN
    COMPUTERNAME
    HOME
    USER
    LOGNAME
    SHELL
    TERM
    LANG
    LC_ALL
    LC_CTYPE
    TZ
    XDG_CONFIG_HOME
    XDG_CACHE_HOME
    XDG_DATA_HOME
    XDG_RUNTIME_DIR
    NO_COLOR
    CI
    SSL_CERT_FILE
    SSL_CERT_DIR
    MIX_ENV
    MIX_HOME
    MIX_ARCHIVES
    HEX_HOME
    ERL_AFLAGS
    ERL_FLAGS
    ELIXIR_ERL_OPTIONS
    REBAR_CACHE_DIR
    PYTHONIOENCODING
    PYTHONUTF8
    VIRTUAL_ENV
    CONDA_PREFIX
    CONDA_DEFAULT_ENV
    NODE_PATH
    NVM_DIR
    FNM_DIR
    PNPM_HOME
    NPM_CONFIG_CACHE
    GOPATH
    GOROOT
    CARGO_HOME
    RUSTUP_HOME
    JAVA_HOME
    SCOOP
    SCOOP_GLOBAL
    GIT_INSTALL_ROOT
    MSYS
    MSYS2_ARG_CONV_EXCL
    MSYS_NO_PATHCONV
  ]

  @moduledoc """
  The port executor: given a *plan* — what to spawn — run it as a local
  subprocess and collect its output.

  This is the executor side of the `execute` tool's seam. Deciding what to
  spawn is each runtime's business (see `PurpleChonkyWhale.Executor.Runtimes`);
  how it runs lives here, once. A composition that needs code to run
  elsewhere — a remote node (`env[:runner] = Krill.RemoteRunner`), over
  SSH, inside a sandbox — swaps the runner without touching the runtimes or
  the tool surface; a plan is plain data, script content included, so nothing
  about a run is tied to this machine.

  stdout and stderr are merged. A settled process is a *result*, not an
  error: its output comes back, with `exit status N` appended when the
  process failed, so a failing test run reads like any other answer instead
  of a broken tool. Only a process that outlives its timeout is an error —
  it is killed (the whole tree: `taskkill /T` on Windows, a `pgrep` walk on
  POSIX) and what it printed so far is reported — so a wedged process
  (waiting on a prompt, serving a port) cannot wedge the turn. The same
  process-tree cleanup runs when the caller is cancelled or exits abnormally
  while a child process is still live, while leaving already-settled
  processes untouched.

  Output is capped head+tail and accumulated by `Executor.Collector`; when
  `env[:output_archive]` is supplied (by `AgentLoop` via `Executor.OutputArchive`),
  omitted bytes are archived on the collecting node. Without an archive the
  middle is only replaced by a byte count, so one runaway process cannot flood
  the session log. Output is expected to be UTF-8; on Windows, bytes that are
  not are transcoded from the OEM codepage (`chcp`'s answer — CP936 on a
  zh-CN machine), and only bytes no interpretation accepts become U+FFFD —
  tool output is persisted as JSON, which would refuse invalid bytes outright.
  """

  @typedoc """
  What to spawn: the executable, the argument vector, an optional cwd
  override, and an optional script.

  The script is *content*, not a path — `run/2` writes it into a fresh
  temporary directory, substitutes the `:script` atom in `args` with the
  file's full path, and deletes the directory after the run. A runtime
  never touches the filesystem, and a plan holds everything a remote
  runner would need to receive. `cwd: :script` runs with the script's
  directory as the process cwd (the cmd batch-file case, where the script
  must be named by a bare basename and `cd`s away itself).
  """
  @type plan :: %{
          exe: String.t(),
          args: [String.t() | :script],
          cwd: String.t() | :script | nil,
          script: %{name: String.t(), content: binary()} | nil
        }

  alias Dexterous.Context
  alias PurpleChonkyWhale.Sandbox
  alias PurpleChonkyWhale.Executor.Collector

  @doc """
  Run a plan and collect its output. Dispatches to `env[:runner]` when a
  remote runner is configured; otherwise runs locally on this node.

  The context carries the working directory (`:cwd`), the tool environment
  (`:env` — only allowlisted host variables plus `:env_allowlist` and
  `:shell_env` reach the child; every other parent variable is explicitly
  unset, and `TEMP`/`TMP`/`TMPDIR` point to a fresh per-run directory), the
  `:timeout_ms` after which the process tree is killed, and the
  `:max_output_bytes` cap on the output.

  When `env[:sandbox]` (or `Context.get(scope, :sandbox)`) is present, the
  materialized plan is wrapped through `PurpleChonkyWhale.Sandbox.wrap_plan/4`
  before spawning. If `env[:require_sandbox?]` is `true` and no sandbox is
  configured, execution fails closed.
  """
  @spec run(plan(), %{
          cwd: String.t(),
          env: map(),
          timeout_ms: pos_integer(),
          max_output_bytes: pos_integer()
        }) :: {:ok, String.t()} | {:error, String.t()}
  def run(plan, ctx) do
    case ctx.env[:runner] do
      nil -> run_local(plan, ctx)
      __MODULE__ -> run_local(plan, ctx)
      remote -> remote.run(plan, ctx)
    end
  end

  @doc """
  Return `true` when `env[:runner]` spawns on this node (the default), or
  `false` for a remote runner such as `Krill.RemoteRunner`.
  """
  @spec local?(map() | keyword()) :: boolean()
  def local?(env) do
    case env[:runner] do
      nil ->
        true

      __MODULE__ ->
        true

      mod when is_atom(mod) ->
        Code.ensure_loaded?(mod) and function_exported?(mod, :local?, 0) and mod.local?()

      _other ->
        false
    end
  end

  defp run_local(plan, ctx) do
    with {:ok, sandbox, env} <- resolve_sandbox(ctx.env),
         {:ok, plan, run_dir, tmp_dir} <- materialize(plan) do
      try do
        run_ctx = %{cwd: ctx.cwd, run_dir: run_dir, tmp_dir: tmp_dir}

        with {:ok, wrapped_plan} <- maybe_wrap_plan(sandbox, plan, run_ctx, env) do
          exec(wrapped_plan, ctx.cwd, env, ctx.timeout_ms, ctx.max_output_bytes, run_dir, tmp_dir)
        end
      after
        File.rm_rf(run_dir)
      end
    end
  end

  defp resolve_sandbox(env) when is_map(env) do
    sandbox =
      case Map.get(env, :sandbox) do
        %Sandbox{} = s ->
          s

        _other ->
          case Map.get(env, :scope) do
            nil ->
              nil

            scope ->
              case Context.get(Context.new(scope), :sandbox) do
                {:ok, %Sandbox{} = s} -> s
                _ -> nil
              end
          end
      end

    cond do
      is_struct(sandbox, Sandbox) ->
        {:ok, sandbox, Map.put(env, :sandbox, sandbox)}

      Map.get(env, :require_sandbox?, false) == true ->
        {:error, "sandbox required but no :sandbox component is configured"}

      true ->
        {:ok, nil, env}
    end
  end

  defp maybe_wrap_plan(nil, plan, _run_ctx, _env), do: {:ok, plan}

  defp maybe_wrap_plan(%Sandbox{} = sandbox, plan, run_ctx, env) do
    Sandbox.wrap_plan(sandbox, plan, run_ctx, env)
  end

  @doc "The default host environment variable names forwarded to child processes."
  @spec default_env_allowlist() :: [String.t()]
  def default_env_allowlist, do: @default_env_allowlist

  # Every run gets its own scratch directory `run_dir` with a child `tmp/`
  # wired to TEMP/TMP/TMPDIR so a script cleaning `$TEMP` cannot touch host
  # temp files — or its own running script file sitting beside `tmp/`.
  defp materialize(plan) do
    run_dir = Path.join(System.tmp_dir!(), "pcw-run-#{System.unique_integer([:positive])}")
    tmp_dir = Path.join(run_dir, "tmp")

    with :ok <- mkdir_p(tmp_dir),
         {:ok, materialized_plan} <- write_script(plan, run_dir) do
      {:ok, materialized_plan, run_dir, tmp_dir}
    else
      {:error, reason} ->
        File.rm_rf(run_dir)
        {:error, reason}
    end
  end

  defp mkdir_p(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, "cannot create temp dir #{dir}: #{:file.format_error(reason)}"}
    end
  end

  defp write_script(%{script: nil} = plan, _run_dir), do: {:ok, plan}

  defp write_script(%{script: %{name: name, content: content}} = plan, run_dir) do
    path = Path.join(run_dir, name)

    case File.write(path, content) do
      :ok ->
        args =
          Enum.map(plan.args, fn
            :script -> path
            arg -> arg
          end)

        cwd = if plan.cwd == :script, do: run_dir, else: plan.cwd
        {:ok, %{plan | args: args, cwd: cwd}}

      {:error, reason} ->
        {:error, "cannot write #{path}: #{:file.format_error(reason)}"}
    end
  end

  @doc """
  Cap an already-collected output binary the way a port run's output is
  capped: head and tail kept, the middle replaced by a byte count, line
  endings normalized and the result decoded to valid UTF-8. A runtime with
  no port to collect from (the in-process Elixir runtime) reuses the same
  output policy through this.
  """
  @spec cap_output(binary(), pos_integer()) :: String.t()
  def cap_output(binary, max_bytes, env \\ %{}) when is_binary(binary) do
    Collector.cap_output(binary, max_bytes, env)
  end

  ## The run

  defp exec(plan, cwd, env, timeout_ms, max_bytes, run_dir, tmp_dir) do
    case open(plan, cwd, env, tmp_dir) do
      {:ok, port, os_pid} ->
        old_trap = Process.flag(:trap_exit, true)
        settled_ref = make_ref()
        Process.put(settled_ref, false)
        watcher = spawn_watcher(self(), port, os_pid, run_dir)

        try do
          acc = Collector.start(env)
          collect(port, os_pid, settled_ref, acc, deadline(timeout_ms), timeout_ms, max_bytes)
        after
          disarm_watcher(watcher)
          settled? = Process.delete(settled_ref) == true

          if not settled? do
            cleanup_unsettled(port, os_pid)
          end

          Process.flag(:trap_exit, old_trap)
        end

      {:error, message} ->
        {:error, message}
    end
  end

  defp open(plan, cwd, env, tmp_dir) do
    port =
      Port.open({:spawn_executable, plan.exe}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        # Windows-only, ignored on POSIX: without :hide a .NET console child
        # (pwsh, powershell) attaches to the BEAM's console and writes there
        # instead of the pipe, so the port would collect nothing.
        :hide,
        args: Enum.map(plan.args, &to_charlist/1),
        cd: to_charlist(plan.cwd || cwd),
        env: child_env(env, tmp_dir)
      ])

    # A port is linked to whoever opened it, and a crashing child must not
    # take the turn down with it.
    Process.unlink(port)

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _other -> nil
      end

    {:ok, port, os_pid}
  rescue
    exception -> {:error, "cannot start #{plan.exe}: #{Exception.message(exception)}"}
  end

  defp child_env(env, tmp_dir) do
    build_child_env(System.get_env(), env, tmp_dir)
  end

  @doc false
  # Exposed for unit tests to verify allowlist filtering, explicit unsetting
  # (`false`), and per-run TEMP/TMP isolation without mutating process env.
  def build_child_env(parent_env, env, tmp_dir) do
    allow_set =
      (@default_env_allowlist ++ extra_allowlist(env))
      |> MapSet.new(&String.upcase/1)

    native_tmp = native_path(tmp_dir)

    overrides =
      %{"TEMP" => native_tmp, "TMP" => native_tmp, "TMPDIR" => native_tmp}
      |> Map.merge(
        Map.new(Map.get(env, :shell_env, %{}), fn {k, v} -> {to_string(k), to_string(v)} end)
      )

    override_by_up =
      Map.new(overrides, fn {k, v} -> {String.upcase(k), {k, v}} end)

    # Port.open extends the parent environment rather than replacing it: every
    # host variable outside the allowlist must be explicitly unset with `false`
    # so API keys and tokens never leak into subprocesses.
    unsets =
      Enum.flat_map(parent_env, fn {key, _val} ->
        up = String.upcase(key)

        case Map.fetch(override_by_up, up) do
          {:ok, {^key, _}} -> []
          {:ok, _different_case} -> [{to_charlist(key), false}]
          :error -> if MapSet.member?(allow_set, up), do: [], else: [{to_charlist(key), false}]
        end
      end)

    sets =
      Enum.map(overrides, fn {key, val} -> {to_charlist(key), to_charlist(val)} end)

    unsets ++ sets
  end

  defp extra_allowlist(env) do
    sandbox_allow =
      case Map.get(env, :sandbox) do
        %Sandbox{profile: %{env_allowlist: list}} when is_list(list) -> list
        _ -> []
      end

    (List.wrap(Map.get(env, :env_allowlist, [])) ++ sandbox_allow)
    |> Enum.map(&to_string/1)
  end

  defp native_path(path) do
    case :os.type() do
      {:win32, _} -> String.replace(path, "/", "\\")
      _posix -> path
    end
  end

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  ## Collecting the output

  defp collect(port, os_pid, settled_ref, acc, deadline_at, timeout_ms, max_bytes) do
    remaining = max(deadline_at - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        collect(
          port,
          os_pid,
          settled_ref,
          Collector.absorb(acc, data, max_bytes),
          deadline_at,
          timeout_ms,
          max_bytes
        )

      {^port, {:exit_status, status}} ->
        # The exit message follows the child's last write, but a straggler
        # may still be in flight. Mark settled before draining/closing so the
        # cleanup path never kills an already-settled process.
        Process.put(settled_ref, true)
        acc = drain(port, acc, max_bytes, deadline(0))
        close(port)
        flush(port)
        Collector.ok(acc, status, max_bytes)

      {:EXIT, _from, reason} when reason != :normal ->
        exit(reason)
    after
      remaining ->
        timed_out(port, os_pid, settled_ref, acc, timeout_ms, max_bytes)
    end
  end

  defp timed_out(port, os_pid, settled_ref, acc, timeout_ms, max_bytes) do
    Process.put(settled_ref, true)
    kill(port, os_pid)
    # Give the dying process a moment to flush what it already wrote.
    acc = drain(port, acc, max_bytes, deadline(@kill_grace_ms))
    close(port)
    flush(port)
    Collector.timeout(acc, timeout_ms, max_bytes)
  end

  defp cleanup_unsettled(port, os_pid) do
    # Distinguish a process that exited right as the caller was interrupted
    # from one that is still live.
    exited_in_mailbox? =
      receive do
        {^port, {:exit_status, _status}} -> true
      after
        0 -> false
      end

    if not exited_in_mailbox? do
      kill(port, os_pid)
    end

    close(port)
    flush(port)
  end

  # A lightweight companion process monitors the caller so that even an
  # untrappable `:kill` exit on the caller process cleans up a still-live OS
  # process tree and temporary script directory.
  defp spawn_watcher(caller, port, os_pid, script_dir) do
    spawn(fn ->
      ref = Process.monitor(caller)

      receive do
        {:disarm, ^caller, ack} ->
          Process.demonitor(ref, [:flush])
          send(caller, {:disarmed, ack})

        {:DOWN, ^ref, :process, ^caller, _reason} ->
          kill(port, os_pid)
          close(port)
          if script_dir, do: File.rm_rf(script_dir)
      end
    end)
  end

  defp disarm_watcher(watcher) when is_pid(watcher) do
    ack = make_ref()
    mref = Process.monitor(watcher)
    send(watcher, {:disarm, self(), ack})

    receive do
      {:disarmed, ^ack} ->
        Process.demonitor(mref, [:flush])
        :ok

      {:DOWN, ^mref, :process, ^watcher, _reason} ->
        :ok
    after
      1_000 ->
        Process.demonitor(mref, [:flush])
        :ok
    end
  end

  defp kill(port, fallback_os_pid) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        kill_os(pid)

      _other when is_integer(fallback_os_pid) ->
        kill_os(fallback_os_pid)

      _other ->
        :ok
    end
  end

  # The child is a plain subprocess, not a session/group leader (`Port.open`
  # spawns with the BEAM's own process group), so `kill -- -pid` would target
  # whatever group happens to share that id — never do that. On Windows
  # `taskkill /T` walks the tree for us; on POSIX the descendants are
  # collected *before* the shell dies (an orphan is reparented and would no
  # longer be found), then the whole set is killed.
  defp kill_os(pid) do
    case :os.type() do
      {:win32, _} ->
        System.cmd("taskkill", ["/F", "/T", "/PID", Integer.to_string(pid)],
          stderr_to_stdout: true
        )

      _posix ->
        kill_tree(pid)
    end

    :ok
  rescue
    _exception -> :ok
  end

  defp kill_tree(pid) do
    Enum.each([pid | descendants(pid)], &signal/1)
  rescue
    # Enumerating descendants is best-effort; the child itself is not.
    _exception -> signal(pid)
  end

  # `pgrep` is absent on some minimal systems; then only the shell is killed.
  defp descendants(pid) do
    case System.find_executable("pgrep") do
      nil -> []
      _pgrep -> pgrep_children(pid, MapSet.new([pid]), [])
    end
  end

  # Depth-first over the process tree, `seen` guarding against a cycle should
  # one ever appear. Returns the descendant pids, in no particular order.
  defp pgrep_children(pid, seen, acc) do
    Enum.reduce(children_of(pid), {seen, acc}, fn child, {seen, acc} ->
      if MapSet.member?(seen, child) do
        {seen, acc}
      else
        seen = MapSet.put(seen, child)
        {seen, pgrep_children(child, seen, [child | acc])}
      end
    end)
    |> elem(1)
  end

  defp children_of(pid) do
    case System.cmd("pgrep", ["-P", Integer.to_string(pid)], stderr_to_stdout: true) do
      {output, 0} -> output |> String.split("\n", trim: true) |> Enum.flat_map(&parse_pid/1)
      _other -> []
    end
  end

  defp parse_pid(text) do
    case Integer.parse(String.trim(text)) do
      {pid, ""} -> [pid]
      _other -> []
    end
  end

  defp signal(pid) do
    System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
    :ok
  rescue
    _exception -> :ok
  end

  defp drain(port, acc, max_bytes, deadline_at) do
    remaining = max(deadline_at - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        drain(port, Collector.absorb(acc, data, max_bytes), max_bytes, deadline_at)

      {^port, {:exit_status, _status}} ->
        acc
    after
      remaining -> acc
    end
  end

  defp flush(port) do
    receive do
      {^port, _message} -> flush(port)
    after
      0 -> :ok
    end
  end

  # Closing an already-closed port raises; the child may have died on its own
  # between the timeout firing and the kill landing.
  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def decode_as(binary, encoding), do: Collector.decode_as(binary, encoding)
end
