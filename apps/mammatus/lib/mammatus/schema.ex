defmodule Mammatus.Schema do
  @moduledoc """
  Schema migrations for the history index.

  The index is a *view* over session JSONL logs, never the source of truth —
  deleting the database and re-scanning must always rebuild an equivalent
  store. Migrations are plain SQL applied in order; `PRAGMA user_version`
  records how far a database has gotten.

  Design notes:

  * `tool_results` deliberately get no table — agent sessions are
    self-narrating execution traces: the assistant's restatement of an
    observation is the primary retrieval surface, and the raw JSONL (its path
    is in `sessions.file`) remains available for drill-down. Tool *results*
    are folded into `messages` with `role = 'tool'` (text truncated, see the
    indexer), and tool *calls* keep a `file_path` anchor so "which session
    touched this file" stays answerable.
  * `messages_fts` is a plain FTS5 table (not contentless/external-content):
    rows are inserted by the indexer alongside `messages`, so no triggers are
    needed and a reparse can delete by `session_id`. `messages_fts_tri` is
    its trigram-tokenized twin (v2) for CJK/Latin substring search; both are
    written and dropped together.
  """

  @migrations [
    {1,
     [
       """
       CREATE TABLE sessions (
         id TEXT PRIMARY KEY,
         source TEXT NOT NULL,
         project TEXT,
         title TEXT,
         started_at INTEGER,
         ended_at INTEGER,
         message_count INTEGER NOT NULL DEFAULT 0,
         file TEXT NOT NULL
       )
       """,
       """
       CREATE TABLE messages (
         session_id TEXT NOT NULL REFERENCES sessions(id),
         seq INTEGER NOT NULL,
         id TEXT,
         parent_id TEXT,
         type TEXT NOT NULL,
         role TEXT,
         text TEXT NOT NULL,
         at INTEGER,
         PRIMARY KEY (session_id, seq)
       )
       """,
       """
       CREATE TABLE tool_calls (
         session_id TEXT NOT NULL,
         message_seq INTEGER NOT NULL,
         name TEXT NOT NULL,
         file_path TEXT,
         is_error INTEGER
       )
       """,
       """
       CREATE INDEX idx_tool_calls_file ON tool_calls(file_path)
       """,
       """
       CREATE VIRTUAL TABLE messages_fts USING fts5(
         session_id UNINDEXED,
         seq UNINDEXED,
         text
       )
       """,
       """
       CREATE TABLE index_state (
         file TEXT PRIMARY KEY,
         mtime INTEGER NOT NULL,
         bytes_processed INTEGER NOT NULL
       )
       """
     ]},
    {2,
     [
       # Trigram companion index (SQLite ≥ 3.34): unicode61 treats a run of
       # CJK as ONE token, so a base-FTS query for a Chinese substring ("状态机"
       # vs stored "隐式状态机") can never match — the trigram index is the
       # substring-capable route (see Query.search/3 routing).
       """
       CREATE VIRTUAL TABLE messages_fts_tri USING fts5(
         session_id UNINDEXED,
         seq UNINDEXED,
         text,
         tokenize='trigram'
       )
       """,
       """
       INSERT INTO messages_fts_tri (session_id, seq, text)
         SELECT session_id, seq, text FROM messages
       """
     ]}
  ]

  @doc "Ordered `{version, statements}` migrations, keyed by `PRAGMA user_version`."
  def migrations, do: @migrations
end
