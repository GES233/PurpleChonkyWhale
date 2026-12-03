defmodule Mammatus.QueryTest do
  use ExUnit.Case, async: true

  alias Mammatus.{Indexer, Query, Store}

  setup do
    dir = Path.join(System.tmp_dir!(), "mammatus-query-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    logs = Path.join(dir, "logs")
    File.mkdir_p!(logs)

    File.write!(Path.join(logs, "session-s1.jsonl"), """
    {"type":"session","version":1,"id":"s1","created_at":1000,"cwd":"D:/proj"}
    {"seq":0,"id":"e0","parent_id":null,"type":"user/message","at":1001,"data":{"content":"looking into the myonuclei paper"}}
    {"seq":1,"id":"e1","parent_id":"e0","type":"assistant/message","at":1002,"data":{"content":"found it, will replace the old notes"}}
    """)

    {:ok, store} = Store.start_link(path: Path.join(dir, "history.sqlite3"))
    :ok = Indexer.scan(store, [%{type: :harness, dir: logs}])

    on_exit(fn -> if Process.alive?(store), do: GenServer.stop(store) end)
    {:ok, store: store}
  end

  describe "readonly_guard/1" do
    test "admits SELECT, WITH, EXPLAIN" do
      assert :ok = Query.readonly_guard("SELECT 1")
      assert :ok = Query.readonly_guard("  with x as (select 1) select * from x")
      assert :ok = Query.readonly_guard("EXPLAIN SELECT 1")
    end

    test "admits string literals that mention write keywords" do
      assert :ok =
               Query.readonly_guard(
                 ~s(SELECT * FROM messages WHERE text LIKE '%String to replace not found%')
               )

      assert :ok = Query.readonly_guard(~s(SELECT 'DROP TABLE' AS joke))
    end

    test "rejects writes and multi-statement input" do
      assert {:error, _} = Query.readonly_guard("DELETE FROM messages")
      assert {:error, _} = Query.readonly_guard("SELECT 1; SELECT 2")
      assert {:error, _} = Query.readonly_guard("SELECT 1; DELETE FROM messages")
    end

    test "tolerates a single trailing semicolon" do
      assert :ok = Query.readonly_guard("SELECT 1;")
    end
  end

  test "query/2 returns capped, cell-truncated results", %{store: store} do
    long = String.duplicate("x", 3_000)

    :ok =
      Store.transact(store, [
        {"INSERT INTO messages_fts (session_id, seq, text) VALUES ('s1', 99, ?)", [long]}
      ])

    assert {:ok, %{rows: [[text]], truncated: false}} =
             Query.query(store, "SELECT text FROM messages_fts WHERE seq = 99")

    assert byte_size(text) == 2_000 + byte_size("…")
  end

  test "query/2 rejects writes even when the head check passes (authorizer floor)", %{
    store: store
  } do
    assert {:error, _} = Query.query(store, "WITH x AS (SELECT 1) DELETE FROM messages")
  end

  test "search finds indexed text with session anchors", %{store: store} do
    assert {:ok, [hit]} = Query.search(store, "myonuclei")
    assert hit.session_id == "s1"
    assert hit.seq == 0
    assert hit.title =~ "myonuclei"
  end

  test "search falls back when the raw query is not valid FTS5", %{store: store} do
    assert {:ok, _} = Query.search(store, "myonuclei AND (")
  end

  test "read returns a capped window", %{store: store} do
    assert {:ok, %{events: events, window: {0, 199}}} = Query.read(store, "s1", 0, 500)
    assert length(events) == 2
    assert {:ok, %{events: []}} = Query.read(store, "missing", 0, 10)
  end

  describe "CJK and substring routing" do
    setup %{store: store} do
      dir = Path.join(System.tmp_dir!(), "mammatus-cjk-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)

      File.write!(Path.join(dir, "session-cjk1.jsonl"), """
      {"type":"session","version":1,"id":"cjk1","created_at":2000,"cwd":"D:/proj"}
      {"seq":0,"id":"c0","parent_id":null,"type":"user/message","at":2001,"data":{"content":"审查隐式状态机的实现细节,顺便修改youer服务端"}}
      """)

      on_exit(fn -> File.rm_rf(dir) end)
      :ok = Indexer.scan(store, [%{type: :harness, dir: dir}])
      :ok
    end

    test "a CJK substring hits through the trigram index", %{store: store} do
      # unicode61 treats 隐式状态机 as ONE token; only the trigram index can
      # match the 状态机 substring.
      assert {:ok, [hit]} = Query.search(store, "状态机")
      assert hit.session_id == "cjk1"
    end

    test "a short CJK token falls back to a substring scan", %{store: store} do
      # 状态 produces no trigrams (needs >= 3 chars); the LIKE route answers.
      assert {:ok, [hit]} = Query.search(store, "状态")
      assert hit.session_id == "cjk1"
    end

    test "a Latin zero-miss retries the trigram index", %{store: store} do
      # "youer" sits inside a CJK run for unicode61, so the base index misses.
      assert {:ok, [hit]} = Query.search(store, "youer")
      assert hit.session_id == "cjk1"
    end

    test "base-index Latin word search is unaffected", %{store: store} do
      assert {:ok, [hit]} = Query.search(store, "myonuclei")
      assert hit.session_id == "s1"
    end

    test "the source filter applies on every route", %{store: store} do
      assert {:ok, [_]} = Query.search(store, "myonuclei", source: "harness")
      assert {:ok, []} = Query.search(store, "myonuclei", source: "kimi")
      assert {:ok, [_]} = Query.search(store, "状态机", source: "harness")
      assert {:ok, []} = Query.search(store, "状态机", source: "kimi")
      assert {:ok, []} = Query.search(store, "状态", source: "kimi")
    end
  end
end
