defmodule PurpleChonkyWhale.CompactionTest do
  use ExUnit.Case, async: false
  alias PurpleChonkyWhale.{AgentLoop, Compaction, Session, TokenMeter, Tools, Usage}
  alias PurpleChonkyWhale.LLM.Client
  alias Dexterous.Context

  defmodule Backend do
    def stream_text(_model, context, opts) do
      send(opts[:observer], {:request, context, opts})
      response = Agent.get_and_update(opts[:script], fn [head | tail] -> {head, tail} end)
      {text, finish, usage, action} = response
      {:ok, handle} = ReqLLM.StreamResponse.MetadataHandle.start_link(fn -> %{usage: usage} end)

      {:ok,
       %ReqLLM.StreamResponse{
         stream:
           Stream.concat(
             Stream.map([text], fn value ->
               action.()
               ReqLLM.StreamChunk.text(value)
             end),
             [ReqLLM.StreamChunk.meta(%{finish_reason: finish})]
           ),
         metadata_handle: handle,
         cancel: fn -> :ok end,
         model: "test",
         context: context
       }}
    end
  end

  setup do
    scope = :"compaction_#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), "pcw-compaction-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, session} = Session.start_link(id: "test", dir: dir, scope: scope)
    {:ok, script} = Agent.start_link(fn -> [] end)

    client = %Client{
      scope: scope,
      model: "test",
      backend: Backend,
      context_window: 6000,
      context_reserve: 500,
      compaction: [max_tokens: 300],
      opts: [script: script, observer: self()]
    }

    tools = %Tools{scope: scope, tools: %{}, env: %{}}
    %{session: session, scope: scope, dir: dir, client: client, script: script, tools: tools}
  end

  defp history(session) do
    Session.append(session, :"system/message", %{
      "content" => "Keep this system instruction verbatim."
    })

    Session.append(session, :"user/message", %{"content" => "Original task"})

    for i <- 1..12 do
      Session.append(session, :"assistant/message", %{
        "content" => "Observation #{i}: " <> String.duplicate("x", 1200)
      })
    end

    Session.append(session, :"user/message", %{"content" => "Continue; do not publish."})
  end

  defp answer(text, action \\ fn -> :ok end),
    do: {text, "stop", %{input_tokens: 50, output_tokens: 10}, action}

  defp text(messages),
    do: Enum.map_join(messages, "\n", fn m -> Enum.map_join(m.content, "", &(&1.text || "")) end)

  test "automatic compaction is durable, charged and hidden from answer chunks", ctx do
    history(ctx.session)
    before = Session.events(ctx.session)
    parent = self()

    {:ok, _} =
      Context.on(Context.new(ctx.scope), :"llm/chunk", fn chunk ->
        send(parent, {:chunk, chunk.text})
      end)

    Agent.update(ctx.script, fn _ ->
      [answer("Task pending; preserve the publication restriction."), answer("done")]
    end)

    assert {:ok, "done"} = AgentLoop.run(ctx.client, ctx.session, ctx.tools, run_id: "r1")
    events = Session.events(ctx.session)
    assert Enum.take(events, length(before)) == before
    assert Enum.any?(events, &(&1.type == :"context/compaction"))
    assert Usage.for_run(ctx.session, "r1").calls == 2
    assert Usage.for_run(ctx.session, "r1").total_tokens == 120
    assert_receive {:chunk, "done"}
    refute_receive {:chunk, "Task pending; preserve the publication restriction."}
    messages = Session.messages(ctx.session)
    assert text(messages) =~ "Keep this system instruction verbatim."
    assert text(messages) =~ "Continue; do not publish."
    assert TokenMeter.measure(messages).total < 4400
    GenServer.stop(ctx.session)
    {:ok, reopened} = Session.start_link(id: "test", dir: ctx.dir, scope: ctx.scope)
    assert Session.messages(reopened) == messages
  end

  test "steering while the summary is generated survives", ctx do
    history(ctx.session)

    Agent.update(ctx.script, fn _ ->
      [
        answer("Earlier work summarized.", fn ->
          Session.append(ctx.session, :"user/message", %{
            "content" => "New correction while compacting"
          })
        end),
        answer("done")
      ]
    end)

    assert {:ok, "done"} = AgentLoop.run(ctx.client, ctx.session, ctx.tools)
    assert text(Session.messages(ctx.session)) =~ "New correction while compacting"
    assert_receive {:request, _, _}
    assert_receive {:request, final_context, _}
    assert text(final_context.messages) =~ "New correction while compacting"
  end

  test "failed or truncated summaries leave the projection unchanged but charge usage", ctx do
    history(ctx.session)
    messages = Session.messages(ctx.session)

    Agent.update(ctx.script, fn _ ->
      [{"partial", "length", %{input_tokens: 50, output_tokens: 10}, fn -> :ok end}]
    end)

    assert {:error, %{type: :compaction_failed}} =
             AgentLoop.run(ctx.client, ctx.session, ctx.tools)

    assert Session.messages(ctx.session) == messages
    assert Usage.for_session(ctx.session).calls == 1
  end

  test "summary spend can exhaust the run before the next agent request", ctx do
    history(ctx.session)
    Agent.update(ctx.script, fn _ -> [answer("Earlier work summarized.")] end)

    assert {:error, %{type: :token_budget_exceeded}} =
             AgentLoop.run(%{ctx.client | max_run_tokens: 60}, ctx.session, ctx.tools)

    assert_receive {:request, _, _}
    refute_receive {:request, _, _}
  end

  test "cancellation during summary streaming never commits a checkpoint", ctx do
    history(ctx.session)
    original = Session.messages(ctx.session)
    {:ok, cancelled} = Agent.start_link(fn -> false end)

    Agent.update(ctx.script, fn _ ->
      [
        answer("must not commit", fn ->
          Agent.update(cancelled, fn _ -> true end)
        end)
      ]
    end)

    assert {:error, {:cancelled, :stop}} =
             AgentLoop.run(ctx.client, ctx.session, ctx.tools,
               should_cancel?: fn ->
                 if Agent.get(cancelled, & &1), do: {:cancel, :stop}, else: false
               end
             )

    assert Session.messages(ctx.session) == original
    refute Enum.any?(Session.events(ctx.session), &(&1.type == :"context/compaction"))
  end

  test "later automatic compaction carries the preceding summary forward", ctx do
    history(ctx.session)

    Agent.update(ctx.script, fn _ ->
      [answer("Remember earlier decision A."), answer("first turn")]
    end)

    assert {:ok, "first turn"} = AgentLoop.run(ctx.client, ctx.session, ctx.tools)
    assert_receive {:request, _, _}
    assert_receive {:request, _, _}

    for _ <- 1..12 do
      Session.append(ctx.session, :"assistant/message", %{
        "content" => String.duplicate("y", 1200)
      })
    end

    Session.append(ctx.session, :"user/message", %{"content" => "Continue again"})

    Agent.update(ctx.script, fn _ ->
      [answer("Remember decisions A and B."), answer("second turn")]
    end)

    assert {:ok, "second turn"} = AgentLoop.run(ctx.client, ctx.session, ctx.tools)
    assert_receive {:request, summary_context, _}
    assert text(summary_context.messages) =~ "Remember earlier decision A."
    assert Enum.count(Session.events(ctx.session), &(&1.type == :"context/compaction")) == 2
    assert text(Session.messages(ctx.session)) =~ "Remember decisions A and B."
  end

  test "disabled compaction and irreducible oversized input retain the hard guard", ctx do
    Session.append(ctx.session, :"user/message", %{"content" => String.duplicate("x", 20000)})

    assert {:error, %{type: :context_budget_exceeded}} =
             AgentLoop.run(ctx.client, ctx.session, ctx.tools)

    assert {:error, %{type: :context_budget_exceeded}} =
             AgentLoop.run(%{ctx.client | compaction: false}, ctx.session, ctx.tools)

    refute_receive {:request, _, _}
  end

  test "checkpoints reject split batches and stale writers; new compactions replace old summaries",
       ctx do
    Session.append(ctx.session, :"user/message", %{"content" => "Keep user request"})

    {:ok, call} =
      Session.append(ctx.session, :"assistant/message", %{
        "content" => "",
        "tool_calls" => [%{"id" => "c1", "name" => "read", "input" => %{}}]
      })

    {:ok, result} =
      Session.append(ctx.session, :"tool/result", %{
        "tool_call_id" => "c1",
        "name" => "read",
        "output" => String.duplicate("x", 4000)
      })

    Session.append(ctx.session, :"assistant/message", %{"content" => "recent"})

    data = %{
      "version" => 1,
      "throughSeq" => call.seq,
      "baseId" => nil,
      "preserveSeqs" => [0],
      "summary" => "first summary"
    }

    assert {:error, %{type: :invalid_compaction}} =
             Session.append(ctx.session, :"context/compaction", data)

    data = %{data | "throughSeq" => result.seq}
    assert {:ok, checkpoint} = Session.append(ctx.session, :"context/compaction", data)

    assert {:error, %{type: :invalid_compaction}} =
             Session.append(ctx.session, :"context/compaction", data)

    {:ok, more} =
      Session.append(ctx.session, :"assistant/message", %{
        "content" => String.duplicate("y", 4000)
      })

    Session.append(ctx.session, :"user/message", %{"content" => "new request"})

    data2 = %{
      data
      | "throughSeq" => more.seq,
        "baseId" => checkpoint.id,
        "preserveSeqs" => [],
        "summary" => "second summary"
    }

    assert {:ok, _} = Session.append(ctx.session, :"context/compaction", data2)
    projection = text(Session.messages(ctx.session))
    assert projection =~ "second summary"
    refute projection =~ "first summary"
    assert projection =~ "new request"
    assert length(Compaction.groups(Compaction.window(Session.events(ctx.session)))) == 2
  end

  test "compact_now compacts below threshold even with auto compaction disabled and honors prompt",
       ctx do
    Session.append(ctx.session, :"system/message", %{"content" => "System rules"})
    Session.append(ctx.session, :"user/message", %{"content" => "Original task"})

    for i <- 1..6 do
      Session.append(ctx.session, :"assistant/message", %{
        "content" => "Note #{i} " <> String.duplicate("y", 900)
      })
    end

    Session.append(ctx.session, :"user/message", %{"content" => "Latest question"})
    before = Session.messages(ctx.session)
    limit = TokenMeter.input_limit(ctx.client)
    assert TokenMeter.measure(before).total < limit * 0.8

    Agent.update(ctx.script, fn _ -> [answer("Beta summary")] end)
    client = %{ctx.client | compaction: false}

    assert {:ok, :compacted} =
             AgentLoop.compact_now(client, ctx.session, ctx.tools,
               prompt: "Focus on beta decisions"
             )

    assert_receive {:request, summary_context, _}
    system_text = text(Enum.filter(summary_context.messages, &(&1.role == :system)))
    assert system_text =~ "Summarize the archived conversation"
    assert system_text =~ "Additional focus instructions:\nFocus on beta decisions"

    projected = text(Session.messages(ctx.session))
    assert projected =~ "Beta summary"
    assert projected =~ "Latest question"
    refute projected =~ "Note 1 "
    assert Usage.for_session(ctx.session).calls == 1
  end

  test "configured compaction prompt is appended for automatic compaction", ctx do
    history(ctx.session)
    client = %{ctx.client | compaction: [max_tokens: 300, prompt: "Keep DB schema details"]}
    Agent.update(ctx.script, fn _ -> [answer("Schema summary"), answer("done")] end)

    assert {:ok, "done"} = AgentLoop.run(client, ctx.session, ctx.tools)
    assert_receive {:request, summary_context, _}
    system_text = text(Enum.filter(summary_context.messages, &(&1.role == :system)))
    assert system_text =~ "Keep DB schema details"
    assert system_text =~ "Summarize the archived conversation"
  end

  test "compact_now returns noop when no prefix is eligible and errors without a ceiling", ctx do
    Session.append(ctx.session, :"user/message", %{"content" => "Only user request"})
    assert {:ok, :noop} = AgentLoop.compact_now(ctx.client, ctx.session, ctx.tools)
    refute_receive {:request, _, _}

    client = %{ctx.client | context_window: nil}

    assert {:error, %{type: :invalid_compaction_config}} =
             AgentLoop.compact_now(client, ctx.session, ctx.tools)
  end
end
