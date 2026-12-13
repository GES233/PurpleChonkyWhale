# 紫色大肥鱼 (umbrella)

An Elixir agent harness and the applications built on it.

- [`apps/purple_chonky_whale`](apps/purple_chonky_whale/README.md) — the
  harness library: durable session log, five pluggable seams (`:llm`,
  `:sessions`, `:tools`, `:memory`, `:sandbox`), the agent loop and run
  supervision. This is the integration surface for everything else.
- `apps/clearance` — shared authorization: decides whether a tool call may
  run (auto-allow, TTL leases, one serialized approval prompt) and owns the
  static shell/AST analyzers.
- `apps/cirrus` — shared LLM entry point in front of the `:llm` seam:
  named model aliases / endpoint profiles and centralized capability
  lookups.
- `apps/noctilucent` — the personal agent application (personas, personal
  interaction surface).
- `apps/nacreous` — the work agent application (multi-user, project
  progress).
- `apps/mammatus` — episodic memory: a SQLite + FTS5 index over session
  logs, exposed to the agent as read-only `history_*` tools.

Run everything from the umbrella root: `mix test`, `mix format`.
