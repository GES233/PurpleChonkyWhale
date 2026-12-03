defmodule Mammatus.Indexer do
  @moduledoc """
  Incrementally mirrors session JSONL logs into the SQLite index.

  The index is a disposable view; the logs are the truth. Consequences, all
  deliberate:

  * Watermarks live in `index_state` as `{mtime, bytes_processed}` per file.
    A file whose size and mtime both match its watermark is skipped, so a
    fresh `scan/2` over quiescent logs costs only a glob + stat per file —
    cheap enough to run before every agent-facing query (`ensure_fresh/2`).
  * Only the unconsumed tail is parsed. A file that shrank below its
    watermark was rewritten: its rows are dropped and it is reparsed from 0.
    Compressed formats (`offset_strategy/0 == :whole`, e.g. DSH's zstd logs)
    can't seek mid-file, so any change drops their rows and reparses the
    whole file — cheap at session-log sizes.
  * Each file is one transaction; one unreadable or unparseable file logs a
    warning and never blocks the rest of the scan.
  """

  require Logger

  alias Mammatus.{Import, Store}

  @doc """
  Scans all sources, parsing what changed. Idempotent and cheap when idle —
  tools call this as `ensure_fresh/2` before answering.
  """
  @spec scan(GenServer.server(), [%{type: atom(), dir: String.t()}]) :: :ok
  def scan(store, sources) do
    Enum.each(sources, &scan_source(store, &1))
    :ok
  end

  def ensure_fresh(store, sources), do: scan(store, sources)

  defp scan_source(store, %{type: type, dir: dir}) do
    module = Import.module_for(type)
    dir = Path.expand(dir)

    if File.dir?(dir) do
      dir
      |> Path.join(module.glob())
      |> Path.wildcard()
      |> Enum.each(&scan_file(store, module, &1))
    else
      Logger.warning("mammatus: source dir does not exist: #{dir}")
    end
  end

  defp scan_file(store, module, path) do
    with {:ok, stat} <- File.stat(path, time: :posix),
         {:ok, watermark} <- watermark(store, path),
         :stale <- staleness(watermark, stat) do
      from_byte = parse_offset(module, watermark, stat)

      if from_byte == 0 and not is_nil(watermark) do
        drop_file_rows(store, path)
      end

      case module.parse_tail(path, from_byte) do
        {:ok, batch, new_byte} ->
          warn_if_silent_drift(module, path, stat, from_byte, batch)
          persist(store, batch, path, stat.mtime, new_byte)

        {:error, reason} ->
          Logger.warning("mammatus: failed to index #{path}: #{inspect(reason)}")
      end
    end

    :ok
  end

  # A from-scratch parse that consumed a substantial file but recognized no
  # messages at all smells like silent format drift (a renamed event type
  # still parses as JSON and indexes nothing). Only whole-file parses are
  # checked — empty incremental tails are the norm, and a young log stays
  # under the size floor.
  @drift_min_bytes 4096

  defp warn_if_silent_drift(module, path, stat, from_byte, batch) do
    if from_byte == 0 and stat.size > @drift_min_bytes and
         batch.messages == [] and batch.tool_calls == [] do
      Logger.warning(
        "mammatus: #{path} (#{stat.size} bytes) parsed as #{inspect(module)} " <>
          "but yielded no messages — source format drift?"
      )
    end

    :ok
  end

  defp staleness(nil, _stat), do: :stale

  defp staleness(%{mtime: mtime, bytes: bytes}, stat) do
    if mtime == stat.mtime and bytes == stat.size, do: :fresh, else: :stale
  end

  # Rewritten files restart from 0 (their rows are dropped by the caller);
  # appended files resume at the byte watermark. `:whole` importers always
  # reparse from 0 — their bytes don't map to records, so the watermark only
  # detects change (staleness check above) and never a resume offset.
  defp parse_offset(module, watermark, stat) do
    case Import.offset_strategy(module) do
      :whole -> 0
      :tail -> tail_offset(watermark, stat)
    end
  end

  defp tail_offset(nil, _stat), do: 0
  defp tail_offset(%{bytes: bytes}, stat) when stat.size >= bytes, do: bytes
  defp tail_offset(_watermark, _stat), do: 0

  defp watermark(store, path) do
    case Store.query(store, "SELECT mtime, bytes_processed FROM index_state WHERE file = ?", [
           path
         ]) do
      {:ok, %{rows: [[mtime, bytes]]}} -> {:ok, %{mtime: mtime, bytes: bytes}}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp drop_file_rows(store, path) do
    Store.transact(store, [
      {"DELETE FROM messages WHERE session_id IN (SELECT id FROM sessions WHERE file = ?)",
       [path]},
      {"DELETE FROM messages_fts WHERE session_id IN (SELECT id FROM sessions WHERE file = ?)",
       [path]},
      {"DELETE FROM messages_fts_tri WHERE session_id IN (SELECT id FROM sessions WHERE file = ?)",
       [path]},
      {"DELETE FROM tool_calls WHERE session_id IN (SELECT id FROM sessions WHERE file = ?)",
       [path]},
      {"DELETE FROM sessions WHERE file = ?", [path]},
      {"DELETE FROM index_state WHERE file = ?", [path]}
    ])
  end

  defp persist(store, batch, path, mtime, new_byte) do
    # Most importers produce one session per file (`batch.session`); a
    # database-backed source (hermes) yields many (`batch.sessions`).
    sessions = batch[:sessions] || [batch.session]

    statements =
      Enum.map(sessions, &session_upsert/1) ++
        Enum.flat_map(batch.messages, &message_statements/1) ++
        Enum.map(batch.tool_calls, &tool_call_statement/1) ++
        [
          {"INSERT INTO index_state (file, mtime, bytes_processed) VALUES (?, ?, ?)
          ON CONFLICT(file) DO UPDATE SET mtime = excluded.mtime, bytes_processed = excluded.bytes_processed",
           [path, mtime, new_byte]}
        ]

    case Store.transact(store, statements) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("mammatus: failed to persist #{path}: #{inspect(reason)}")
    end
  end

  # `ended_at` grows monotonically; `title` once set stays (first user
  # message wins); `message_count` accumulates per batch — message inserts
  # are OR IGNORE against the (session_id, seq) primary key, so a tail can
  # never double-count rows it already stored.
  defp session_upsert(session) do
    {"""
     INSERT INTO sessions (id, source, project, title, started_at, ended_at, message_count, file)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET
       project = COALESCE(excluded.project, sessions.project),
       title = COALESCE(sessions.title, excluded.title),
       started_at = COALESCE(sessions.started_at, excluded.started_at),
       ended_at = MAX(COALESCE(sessions.ended_at, 0), COALESCE(excluded.ended_at, 0)),
       message_count = sessions.message_count + excluded.message_count
     """,
     [
       session.id,
       session.source,
       session[:project],
       session[:title],
       session[:started_at],
       session[:ended_at],
       session.message_count,
       session.file
     ]}
  end

  # FTS inserts come FIRST and dedupe against the `messages` primary key (an
  # indexed lookup): an FTS5 table can't be indexed, so a NOT EXISTS against
  # `messages_fts` itself is a full table scan per insert — fine for hundreds
  # of rows, fatal for a 20k-message initial import. "Row in `messages`"
  # tracks "row indexed" exactly, because the `INSERT OR IGNORE` below skips
  # whatever the guards skipped.
  defp message_statements(message) do
    [
      {"INSERT INTO messages_fts (session_id, seq, text)
        SELECT ?, ?, ? WHERE NOT EXISTS
          (SELECT 1 FROM messages WHERE session_id = ? AND seq = ?)",
       [message.session_id, message.seq, message.text, message.session_id, message.seq]},
      {"INSERT INTO messages_fts_tri (session_id, seq, text)
        SELECT ?, ?, ? WHERE NOT EXISTS
          (SELECT 1 FROM messages WHERE session_id = ? AND seq = ?)",
       [message.session_id, message.seq, message.text, message.session_id, message.seq]},
      {"INSERT OR IGNORE INTO messages (session_id, seq, id, parent_id, type, role, text, at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
       [
         message.session_id,
         message.seq,
         message[:id],
         message[:parent_id],
         message.type,
         message[:role],
         message.text,
         message[:at]
       ]}
    ]
  end

  defp tool_call_statement(call) do
    {"INSERT INTO tool_calls (session_id, message_seq, name, file_path, is_error)
      VALUES (?, ?, ?, ?, ?)",
     [call.session_id, call.message_seq, call[:name], call[:file_path], call[:is_error]]}
  end
end
