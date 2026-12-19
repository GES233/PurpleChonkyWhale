defmodule PurpleChonkyWhale.Tool.Env do
  @moduledoc """
  The typed execution environment handed to a tool.

  Tools are plain modules shared by the kernel, the agent applications and the
  krill worker, so their environment used to be an untyped `map()` whose keys
  were duplicated at every producer and consumer. This struct is the single
  place those keys and their shapes are declared.

  The registry builds the environment at its boundary:

    * presets and the agent loop construct it with `new/2` / `merge/2`;
    * `PurpleChonkyWhale.Tools` hands a `%Env{}` to every `execute/2`;
    * `Krill` builds one for its worker side before applying a grant.

  Keys outside the known set are kept as ordinary top-level map entries on
  the struct rather than rejected: applications may need private values for
  their own tool modules (a test notification pid, for example), and both
  `env.custom_key` and `env[:custom_key]` keep working for them. Pass
  `strict?: true` to `new/2` when the caller owns the whole environment and an
  unknown key is a typo. `get/2`, `get/3`, `put/3`, `merge/2` and the `Access`
  callbacks cover both the named fields and those extensions, so `env[:cwd]`
  keeps working for direct callers that pass a plain map or keyword list.

  `execute/2` implementations still read through `Access` because tools are
  also called directly with keyword lists; the registry itself only passes
  this struct.
  """

  alias PurpleChonkyWhale.Security.Grant
  alias PurpleChonkyWhale.Sandbox

  @behaviour Access

  @typedoc "A program override: bare executable name/path or `{program, leading_args}`."
  @type program_override :: String.t() | {String.t(), [String.t()]} | nil

  @type t :: %__MODULE__{
          cwd: String.t() | nil,
          skill_dirs: [String.t()] | nil,
          vision?: boolean() | nil,
          protected_dirs: [String.t()] | nil,
          allowed_runtimes: [String.t()] | nil,
          remote: map() | keyword() | nil,
          runner: module() | nil,
          session_id: term(),
          run_id: term(),
          tool_call_id: term(),
          session: pid() | nil,
          output_archive: module() | nil,
          readable_roots: [String.t()] | nil,
          writable_roots: [String.t()] | nil,
          scope: term(),
          sandbox: Sandbox.t() | nil,
          require_sandbox?: boolean(),
          grant: Grant.t() | nil,
          shell_env: map() | keyword(),
          env_allowlist: [String.t()],
          shell_timeout_ms: integer() | nil,
          max_output_bytes: integer() | nil,
          max_saved_output_bytes: integer() | nil,
          shell: program_override(),
          powershell: program_override(),
          python: program_override(),
          elixir: program_override(),
          search_ignore_dirs: [String.t()] | nil,
          edit_hook: (String.t(), binary() -> any()) | nil,
          watch_dirs: [String.t()] | nil,
          stream_to: map() | nil,
          stream_timeout_ms: integer() | nil
        }

  defstruct cwd: nil,
            skill_dirs: nil,
            vision?: true,
            protected_dirs: nil,
            allowed_runtimes: nil,
            remote: nil,
            runner: nil,
            session_id: nil,
            run_id: nil,
            tool_call_id: nil,
            session: nil,
            output_archive: nil,
            readable_roots: nil,
            writable_roots: nil,
            scope: nil,
            sandbox: nil,
            require_sandbox?: false,
            grant: nil,
            shell_env: %{},
            env_allowlist: [],
            shell_timeout_ms: nil,
            max_output_bytes: nil,
            max_saved_output_bytes: nil,
            shell: nil,
            powershell: nil,
            python: nil,
            elixir: nil,
            search_ignore_dirs: nil,
            edit_hook: nil,
            watch_dirs: nil,
            stream_to: nil,
            stream_timeout_ms: nil

  @fields [
    :cwd,
    :skill_dirs,
    :vision?,
    :protected_dirs,
    :allowed_runtimes,
    :remote,
    :runner,
    :session_id,
    :run_id,
    :tool_call_id,
    :session,
    :output_archive,
    :readable_roots,
    :writable_roots,
    :scope,
    :sandbox,
    :require_sandbox?,
    :grant,
    :shell_env,
    :env_allowlist,
    :shell_timeout_ms,
    :max_output_bytes,
    :max_saved_output_bytes,
    :shell,
    :powershell,
    :python,
    :elixir,
    :search_ignore_dirs,
    :edit_hook,
    :watch_dirs,
    :stream_to,
    :stream_timeout_ms
  ]

  @doc """
  Build an environment from a map or keyword list.

  Known keys are moved onto the struct and their shapes are checked. Unknown
  keys are kept as top-level extensions; with `strict?: true` they raise
  instead.
  """
  @spec new(t() | map() | keyword() | nil, keyword()) :: t()
  def new(env \\ %{}, opts \\ [])

  def new(nil, _opts), do: %__MODULE__{}

  def new(%__MODULE__{} = env, opts) do
    if Keyword.get(opts, :strict?, false) and extensions(env) != [] do
      raise ArgumentError, "unknown tool env keys: #{inspect(extensions(env))}"
    end

    env
    |> normalize_defaults()
    |> validate!()
  end

  def new(fields, opts) when is_list(fields), do: fields |> Map.new() |> new(opts)

  def new(fields, opts) when is_map(fields) do
    fields = Map.delete(fields, :__struct__)

    if bad = Enum.find(Map.keys(fields), &(not is_atom(&1))) do
      raise ArgumentError, "tool env keys must be atoms, got: #{inspect(bad)}"
    end

    {known, unknown} = Enum.split_with(fields, fn {key, _value} -> key in @fields end)

    if Keyword.get(opts, :strict?, false) and unknown != [] do
      raise ArgumentError, "unknown tool env keys: #{inspect(Enum.map(unknown, &elem(&1, 0)))}"
    end

    %__MODULE__{}
    |> struct(Map.new(known))
    |> Map.merge(Map.new(unknown))
    |> normalize_defaults()
    |> validate!()
  end

  @doc "Fetch one environment key, including extension keys, as an `{:ok, value}` tuple."
  @spec fetch(t() | map() | keyword(), atom()) :: {:ok, term()} | :error
  @impl Access
  def fetch(env, key) when is_atom(key) do
    case env do
      %__MODULE__{} = env ->
        Map.fetch(env, key)

      _map_or_keyword ->
        Access.fetch(env, key)
    end
  end

  @doc "Fetch one environment key, returning `default` when it is absent."
  @spec get(t() | map() | keyword(), atom(), term()) :: term()
  def get(env, key, default \\ nil) when is_atom(key) do
    case fetch(env, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @doc "Return a copy of `env` with one key set."
  @spec put(t() | map() | keyword(), atom(), term()) :: t()
  def put(env, key, value) when is_atom(key), do: merge(env, %{key => value})

  @doc """
  Merge `extra` into `env` and return a validated struct.

  Known keys overwrite their struct fields; unknown keys merge onto the top
  level. Existing extension keys not mentioned in `extra` are retained.
  """
  @spec merge(t() | map() | keyword(), map() | keyword()) :: t()
  def merge(env, extra) do
    env = new(env)
    extra = extra |> Map.new() |> Map.delete(:__struct__)

    if bad = Enum.find(Map.keys(extra), &(not is_atom(&1))) do
      raise ArgumentError, "tool env keys must be atoms, got: #{inspect(bad)}"
    end

    {known, unknown} = Enum.split_with(extra, fn {key, _value} -> key in @fields end)

    env
    |> struct(Map.new(known))
    |> Map.merge(Map.new(unknown))
    |> normalize_defaults()
    |> validate!()
  end

  @doc "Remove one key, returning `{removed_value, updated_env}`."
  @spec pop(t() | map() | keyword(), atom()) :: {term(), t()}
  @impl Access
  def pop(env, key) when is_atom(key) do
    env = new(env)

    if key in @fields do
      defaults = %__MODULE__{}
      {Map.fetch!(env, key), Map.put(env, key, Map.fetch!(defaults, key))}
    else
      Map.pop(env, key)
    end
  end

  @impl Access
  def get_and_update(%__MODULE__{} = env, key, fun) when is_atom(key) do
    if key in @fields do
      current = Map.fetch!(env, key)

      case fun.(current) do
        {get, update} -> {get, %{env | key => update}}
        :pop -> {current, Map.put(env, key, Map.fetch!(%__MODULE__{}, key))}
      end
    else
      current = Map.get(env, key)

      case fun.(current) do
        {get, update} -> {get, Map.put(env, key, update)}
        :pop -> {current, Map.delete(env, key)}
      end
    end
  end

  def get_and_update(other, key, fun), do: Access.get_and_update(other, key, fun)

  defp extensions(%__MODULE__{} = env), do: Map.keys(env) -- [:__struct__ | @fields]

  defp validate!(%__MODULE__{} = env) do
    ensure(env.cwd, :cwd, &(is_nil(&1) or is_binary(&1)), "string or nil")
    ensure(env.vision?, :vision?, &(is_boolean(&1) or is_nil(&1)), "boolean or nil")

    ensure(env.skill_dirs, :skill_dirs, &list_or_nil?/1, "list of directories or nil")
    ensure(env.protected_dirs, :protected_dirs, &list_or_nil?/1, "list or nil")
    ensure(env.allowed_runtimes, :allowed_runtimes, &list_or_nil?/1, "list or nil")
    ensure(env.readable_roots, :readable_roots, &list_or_nil?/1, "list or nil")
    ensure(env.writable_roots, :writable_roots, &list_or_nil?/1, "list or nil")
    ensure(env.search_ignore_dirs, :search_ignore_dirs, &list_or_nil?/1, "list or nil")
    ensure(env.watch_dirs, :watch_dirs, &list_or_nil?/1, "list or nil")
    ensure(env.env_allowlist, :env_allowlist, &is_list/1, "list")
    ensure(env.require_sandbox?, :require_sandbox?, &is_boolean/1, "boolean")

    ensure(
      env.remote,
      :remote,
      &(is_nil(&1) or is_map(&1) or is_list(&1)),
      "map, keyword list or nil"
    )

    ensure(env.runner, :runner, &(is_nil(&1) or is_atom(&1)), "module or nil")
    ensure(env.output_archive, :output_archive, &(is_nil(&1) or is_atom(&1)), "module or nil")
    ensure(env.session, :session, &(is_nil(&1) or is_pid(&1)), "pid or nil")
    ensure(env.sandbox, :sandbox, &(is_nil(&1) or is_struct(&1, Sandbox)), "Sandbox or nil")
    ensure(env.grant, :grant, &(is_nil(&1) or is_struct(&1, Grant)), "Grant or nil")
    ensure(env.shell_env, :shell_env, &(is_map(&1) or is_list(&1)), "map or keyword list")
    ensure(env.edit_hook, :edit_hook, &(is_nil(&1) or is_function(&1)), "function or nil")
    ensure(env.stream_to, :stream_to, &(is_nil(&1) or is_map(&1)), "map or nil")

    ensure(env.shell_timeout_ms, :shell_timeout_ms, &integer_or_nil?/1, "integer or nil")
    ensure(env.max_output_bytes, :max_output_bytes, &integer_or_nil?/1, "integer or nil")

    ensure(
      env.max_saved_output_bytes,
      :max_saved_output_bytes,
      &integer_or_nil?/1,
      "integer or nil"
    )

    ensure(env.stream_timeout_ms, :stream_timeout_ms, &integer_or_nil?/1, "integer or nil")

    Enum.each([:shell, :powershell, :python, :elixir], fn key ->
      ensure(
        Map.fetch!(env, key),
        key,
        &program_override?/1,
        "program name/path, {program, args} or nil"
      )
    end)

    env
  end

  defp ensure(value, key, predicate, expected) do
    unless predicate.(value) do
      raise ArgumentError,
            "invalid tool env #{inspect(key)}: expected #{expected}, got: #{inspect(value)}"
    end
  end

  defp list_or_nil?(value), do: is_nil(value) or is_list(value)
  defp integer_or_nil?(value), do: is_nil(value) or is_integer(value)

  defp normalize_defaults(%__MODULE__{} = env) do
    %{
      env
      | shell_env: env.shell_env || %{},
        env_allowlist: env.env_allowlist || [],
        vision?: if(is_nil(env.vision?), do: true, else: env.vision?),
        require_sandbox?: if(is_nil(env.require_sandbox?), do: false, else: env.require_sandbox?)
    }
  end

  defp program_override?(nil), do: true
  defp program_override?(value) when is_binary(value), do: true

  defp program_override?({program, args}) when is_binary(program) and is_list(args), do: true
  defp program_override?(_value), do: false
end
