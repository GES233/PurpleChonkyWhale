defmodule Noctilucent.PresetsTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Noctilucent.{Policy, Presets}
  alias PurpleChonkyWhale.{Memory, Sandbox, Sessions, Tool, Tools}
  alias Dexterous.Context
  alias DexterousLoader.Entry

  defp entry(entries, id), do: Enum.find(entries, &(&1.id == id))

  test "every persona mounts the four seams plus sandbox and policy", %{tmp_dir: tmp_dir} do
    for persona <- Presets.personas() do
      entries = Presets.entries(persona, home: tmp_dir, cwd: tmp_dir)

      assert [
               %Entry{id: :llm, component: Cirrus.LLM},
               %Entry{id: :sessions, component: Sessions},
               %Entry{id: :sandbox, component: Sandbox},
               %Entry{id: :tools, component: Tools},
               %Entry{id: :memory, component: Memory},
               %Entry{id: :history, component: Mammatus},
               %Entry{id: :policy, component: Policy}
             ] = entries

      tools_config = entry(entries, :tools).config
      assert Keyword.fetch!(tools_config, :require_grant?) == true
      assert Keyword.fetch!(tools_config, :require_sandbox?) == true
      assert %Tool.Env{} = Keyword.fetch!(tools_config, :env)

      sandbox_config = entry(entries, :sandbox).config
      expected_mode = if persona == :tutor, do: :read_only, else: :workspace_write
      assert Keyword.fetch!(sandbox_config, :mode) == expected_mode
      assert Keyword.fetch!(sandbox_config, :network?) == :on_grant
      assert Keyword.fetch!(sandbox_config, :fail_open?) == false
    end
  end

  test "Presets composition enforces Policy gate end-to-end (reads allowed, writes fail closed without ask)",
       %{tmp_dir: tmp_dir} do
    cwd = Path.join(tmp_dir, "work")
    File.mkdir_p!(cwd)
    File.write!(Path.join(cwd, "note.txt"), "hello")

    scope = :"presets_policy_e2e_#{System.unique_integer([:positive])}"
    ctx = Context.new(scope)
    entries = Presets.entries(:coding, home: Path.join(tmp_dir, "home"), cwd: cwd)
    {:ok, _loader} = DexterousLoader.start_link(ctx, entries)

    _sandbox = await_binding(ctx, :sandbox)
    tools = await_binding(ctx, :tools)
    _policy = await_binding(ctx, :policy)

    assert {:ok, "1\thello"} = Tools.execute(tools, "read", %{"file_path" => "note.txt"})

    assert {:error, %{type: :denied}} =
             Tools.execute(tools, "write", %{"file_path" => "out.txt", "content" => "blocked"})
  end

  test "remote option swaps file tools for proxies, drops recompile and injects RemoteRunner",
       %{tmp_dir: tmp_dir} do
    remote = [node: :"krill@127.0.0.1"]
    entries = Presets.entries(:coding, home: tmp_dir, cwd: "D:/work/proj", remote: remote)
    tools_config = entry(entries, :tools).config
    tools = Keyword.fetch!(tools_config, :tools)

    assert Krill.Remote.Read in tools
    assert Krill.Remote.Write in tools
    assert Krill.Remote.Edit in tools
    assert Krill.Remote.Glob in tools
    assert Krill.Remote.Grep in tools
    assert Tools.Executor in tools
    refute Tools.Read in tools
    refute Tools.Recompile in tools

    env = Keyword.fetch!(tools_config, :env)
    assert %Tool.Env{} = env
    assert env[:remote] == remote
    assert env[:runner] == Krill.RemoteRunner
    assert env[:cwd] == "D:/work/proj"
    refute Enum.any?(env[:skill_dirs], &String.starts_with?(&1, "D:/work/proj"))
  end

  defp await_binding(ctx, key, attempts \\ 50)
  defp await_binding(_ctx, key, 0), do: raise("#{key} not bound in time")

  defp await_binding(ctx, key, attempts) do
    case Context.get(ctx, key) do
      {:ok, val} ->
        val

      :error ->
        Process.sleep(10)
        await_binding(ctx, key, attempts - 1)
    end
  end

  test "memory layers are persona-writable then global-read-only", %{tmp_dir: tmp_dir} do
    layers =
      Presets.entries(:personal, home: tmp_dir)
      |> entry(:memory)
      |> Map.fetch!(:config)
      |> Keyword.fetch!(:layers)

    assert [{:persona, persona_dir, [writable: true]} | global] = layers
    assert persona_dir == Path.join([tmp_dir, "personal", "memory"])

    case global do
      [{:global, _dir, [writable: false]}] -> :ok
      [] -> :ok
    end
  end

  test "every persona can save, update and delete memories", %{tmp_dir: tmp_dir} do
    for persona <- Presets.personas() do
      tools =
        Presets.entries(persona, home: tmp_dir)
        |> entry(:tools)
        |> Map.fetch!(:config)
        |> Keyword.fetch!(:tools)

      assert Tools.MemorySave in tools
      assert Tools.MemoryUpdate in tools
      assert Tools.MemoryDelete in tools
    end
  end

  test "each persona gets its own session directory", %{tmp_dir: tmp_dir} do
    dirs =
      Map.new(Presets.personas(), fn persona ->
        entry = entry(Presets.entries(persona, home: tmp_dir), :sessions)
        {persona, Keyword.fetch!(entry.config, :dir)}
      end)

    assert dirs.coding == Path.join([tmp_dir, "sessions", "coding"])
    assert dirs.personal == Path.join([tmp_dir, "sessions", "personal"])
    assert dirs.tutor == Path.join([tmp_dir, "sessions", "tutor"])
  end

  test "tool sets grant write access by persona", %{tmp_dir: tmp_dir} do
    tools = fn persona ->
      Presets.entries(persona, home: tmp_dir)
      |> entry(:tools)
      |> Map.fetch!(:config)
      |> Keyword.fetch!(:tools)
    end

    coding = tools.(:coding)
    assert Tools.Write in coding
    assert Tools.Executor in coding
    assert Tools.Recompile in coding

    personal = tools.(:personal)
    assert Tools.Write in personal
    assert Tools.TodoWrite in personal
    refute Tools.Executor in personal
    refute Tools.Recompile in personal

    tutor = tools.(:tutor)
    assert Tools.Read in tutor
    refute Tools.Write in tutor
    refute Tools.Edit in tutor
    refute Tools.Executor in tutor
  end

  test "the skill directory chain is workspace → persona → global", %{tmp_dir: tmp_dir} do
    cwd = Path.join(tmp_dir, "proj")

    env =
      Presets.entries(:coding, home: tmp_dir, cwd: cwd)
      |> entry(:tools)
      |> Map.fetch!(:config)
      |> Keyword.fetch!(:env)

    assert [workspace | _] = env.skill_dirs
    assert workspace == Path.join(cwd, ".agents/skills")
    assert Path.join([tmp_dir, "coding", "skills"]) in env.skill_dirs

    if home = System.user_home() do
      assert List.last(env.skill_dirs) == Path.join(home, ".agents/skills")
    end
  end

  test "the model defaults per persona and is overridable", %{tmp_dir: tmp_dir} do
    default = entry(Presets.entries(:coding, home: tmp_dir), :llm)
    assert Keyword.fetch!(default.config, :model) == "deepseek:deepseek-flash"

    custom =
      Presets.entries(:tutor, home: tmp_dir, model: "anthropic:claude-sonnet-4-5")
      |> entry(:llm)

    assert Keyword.fetch!(custom.config, :model) == "anthropic:claude-sonnet-4-5"
  end

  test "the llm entry accepts Cirrus model aliases", %{tmp_dir: tmp_dir} do
    llm = Presets.entries(:coding, home: tmp_dir, model: :fast) |> entry(:llm)

    assert llm.component == Cirrus.LLM
    resolved = Cirrus.resolve_config(llm.config)
    assert resolved[:model] == "deepseek:deepseek-flash"
    assert resolved[:context_window] == Cirrus.context_window("deepseek:deepseek-flash")
  end

  test "llm_opts pass through to the llm entry", %{tmp_dir: tmp_dir} do
    entry =
      Presets.entries(:coding,
        home: tmp_dir,
        llm_opts: [temperature: 0.2, base_url: "https://relay.example.com"]
      )
      |> entry(:llm)

    assert Keyword.get(entry.config, :temperature) == 0.2
    assert Keyword.get(entry.config, :base_url) == "https://relay.example.com"
  end

  test "unknown personas raise", %{tmp_dir: tmp_dir} do
    assert_raise ArgumentError, ~r/unknown persona/, fn ->
      apply(Presets, :entries, [:unknown, [home: tmp_dir]])
    end

    assert_raise ArgumentError, ~r/unknown persona/, fn ->
      apply(Presets, :system_prompt, [:unknown, []])
    end
  end

  test "system prompts mention capabilities matching their tool sets", %{tmp_dir: tmp_dir} do
    assert Presets.system_prompt(:coding, cwd: tmp_dir) =~ "recompile"
    assert Presets.system_prompt(:personal, cwd: tmp_dir) =~ "todo_write"
    tutor = Presets.system_prompt(:tutor, cwd: tmp_dir)
    assert tutor =~ "read/glob/grep"
    assert tutor =~ "but cannot"
  end

  test "the tools env carries vision? from the model's input modalities", %{tmp_dir: tmp_dir} do
    vision? = fn model ->
      Presets.entries(:personal, home: tmp_dir, model: model)
      |> entry(:tools)
      |> Map.fetch!(:config)
      |> Keyword.fetch!(:env)
      |> Map.fetch!(:vision?)
    end

    text_only = LLMDB.Model.new!(%{id: "t", provider: :acme, modalities: %{input: [:text]}})

    sighted =
      LLMDB.Model.new!(%{id: "v", provider: :acme, modalities: %{input: [:text, :image]}})

    assert vision?.(text_only) == false
    assert vision?.(sighted) == true
    # Models unknown to the catalog fail open; the provider is the final arbiter.
    assert vision?.("acme:not-in-the-catalog") == true
  end

  test "the tools env carries protected_dirs and disables in-process elixir by default", %{
    tmp_dir: tmp_dir
  } do
    env =
      Presets.entries(:coding, home: tmp_dir, cwd: tmp_dir)
      |> entry(:tools)
      |> Map.fetch!(:config)
      |> Keyword.fetch!(:env)

    assert Path.expand(tmp_dir) in env.protected_dirs
    assert "shell" in env.allowed_runtimes
    assert "elixir_subprocess" in env.allowed_runtimes
    refute "elixir" in env.allowed_runtimes
  end
