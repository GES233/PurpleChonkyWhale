# Mammatus

Episodic memory for the agent: an incremental SQLite + FTS5 index over
session logs (the harness's own, plus kimi-code / codex / claude / DSH /
Hermes), exposed as four read-only tools — `history_search`,
`history_sessions`, `history_read`, `history_query`.

The agent searches its own past instead of having a distilled memory store
guess what it will need. The index is a disposable view; the JSONL logs stay
the source of truth.

```elixir
%Entry{
  id: :history,
  component: Mammatus,
  config: [
    index: "~/.pcw/personal/history.sqlite3",
    sources: [
      %{type: :harness, dir: "~/.pcw/sessions/personal"},
      %{type: :kimi, dir: "~/.kimi-code/sessions"},
      %{type: :dsh, dir: "~/.dsh/sessions"},
      %{type: :hermes, dir: "D:/Harnesses/Hermes"}
    ]
  ]
}
```

Both agent presets (`noctilucent`, `nacreous`) mount it by default for their
own session dirs; external sources opt in via `:history_opts`.

See [AGENTS.md](AGENTS.md) for the architecture invariants.
