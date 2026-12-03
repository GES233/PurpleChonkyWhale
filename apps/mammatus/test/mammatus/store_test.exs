defmodule Mammatus.StoreTest do
  use ExUnit.Case, async: true

  alias Mammatus.Store

  setup do
    dir = Path.join(System.tmp_dir!(), "mammatus-store-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, path: Path.join(dir, "history.sqlite3")}
  end

  test "opens and migrates; reopening is idempotent", %{path: path} do
    latest = Mammatus.Schema.migrations() |> Enum.map(&elem(&1, 0)) |> Enum.max()

    {:ok, store} = Store.start_link(path: path)
    assert {:ok, %{rows: [[^latest]]}} = Store.query(store, "PRAGMA user_version")
    GenServer.stop(store)

    {:ok, store} = Store.start_link(path: path)
    assert {:ok, %{rows: [[^latest]]}} = Store.query(store, "PRAGMA user_version")
    GenServer.stop(store)
  end

  test "query caps stepped rows and reports truncation", %{path: path} do
    {:ok, store} = Store.start_link(path: path)

    :ok = Store.exec(store, "CREATE TABLE t (n INTEGER)")

    :ok =
      Store.transact(store, [
        {"INSERT INTO t (n) VALUES (?)", [1]},
        {"INSERT INTO t (n) VALUES (?)", [2]},
        {"INSERT INTO t (n) VALUES (?)", [3]}
      ])

    assert {:ok, %{rows: [[1], [2], [3]], truncated: false}} =
             Store.query(store, "SELECT n FROM t")

    assert {:ok, %{rows: [[1], [2]], truncated: true}} =
             Store.query(store, "SELECT n FROM t", [], max_rows: 2)

    GenServer.stop(store)
  end

  test "transact rolls back when a statement fails", %{path: path} do
    {:ok, store} = Store.start_link(path: path)
    :ok = Store.exec(store, "CREATE TABLE t (n INTEGER)")

    assert {:error, _} =
             Store.transact(store, [
               {"INSERT INTO t (n) VALUES (?)", [1]},
               {"INSERT INTO nope (n) VALUES (?)", [2]}
             ])

    assert {:ok, %{rows: [[0]]}} = Store.query(store, "SELECT COUNT(*) FROM t")
    GenServer.stop(store)
  end

  test "read_only queries are denied mutation by the authorizer", %{path: path} do
    {:ok, store} = Store.start_link(path: path)

    assert {:error, _} =
             Store.query(
               store,
               "INSERT INTO sessions (id, source, file) VALUES ('x', 'y', 'z')",
               [],
               read_only: true
             )

    assert {:error, _} = Store.query(store, "DROP TABLE sessions", [], read_only: true)

    # …while reads through the same path keep working
    assert {:ok, %{rows: []}} = Store.query(store, "SELECT * FROM sessions", [], read_only: true)

    # and the authorizer is cleared afterwards for the owning writer
    assert :ok =
             Store.transact(store, [
               {"INSERT INTO sessions (id, source, file) VALUES (?, ?, ?)", ["x", "harness", "f"]}
             ])

    GenServer.stop(store)
  end

  test "bind arity mismatches become errors, not crashes", %{path: path} do
    {:ok, store} = Store.start_link(path: path)
    assert {:error, _} = Store.query(store, "SELECT ? + ?", [1])
    assert Process.alive?(store)
    GenServer.stop(store)
  end
end
