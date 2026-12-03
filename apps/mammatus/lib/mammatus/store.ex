defmodule Mammatus.Store do
  @moduledoc """
  Single-writer GenServer owning the history index's SQLite connection.

  One process, one connection: all reads and writes serialize through it, so
  WAL mode plus `BEGIN IMMEDIATE` transactions are all the concurrency
  control the index needs. The database is a *view* over session JSONL logs
  (see `Mammatus.Schema`), never the source of truth — losing it costs one
  re-scan.

  `query/4` enforces a row cap by stepping at most `max_rows` rows and
  reporting `:truncated` — callers serving the model must pass a cap so a
  careless query cannot dump the whole store into a context window.
  """

  use GenServer

  alias Exqlite.Sqlite3

  defstruct [:conn, :path]

  @type statement :: {sql :: String.t(), params :: [term()]}
  @type query_result :: %{
          columns: [String.t()],
          rows: [[term()]],
          truncated: boolean()
        }

  @doc "Opens (creating and migrating if needed) the index at `opts[:path]`."
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Runs DDL/PRAGMA SQL with no result rows."
  @spec exec(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def exec(store, sql), do: GenServer.call(store, {:exec, sql}, 30_000)

  @doc """
  Runs a query, returning `%{columns, rows, truncated}`.

  Options: `:max_rows` caps stepped rows (default `:infinity`); `:read_only`
  installs a SQLite authorizer for the duration of the call that denies every
  mutation, DDL, ATTACH and PRAGMA — the hard floor under the SQL-level
  read-only guard in `Mammatus.Query`.
  """
  @spec query(GenServer.server(), String.t(), [term()], keyword()) ::
          {:ok, query_result()} | {:error, term()}
  def query(store, sql, params \\ [], opts \\ []) do
    GenServer.call(store, {:query, sql, params, opts}, 60_000)
  end

  @doc "Runs `[{sql, params}]` inside one `BEGIN IMMEDIATE` transaction."
  @spec transact(GenServer.server(), [statement()]) :: :ok | {:error, term()}
  def transact(store, statements) do
    GenServer.call(store, {:transact, statements}, 120_000)
  end

  @impl true
  def init(opts) do
    path = opts |> Keyword.fetch!(:path) |> Path.expand()
    File.mkdir_p!(Path.dirname(path))

    with {:ok, conn} <- Sqlite3.open(path),
         :ok <- Sqlite3.execute(conn, "PRAGMA journal_mode=WAL"),
         :ok <- Sqlite3.execute(conn, "PRAGMA foreign_keys=ON"),
         :ok <- Sqlite3.set_busy_timeout(conn, 5_000),
         :ok <- migrate(conn) do
      {:ok, %__MODULE__{conn: conn, path: path}}
    end
  end

  @impl true
  def terminate(_reason, state) do
    Sqlite3.close(state.conn)
    :ok
  end

  @impl true
  def handle_call({:exec, sql}, _from, state) do
    {:reply, Sqlite3.execute(state.conn, sql), state}
  end

  def handle_call({:query, sql, params, opts}, _from, state) do
    {:reply, run_query(state.conn, sql, params, opts), state}
  end

  def handle_call({:transact, statements}, _from, state) do
    {:reply, run_transact(state.conn, statements), state}
  end

  ## Internals

  # No :pragma in the deny list: FTS5 reads trip SQLITE_PRAGMA internally, so
  # denying it breaks SELECTs over messages_fts. That is safe because the
  # SQL-level guard in Mammatus.Query already rejects anything not headed by
  # SELECT/WITH/EXPLAIN — a bare PRAGMA statement never gets this far.
  @read_only_denials [
    :attach,
    :detach,
    :insert,
    :update,
    :delete,
    :create_table,
    :drop_table,
    :create_index,
    :drop_index,
    :create_trigger,
    :drop_trigger,
    :create_view,
    :drop_view,
    :alter_table,
    :reindex,
    :analyze,
    :savepoint,
    :transaction,
    :create_temp_table,
    :create_temp_index,
    :create_temp_trigger,
    :create_temp_view,
    :drop_temp_table,
    :drop_temp_index,
    :drop_temp_trigger,
    :drop_temp_view,
    :create_vtable,
    :drop_vtable
  ]

  defp run_query(conn, sql, params, opts) do
    max_rows = Keyword.get(opts, :max_rows, :infinity)

    if Keyword.get(opts, :read_only, false) do
      Sqlite3.set_authorizer(conn, @read_only_denials)
    end

    try do
      with {:ok, stmt} <- Sqlite3.prepare(conn, sql),
           :ok <- safe_bind(stmt, params) do
        {:ok, columns} = Sqlite3.columns(conn, stmt)

        try do
          fetch_rows(conn, stmt, max_rows, [], columns)
        after
          Sqlite3.release(conn, stmt)
        end
      end
    after
      if Keyword.get(opts, :read_only, false) do
        Sqlite3.set_authorizer(conn, [])
      end
    end
  end

  # bind/2 raises ArgumentError on a parameter-count mismatch; model-supplied
  # SQL reaches here, so a raise must become an error tuple, never a crash.
  defp safe_bind(stmt, params) do
    Sqlite3.bind(stmt, params)
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  defp fetch_rows(conn, stmt, max_rows, acc, columns) do
    if max_rows != :infinity and length(acc) >= max_rows do
      {:ok, %{columns: columns, rows: Enum.reverse(acc), truncated: true}}
    else
      case Sqlite3.step(conn, stmt) do
        {:row, row} -> fetch_rows(conn, stmt, max_rows, [row | acc], columns)
        :done -> {:ok, %{columns: columns, rows: Enum.reverse(acc), truncated: false}}
        :busy -> {:error, "database busy"}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp run_transact(conn, statements) do
    with :ok <- Sqlite3.execute(conn, "BEGIN IMMEDIATE"),
         :ok <- run_statements(conn, statements) do
      Sqlite3.execute(conn, "COMMIT")
    else
      {:error, reason} ->
        Sqlite3.execute(conn, "ROLLBACK")
        {:error, reason}
    end
  end

  defp run_statements(conn, [{sql, params} | rest]) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, sql),
         :ok <- safe_bind(stmt, params) do
      try do
        case drain(conn, stmt) do
          :ok -> run_statements(conn, rest)
          {:error, reason} -> {:error, reason}
        end
      after
        Sqlite3.release(conn, stmt)
      end
    end
  end

  defp run_statements(_conn, []), do: :ok

  defp drain(conn, stmt) do
    case Sqlite3.step(conn, stmt) do
      :done -> :ok
      {:row, _} -> drain(conn, stmt)
      :busy -> {:error, "database busy"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp migrate(conn) do
    {:ok, %{rows: [[version]]}} =
      run_query(conn, "PRAGMA user_version", [], [])

    Enum.reduce_while(Mammatus.Schema.migrations(), :ok, fn {v, statements}, :ok ->
      if v > version do
        statements = statements ++ ["PRAGMA user_version = #{v}"]

        case run_transact(conn, Enum.map(statements, &{&1, []})) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      else
        {:cont, :ok}
      end
    end)
  end
end
