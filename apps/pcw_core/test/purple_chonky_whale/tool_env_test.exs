defmodule PurpleChonkyWhale.Tool.EnvTest do
  use ExUnit.Case, async: true

  alias PurpleChonkyWhale.{Tool, Tools}

  test "new/1 normalizes maps and keyword lists and exposes the documented defaults" do
    env = Tool.Env.new(cwd: "/tmp/work")

    assert %Tool.Env{} = env
    assert env.cwd == "/tmp/work"
    assert env[:cwd] == "/tmp/work"
    assert env.vision? == true
    assert env.shell_env == %{}
    assert env.env_allowlist == []
    assert env.require_sandbox? == false
    assert Tool.Env.get(env, :missing, :fallback) == :fallback

    defaults = Tool.Env.new(%{shell_env: nil, env_allowlist: nil, vision?: nil})
    assert defaults.shell_env == %{}
    assert defaults.env_allowlist == []
    assert defaults.vision? == true
  end

  test "unknown keys are retained as accessible extensions, or rejected in strict mode" do
    env = Tool.Env.new(%{cwd: "/tmp/work", custom_marker: 42})

    assert env[:custom_marker] == 42
    assert Tool.Env.get(env, :custom_marker) == 42
    assert Map.has_key?(Map.from_struct(env), :custom_marker)

    assert_raise ArgumentError, ~r/unknown tool env keys: \[:typo\]/, fn ->
      Tool.Env.new(%{cwd: "/tmp/work", typo: true}, strict?: true)
    end
  end

  test "merge/2 keeps existing extensions, updates known fields and validates the result" do
    env =
      %{cwd: "/tmp/work", custom_marker: 1}
      |> Tool.Env.new()
      |> Tool.Env.merge(%{custom_marker: 2, run_id: "run-1"})
      |> Tool.Env.merge(%{shell_env: %{"A" => "B"}})

    assert %Tool.Env{cwd: "/tmp/work", run_id: "run-1"} = env
    assert env[:custom_marker] == 2
    assert env.shell_env == %{"A" => "B"}

    updated = Tool.Env.merge(env, %{vision?: false})
    assert %Tool.Env{vision?: false} = updated
    assert updated[:custom_marker] == 2

    assert_raise ArgumentError, ~r/invalid tool env :cwd/, fn ->
      Tool.Env.merge(env, %{cwd: 123})
    end
  end

  test "Tools.with_env returns a typed environment and keeps extra keys accessible" do
    registry = %Tools{tools: %{}, env: %{cwd: "/tmp/work", notify_pid: self()}, scope: :unused}

    updated = Tools.with_env(registry, %{run_id: "run-1"})
    assert %Tools{env: env} = updated

    assert %Tool.Env{cwd: "/tmp/work", run_id: "run-1"} = env
    assert env[:notify_pid] == self()

    # The original registry is not mutated (immutable data).
    assert registry.env[:run_id] == nil
    assert registry.env[:notify_pid] == self()
  end

  test "Access get_and_update works on named fields and extensions" do
    env = Tool.Env.new(%{cwd: "/tmp/work", custom_marker: 1})

    assert {"/tmp/work", %Tool.Env{cwd: "/tmp/other"}} =
             get_and_update_in(env[:cwd], &{&1, "/tmp/other"})

    assert {1, updated} = get_and_update_in(env[:custom_marker], &{&1, &1 + 1})
    assert %Tool.Env{} = updated
    assert updated[:custom_marker] == 2
  end
end