end

# The config override layer is global application env, so these tests cannot
# run concurrently with PresetsTest (or anything else resolving personas).
defmodule Noctilucent.PresetsConfigTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Noctilucent.Presets

  setup do
    on_exit(fn -> Application.delete_env(:noctilucent, :personas) end)
    :ok
  end

  test "a config entry shallow-merges onto the built-in descriptor", %{tmp_dir: tmp_dir} do
    Application.put_env(:noctilucent, :personas, personal: [model: "anthropic:claude-sonnet-4-5"])

    entries = Presets.entries(:personal, home: tmp_dir)
    llm = Enum.find(entries, &(&1.id == :llm))
    assert Keyword.fetch!(llm.config, :model) == "anthropic:claude-sonnet-4-5"

    # Untouched fields keep the built-in values.
    tools = Enum.find(entries, &(&1.id == :tools))
    assert PurpleChonkyWhale.Tools.TodoWrite in Keyword.fetch!(tools.config, :tools)

    sandbox = Enum.find(entries, &(&1.id == :sandbox))
    assert Keyword.fetch!(sandbox.config, :mode) == :workspace_write

    # The :model option still wins over the descriptor.
    entries = Presets.entries(:personal, home: tmp_dir, model: "deepseek:deepseek-flash")
    llm = Enum.find(entries, &(&1.id == :llm))
    assert Keyword.fetch!(llm.config, :model) == "deepseek:deepseek-flash"
  end

  test "a config-only persona is listed and composable", %{tmp_dir: tmp_dir} do
    Application.put_env(:noctilucent, :personas,
      reader: [tools: [PurpleChonkyWhale.Tools.Read], prompt: "You read things."]
    )

    assert :reader in Presets.personas()

    entries = Presets.entries(:reader, home: tmp_dir)
    tools = Enum.find(entries, &(&1.id == :tools))

    assert Keyword.fetch!(tools.config, :tools) ==
             [PurpleChonkyWhale.Tools.Read] ++ Mammatus.Tools.history_tools()

    # Config-only personas fall back to the conservative defaults.
    sandbox = Enum.find(entries, &(&1.id == :sandbox))
    assert Keyword.fetch!(sandbox.config, :mode) == :workspace_write

    sessions = Enum.find(entries, &(&1.id == :sessions))
    assert Keyword.fetch!(sessions.config, :dir) == Path.join([tmp_dir, "sessions", "reader"])

    assert Presets.system_prompt(:reader, cwd: tmp_dir) == "You read things."
  end

  test "descriptor/1 returns nil for unknown personas and carries hmr?", %{} do
    assert Presets.descriptor(:unknown) == nil
    assert Presets.descriptor(:coding).hmr? == true
    assert Presets.descriptor(:personal).hmr? == false
    assert Presets.descriptor(:tutor).hmr? == false
  end
end
