defmodule Mammatus.ToolsTest do
  use ExUnit.Case, async: false

  alias Dexterous.Context
  alias Mammatus.Tools.{Query, Read, Search, Sessions}

  setup do
    scope = :"mammatus_tools_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "mammatus-tools-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    logs = Path.join(dir, "logs")
    File.mkdir_p!(logs)

    File.write!(Path.join(logs, "session-s1.jsonl"), """
    {"type":"session","version":1,"id":"s1","created_at":1000,"cwd":"D:/proj"}
    {"seq":0,"id":"e0","parent_id":null,"type":"user/message","at":1001,"data":{"content":"the lambda calculus detour"}}
    {"seq":1,"id":"e1","parent_id":"e0","type":"assistant/message","at":1002,"data":{"content":"wrote it down"}}
    """)

    ctx = Context.new(scope)

    {:ok, _pid} =
      Context.use(ctx, Mammatus,
        index: Path.join(dir, "history.sqlite3"),
        sources: [%{type: :harness, dir: logs}]
      )

    assert eventually(fn -> match?({:ok, _}, Context.get(ctx, :history)) end)

    {:ok, env: %{scope: scope}}
  end

  defp eventually(fun, attempts \\ 50)
  defp eventually(_fun, 0), do: false

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(20)
      eventually(fun, attempts - 1)
    end
  end

  test "history_search finds indexed text", %{env: env} do
    assert {:ok, output} = Search.execute(%{"query" => "lambda"}, env)
    assert output =~ "s1#0"
    assert output =~ "lambda calculus"
  end

  test "history_sessions lists summaries with the log file", %{env: env} do
    assert {:ok, output} = Sessions.execute(%{}, env)
    assert output =~ "s1"
    assert output =~ "lambda calculus detour"
    assert output =~ "session-s1.jsonl"
  end

  test "history_read returns a verbatim window", %{env: env} do
    assert {:ok, output} = Read.execute(%{"session_id" => "s1", "from_seq" => 0}, env)
    assert output =~ "[0] user"
    assert output =~ "[1] assistant"
  end

  test "history_query runs read-only SQL", %{env: env} do
    assert {:ok, output} = Query.execute(%{"sql" => "SELECT COUNT(*) AS n FROM messages"}, env)
    assert output =~ "1 row(s)"
    assert output =~ "2"

    assert {:error, _} = Query.execute(%{"sql" => "DELETE FROM messages"}, env)
  end

  test "tools degrade to a readable error without a history provision" do
    assert {:error, %{type: :unknown_tool, message: message}} =
             Search.execute(%{"query" => "x"}, %{})

    assert message =~ "no history index"
  end
end
