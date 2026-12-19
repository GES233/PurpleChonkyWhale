# AGENTS.md — umbrella root

Elixir umbrella for the PurpleChonkyWhale agent harness and the apps built on
it. This file is only the index. Each app's AGENTS.md / README.md is the
source of truth for that app's architecture; module moduledocs are the design
record for behaviour.

## Apps

| App | Role | Read next |
| --- | --- | --- |
| `apps/purple_chonky_whale` | Agent harness library: brain kernel and seams | [AGENTS](apps/purple_chonky_whale/AGENTS.md) |
| `apps/pcw_core` | Dependency-light execution core shared by the kernel and krill | [AGENTS](apps/pcw_core/AGENTS.md) |
| `apps/krill` | Standalone remote worker for file tools and subprocesses | [AGENTS](apps/krill/AGENTS.md) |
| `apps/clearance` | Shared authorization: policy ladder, leases, static analyzers | [README](apps/clearance/README.md) |
| `apps/mammatus` | SQLite/FTS5 history index exposed as `history_*` tools | [AGENTS](apps/mammatus/AGENTS.md) |
| `apps/cirrus` | Shared LLM entry point: model aliases and catalog lookups | [README](apps/cirrus/README.md) |
| `apps/noctilucent` | Personal agent application: personas, CLI, conversation service | [AGENTS](apps/noctilucent/AGENTS.md) |
| `apps/nacreous` | Headless work agent application: presets and artifacts | [AGENTS](apps/nacreous/AGENTS.md) |

## Umbrella-level rules

- Run `mix test` / `mix format` from this root; formatting is governed by the
  root `.formatter.exs` (`subdirectories: ["apps/*"]`) plus each app's own
  `.formatter.exs`. `apps/*/examples/` is intentionally excluded from
  formatting.
- Shared compile-time config (e.g. the codepagex whitelist) lives in the root
  `config/config.exs`; app-specific config goes under each app.
- Dependencies are vendored at the root `deps/`; Dexterous apps come from a
  sparse git checkout. `anubis_mcp` (+ its hard dep `peri`) backs the MCP
  client used by `PurpleChonkyWhale.MCP`.
- Keep documentation single-sourced: behaviour belongs in moduledocs, an
  app's invariants and pitfalls in its AGENTS/README, and this file should
  link to them rather than restate them.
