defmodule Noctilucent.Presets do
  @moduledoc """
  Persona presets: ready-made compositions for the built-in agent personas
  `:coding`, `:personal` and `:tutor`.

  A persona is not a code fork — it is a *descriptor*: a plain map naming the
  model, the tool set, the sandbox mode and the opening prompt. The built-in
  personas are data literals in `@descriptors`; `descriptor/1` resolves a
  persona name against the built-ins merged with the application config
  override layer:

      config :noctilucent, :personas,
        personal: [model: "anthropic:claude-sonnet-4-5"],
        reader: [tools: [PurpleChonkyWhale.Tools.Read], prompt: "You are ..."]

  Config entries shallow-merge onto the built-in descriptor of the same name,
  or define a brand-new persona (which then needs at least a `:tools` list to
  be useful). Runtime-only values — `:cwd`, `:home`, CLI flags — are *not*
  descriptor fields; they are passed as options to `entries/2` and merged at
  composition time.

  Descriptor fields:

    * `:model` — default ReqLLM model spec or `Cirrus` alias (e.g. `:fast`),
      overridden by the `:model` option
    * `:tools` — tool modules granted to the persona
    * `:sandbox_mode` — `:workspace_write` (default) or `:read_only`
    * `:hmr?` — whether the persona's tool set needs `DexterousHMR`
      registered (the `recompile` tool); front ends read this to wire HMR
    * `:prompt` — the persona's opening system prompt, either a binary (used
      verbatim) or a `(cwd :: String.t() -> String.t())` fun

  `entries/2` returns the composition entries (`:llm`, `:sessions`, `:sandbox`,
  `:tools`, `:memory`, `:history`, `:policy`) ready for
  `DexterousLoader.start_link/2`; `system_prompt/2` gives the persona's opening
  `:"system/message"` content, which the caller appends to a fresh session
  (model-visible means logged).

  Isolation between personas falls out of the composition: each preset points
  `:sessions` at its own directory, declares its own tool list, and layers
  `:memory` as persona (writable, `<home>/<persona>/memory`) → global
  (read-only, `~/.agents/memory`); each loader gets its own scope (and with
  it, its own event bus).

  Options for `entries/2` (`system_prompt/2` reads only `:cwd`):

    * `:model` — ReqLLM model spec (default: the descriptor's)
    * `:home` — base directory for persona state (default `~/.pcw`); session
      logs live in `<home>/sessions/<persona>`, persona-level skills in
      `<home>/<persona>/skills`
    * `:cwd` — working directory for the tools and the workspace skill layer
      (default `File.cwd!()`)
    * `:llm_opts` — extra `:llm` entry config (e.g. `:temperature`,
      `:base_url`, `:api_key`), passed through
    * `:mcp_servers` — MCP server declarations (see
      `PurpleChonkyWhale.MCP`), passed through to the `:tools` entry config;
      defaults to `[]`, so no MCP client (and no external subprocess) starts
      unless the caller opts in
    * `:policy_opts` — extra config passed to `Noctilucent.Policy` (e.g.
      `:ask`, `:auto_allow`, `:lease_ttl_ms`, `:initial_leases`)
    * `:sandbox_opts` — extra config passed to `PurpleChonkyWhale.Sandbox`
      (e.g. `:backend`, `:mode`, `:network?`, `:backend_opts`)
    * `:history_opts` — extra config for the `:history` component
      (`Mammatus`), merged over the defaults (index at
      `<home>/<persona>/history.sqlite3`, indexing the persona's own session
      dir). Pass `:sources` to add external logs, e.g. kimi-code's
      `~/.kimi-code/sessions` with `%{type: :kimi, dir: ...}` — when you do,
      include the harness source too, as the merge replaces the list
    * `:remote` — krill node target (see `Krill.Transport`); replaces the five
      file tools with `Krill.Remote.*`, drops `recompile`, and runs `execute`
      through `Krill.RemoteRunner`

  The skill directory chain (earlier entries win name collisions) is:
  workspace (`<cwd>/.agents/skills`, `<cwd>/.claude/skills`, `<cwd>/skills`)
  → persona (`<home>/<persona>/skills`) → global (`~/.agents/skills`).
  """

  alias Noctilucent.Policy
  alias PurpleChonkyWhale.{Memory, Sandbox, Sessions, Tool, Tools}
  alias DexterousLoader.Entry

  @type persona :: atom()
  @type descriptor :: %{
          name: persona(),
          model: String.t(),
          tools: [module()],
          sandbox_mode: :workspace_write | :read_only,
          hmr?: boolean(),
          prompt: String.t() | (String.t() -> String.t())
        }

  @default_model "deepseek:deepseek-flash"

  @personal_tools [
    Tools.Read,
    Tools.Write,
    Tools.Edit,
    Tools.Glob,
    Tools.Grep,
    Tools.TodoWrite,
    Tools.Skill,
    Tools.MemorySave,
    Tools.MemoryUpdate,
    Tools.MemoryDelete
  ]

  # Descriptors live in function bodies, not module attributes: anonymous
  # functions cannot be escaped from attributes. A keyword list keeps the
  # declaration order, which `personas/0` exposes.
  defp builtins do
    [
      coding: %{
        name: :coding,
        model: @default_model,
        tools: [
          Tools.Read,
          Tools.Write,
          Tools.Edit,
          Tools.Glob,
          Tools.Grep,
          Tools.Executor,
          Tools.TodoWrite,
          Tools.Skill,
          Tools.Recompile,
          Tools.MemorySave,
          Tools.MemoryUpdate,
          Tools.MemoryDelete
        ],
        sandbox_mode: :workspace_write,
        hmr?: true,
        prompt: fn cwd ->
          """
          You are a coding agent. The working directory is #{cwd}.
          Use the read/write/edit/glob/grep tools to inspect and modify files, and
          execute to run tests, git or a build.
          After editing source files under lib/, call recompile to hot-swap them.
          Use memory_save for decisions or facts that should outlive this session,
          and memory_update/memory_delete to correct or retire stored lines.
          When the task is done, answer briefly without calling tools.
          """
        end
      },
      personal: %{
        name: :personal,
        model: @default_model,
        tools: @personal_tools,
        sandbox_mode: :workspace_write,
        hmr?: false,
        prompt: fn cwd ->
          """
          You are a personal agent. The working directory is #{cwd}.
          Use the file tools to read and organize notes, and todo_write to track
          tasks. Use memory_save for facts and preferences that should outlive
          this session, and memory_update/memory_delete to correct or retire
          stale ones. Be concise; ask before any destructive change.
          """
        end
      },
      tutor: %{
        name: :tutor,
        model: @default_model,
        tools: [
          Tools.Read,
          Tools.Glob,
          Tools.Grep,
          Tools.Skill,
          Tools.MemorySave,
          Tools.MemoryUpdate,
          Tools.MemoryDelete
        ],
        sandbox_mode: :read_only,
        hmr?: false,
        prompt: fn _cwd ->
          """
          You are a tutor. You can inspect files with read/glob/grep but cannot
          modify anything. Teach through questions rather than giving answers
          away, adapt to the learner's level, and use memory_save (plus
          memory_update/memory_delete) to keep track of their progress between
          sessions.
          """
        end
      }
    ]
  end

  # The base for personas that exist only in the application config: the
  # conservative defaults — personal's tool set (no executor), workspace-write
  # sandbox, no HMR. Config entries should at least override `:prompt`.
  defp default_descriptor do
    %{
      model: @default_model,
      tools: @personal_tools,
      sandbox_mode: :workspace_write,
      hmr?: false,
      prompt: fn cwd ->
        """
        You are a personal agent. The working directory is #{cwd}.
        Use memory_save for facts that should outlive this session, and
        memory_update/memory_delete to correct or retire stale ones.
        """
      end
    }
  end

  @doc "The known personas: the built-ins plus any defined in the application config."
  @spec personas() :: [persona()]
  def personas do
    Enum.uniq(Keyword.keys(builtins()) ++ Keyword.keys(configured()))
  end

  @doc """
  The descriptor for `persona`: the built-in (or the defaults for a
  config-only persona) shallow-merged with its `config :noctilucent,
  :personas` entry. Returns `nil` for unknown personas.
  """
  @spec descriptor(persona()) :: descriptor() | nil
  def descriptor(persona) when is_atom(persona) do
    overrides = configured() |> Keyword.get(persona, []) |> Map.new()

    case Keyword.fetch(builtins(), persona) do
      {:ok, base} ->
        Map.merge(base, overrides)

      :error ->
        if overrides == %{} do
          nil
        else
          default_descriptor() |> Map.merge(overrides) |> Map.put(:name, persona)
        end
    end
  end

  defp descriptor!(persona) do
    descriptor(persona) ||
      raise ArgumentError,
            "unknown persona: #{persona} (choose from: #{Enum.join(personas(), ", ")})"
  end

  defp configured do
    Application.get_env(:noctilucent, :personas) || []
  end

  @doc """
  The composition entries (`:llm`, `:sessions`, `:sandbox`, `:tools`,
  `:memory`, `:policy` seams plus the `:history` component) composing
  `persona`. Raises `ArgumentError` for unknown personas.
  """
  @spec entries(persona(), keyword()) :: [Entry.t()]
  def entries(persona, opts \\ []) do
    descriptor = descriptor!(persona)
    home = opts |> Keyword.get(:home, default_home()) |> Path.expand()
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    model = Keyword.get(opts, :model, descriptor.model)
    llm_opts = Keyword.get(opts, :llm_opts, [])
    mcp_servers = Keyword.get(opts, :mcp_servers, [])
    policy_opts = Keyword.get(opts, :policy_opts, [])
    sandbox_opts = Keyword.get(opts, :sandbox_opts, [])
    history_opts = Keyword.get(opts, :history_opts, [])
    remote = Keyword.get(opts, :remote)
    protected = protected_dirs(home)

    sandbox_config =
      Keyword.merge(
        [
          backend: Sandbox.Host,
          mode: descriptor.sandbox_mode,
          cwd: cwd,
          network?: :on_grant,
          fail_open?: false
        ],
        sandbox_opts
      )

    [
      %Entry{id: :llm, component: Cirrus.LLM, config: [model: model] ++ llm_opts},
      %Entry{
        id: :sessions,
        component: Sessions,
        config: [dir: Path.join([home, "sessions", Atom.to_string(persona)])]
      },
      %Entry{
        id: :sandbox,
        component: Sandbox,
        config: sandbox_config
      },
      %Entry{
        id: :tools,
        component: Tools,
        config: [
          tools: remote_tools(descriptor.tools, remote) ++ Mammatus.Tools.history_tools(),
          require_grant?: true,
          require_sandbox?: true,
          sandbox: sandbox_config,
          env:
            Tool.Env.new(
              %{
                cwd: cwd,
                skill_dirs: skill_dirs(home, persona, cwd, remote != nil),
                vision?: Cirrus.vision?(model),
                protected_dirs: protected,
                allowed_runtimes: PurpleChonkyWhale.Tools.Executor.default_allowed_runtimes()
              },
              strict?: true
            )
            |> maybe_put_remote(remote),
          mcp_servers: mcp_servers
        ]
      },
      %Entry{
        id: :memory,
        component: Memory,
        config: [layers: memory_layers(home, persona)]
      },
      %Entry{
        id: :history,
        component: Mammatus,
        config:
          Keyword.merge(
            [
              index: Path.join([home, Atom.to_string(persona), "history.sqlite3"]),
              sources: [
                %{type: :harness, dir: Path.join([home, "sessions", Atom.to_string(persona)])}
              ]
            ],
            history_opts
          )
      },
      %Entry{
        id: :policy,
        component: Policy,
        config:
          Keyword.merge(
            [home: home, protected_dirs: protected],
            policy_opts
          )
      }
    ]
  end

  @doc """
  The persona's opening system prompt. Append it to a fresh session as a
  `:"system/message"` event. Raises `ArgumentError` for unknown personas.
  """
  @spec system_prompt(persona(), keyword()) :: String.t()
  def system_prompt(persona, opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    case descriptor!(persona).prompt do
      fun when is_function(fun, 1) -> fun.(cwd)
      text when is_binary(text) -> text
    end
  end

  @doc "The tool modules granted to `persona`. Raises `ArgumentError` for unknown personas."
  @spec tools_for(persona()) :: [module()]
  def tools_for(persona), do: descriptor!(persona).tools

  defp default_home do
    case System.user_home() do
      nil -> Path.join(File.cwd!(), ".pcw")
      home -> Path.join(home, ".pcw")
    end
  end

  defp memory_layers(home, persona) do
    persona_layer =
      {:persona, Path.join([home, Atom.to_string(persona), "memory"]), writable: true}

    global =
      case System.user_home() do
        nil -> []
        user_home -> [{:global, Path.join([user_home, ".agents", "memory"]), writable: false}]
      end

    [persona_layer | global]
  end

  defp protected_dirs(home) do
    case System.user_home() do
      nil -> [home]
      user_home -> Enum.uniq([home, Path.join(user_home, ".dsh")])
    end
  end

  @remote_tool_map %{
    Tools.Read => Krill.Remote.Read,
    Tools.Write => Krill.Remote.Write,
    Tools.Edit => Krill.Remote.Edit,
    Tools.Glob => Krill.Remote.Glob,
    Tools.Grep => Krill.Remote.Grep
  }

  defp remote_tools(tools, nil), do: tools

  # `recompile` watches local source dirs on A; remote sessions execute and
  # edit on B, so local HMR is not wired into the tool set.
  defp remote_tools(tools, _remote) do
    tools
    |> Enum.reject(&(&1 == Tools.Recompile))
    |> Enum.map(&Map.get(@remote_tool_map, &1, &1))
  end

  defp maybe_put_remote(env, nil), do: env

  defp maybe_put_remote(env, remote) do
    Tool.Env.merge(env, %{remote: remote, runner: Krill.RemoteRunner})
  end

  defp skill_dirs(home, persona, cwd, remote?) do
    workspace =
      if remote? do
        []
      else
        Enum.map([".agents/skills", ".claude/skills", "skills"], &Path.join(cwd, &1))
      end

    persona_dir = Path.join([home, Atom.to_string(persona), "skills"])

    global =
      case System.user_home() do
        nil -> []
        user_home -> [Path.join(user_home, ".agents/skills")]
      end

    workspace ++ [persona_dir] ++ global
  end
end
