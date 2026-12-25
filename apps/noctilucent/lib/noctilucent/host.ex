defmodule Noctilucent.Host do
  @moduledoc """
  The session host: owns one composition and its session lifecycle, with no
  opinion about how a front end looks or talks.

  A host is plain data (`%Host{}`) plus functions — deliberately not a
  GenServer. Turn concurrency already lives in `PurpleChonkyWhale.AgentRun`;
  the caller (the CLI's REPL loop today, a Gateway tomorrow) serializes its
  own state and drives the host. `start/1` composes the persona's seams via
  `Noctilucent.Presets`, waits for their handles, and opens the session;
  `open_session/2` switches or resumes sessions; `start_turn/3` hands a
  prompt to `AgentRun`.

  Front-end concerns stay outside: the approval asker is *injected* via the
  `:ask` option (the CLI passes its terminal prompt; a headless caller passes
  a deny-all), and render event subscriptions are the front end's own
  `Context.on/3` calls against `host.ctx`.

  A fresh session is seeded with the persona's system prompt plus the
  recalled memory as a second `:"system/message"` (recalled memory is
  model-visible, therefore logged); resumed sessions keep their log
  untouched. A log that cannot be opened (unsupported format, or a corrupt
  file that could not be moved aside) comes back as `{:error, reason}` — the
  caller renders it; `start/1` never calls `System.halt`, that is the front
  end's privilege.
  """

  alias Noctilucent.{Policy, Presets}

  alias PurpleChonkyWhale.{
    AgentLoop,
    AgentRun,
    AgentRunSupervisor,
    Memory,
    Session,
    Sessions,
    Tools
  }

  alias Dexterous.Context

  defstruct [
    :ctx,
    :loader,
    :persona,
    :cwd,
    :system,
    :llm,
    :sessions,
    :sandbox,
    :tools,
    :memory,
    :policy,
    :runs,
    :session_id,
    :session,
    vision?: true
  ]

  @type t :: %__MODULE__{}

  @doc """
  Compose `persona` and open its session.

  Options:

    * `:persona` (required) — a name known to `Noctilucent.Presets`
    * `:cwd` — working directory (default `File.cwd!()`, or the krill node's
      workspace root when `:remote` is set); must exist on the target machine
    * `:remote` — optional krill target (e.g. `[node: :"krill@192.168.137.2"]`);
      file tools and `execute` run on that node, while session logs, memory,
      approvals and output archives stay here
    * `:home`, `:model`, `:base_url` — passed through to the composition
    * `:session` — open or resume this session id (default: a fresh
      `<persona>-<random>` id)
    * `:ask` — the approval asker injected into the policy (default: deny
      everything, i.e. headless-safe)
    * `:ctx` — the `Dexterous` scope to compose into (default
      `Dexterous.root()`); tests pass an isolated `Context.new/1` scope

  Returns `{:ok, %Host{}}` or `{:error, reason}`; use
  `describe_open_error/1` to render session-open failures.
  """
  @spec start(keyword()) :: {:ok, t()} | {:error, term()}
  def start(opts) do
    persona = Keyword.fetch!(opts, :persona)

    with {:ok, remote, cwd, remote_info} <- resolve_workspace(opts) do
      ctx = Keyword.get(opts, :ctx) || Dexterous.root()

      entries_opts =
        [
          cwd: cwd,
          llm_opts:
            Keyword.merge(
              Keyword.get(opts, :llm_opts, []),
              if_set(:base_url, Keyword.get(opts, :base_url))
            ),
          policy_opts: [ask: Keyword.get(opts, :ask, fn _request -> :deny end)]
        ] ++
          if_set(:home, Keyword.get(opts, :home)) ++
          if_set(:model, Keyword.get(opts, :model)) ++
          if_set(:remote, remote)

      entries =
        Presets.entries(persona, entries_opts) ++
          [
            %DexterousLoader.Entry{id: :runs, component: AgentRunSupervisor, config: []}
          ]

      {:ok, loader} = DexterousLoader.start_link(ctx, entries)

      # Descriptors whose tool set includes recompile need the HMR loop with
      # this composition's loader registered. DexterousHMR is a named
      # singleton, so repeated starts are tolerated. Remote sessions edit code
      # on the krill node and do not mount `recompile`.
      if is_nil(remote) and Presets.descriptor(persona).hmr? do
        case DexterousHMR.start_link() do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        :ok = DexterousHMR.register(loader)
      end

      tools = await(ctx, :tools)

      host = %__MODULE__{
        ctx: ctx,
        loader: loader,
        persona: persona,
        cwd: cwd,
        system:
          Presets.system_prompt(persona, cwd: cwd) <>
            remote_section(remote, remote_info) <> skill_section(tools),
        llm: await(ctx, :llm),
        sessions: await(ctx, :sessions),
        sandbox: await(ctx, :sandbox),
        tools: tools,
        memory: await(ctx, :memory),
        policy: await(ctx, :policy),
        runs: await(ctx, :runs),
        vision?: tools.env[:vision?] != false
      }

      case open_session(host, Keyword.get(opts, :session) || fresh_id(persona)) do
        {:ok, _} = result ->
          result

        error ->
          close(host)
          error
      end
    end
  end

  @doc "Stop this host's runs and retire its composition. Clients should detach instead."
  def close(%__MODULE__{} = host) do
    # Stop execution before retiring the log it may still need for settlement.
    safe_stop(fn -> Supervisor.stop(host.runs.sup) end)
    safe_stop(fn -> DexterousLoader.reconcile(host.loader, []) end)
    safe_stop(fn -> GenServer.stop(host.loader) end)
    :ok
  end

  defp safe_stop(fun) do
    fun.()
  catch
    :exit, _ -> :ok
  end

  @doc """
  Open (or resume) session `id`, switching the host to it. A fresh log is
  seeded with the system prompt and recalled memory; an existing log is kept
  untouched.
  """
  @spec open_session(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def open_session(%__MODULE__{} = host, id) do
    # `host.cwd` only lands in the header of a fresh log; it records the
    # working directory the session was opened for, which is not necessarily
    # the store process's own cwd.
    with {:ok, session} <- Sessions.open(host.sessions, id, cwd: host.cwd) do
      {:ok, _} = Session.seal_unsettled(session)

      if Session.events(session) == [] do
        {:ok, _} = Session.append(session, :"system/message", %{"content" => host.system})

        case Memory.recall(host.memory) do
          "" ->
            :ok

          recalled ->
            {:ok, _} =
              Session.append(session, :"system/message", %{
                "content" => "Recalled long-term memory:\n\n" <> recalled
              })
        end
      end

      {:ok, %__MODULE__{host | session_id: id, session: session}}
    end
  end

  @doc "Sorted ids of the persona's saved sessions."
  @spec list_sessions(t()) :: [String.t()]
  def list_sessions(%__MODULE__{} = host) do
    host.sessions |> Sessions.list() |> Enum.sort()
  end

  @doc "Start a turn on the host's current session. See `PurpleChonkyWhale.AgentRun.start/1`."
  @spec start_turn(t(), String.t(), [map()]) ::
          {:ok, pid(), String.t()} | {:error, term()}
  def start_turn(%__MODULE__{} = host, text, parts \\ []) do
    AgentRun.start(
      supervisor: host.runs,
      session: host.session,
      session_id: host.session_id,
      client: host.llm,
      tools: host.tools,
      prompt: text,
      parts: parts
    )
  end

  @doc """
  Compact the current session's context once on demand. `prompt` optionally
  appends focus instructions to the summary prompt. Callers must serialize
  this with turns; see `PurpleChonkyWhale.AgentLoop.compact_now/4`.
  """
  @spec compact(t(), String.t() | nil, keyword()) ::
          {:ok, :compacted | :noop} | {:error, term()}
  def compact(%__MODULE__{} = host, prompt \\ nil, opts \\ []) do
    opts = if is_binary(prompt), do: Keyword.put(opts, :prompt, prompt), else: opts
    AgentLoop.compact_now(host.llm, host.session, host.tools, opts)
  end

  @doc "Active (non-expired) capability leases held by the host's policy."
  @spec leases(t() | %{policy: pid() | nil}) :: [PurpleChonkyWhale.Security.Grant.t()]
  def leases(%{policy: nil}), do: []
  def leases(%{policy: policy}), do: Policy.leases(policy)

  @doc "Revoke all active capability leases. Returns `:ok` even without a policy."
  @spec revoke_all(t() | %{policy: pid() | nil}) :: :ok
  def revoke_all(%{policy: nil}), do: :ok
  def revoke_all(%{policy: policy}), do: Policy.revoke_all(policy)

  @doc "A fresh session id prefixed with the persona name."
  @spec fresh_id(atom()) :: String.t()
  def fresh_id(persona),
    do: "#{persona}-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  @doc "Render a session-open failure for a human."
  @spec describe_open_error(term()) :: String.t()
  def describe_open_error({:invalid_cwd, cwd}) do
    "working directory does not exist or is not a directory: #{cwd}"
  end

  def describe_open_error({:corrupt_session_log, path, line}) do
    "session log #{path} is corrupt (line #{line}) and could not be moved aside"
  end

  def describe_open_error({:unsupported_session_format, version}) do
    "unsupported session log format version: #{inspect(version)}"
  end

  def describe_open_error({:session_unreadable, path, reason}) do
    "cannot read #{path}: #{:file.format_error(reason)}"
  end

  def describe_open_error({:remote_unavailable, message}) do
    "cannot reach remote environment: #{message}"
  end

  def describe_open_error(other), do: inspect(other)

  defp resolve_workspace(opts) do
    launch_cwd = File.cwd!()

    case Keyword.get(opts, :remote) do
      nil ->
        cwd = Path.expand(Keyword.get(opts, :cwd) || launch_cwd, launch_cwd)
        if File.dir?(cwd), do: {:ok, nil, cwd, nil}, else: {:error, {:invalid_cwd, cwd}}

      remote ->
        remote = if is_map(remote), do: Map.to_list(remote), else: remote
        transport = Keyword.get(remote, :transport, Krill.Transport.Erpc)

        with {:ok, remote} <- transport.connect(remote),
             {:ok, info} <- transport.info(remote) do
          cwd = remote_cwd(opts[:cwd], info.cwd)
          {:ok, Keyword.put(remote, :encoding, info[:encoding]), cwd, info}
        else
          {:error, message} -> {:error, {:remote_unavailable, message}}
        end
    end
  end

  # Relative cwd arguments resolve against B's workspace root, never A's
  # process cwd (which may even be a different OS).
  defp remote_cwd(nil, root), do: root

  defp remote_cwd(given, root) do
    if absolute_on_target?(given), do: given, else: Path.join(root, given)
  end

  defp absolute_on_target?(path) do
    String.starts_with?(path, ["/", "\\\\"]) or Regex.match?(~r/^[a-zA-Z]:[\\\/]/, path)
  end

  defp remote_section(nil, _info), do: ""

  defp remote_section(remote, info) do
    node = Keyword.get(remote, :node, "remote")

    "\n\nThe workspace #{info.cwd} is on remote krill node #{node} (OS: #{inspect(info.os)}). " <>
      "#{info.shell} All file tools and execute run on that node against its filesystem."
  end

  defp if_set(_key, nil), do: []
  defp if_set(key, value), do: [{key, value}]

  defp await(ctx, key) do
    Enum.reduce_while(1..100, nil, fn _, _ ->
      case Context.get(ctx, key) do
        {:ok, value} -> {:halt, value}
        :error -> {:cont, Process.sleep(10)}
      end
    end) || raise "#{key} was not bound in time"
  end

  defp skill_section(tools) do
    Tools.Skill.prompt_section(tools.env)
  end
end
