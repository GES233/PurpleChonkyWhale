defmodule Mammatus.IndexerTest do
  use ExUnit.Case, async: false

  alias Mammatus.{Indexer, Query, Store}

  setup do
    dir = Path.join(System.tmp_dir!(), "mammatus-indexer-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, store} = Store.start_link(path: Path.join(dir, "history.sqlite3"))
    on_exit(fn -> if Process.alive?(store), do: GenServer.stop(store) end)

    {:ok, dir: dir, store: store}
  end

  defp write(path, lines), do: File.write!(path, Enum.join(lines, "\n") <> "\n")
  defp append(path, text), do: File.write!(path, text, [:append])

  describe "harness logs" do
    setup %{dir: dir} do
      logs = Path.join(dir, "harness")
      File.mkdir_p!(logs)

      write(Path.join(logs, "session-s1.jsonl"), [
        ~s({"type":"session","version":1,"id":"s1","created_at":1000,"cwd":"D:/proj"}),
        ~s({"seq":0,"id":"e0","parent_id":null,"type":"user/message","at":1001,"data":{"content":"looking into the myonuclei paper"}}),
        ~s({"seq":1,"id":"e1","parent_id":"e0","type":"assistant/message","at":1002,"data":{"content":"found the pdf","tool_calls":[{"id":"c1","name":"read","input":{"file_path":"/tmp/a.pdf"}}]}}),
        ~s({"seq":2,"id":"e2","parent_id":"e1","type":"tool/result","at":1003,"data":{"message":{"content":"pdf bytes","isError":false,"toolCallId":"c1"}}}),
        ~s({"seq":3,"id":"e3","parent_id":"e2","type":"turn/start","at":1004,"data":{}})
      ])

      {:ok, logs: logs}
    end

    test "indexes messages, skips markers, anchors tool calls", %{store: store, logs: logs} do
      :ok = Indexer.scan(store, [%{type: :harness, dir: logs}])

      assert {:ok, [session]} = Query.sessions(store)
      assert session.session_id == "s1"
      assert session.title =~ "myonuclei"
      assert session.message_count == 3
      assert session.project == "D:/proj"

      assert {:ok, [hit]} = Query.search(store, "myonuclei")
      assert hit.seq == 0

      assert {:ok, %{rows: [["read", "/tmp/a.pdf", 0]]}} =
               Query.query(store, "SELECT name, file_path, is_error FROM tool_calls")
    end

    test "incremental tail: appends index on rescan without double-counting", %{
      store: store,
      logs: logs
    } do
      source = [%{type: :harness, dir: logs}]
      :ok = Indexer.scan(store, source)

      # An unchanged rescan touches nothing.
      assert {:ok, %{rows: [[3]]}} = Query.query(store, "SELECT message_count FROM sessions")
      :ok = Indexer.scan(store, source)
      assert {:ok, %{rows: [[3]]}} = Query.query(store, "SELECT message_count FROM sessions")

      append(
        Path.join(logs, "session-s1.jsonl"),
        ~s({"seq":4,"id":"e4","parent_id":"e3","type":"user/message","at":1005,"data":{"content":"second topic alpha"}}) <>
          "\n"
      )

      :ok = Indexer.scan(store, source)
      assert {:ok, %{rows: [[4]]}} = Query.query(store, "SELECT message_count FROM sessions")
      assert {:ok, [hit]} = Query.search(store, "alpha")
      assert hit.seq == 4
    end

    test "a torn trailing line waits for completion", %{store: store, logs: logs} do
      source = [%{type: :harness, dir: logs}]
      :ok = Indexer.scan(store, source)

      path = Path.join(logs, "session-s1.jsonl")

      append(
        path,
        ~s({"seq":4,"id":"e4","parent_id":"e3","type":"user/message","at":1005,"data":{"content":"incomplete ga)
      )

      :ok = Indexer.scan(store, source)
      assert {:ok, []} = Query.search(store, "gamma")

      append(path, ~s(mma","id":"e4"}}) <> "\n")
      :ok = Indexer.scan(store, source)
      assert {:ok, [_]} = Query.search(store, "gamma")
    end

    test "v0 headerless logs index with synthesized ids", %{store: store, dir: dir} do
      logs = Path.join(dir, "v0")
      File.mkdir_p!(logs)

      write(Path.join(logs, "session-legacy1.jsonl"), [
        ~s({"seq":0,"type":"user/message","at":"2026-01-01T00:00:00Z","data":{"content":"legacy beta note"}})
      ])

      :ok = Indexer.scan(store, [%{type: :harness, dir: logs}])

      assert {:ok, [hit]} = Query.search(store, "beta")
      assert hit.session_id == "legacy1"
    end

    test "undecodable lines are skipped, the file still indexes", %{store: store, dir: dir} do
      logs = Path.join(dir, "dirty")
      File.mkdir_p!(logs)

      write(Path.join(logs, "session-d1.jsonl"), [
        ~s({"type":"session","version":1,"id":"d1","created_at":1000,"cwd":"D:/proj"}),
        "this is not json",
        ~s({"seq":1,"id":"e1","parent_id":null,"type":"user/message","at":1001,"data":{"content":"survives corruption delta"}})
      ])

      :ok = Indexer.scan(store, [%{type: :harness, dir: logs}])
      assert {:ok, [_]} = Query.search(store, "delta")
    end

    test "a rewritten file is dropped and reparsed from scratch", %{store: store, logs: logs} do
      source = [%{type: :harness, dir: logs}]
      :ok = Indexer.scan(store, source)

      write(Path.join(logs, "session-s1.jsonl"), [
        ~s({"type":"session","version":1,"id":"s1","created_at":1000,"cwd":"D:/proj"}),
        ~s({"seq":0,"id":"e0","parent_id":null,"type":"user/message","at":1001,"data":{"content":"totally different epsilon"}})
      ])

      # File shrank: mtime tick forces staleness; size below the old byte
      # watermark triggers the rewind path.
      :ok = Indexer.scan(store, source)

      assert {:ok, []} = Query.search(store, "myonuclei")
      assert {:ok, [_]} = Query.search(store, "epsilon")
      assert {:ok, %{rows: [[0]]}} = Query.query(store, "SELECT COUNT(*) FROM tool_calls")
    end

    test "a substantial file yielding no messages warns about format drift", %{
      store: store,
      dir: dir
    } do
      import ExUnit.CaptureLog

      logs = Path.join(dir, "drift")
      File.mkdir_p!(logs)
      source = [%{type: :harness, dir: logs}]

      padding = String.duplicate("x", 5000)

      write(Path.join(logs, "session-x1.jsonl"), [
        ~s({"type":"session","version":1,"id":"x1","created_at":1000,"cwd":"D:/proj"}),
        ~s({"seq":1,"type":"renamed/event","at":1002,"data":{"padding":"#{padding}"}})
      ])

      assert capture_log(fn -> :ok = Indexer.scan(store, source) end) =~ "format drift"

      # A young log under the size floor stays quiet.
      write(Path.join(logs, "session-x2.jsonl"), [
        ~s({"type":"session","version":1,"id":"x2","created_at":1000,"cwd":"D:/proj"})
      ])

      refute capture_log(fn -> :ok = Indexer.scan(store, source) end) =~ "format drift"
    end
  end

  describe "kimi wire logs" do
    test "indexes prompts, assistant text, and tool calls", %{store: store, dir: dir} do
      wire_dir = Path.join([dir, "kimi", "wd_q_abc", "session_1111-2222", "agents", "main"])
      File.mkdir_p!(wire_dir)

      File.write!(
        Path.join([dir, "kimi", "wd_q_abc", "session_1111-2222", "state.json"]),
        Jason.encode!(%{"cwd" => "C:/Users/Q", "title" => "kimi session", "createdAt" => 2000})
      )

      write(Path.join(wire_dir, "wire.jsonl"), [
        ~s({"type":"metadata","protocol_version":"1.5","created_at":2000}),
        ~s({"type":"turn.prompt","input":[{"type":"text","text":"find the zeta function note"}],"origin":{"kind":"user"},"time":2001}),
        ~s({"type":"context.append_loop_event","event":{"type":"content.part","uuid":"u1","part":{"type":"text","text":"here is the zeta note"}},"time":2002}),
        ~s({"type":"context.append_loop_event","event":{"type":"tool.call","uuid":"u2","toolCallId":"t1","name":"Bash","args":{"command":"ls"}},"time":2003}),
        ~s({"type":"context.append_loop_event","event":{"type":"tool.result","uuid":"u3","toolCallId":"t1","result":{"output":"file.txt"}},"time":2004})
      ])

      :ok = Indexer.scan(store, [%{type: :kimi, dir: Path.join(dir, "kimi")}])

      assert {:ok, [session]} = Query.sessions(store, source: "kimi")
      assert session.session_id == "kimi:session_1111-2222"
      assert session.project == "C:/Users/Q"
      assert session.title == "kimi session"

      assert {:ok, hits} = Query.search(store, "zeta")
      assert length(hits) == 2
      assert Enum.find(hits, &(&1.role == "user")).snippet =~ "zeta function note"

      assert {:ok, %{rows: [["Bash"]]}} =
               Query.query(
                 store,
                 "SELECT name FROM tool_calls WHERE session_id = 'kimi:session_1111-2222'"
               )
    end
  end

  describe "codex rollouts" do
    test "indexes messages and function calls, skips developer prompts", %{store: store, dir: dir} do
      logs = Path.join([dir, "codex", "2026", "11", "25"])
      File.mkdir_p!(logs)

      write(
        Path.join(logs, "rollout-2026-11-25T19-37-18-aaaabbbb-cccc-dddd-eeee-ffffffffffff.jsonl"),
        [
          ~s({"timestamp":"2026-11-25T11:37:18.929Z","ordinal":0,"type":"session_meta","payload":{"id":"aaaabbbb-cccc-dddd-eeee-ffffffffffff","cwd":"C:/work","timestamp":"2026-11-25T11:37:18.929Z"}}),
          ~s({"timestamp":"2026-11-25T11:39:36.244Z","ordinal":1,"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"huge system prompt"}]}}),
          ~s({"timestamp":"2026-11-25T11:40:00.000Z","ordinal":2,"type":"response_item","payload":{"type":"message","id":"m1","role":"user","content":[{"type":"input_text","text":"theta migration question"}]}}),
          ~s({"timestamp":"2026-11-25T11:40:01.000Z","ordinal":3,"type":"response_item","payload":{"type":"function_call","name":"shell","call_id":"call1","arguments":"{\\"command\\": \\"ls\\"}"}}),
          ~s({"timestamp":"2026-11-25T11:40:02.000Z","ordinal":4,"type":"response_item","payload":{"type":"function_call_output","call_id":"call1","output":"ok"}})
        ]
      )

      :ok = Indexer.scan(store, [%{type: :codex, dir: Path.join(dir, "codex")}])

      assert {:ok, [session]} = Query.sessions(store, source: "codex")
      assert session.session_id == "codex:aaaabbbb-cccc-dddd-eeee-ffffffffffff"
      assert session.project == "C:/work"
      assert session.title =~ "theta"

      assert {:ok, [hit]} = Query.search(store, "theta")
      assert hit.role == "user"

      assert {:ok, []} = Query.search(store, "huge system prompt")

      assert {:ok, %{rows: [["shell", 0]]}} =
               Query.query(store, "SELECT name, is_error FROM tool_calls")
    end
  end

  describe "claude transcripts" do
    test "indexes user/assistant text, tool_use, and summaries", %{store: store, dir: dir} do
      logs = Path.join([dir, "claude", "proj-a"])
      File.mkdir_p!(logs)

      write(Path.join(logs, "session-x.jsonl"), [
        ~s({"type":"summary","summary":"eta research session","leafUuid":"l1"}),
        ~s({"type":"user","uuid":"u1","parentUuid":null,"timestamp":"2026-11-01T10:00:00Z","cwd":"C:/proj","sessionId":"sess-1","message":{"role":"user","content":"read the eta paper"}}),
        ~s({"type":"assistant","uuid":"u2","parentUuid":"u1","timestamp":"2026-11-01T10:00:05Z","sessionId":"sess-1","message":{"role":"assistant","content":[{"type":"text","text":"reading it now"},{"type":"tool_use","id":"tu1","name":"Read","input":{"file_path":"/p/eta.pdf"}}]}})
      ])

      :ok = Indexer.scan(store, [%{type: :claude, dir: Path.join(dir, "claude")}])

      assert {:ok, [session]} = Query.sessions(store, source: "claude")
      assert session.session_id == "claude:sess-1"
      assert session.title == "eta research session"
      assert session.project == "C:/proj"

      assert {:ok, [_hit]} = Query.search(store, "eta")

      assert {:ok, %{rows: [["Read", "/p/eta.pdf"]]}} =
               Query.query(store, "SELECT name, file_path FROM tool_calls")
    end
  end

  describe "dsh zstd logs" do
    # DSH appends one zstd frame per write batch; chunking emulates that so
    # truncation tests can drop a whole trailing frame.
    defp write_dsh(path, lines) do
      bin =
        lines
        |> Enum.chunk_every(2)
        |> Enum.map(fn chunk ->
          :zstd.compress(Enum.join(chunk, "\n") <> "\n") |> IO.iodata_to_binary()
        end)
        |> IO.iodata_to_binary()

      File.write!(path, bin)
      bin
    end

    defp dsh_lines do
      [
        ~s({"type":"session","version":4,"id":"dsh-1","createdAt":3000,"cwd":"D:/proj"}),
        ~s({"type":"user/message","seq":1,"time":3001,"data":{"content":[{"type":"text","text":"where is the omicron draft"}],"role":"user","id":"m1"}}),
        ~s({"type":"assistant/message","seq":2,"time":3002,"data":{"turn":1,"step":1,"message":{"role":"assistant","content":[{"type":"reasoning","text":"thinking"},{"type":"text","text":"looking for omicron"},{"type":"tool-call","id":"c1","name":"grep","arguments":"{}"}],"id":"m2"}}}),
        ~s({"type":"tool/call","seq":3,"time":3003,"data":{"turn":1,"step":1,"callId":"c1","name":"grep","arguments":"{\\"path\\":\\"/tmp/o.txt\\"}"}}),
        ~s({"type":"tool/result","seq":4,"time":3004,"data":{"message":{"role":"tool","toolCallId":"c1","content":[{"type":"text","text":"found omicron"}],"isError":false,"id":"m3"}}}),
        ~s({"type":"step/start","seq":5,"time":3005,"data":{"turn":1,"step":2}}),
        ~s({"type":"session/title","seq":6,"time":3006,"data":{"title":"omicron hunt"}})
      ]
    end

    test "indexes messages, tool calls and metadata through zstd", %{store: store, dir: dir} do
      logs = Path.join([dir, "dsh", "--D-proj--", "dsh-1"])
      File.mkdir_p!(logs)
      write_dsh(Path.join(logs, "session.v4.jsonl.zstd"), dsh_lines())

      :ok = Indexer.scan(store, [%{type: :dsh, dir: Path.join(dir, "dsh")}])

      assert {:ok, [session]} = Query.sessions(store, source: "dsh")
      assert session.session_id == "dsh:dsh-1"
      assert session.project == "D:/proj"
      assert session.title == "omicron hunt"
      assert session.started_at == 3000
      assert session.message_count == 3

      assert {:ok, hits} = Query.search(store, "omicron")
      assert Enum.find(hits, &(&1.role == "user")).seq == 1
      # Reasoning parts are not indexed.
      assert {:ok, []} = Query.search(store, "thinking")

      assert {:ok, %{rows: [["grep", "/tmp/o.txt", 0]]}} =
               Query.query(store, "SELECT name, file_path, is_error FROM tool_calls")
    end

    test "a grown file is reparsed whole without double-counting", %{store: store, dir: dir} do
      logs = Path.join([dir, "dsh", "--D-proj--", "dsh-1"])
      File.mkdir_p!(logs)
      path = Path.join(logs, "session.v4.jsonl.zstd")
      source = [%{type: :dsh, dir: Path.join(dir, "dsh")}]

      write_dsh(path, Enum.take(dsh_lines(), 2))
      :ok = Indexer.scan(store, source)
      assert {:ok, %{rows: [[1]]}} = Query.query(store, "SELECT message_count FROM sessions")

      # DSH appends frames as the session grows: the new file still contains
      # every old event plus the new ones.
      write_dsh(path, dsh_lines())
      :ok = Indexer.scan(store, source)

      assert {:ok, %{rows: [[3]]}} = Query.query(store, "SELECT message_count FROM sessions")
      assert {:ok, %{rows: [[3]]}} = Query.query(store, "SELECT COUNT(*) FROM messages")
      assert {:ok, %{rows: [[1]]}} = Query.query(store, "SELECT COUNT(*) FROM tool_calls")
      assert {:ok, hits} = Query.search(store, "omicron")
      assert length(hits) == 3
    end

    test "a mid-write file indexes its complete frames and skips the torn tail", %{
      store: store,
      dir: dir
    } do
      logs = Path.join([dir, "dsh", "--D-proj--", "dsh-1"])
      File.mkdir_p!(logs)
      path = Path.join(logs, "session.v4.jsonl.zstd")
      source = [%{type: :dsh, dir: Path.join(dir, "dsh")}]

      bin = write_dsh(path, dsh_lines())
      # Cut into the last frame: only the earlier chunks survive.
      File.write!(path, binary_part(bin, 0, byte_size(bin) - 3))

      :ok = Indexer.scan(store, source)

      assert {:ok, [session]} = Query.sessions(store, source: "dsh")
      assert session.message_count == 3
      # The torn tail carried the title event; until then the first user
      # message stands in as the fallback title.
      assert session.title == "where is the omicron draft"

      write_dsh(path, dsh_lines())
      :ok = Indexer.scan(store, source)
      assert {:ok, [session]} = Query.sessions(store, source: "dsh")
      assert session.title == "omicron hunt"
    end

    test "garbage input logs a warning and never blocks the scan", %{store: store, dir: dir} do
      logs = Path.join([dir, "dsh", "--D-proj--", "dsh-bad"])
      File.mkdir_p!(logs)
      File.write!(Path.join(logs, "session.v4.jsonl.zstd"), "not zstd at all")

      assert :ok = Indexer.scan(store, [%{type: :dsh, dir: Path.join(dir, "dsh")}])
      assert {:ok, []} = Query.sessions(store, source: "dsh")
    end
  end

  describe "hermes state.db" do
    alias Exqlite.Sqlite3

    defp exec(conn, sql, params) do
      {:ok, stmt} = Sqlite3.prepare(conn, sql)
      :ok = Sqlite3.bind(stmt, params)
      :done = Sqlite3.step(conn, stmt)
      Sqlite3.release(conn, stmt)
    end

    # A minimal state.db: just the columns the importer reads.
    defp create_hermes_db(dir, sessions, messages) do
      path = Path.join(dir, "state.db")
      {:ok, conn} = Sqlite3.open(path)

      :ok =
        Sqlite3.execute(
          conn,
          "CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT, cwd TEXT, started_at REAL, ended_at REAL)"
        )

      :ok =
        Sqlite3.execute(
          conn,
          "CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT, tool_calls TEXT, timestamp REAL)"
        )

      for {id, title, cwd, started} <- sessions do
        exec(conn, "INSERT INTO sessions (id, title, cwd, started_at) VALUES (?, ?, ?, ?)", [
          id,
          title,
          cwd,
          started
        ])
      end

      for {id, sid, role, content, tool_calls, ts} <- messages do
        exec(
          conn,
          "INSERT INTO messages (id, session_id, role, content, tool_calls, timestamp) VALUES (?, ?, ?, ?, ?, ?)",
          [id, sid, role, content, tool_calls, ts]
        )
      end

      Sqlite3.close(conn)
      path
    end

    defp hermes_fixture(dir) do
      create_hermes_db(
        dir,
        [
          {"s-a", "sigma adapter port", "D:/proj", 1_752_600_000.0},
          {"s-b", "second hermes session", "D:/other", 1_752_600_100.0}
        ],
        [
          {1, "s-a", "system", "you are an agent", nil, 1_752_600_001.0},
          {2, "s-a", "user", "port the sigma adapter to Elixir", nil, 1_752_600_002.0},
          {3, "s-a", "assistant", "",
           ~s([{"id":"c1","function":{"name":"read_file","arguments":"{\\"path\\":\\"D:/src/sigma.ex\\"}"}}]),
           1_752_600_003.0},
          {4, "s-a", "tool", "defmodule Sigma do", nil, 1_752_600_004.0},
          {5, "s-a", "assistant", "[SILENT]", nil, 1_752_600_005.0},
          {6, "s-a", "assistant", "the sigma adapter reads cleanly", nil, 1_752_600_006.0},
          {7, "s-b", "user", "unrelated question about tau", nil, 1_752_600_101.0}
        ]
      )
    end

    test "indexes sessions, messages and tool calls from state.db", %{store: store, dir: dir} do
      logs = Path.join(dir, "hermes")
      File.mkdir_p!(logs)
      hermes_fixture(logs)

      :ok = Indexer.scan(store, [%{type: :hermes, dir: logs}])

      assert {:ok, sessions} = Query.sessions(store, source: "hermes")
      assert length(sessions) == 2

      s_a = Enum.find(sessions, &(&1.session_id == "hermes:s-a"))
      assert s_a.title == "sigma adapter port"
      assert s_a.project == "D:/proj"
      assert s_a.started_at == 1_752_600_000_000
      # system prompt, the empty assistant row and "[SILENT]" are skipped.
      assert s_a.message_count == 3
      assert Path.basename(s_a.file) == "state.db"

      assert {:ok, hits} = Query.search(store, "sigma")
      assert length(hits) == 3

      assert {:ok, %{rows: [["read_file", "D:/src/sigma.ex", nil]]}} =
               Query.query(store, "SELECT name, file_path, is_error FROM tool_calls")
    end

    test "incremental by message id: new rows index on rescan without double-counting", %{
      store: store,
      dir: dir
    } do
      logs = Path.join(dir, "hermes")
      File.mkdir_p!(logs)
      hermes_fixture(logs)
      source = [%{type: :hermes, dir: logs}]

      :ok = Indexer.scan(store, source)
      assert {:ok, %{rows: [[4]]}} = Query.query(store, "SELECT COUNT(*) FROM messages")

      # Hermes keeps writing: append new messages with higher ids.
      {:ok, conn} = Sqlite3.open(Path.join(logs, "state.db"))

      exec(
        conn,
        "INSERT INTO messages (id, session_id, role, content, tool_calls, timestamp) VALUES (?, ?, ?, ?, ?, ?)",
        [8, "s-a", "user", "follow-up on the sigma port", nil, 1_752_600_007.0]
      )

      Sqlite3.close(conn)

      :ok = Indexer.scan(store, source)
      assert {:ok, %{rows: [[5]]}} = Query.query(store, "SELECT COUNT(*) FROM messages")
      assert {:ok, [hit]} = Query.search(store, "follow-up")
      assert hit.session_id == "hermes:s-a"

      # s-a accumulated its new message; s-b is untouched.
      assert {:ok, %{rows: [[4], [1]]}} =
               Query.query(
                 store,
                 "SELECT message_count FROM sessions ORDER BY message_count DESC"
               )
    end
  end
end
