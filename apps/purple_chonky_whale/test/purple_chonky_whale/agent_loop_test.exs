defmodule PurpleChonkyWhale.AgentLoopTest do
  use ExUnit.Case, async: false

  alias PurpleChonkyWhale.{AgentLoop, Session, Sessions, Tools, Usage}
  alias PurpleChonkyWhale.LLM.Client
  alias PurpleChonkyWhale.Tools.{Read, Write}
  alias Dexterous.Context

  defmodule ScriptedBackend do
    @moduledoc false

    # opts[:script] is an Agent holding a list of canned responses; each
    # call pops the next one. opts[:kill_session] kills that session process
    # mid-call, simulating a session that dies while a step is in flight.
    def stream_text(_model, _context, opts) do
      script = Keyword.fetch!(opts, :script)

      response =
        Agent.get_and_update(script, fn
          [head | rest] -> {head, rest}
          [] -> {{:text, "(script exhausted)"}, []}
        end)

      if pid = opts[:kill_session], do: GenServer.stop(pid)

      {:ok, to_stream_response(response)}
    end

    defp to_stream_response({:text, text}) do
      stream([ReqLLM.StreamChunk.text(text), ReqLLM.StreamChunk.meta(%{finish_reason: "stop"})])
    end

    defp to_stream_response({:tool_calls, calls}) do
      chunks =
        Enum.map(calls, fn call ->
          ReqLLM.StreamChunk.tool_call(call.name, call.arguments, %{"id" => call.id})
        end)

      stream(chunks ++ [ReqLLM.StreamChunk.meta(%{finish_reason: "tool_use"})])
    end

    defp to_stream_response({:text_with_usage, text, usage}) do
      {:text, text}
      |> to_stream_response()
      |> with_usage(usage)
    end

    defp to_stream_response({:tool_calls_with_usage, calls, usage}) do
      {:tool_calls, calls}
      |> to_stream_response()
      |> with_usage(usage)
    end

    defp to_stream_response({:thinking_tool_calls, thinking, signature, calls}) do
      thinking_chunk =
        ReqLLM.StreamChunk.thinking(thinking, %{signature: signature, provider: :anthropic})

      call_chunks =
        Enum.map(calls, fn call ->
          ReqLLM.StreamChunk.tool_call(call.name, call.arguments, %{"id" => call.id})
        end)

      stream(
        [thinking_chunk | call_chunks] ++ [ReqLLM.StreamChunk.meta(%{finish_reason: "tool_use"})]
      )
    end

    defp to_stream_response({:stream_timeout, reason}) do
      raising_stream =
        Stream.resource(
          fn -> :ok end,
          fn :ok ->
            raise %ReqLLM.Error.API.Stream{
              reason: "Stream failed: #{inspect(reason)}",
              cause: reason
            }
          end,
          fn _ -> :ok end
        )

      stream(raising_stream)
    end

    defp stream(chunks) do
      %ReqLLM.StreamResponse{
        stream: chunks,
        metadata_handle: nil,
        cancel: fn -> :ok end,
        model: "scripted",
        context: ReqLLM.Context.new()
      }
    end

    defp with_usage(%ReqLLM.StreamResponse{} = response, usage) do
      {:ok, handle} =
        ReqLLM.StreamResponse.MetadataHandle.start_link(fn -> %{usage: usage} end)

      %{response | metadata_handle: handle}
    end
  end

  setup do
    scope = :"loop_test_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "pcw-loop-test-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    ctx = Context.new(scope)

    {:ok, _} = Context.use(ctx, Sessions, dir: Path.join(dir, "sessions"))
    {:ok, _} = Context.use(ctx, Tools, tools: [Read, Write], env: %{cwd: dir})

    {:ok, script} = Agent.start_link(fn -> [] end)

    client = %Client{
      scope: scope,
      model: "scripted",
      backend: ScriptedBackend,
      opts: [script: script]
    }

    {:ok, ctx: ctx, scope: scope, dir: dir, script: script, client: client}
  end

  defp open_session(%{dir: dir, scope: scope}, id) do
    {:ok, pid} = Session.start_link(id: id, dir: Path.join(dir, "sessions"), scope: scope)
    {:ok, _} = Session.append(pid, :"user/message", %{"content" => "do the thing"})
    pid
  end

  defp script(script, responses), do: Agent.update(script, fn _ -> responses end)

  test "a final answer ends the turn with no tool calls", %{
    dir: dir,
    client: client,
    script: script
  } do
    session = open_session(%{dir: dir, scope: client.scope}, :s1)
    script(script, [{:text, "done already"}])

    assert {:ok, "done already"} =
             AgentLoop.run(client, session, %Tools{tools: %{}, env: %{}, scope: client.scope})

    types = session |> Session.events() |> Enum.map(& &1.type)

    assert types == [
             :"user/message",
             :"turn/start",
             :"step/start",
             :"assistant/message",
             :"turn/end"
           ]

    messages = Session.messages(session)
    assert Enum.map(messages, & &1.role) == [:user, :assistant]
  end

  test "a tool call round: tool runs, result is logged, loop continues", %{
    dir: dir,
    ctx: ctx,
    script: script
  } do
    sessions = await(ctx, :sessions)
    tools = await(ctx, :tools)
    {:ok, session} = Sessions.open(sessions, :s2)
    {:ok, _} = Session.append(session, :"user/message", %{"content" => "write the file"})

    script(script, [
      {:tool_calls,
       [%{id: "c1", name: "write", arguments: %{"file_path" => "out.txt", "content" => "hello"}}]},
      {:text, "wrote it"}
    ])

    assert {:ok, "wrote it"} = AgentLoop.run(client_from(ctx, script), session, tools)
    assert File.read!(Path.join(dir, "out.txt")) == "hello"

    types = session |> Session.events() |> Enum.map(& &1.type)

    assert types == [
             :"user/message",
             :"turn/start",
             :"step/start",
             :"assistant/message",
             :"tool/result",
             :"step/start",
             :"assistant/message",
             :"turn/end"
           ]

    # The model-visible history of the next step contains the tool exchange.
    assert Enum.map(Session.messages(session), & &1.role) == [
             :user,
             :assistant,
             :tool,
             :assistant
           ]
  end

  test "one step may carry several tool calls; each runs and is logged", %{
    ctx: ctx,
    script: script,
    dir: dir
  } do
    tools = await(ctx, :tools)
    session = open_session(%{dir: dir, scope: ctx.scope}, :s2b)

    script(script, [
      {:tool_calls,
       [
         %{id: "c1", name: "write", arguments: %{"file_path" => "a.txt", "content" => "A"}},
         %{id: "c2", name: "write", arguments: %{"file_path" => "b.txt", "content" => "B"}}
       ]},
      {:text, "both written"}
    ])

    assert {:ok, "both written"} = AgentLoop.run(client_from(ctx, script), session, tools)
    assert File.read!(Path.join(dir, "a.txt")) == "A"
    assert File.read!(Path.join(dir, "b.txt")) == "B"

    types = session |> Session.events() |> Enum.map(& &1.type)

    assert types == [
             :"user/message",
             :"turn/start",
             :"step/start",
             :"assistant/message",
             :"tool/result",
             :"tool/result",
             :"step/start",
             :"assistant/message",
             :"turn/end"
           ]

    # The assistant message carries both calls; each gets its own tool message.
    assert Enum.map(Session.messages(session), & &1.role) == [
             :user,
             :assistant,
             :tool,
             :tool,
             :assistant
           ]

    assert Enum.map(Session.events(session), & &1.type)
           |> Enum.filter(&(&1 == :"tool/result"))
           |> length() ==
             2
  end

  test "chunks flow through the event bus while the loop runs", %{
    ctx: ctx,
    script: script,
    dir: dir
  } do
    tools = await(ctx, :tools)
    session = open_session(%{dir: dir, scope: ctx.scope}, :s3)
    test_pid = self()
    {:ok, _} = Context.on(ctx, :"llm/chunk", fn chunk -> send(test_pid, {:chunk, chunk.type}) end)

    script(script, [
      {:tool_calls,
       [%{id: "c1", name: "write", arguments: %{"file_path" => "o.txt", "content" => "x"}}]},
      {:text, "ok"}
    ])

    assert {:ok, "ok"} = AgentLoop.run(client_from(ctx, script), session, tools)
    assert_received {:chunk, :tool_call}
    assert_received {:chunk, :content}
  end

  test "the step budget caps runaway loops and still closes the turn", %{
    ctx: ctx,
    script: script,
    dir: dir
  } do
    tools = await(ctx, :tools)
    session = open_session(%{dir: dir, scope: ctx.scope}, :s4)

    endless =
      {:tool_calls,
       [%{id: "c", name: "write", arguments: %{"file_path" => "x.txt", "content" => "x"}}]}

    script(script, List.duplicate(endless, 10))

    assert {:error, :max_steps_exceeded} =
             AgentLoop.run(client_from(ctx, script), session, tools, max_steps: 3)

    types = session |> Session.events() |> Enum.map(& &1.type)
    assert List.last(types) == :"turn/end"
    assert Enum.count(types, &(&1 == :"step/start")) == 3
  end

  test "a session dying mid-turn fails the step, not the runner", %{
    ctx: ctx,
    script: script,
    dir: dir
  } do
    tools = await(ctx, :tools)
    session = open_session(%{dir: dir, scope: ctx.scope}, :s5)
    script(script, [{:text, "never appended"}])

    client = %Client{
      scope: ctx.scope,
      model: "scripted",
      backend: ScriptedBackend,
      opts: [script: script, kill_session: session]
    }

    # The step's own Session.append fails with :noproc; the turn-closing
    # append in the `after` clause must not mask that with a second crash.
    assert catch_exit(AgentLoop.run(client, session, tools))
  end

  test "persists thinking and signature across tool call steps and seals prior interrupted calls",
       %{
         ctx: ctx,
         script: script,
         dir: dir
       } do
    tools = await(ctx, :tools)
    session = open_session(%{dir: dir, scope: ctx.scope}, :s6)

    # Seed an unsettled tool call from a previous interrupted turn.
    {:ok, _} =
      Session.append(session, :"assistant/message", %{
        "content" => "",
        "tool_calls" => [%{"id" => "dangling_1", "name" => "read", "input" => %{}}]
      })

    script(script, [
      {:thinking_tool_calls, "Let me write hello.txt first.", "sig_claude_999",
       [%{id: "c1", name: "write", arguments: %{"file_path" => "hello.txt", "content" => "hi"}}]},
      {:text, "all done"}
    ])

    assert {:ok, "all done"} = AgentLoop.run(client_from(ctx, script), session, tools)

    messages = Session.messages(session)

    # The dangling call from before the turn was sealed with an error result,
    # and the new assistant step preserved its thinking + signature.
    assert Enum.any?(messages, fn msg ->
             msg.role == :tool and msg.tool_call_id == "dangling_1" and
               msg.metadata.is_error == true
           end)

    thinking_assistant =
      Enum.find(messages, fn msg ->
        msg.role == :assistant and is_list(msg.reasoning_details) and msg.reasoning_details != []
      end)

    assert thinking_assistant != nil

    assert [
             %ReqLLM.Message.ReasoningDetails{
               text: "Let me write hello.txt first.",
               signature: "sig_claude_999",
               encrypted?: true,
               provider: :anthropic
             }
           ] = thinking_assistant.reasoning_details
  end

  test "a mid-stream transport timeout returns {:error, _} and closes the turn without crashing",
       %{
         ctx: ctx,
         script: script,
         dir: dir
       } do
    tools = await(ctx, :tools)
    session = open_session(%{dir: dir, scope: ctx.scope}, :s7)
    script(script, [{:stream_timeout, :timeout}])

    assert {:error, %ReqLLM.Error.API.Stream{cause: :timeout}} =
             AgentLoop.run(client_from(ctx, script), session, tools)

    types = session |> Session.events() |> Enum.map(& &1.type)
    assert List.last(types) == :"turn/end"
  end

  test "records provider usage as a non-model-visible session event", %{
    ctx: ctx,
    dir: dir,
    script: script,
    client: client
  } do
    session = open_session(%{dir: dir, scope: ctx.scope}, :s_usage)

    script(script, [
      {:text_with_usage, "done",
       %{input_tokens: 10, output_tokens: 4, total_cost: 0.001}}
    ])

    assert {:ok, "done"} =
             AgentLoop.run(
               client,
               session,
               %Tools{tools: %{}, env: %{}, scope: client.scope},
               run_id: "run_usage"
             )

    usage_events =
      session
      |> Session.events()
      |> Enum.filter(&(&1.type == :"llm/usage"))

    assert [
             %{
               data: %{
                 "runId" => "run_usage",
                 "step" => 0,
                 "usage" => %{"input_tokens" => 10, "output_tokens" => 4, "total_tokens" => 14}
               }
             }
           ] = usage_events

    assert Usage.for_session(session).total_tokens == 14
    assert Usage.for_session(session).total_cost == 0.001
    assert Enum.map(Session.messages(session), & &1.role) == [:user, :assistant]
  end

  test "refuses a request over the estimated context budget before calling the backend", %{
    ctx: ctx,
    dir: dir,
    script: script,
    client: client
  } do
    session = open_session(%{dir: dir, scope: ctx.scope}, :s_budget)
    script(script, [{:text, "should not run"}])

    client = %{client | context_window: 1, context_reserve: 0}

    assert {:error, %{type: :context_budget_exceeded}} =
             AgentLoop.run(
               client,
               session,
               %Tools{tools: %{}, env: %{}, scope: client.scope}
             )

    assert Agent.get(script, & &1) == [{:text, "should not run"}]
    refute Enum.any?(Session.events(session), &(&1.type == :"assistant/message"))
    assert List.last(Session.events(session)).type == :"turn/end"
  end

  test "stops before the next step once a run exceeds its token budget", %{
    ctx: ctx,
    dir: dir,
    script: script,
    client: client
  } do
    tools = await(ctx, :tools)
    session = open_session(%{dir: dir, scope: ctx.scope}, :s_run_budget)

    script(script, [
      {:tool_calls_with_usage,
       [%{id: "c1", name: "write", arguments: %{"file_path" => "out.txt", "content" => "hi"}}],
       %{input_tokens: 10, output_tokens: 2, total_tokens: 12}},
      {:text, "should not run"}
    ])

    client = %{client | max_run_tokens: 12}

    assert {:error, %{type: :token_budget_exceeded, scope: :run}} =
             AgentLoop.run(client, session, tools)

    assert Agent.get(script, & &1) == [{:text, "should not run"}]
  end

  test "uses prior usage events for the session token budget", %{
    ctx: ctx,
    dir: dir,
    script: script,
    client: client
  } do
    session = open_session(%{dir: dir, scope: ctx.scope}, :s_session_budget)
    script(script, [{:text, "should not run"}])

    {:ok, _} =
      Usage.append(session, "previous_run", 0, %{
        input_tokens: 10,
        output_tokens: 10,
        total_tokens: 20
      })

    client = %{client | max_session_tokens: 20}

    assert {:error, %{type: :token_budget_exceeded, scope: :session}} =
             AgentLoop.run(
               client,
               session,
               %Tools{tools: %{}, env: %{}, scope: client.scope},
               run_id: "next_run"
             )

    assert Agent.get(script, & &1) == [{:text, "should not run"}]
  end

  defp client_from(ctx, script) do
    %Client{scope: ctx.scope, model: "scripted", backend: ScriptedBackend, opts: [script: script]}
  end

  defp await(ctx, key) do
    Enum.reduce_while(1..100, nil, fn _, _ ->
      case Context.get(ctx, key) do
        {:ok, value} -> {:halt, value}
        :error -> {:cont, Process.sleep(10)}
      end
    end) || raise "#{key} was not bound in time"
  end
end
