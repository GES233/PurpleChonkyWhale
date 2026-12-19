# AGENTS.md — working in `mammatus`

The agent's episodic memory: an incremental SQLite + FTS5 index over session
logs (the harness's own, plus kimi-code / codex / claude / DSH / Hermes),
exposed to the agent as four read-only `history_*` tools. Design lineage:
Hatchery's
"bitter lesson for agent memory" (agentic search over the raw event log
beats distilled memory stores) and Obelisk's coding-agent execution-memory
engineering (helpers control token budget; never dump whole sessions).

## Invariants

- **The index is a view; the logs are the truth.** Nothing here mutates a
  session log. Deleting the database and re-scanning must rebuild an
  equivalent store. There is no migration story for user data because there
  is no user data — only derived rows.
- **A component, not a seam.** Retrieval has exactly one consumer (the
  tools), so `Mammatus` mounts like `Clearance.Component` and provides
  `:history` = `%{store:, sources:}`. Tools reach it via `env[:scope]` +
  `Context.get/2` (`Mammatus.Tools.fetch_history/1`), mirroring
  `Tools.MemorySave`'s `:memory` lookup.
- **Raw exqlite, no Ecto.** The workload is bulk insert + FTS5 + ad-hoc raw
  SQL by design; a single GenServer (`Mammatus.Store`) owns the connection
  (WAL, `BEGIN IMMEDIATE` per file). Schema versions ride
  `PRAGMA user_version` (`Mammatus.Schema`).
- **Reads are bounded here, not by the caller.** Search returns snippets,
  `read` caps at 200 events per window, the SQL escape hatch caps at 500
  rows / 2000-byte cells. SQLite rarely loses information but overfetches
  happily; these caps are the model's token budget.
- **Read-only twice over.** `Query.readonly_guard/1` admits only
  SELECT/WITH/EXPLAIN by statement *head* (a full-string keyword scan would
  reject legal queries whose string literals mention `REPLACE`), and
  `Store`'s `:read_only` option installs a SQLite authorizer denying all
  mutation. Note: `:pragma` must stay *allowed* in the authorizer — FTS5
  reads trip SQLITE_PRAGMA internally, and bare PRAGMA statements are
  already rejected by the head guard.
- **Lossy common model for external sources.** Importers map kimi/codex/
  claude/dsh/hermes logs onto the same sessions/messages/tool_calls tables
  (source column distinguishes); provider-specific crumbs are dropped on
  purpose. Formats without a native sequence number use each line's byte
  offset as `seq` — stable across incremental tail parses. Compressed
  formats (DSH's `session.v4.jsonl.zstd`) declare `offset_strategy: :whole`
  and reparse the whole file on any change — zstd frames can't be seeked,
  and session logs are small enough that correctness beats incrementalism.
  Decompression is OTP's built-in `:zstd` (OTP 28+, no NIF).
- **Search routes by script.** `messages_fts` (unicode61) ranks Latin words;
  `messages_fts_tri` (trigram) answers CJK and mixed-script substrings —
  unicode61 treats a CJK run as ONE token, so the base index can never match
  inside it. CJK query → trigram → LIKE scan of canonical rows; Latin query →
  base FTS, trigram retry on a zero-miss, LIKE last (short tokens < 3 chars
  produce no trigrams and silently miss). Trigram needs SQLite ≥ 3.34; the
  like route needs nothing.
- **Database-backed sources.** `:hermes` reads Hermes' live `state.db`
  (opened `mode: :readonly`, never written) — one file holding *many*
  sessions, so a batch carries `sessions` (a list), not one `session`.
  `messages.id` is the native sequence: the byte watermark doubles as the
  high-water id and never equals the file size, keeping the file permanently
  "stale" so every scan runs one cheap `WHERE id > ?` tail query. Session
  metadata refreshes only for sessions with new messages; flag churn on
  imported rows (rewind, compaction) is deliberately not tracked.
- **Incremental and fault-tolerant.** `index_state` watermarks per file
  (`mtime`, `bytes_processed`); a shrunken file is dropped and reparsed; a
  torn trailing line waits; an undecodable line logs and skips; one bad
  file never blocks a scan. Freshness is pull-based: `Indexer.scan/2` runs
  at component start and before every tool answer (`ensure_fresh/2`) — no
  background timer, no `session/event` subscription (yet).

## Layout

- `lib/mammatus.ex` — the component (`use Dexterous.Component, provide: [:history]`).
- `lib/mammatus/store.ex` — connection-owning GenServer, migrations, authorizer.
- `lib/mammatus/schema.ex` — versioned DDL.
- `lib/mammatus/indexer.ex` — scan loop, watermarks, statement building.
- `lib/mammatus/import.ex` + `import/{harness,kimi,codex,claude,dsh,hermes}.ex` —
  importer behaviour, shared tail-reading, per-source mappings. Tail importers
  `use Mammatus.Import` for the common `parse_tail/2`; `import/acc.ex` owns the
  shared accumulator (`new/0`, `put_message/2`, `put_error/3`,
  `apply_errors/1`, `finish/2`). Hermes keeps its own accumulator and
  `parse_tail/2` (many sessions per file); the compressed DSH source keeps only
  its own `parse_tail/2` and still uses the shared accumulator.
- `lib/mammatus/query.ex` — the read API (search/sessions/read/query) with caps.
- `lib/mammatus/tools.ex` + `tools/{search,sessions,read,query}.ex` — the
  four `history_*` tools (`capabilities: [:memory]`, hence auto-allowed by
  both agent apps' default policies).

## Wiring

Both presets mount it: noctilucent indexes `<home>/sessions/<persona>` into
`<home>/<persona>/history.sqlite3`, nacreous its own `sessions/` dir; the
four tools append to every tool list. External sources opt in via
`:history_opts` (`sources: [%{type: :kimi, dir: "~/.kimi-code/sessions"}, …]`
— merging replaces the default list, so include the harness source too).

## Pitfalls

- FTS5 `MATCH`/`snippet()` reject table aliases — spell `messages_fts` out.
- FTS5 tables can't be indexed, so `WHERE NOT EXISTS (... messages_fts ...)`
  is a full scan *per insert* — an initial 20k-message import never finishes.
  The FTS inserts dedupe against the `messages` primary key instead and must
  precede the `INSERT OR IGNORE INTO messages` in `message_statements/1`;
  "row in `messages`" tracks "row indexed" exactly.
- `bind/2` raises `ArgumentError` on arity mismatch; the store converts that
  to an error tuple. Never let model SQL crash the pipeline.
- All message text (including `tool/result`) is capped at 10k bytes in the
  index; the raw file
  (`sessions.file`) is the drill-down path — tools' descriptions say so.
- Tests live in `test/mammatus/`; fixtures are inline JSONL strings (zstd
  fixtures are compressed in-test with OTP's `:zstd.compress/1`).
  `apps/mammatus/tmp/` is gitignored (smoke scripts, throwaway indexes).
