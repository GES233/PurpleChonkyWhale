defmodule PurpleChonkyWhale.OutputArchiveTest do
  use ExUnit.Case, async: false
  alias PurpleChonkyWhale.{AgentLoop, Session, Tools}
  alias PurpleChonkyWhale.Executor.{OutputArchive, Runner}
  alias PurpleChonkyWhale.LLM.Client
  alias PurpleChonkyWhale.Tools.{Executor, Read, Grep, Write}

  setup do
    dir = Path.join(System.tmp_dir!(), "pcw-output-#{System.unique_integer([:positive])}")
    cwd = Path.join(dir, "workspace")
    File.mkdir_p!(cwd)
    scope = :"output_test_#{System.unique_integer([:positive])}"
    {:ok, session} = Session.start_link(id: "one", dir: Path.join(dir, "sessions"), scope: scope)
    on_exit(fn -> File.rm_rf(dir) end)

    %{
      session: session,
      dir: dir,
      cwd: cwd,
      scope: scope,
      env: %{
        session: session,
        cwd: cwd,
        run_id: "run",
        tool_call_id: "call",
        output_archive: OutputArchive
      }
    }
  end

  test "large output survives truncation and reopening without inflating JSONL", ctx do
    full =
      "start\n" <>
        String.duplicate("padding\n", 1000) <>
        "hidden-needle 中文\n" <>
        String.duplicate("more\n", 1000) <> "end\n"

    preview = Runner.cap_output(full, 100, ctx.env)
    assert preview =~ "bytes omitted"
    assert preview =~ "Full output:"
    refute preview =~ "hidden-needle"
    ending = Enum.find(Session.events(ctx.session), &(&1.type == :"output/end"))
    path = ending.data["path"]
    assert File.read!(path) == full
    assert ending.data["complete"]
    refute File.exists?(ending.data["rawPath"])
    log = File.read!(Path.join([ctx.dir, "sessions", "session-one.jsonl"]))
    refute log =~ "hidden-needle"
    assert log =~ "output/end"
    GenServer.stop(ctx.session)

    {:ok, reopened} =
      Session.start_link(id: "one", dir: Path.join(ctx.dir, "sessions"), scope: ctx.scope)

    assert Enum.any?(Session.events(reopened), &(&1.data["path"] == path))
    assert File.read!(path) == full
  end

  test "multibyte sequences spanning chunks decode only after collection", ctx do
    pid = OutputArchive.start(ctx.env, &Runner.decode_as(&1, nil))
    bytes = "中文\n"
    for <<byte <- bytes>>, do: OutputArchive.append(pid, <<byte>>)
    assert %{complete: true, path: path} = OutputArchive.finish(pid, "exit:0")
    assert File.read!(path) == bytes
  end

  test "the archive cap is explicit and does not change preview accounting", ctx do
    preview =
      Runner.cap_output(
        String.duplicate("x", 1000),
        20,
        Map.put(ctx.env, :max_saved_output_bytes, 80)
      )

    assert preview =~ "980 bytes omitted"
    assert preview =~ "Partial output"
    assert preview =~ "80/1000"
    ending = Enum.find(Session.events(ctx.session), &(&1.type == :"output/end"))
    refute ending.data["complete"]
    assert byte_size(File.read!(ending.data["path"])) == 80
  end

  test "writer survives owner cancellation and finalizes already-received bytes", ctx do
    parent = self()

    owner =
      spawn(fn ->
        archive = OutputArchive.start(ctx.env, &Runner.decode_as(&1, nil))
        :ok = OutputArchive.append(archive, "partial\n")
        send(parent, {:writer, archive})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:writer, archive}
    ref = Process.monitor(archive)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^archive, :normal}, 3000
    ending = Enum.find(Session.events(ctx.session), &(&1.type == :"output/end"))
    assert ending.data["outcome"] == "interrupted"
    refute ending.data["complete"]
    assert File.read!(ending.data["path"]) == "partial\n"
  end

  test "archive creation failure leaves command output usable and warns", ctx do
    File.mkdir_p!(Path.dirname(Session.output_dir(ctx.session)))
    File.write!(Session.output_dir(ctx.session), "not a directory")
    preview = Runner.cap_output("hello", 100, ctx.env)
    assert preview =~ "hello"
    assert preview =~ "archive unavailable"
  end

  test "per-session read access does not expose sibling sessions or permit writes", ctx do
    Runner.cap_output("saved", 2, ctx.env)
    path = Enum.find(Session.events(ctx.session), &(&1.type == :"output/end")).data["path"]
    root = Session.output_dir(ctx.session)
    env = Map.merge(ctx.env, %{readable_roots: [root], protected_dirs: [root]})
    assert {:ok, text} = Read.execute(%{"file_path" => path}, env)
    assert text =~ "saved"
    assert {:error, _} = Write.execute(%{"file_path" => path, "content" => "overwrite"}, env)
    sibling = Path.join(Path.dirname(root), "other/secret.txt")
    File.mkdir_p!(Path.dirname(sibling))
    File.write!(sibling, "secret")
    assert {:error, _} = Read.execute(%{"file_path" => sibling}, env)

    narrowed =
      PurpleChonkyWhale.Security.Grant.apply_to_env(
        PurpleChonkyWhale.Security.Grant.new(capabilities: [:fs_read], readable_roots: [ctx.cwd]),
        env
      )

    assert {:error, _} = Read.execute(%{"file_path" => path}, narrowed)
  end

  defmodule Backend do
    def stream_text(_model, _context, opts) do
      n = Agent.get_and_update(opts[:counter], &{&1, &1 + 1})

      chunks =
        case n do
          0 ->
            [
              ReqLLM.StreamChunk.tool_call(
                "execute",
                %{
                  "runtime" => "python",
                  "code" =>
                    "print('start'); print('x'*2000); print('hidden-needle'); print('y'*2000); print('end')",
                  "max_output_bytes" => 80
                },
                %{"id" => "exec"}
              )
            ]

          1 ->
            path =
              Enum.find(Session.events(opts[:session]), &(&1.type == :"output/end")).data["path"]

            [
              ReqLLM.StreamChunk.tool_call(
                "grep",
                %{"path" => path, "pattern" => "hidden-needle"},
                %{"id" => "grep"}
              )
            ]

          _ ->
            [ReqLLM.StreamChunk.text("done")]
        end

      {:ok,
       %ReqLLM.StreamResponse{
         stream: chunks,
         metadata_handle: nil,
         cancel: fn -> :ok end,
         model: "test",
         context: ReqLLM.Context.new()
       }}
    end
  end

  if System.find_executable("python3") || System.find_executable("python") do
    test "agent loop supplies read-only archive access and retrieves omitted output", ctx do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Session.append(ctx.session, :"user/message", %{
        "content" => "execute and find the omitted line"
      })

      client = %Client{
        scope: ctx.scope,
        model: "test",
        backend: Backend,
        opts: [counter: counter, session: ctx.session]
      }

      tools = %Tools{
        scope: ctx.scope,
        env: %{cwd: ctx.cwd},
        tools: %{"execute" => Executor, "grep" => Grep}
      }

      assert {:ok, "done"} = AgentLoop.run(client, ctx.session, tools)

      result =
        Enum.filter(Session.events(ctx.session), &(&1.type == :"tool/result")) |> List.last()

      assert Jason.encode!(result.data) =~ "hidden-needle"
    end

    test "timeout archives output received before killing the subprocess", ctx do
      assert {:error, message} =
               Executor.execute(
                 %{
                   "runtime" => "python",
                   "code" =>
                     "import time; print('partial-output-'*300, flush=True); time.sleep(10)",
                   "timeout_ms" => 1500,
                   "max_output_bytes" => 40
                 },
                 ctx.env
               )

      assert message =~ "timed out"
      assert message =~ "Full output:"
      ending = Enum.find(Session.events(ctx.session), &(&1.type == :"output/end"))
      assert ending.data["outcome"] == "timeout"
      assert File.read!(ending.data["path"]) =~ "partial-output-"
    end
  end
end
