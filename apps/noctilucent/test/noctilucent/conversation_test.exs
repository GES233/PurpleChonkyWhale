defmodule Noctilucent.ConversationTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias Noctilucent.{CLI, Conversation, Gateway}
  alias PurpleChonkyWhale.{AgentRun, Session}
  @moduletag :tmp_dir

  defmodule Backend do
    def stream_text(model, context, opts) do
      script = Keyword.fetch!(opts, :script)

      step =
        Agent.get_and_update(script, fn
          [head | tail] -> {head, tail}
          [] -> {{:text, "done"}, []}
        end)

      chunks =
        case step do
          {:block, test} ->
            send(test, {:model_waiting, self()})

            receive do
              :release -> [ReqLLM.StreamChunk.text("released")]
            end

          {:write, path} ->
            [
              ReqLLM.StreamChunk.tool_call(
                "write",
                %{"file_path" => path, "content" => "approved"},
                %{
                  "id" => "call-write"
                }
              )
            ]

          {:text, text} ->
            [ReqLLM.StreamChunk.text(text)]

          {:summary, test, text} ->
            send(test, {:summary_request, context})
            [ReqLLM.StreamChunk.text(text)]
        end

      {:ok,
       %ReqLLM.StreamResponse{
         stream: chunks,
         metadata_handle: nil,
         cancel: fn -> :ok end,
         model: model,
         context: context
       }}
    end
  end

  setup %{tmp_dir: dir} do
    script = start_supervised!({Agent, fn -> [] end})

    opts = [
      persona: :personal,
      home: Path.join(dir, "home"),
      cwd: dir,
      session: "test",
      llm_opts: [backend: Backend, script: script]
    ]

    {:ok, server} = Gateway.open(opts)

    on_exit(fn ->
      if Process.alive?(server),
        do: DynamicSupervisor.terminate_child(Noctilucent.ConversationSupervisor, server)
    end)

    %{server: server, opts: opts, script: script}
  end

  test "client death leaves a running task alive; open attaches without reopening the log", ctx do
    # Capture the test pid outside the Agent callback.
    test = self()
    Agent.update(ctx.script, fn _ -> [{:block, test}] end)

    client =
      spawn(fn ->
        {:ok, _} = Conversation.attach(ctx.server)
        send(test, {:submitted, Conversation.submit(ctx.server, "hello")})
      end)

    mon = Process.monitor(client)
    assert_receive {:submitted, {:ok, {:started, run_id}}}, 2000
    assert_receive {:DOWN, ^mon, :process, ^client, _}
    assert_receive {:model_waiting, worker}, 2000
    assert AgentRun.status(run_id).status == :running
    before_events = Conversation.history(ctx.server)
    assert {:ok, same} = Gateway.open(ctx.opts)
    assert same == ctx.server
    assert Conversation.history(same) == before_events
    {:ok, snap} = Conversation.attach(same)
    assert snap.run_id == run_id
    send(worker, :release)
    assert_receive {:conversation, ^same, {:finished, ^run_id, {:ok, "released"}}}, 2000
  end

  test "real tool approval survives EOF and can be answered once after reconnect", ctx do
    path = Path.join(ctx.tmp_dir, "result.txt")
    Agent.update(ctx.script, fn _ -> [{:write, path}] end)
    {:ok, _} = Conversation.attach(ctx.server)
    {:ok, {:started, run_id}} = Conversation.submit(ctx.server, "write the file")
    server = ctx.server
    assert_receive {:conversation, ^server, {:approval, approval}}, 3000
    refute File.exists?(path)
    send(self(), :stdin_eof)
    output = capture_io(fn -> CLI.connect(server, read_stdin?: false) end)
    assert output =~ "approval required"
    assert output =~ "detached"
    assert [%{id: id}] = Conversation.snapshot(server).approvals
    assert id == approval.id
    {:ok, resumed} = Conversation.attach(server)
    assert [%{id: ^id}] = resumed.approvals
    assert :ok = Conversation.answer(server, id, :once)
    assert {:error, :approval_expired} = Conversation.answer(server, id, :once)
    assert_receive {:conversation, ^server, {:finished, ^run_id, {:ok, "done"}}}, 3000
    assert File.read!(path) == "approved"
  end

  test "concurrent clients cannot answer the same approval twice", ctx do
    Agent.update(ctx.script, fn _ -> [{:write, Path.join(ctx.tmp_dir, "race.txt")}] end)
    server = ctx.server
    Conversation.attach(server)
    Conversation.submit(server, "write")
    assert_receive {:conversation, ^server, {:approval, %{id: id}}}, 3000

    replies =
      [:once, :deny]
      |> Enum.map(fn choice -> Task.async(fn -> Conversation.answer(server, id, choice) end) end)
      |> Enum.map(&Task.await/1)

    assert Enum.sort(replies) == Enum.sort([:ok, {:error, :approval_expired}])
  end

  test "cancel invalidates approval without executing the tool", ctx do
    path = Path.join(ctx.tmp_dir, "cancelled.txt")
    Agent.update(ctx.script, fn _ -> [{:write, path}] end)
    server = ctx.server
    Conversation.attach(server)
    {:ok, {:started, run_id}} = Conversation.submit(server, "write")
    assert_receive {:conversation, ^server, {:approval, %{id: id}}}, 3000
    assert :ok = Conversation.cancel(server)
    assert {:error, :approval_expired} = Conversation.answer(server, id, :once)
    assert_receive {:conversation, ^server, {:finished, ^run_id, _}}, 3000
    refute File.exists?(path)
    assert Conversation.snapshot(server).approvals == []
  end

  test "policy timeout removes the pending approval even with no clients", ctx do
    test = self()
    Agent.update(ctx.script, fn _ -> [{:block, test}] end)
    server = ctx.server
    {:ok, {:started, run_id}} = Conversation.submit(server, "wait")
    assert_receive {:model_waiting, _}, 2000

    policy =
      start_supervised!({Clearance.Policy, asker: &Conversation.ask(server, &1), auto_allow: []})

    task =
      Task.async(fn ->
        Clearance.check(
          policy,
          %{name: "write", arguments: %{}, capabilities: [:fs_write], run_id: run_id},
          300
        )
      end)

    eventually(fn -> Conversation.snapshot(server).approvals != [] end)
    [approval] = Conversation.snapshot(server).approvals
    assert {:deny, _} = Task.await(task)
    eventually(fn -> Conversation.snapshot(server).approvals == [] end)
    assert {:error, :approval_expired} = Conversation.answer(server, approval.id, :once)
  end

  test "backend owns FIFO submissions when the client detaches", ctx do
    test = self()
    Agent.update(ctx.script, fn _ -> [{:block, test}, {:text, "second"}, {:text, "third"}] end)
    server = ctx.server
    Conversation.attach(server)
    Conversation.submit(server, "first")
    assert_receive {:model_waiting, worker}, 2000
    assert {:ok, {:queued, _}} = Conversation.submit(server, "second")
    assert {:ok, {:queued, _}} = Conversation.submit(server, "third")
    Conversation.detach(server)
    send(worker, :release)

    eventually(fn ->
      snap = Conversation.snapshot(server)
      snap.phase == :idle && snap.queued == []
    end)

    prompts =
      for %{type: :"user/message", data: data} <- Conversation.history(server),
          do: data["content"]

    assert prompts == ["first", "second", "third"]
  end

  test "notification retries are idempotent, replayable and never start the model", ctx do
    server = ctx.server
    {:ok, first} = Conversation.notify(server, "remote-worker", "m1", "finished remotely")
    assert {:ok, ^first} = Conversation.notify(server, "remote-worker", "m1", "finished remotely")

    assert {:error, :message_id_conflict} =
             Conversation.notify(server, "remote-worker", "m1", "different")

    {:ok, snap} = Conversation.attach(server, first.seq - 1)
    assert snap.events == [first]
    assert snap.run_id == nil
    assert Conversation.history(server, first.seq) == []
    assert Agent.get(ctx.script, & &1) == []
  end

  test "terminal quit detaches during execution and leaves queued work in the backend", ctx do
    test = self()
    Agent.update(ctx.script, fn _ -> [{:block, test}] end)
    server = ctx.server
    {:ok, {:started, id}} = Conversation.submit(server, "first")
    assert_receive {:model_waiting, worker}, 2000
    send(self(), {:stdin_line, "second"})
    send(self(), {:stdin_line, "/quit"})
    output = capture_io(fn -> CLI.connect(server, read_stdin?: false) end)
    assert output =~ "queued"
    assert AgentRun.status(id).status == :running
    assert [%{text: "second"}] = Conversation.snapshot(server).queued
    send(worker, :release)
  end

  test "two concurrent opens share one owner and a fresh scope", ctx do
    results =
      1..4
      |> Enum.map(fn _ -> Task.async(fn -> Gateway.open(ctx.opts) end) end)
      |> Enum.map(&Task.await/1)

    assert Enum.uniq(results) == [{:ok, ctx.server}]

    assert {:error, :invalid_session_id} =
             Gateway.open(Keyword.put(ctx.opts, :session, "../test"))
  end

  test "same session name in two homes can run concurrently", ctx do
    test = self()
    Agent.update(ctx.script, fn _ -> [{:block, test}, {:block, test}] end)

    {:ok, other} =
      Gateway.open(Keyword.put(ctx.opts, :home, Path.join(ctx.tmp_dir, "other-home")))

    on_exit(fn -> if Process.alive?(other), do: Conversation.close(other) end)
    assert {:ok, {:started, first}} = Conversation.submit(ctx.server, "one")
    assert_receive {:model_waiting, worker1}, 2000
    assert {:ok, {:started, second}} = Conversation.submit(other, "two")
    assert_receive {:model_waiting, worker2}, 2000
    assert first != second
    assert AgentRun.status(first).status == :running
    assert AgentRun.status(second).status == :running
    send(worker1, :release)
    send(worker2, :release)
  end

  test "a killed conversation retires its running composition without restarting the run", ctx do
    test = self()
    Agent.update(ctx.script, fn _ -> [{:block, test}] end)
    server = ctx.server
    {:ok, {:started, _}} = Conversation.submit(server, "wait")
    assert_receive {:model_waiting, worker}, 2000
    state = :sys.get_state(server)
    run_pid = state.run.pid
    session_pid = state.host.session
    resources = state.resources

    ExUnit.CaptureLog.capture_log(fn ->
      Process.exit(server, :kill)
      eventually(fn -> not Process.alive?(resources) end)
      eventually(fn -> not Process.alive?(run_pid) && not Process.alive?(session_pid) end)
      refute Process.alive?(worker)
    end)
  end

  test "terminal session switching leaves the old run alive and detaches the new subscription on EOF",
       ctx do
    test = self()
    Agent.update(ctx.script, fn _ -> [{:block, test}] end)
    {:ok, {:started, id}} = Conversation.submit(ctx.server, "wait")
    assert_receive {:model_waiting, worker}, 2000
    send(self(), {:stdin_line, "/resume another"})
    send(self(), :stdin_eof)
    capture_io(fn -> CLI.connect(ctx.server, read_stdin?: false, open_opts: ctx.opts) end)
    {:ok, other} = Gateway.open(Keyword.put(ctx.opts, :session, "another"))
    on_exit(fn -> if Process.alive?(other), do: Conversation.close(other) end)
    assert :sys.get_state(other).clients == %{}
    assert :sys.get_state(ctx.server).clients == %{}
    assert AgentRun.status(id).status == :running
    send(worker, :release)
  end

  test "inbox notifications persist across explicit close and reopen", ctx do
    assert {:ok, event} = Conversation.notify(ctx.server, "agent", "message-1", "report")
    Conversation.close(ctx.server)
    {:ok, reopened} = Gateway.open(ctx.opts)
    on_exit(fn -> if Process.alive?(reopened), do: Conversation.close(reopened) end)
    assert {:ok, ^event} = Conversation.notify(reopened, "agent", "message-1", "report")
    assert Conversation.snapshot(reopened).run_id == nil
  end

  test "Conversation.compact compacts with a prompt and rejects busy state", ctx do
    test = self()
    server = open_compact_server(ctx)
    seed_compact_history(server)
    {:ok, _} = Conversation.attach(server)

    Agent.update(ctx.script, fn _ -> [{:block, test}] end)
    {:ok, {:started, _}} = Conversation.submit(server, "keep me busy")
    assert_receive {:model_waiting, worker}, 2000
    assert {:error, :busy} = Conversation.compact(server, nil)
    send(worker, :release)
    assert_receive {:conversation, ^server, {:finished, _, {:ok, _}}}, 2000

    Agent.update(ctx.script, fn _ -> [{:summary, test, "Gamma summary"}] end)
    assert :ok = Conversation.compact(server, "Focus on gamma")
    assert_receive {:conversation, ^server, {:compacted, {:ok, :compacted}}}, 3000
    assert_receive {:summary_request, summary_context}
    assert system_prompt_text(summary_context) =~ "Focus on gamma"

    checkpoint =
      Enum.find(Conversation.history(server), &(&1.type == :"context/compaction"))

    assert checkpoint.data["summary"] == "Gamma summary"
    assert Conversation.snapshot(server).phase == :idle
  end

  test "terminal /compact passes an optional prompt and prints the result", ctx do
    test = self()
    server = open_compact_server(ctx)
    seed_compact_history(server)
    Agent.update(ctx.script, fn _ -> [{:summary, test, "Cli summary"}] end)

    send(self(), {:stdin_line, "/compact focus via cli"})

    spawn(fn ->
      try do
        eventually(fn ->
          Enum.any?(Conversation.history(server), &(&1.type == :"context/compaction"))
        end)
      after
        send(test, {:stdin_line, "/quit"})
      end
    end)

    output = capture_io(fn -> CLI.connect(server, read_stdin?: false) end)
    assert output =~ "[compacting context...]"
    assert output =~ "[context compacted]"
    assert_receive {:summary_request, summary_context}
    assert system_prompt_text(summary_context) =~ "Additional focus instructions:\nfocus via cli"
  end

  defp open_compact_server(ctx) do
    opts = [
      persona: :personal,
      home: Path.join(ctx.tmp_dir, "home"),
      cwd: ctx.tmp_dir,
      session: "compact-#{System.unique_integer([:positive])}",
      llm_opts: [
        backend: Backend,
        script: ctx.script,
        context_window: 6000,
        context_reserve: 500,
        compaction: [max_tokens: 150, keep_ratio: 0.05, threshold: 0.99]
      ]
    ]

    {:ok, server} = Gateway.open(opts)
    on_exit(fn -> if Process.alive?(server), do: Conversation.close(server) end)
    server
  end

  defp seed_compact_history(server) do
    session = :sys.get_state(server).host.session
    Session.append(session, :"system/message", %{"content" => "System rules"})
    Session.append(session, :"user/message", %{"content" => "Original task"})

    for i <- 1..6 do
      Session.append(session, :"assistant/message", %{
        "content" => "Note #{i} " <> String.duplicate("y", 900)
      })
    end

    Session.append(session, :"user/message", %{"content" => "Latest question"})
  end

  defp system_prompt_text(context) do
    context.messages
    |> Enum.filter(&(&1.role == :system))
    |> Enum.map_join("\n", fn m -> Enum.map_join(m.content, "", &(&1.text || "")) end)
  end

  test "immediate reopen after close never returns a stale or dying pid", ctx do
    for i <- 1..12 do
      {:ok, server} = Gateway.open(ctx.opts)
      key = :sys.get_state(server).key
      assert :ok = Conversation.close(server)
      assert Registry.lookup(Noctilucent.ConversationRegistry, key) == []
      assert Registry.lookup(Noctilucent.ConversationRegistry, {:resources, key}) == []

      {:ok, reopened} = Gateway.open(ctx.opts)
      assert Process.alive?(reopened)
      assert %{session_id: "test", phase: :idle} = Conversation.snapshot(reopened)
      id = "reopen-#{i}-#{System.unique_integer([:positive])}"
      assert {:ok, _event} = Conversation.notify(reopened, "agent", id, "ping")
      assert :ok = Conversation.close(reopened)
    end
  end

  defp eventually(fun, remaining \\ 150)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, remaining) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(20)
          eventually(fun, remaining - 1)
        )
  end
end
